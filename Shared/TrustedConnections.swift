import Foundation
import Network
import Combine
import CryptoKit

/// Authenticated request channel; never accepts a plaintext request.
@MainActor
final class TrustedConnections: ObservableObject {
    static let shared = TrustedConnections()
    static let service = "_duoconnect._tcp"
    @Published private(set) var macs: [NWBrowser.Result] = []
    @Published private(set) var status = ""
    @Published private(set) var lastFailure: String?
    @Published private(set) var discoveryFailure: String?
    @Published private(set) var connecting = false
    @Published private(set) var awaitingPairedMac: String?
    private var pairedWait: Task<Void, Never>?
    private var connectIntent: UUID?
    private var nearbyUnavailable: (() -> Void)?
    private var intentRetry: Task<Void, Never>?
    private var intentRound = 0
    private var intentDeadline = 0.0
    private var requestAccepted = false
    private var retryableRejection: (String) -> Bool = { _ in false }
    static let receiverDiscoveryPending = "Phone discovery is still pending. Keep both apps open and retry."
    @Published private(set) var serverStatus = "No paired-Mac service started"
    private var listeners: [String: NWListener] = [:]
    /// Phones whose pair-derived direct port was busy; their listener uses any free port.
    private var directPortTaken: Set<String> = []
    private var browser: BonjourBrowser?
    private var request: NWConnection?
    private var candidates: [NWConnection] = []
    private var receiver: StreamReceiver?
    private var linkObservation: AnyCancellable?
    private var hasStreamed = false
    private var serveName = ""
    private var handler: ((String, String, NWEndpoint) -> String?)?
    /// The trusted LAN channel can report the Mac's remote route or request
    /// a desktop session. Nothing about the relay is advertised over Bonjour.
    struct RemoteRequest {
        var desktop: (nonce: Data, endpoint: NWEndpoint)?
        /// The interface the authenticated request arrived on, for the Mac's link report.
        var interface: NWInterface.InterfaceType?
        var mode: RemoteAccess.Mode = .desktop
    }
    struct RemoteReply {
        let error: String?
        let relay: RemoteAccess.Server?
        var status = MacStatusReport()
        /// The phone's measured round trip from proof to reply. Never sent.
        var latencyMs: Double?
        var object: [String: Any] {
            var response: [String: Any] = ["accepted": error == nil]
            if let error { response["message"] = error }
            if let relay { response["relay"] = relay.text }
            if let battery = status.battery { response["battery"] = battery.percent; response["charging"] = battery.charging }
            switch status.link {
            case .ethernet: response["link"] = "ethernet"
            case .wifi(let generation):
                response["link"] = "wifi"
                if let generation { response["wifiGeneration"] = generation }
            case .cellular, nil: break
            }
            return response
        }

        /// Parses a Mac's reply. Unknown or malformed status fields read as
        /// absent, so a reply from an older Mac carries an empty status.
        static func parse(_ response: [String: Any], latencyMs: Double? = nil) -> RemoteReply? {
            guard let accepted = response["accepted"] as? Bool else { return nil }
            var status = MacStatusReport()
            if let percent = response["battery"] as? Int, (0...100).contains(percent) {
                status.battery = MacBattery(percent: percent, charging: response["charging"] as? Bool ?? false)
            }
            switch response["link"] as? String {
            case "ethernet": status.link = .ethernet
            case "wifi":
                let generation = (response["wifiGeneration"] as? String).flatMap { NetworkLink.wifiGenerations.contains($0) ? $0 : nil }
                status.link = .wifi(generation: generation)
            default: break
            }
            return RemoteReply(error: accepted ? nil : (response["message"] as? String ?? "Remote Control is unavailable."),
                               relay: (response["relay"] as? String).flatMap(RemoteAccess.Server.init),
                               status: status, latencyMs: latencyMs)
        }
    }
    var remoteHandler: ((String, RemoteRequest) -> RemoteReply)?
    var widgetSnapshotHandler: ((String) async -> Result<MacWidgetSnapshot, MacWidgetSnapshot.Failure>)?
    private var generation = UUID()
    @Published private(set) var browserDiagnostic = "Not searching for trusted Macs"
    @Published private(set) var rememberedPeers: [TrustedPeerRegistry.Record] = []
    @Published var allowTrustedPhones: Bool {
        didSet {
            preferences.set(allowTrustedPhones, forKey: "duo.allowTrustedPhones.v1")
            if !allowTrustedPhones { onDisabled?() }
            refreshServers()
        }
    }
    var onRevoked: ((String) -> Void)?
    var onDisabled: (() -> Void)?
    var onNetworkPathChanged: (() -> Void)?
    private var availability: () -> String? = { nil }
    private var suspended = false
    private var lifecycleActive = false
    private var observers: [NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var recovery: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryCount = 0
    private var selectedMac: String?
    private let preferences: UserDefaults
    private let erase: (String) throws -> Void
    private let requestTimeout: TimeInterval

    private let ownID: String
    private let lookup: (String) throws -> SymmetricKey?
    private let peers: () -> [String]
    init(ownID: String = PairingApprovalCoordinator.localID,
         lookup: @escaping (String) throws -> SymmetricKey? = { try SecurePairingKeyStore.load(peerID: $0) },
         peers: @escaping () -> [String] = { UserDefaults.standard.stringArray(forKey: "duo.securePeers.v1") ?? [] },
         preferences: UserDefaults = .standard,
         requestTimeout: TimeInterval = 15,
         erase: @escaping (String) throws -> Void = { try SecurePairingKeyStore.remove(peerID: $0) }) {
        self.ownID = ownID; self.lookup = lookup; self.peers = peers
        self.preferences = preferences; self.erase = erase
        self.requestTimeout = max(0.05, min(15, requestTimeout))
        self.allowTrustedPhones = preferences.object(forKey: "duo.allowTrustedPhones.v1") as? Bool ?? true
        refreshRecords()
    }
    deinit {
        listeners.values.forEach { $0.cancel() }; candidates.forEach { $0.cancel() }
        request?.cancel(); pathMonitor?.cancel()
        recovery?.cancel(); retry?.cancel(); intentRetry?.cancel()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }
    func listeningPort(for peer: String) -> NWEndpoint.Port? {
        guard let listener = listeners[peer], case .ready = listener.state,
              let port = listener.port, port.rawValue != 0 else { return nil }
        return port
    }

    static func identity(_ a: String, _ b: String) -> String { PairedTransport.identity(a, b) }

    private func refreshRecords() {
        rememberedPeers = TrustedPeerRegistry.records(peers: peers(), defaults: preferences)
    }

    private func watchLifecycle() {
        lifecycleActive = true
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(forName: .init("DuoPairSaved"), object: nil, queue: .main) { [weak self] note in
            let peer = note.object as? String
            Task { @MainActor in
                guard let self, self.lifecycleActive else { return }
                if let peer {
                    // Explicit re-pairing replaces the old key. Retire old Wi-Fi
                    // sessions before restoring listeners with the new key.
                    self.onRevoked?(peer)
                    if self.selectedMac == peer || self.preferences.string(forKey: "duo.selectedPairedMac") == peer {
                        self.receiver?.disconnectPairedStream(stopListening: true)
                    }
                }
                self.refreshRecords(); self.recoverAfterEnvironmentChange()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .init("DuoPairRevoked"), object: nil, queue: .main) { [weak self] note in
            guard let peer = note.object as? String else { return }
            Task { @MainActor in
                guard let self, self.lifecycleActive else { return }
                self.didRevoke(peer)
            }
        })
        let monitor = NWPathMonitor(); pathMonitor = monitor
        let filter = PathChangeFilter()
        monitor.pathUpdateHandler = { [weak self] update in
            guard filter.changed(update) else { return }
            Task { @MainActor in self?.scheduleRecovery() }
        }
        monitor.start(queue: DispatchQueue(label: "DuoDisplay.trusted-network"))
    }

    func serve(name: String, availability: @escaping () -> String? = { nil },
               retryableRejection: @escaping (String) -> Bool = { _ in false },
               handler: @escaping (String, String, NWEndpoint) -> String?) {
        self.serveName = name; self.handler = handler; self.availability = availability; self.retryableRejection = retryableRejection
        watchLifecycle(); refreshRecords(); refreshServers()
    }

    private func scheduleRecovery() {
        guard lifecycleActive else { return }
        recovery?.cancel()
        recovery = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self, self.lifecycleActive else { return }
            self.onNetworkPathChanged?()
            self.recoverAfterEnvironmentChange()
        }
    }
    /// Called by network changes, wake, foreground return and explicit Refresh.
    /// Rebuilds discovery/control listeners, never bypasses pairing or restarts capture.
    /// Remote Control owns the phone's paired listener while this returns true.
    /// LAN recovery (foreground, wake, path change, Refresh) then leaves the
    /// listener and live remote session alone; Remote Control restores LAN once
    /// when its attempt ends. A deliberate local Connect calls `onLocalTakeover`.
    var remoteOwnsListener: () -> Bool = { false }
    var onLocalTakeover: () -> Void = {}
    private(set) var recoveriesDeferredToRemote = 0

    func recoverAfterEnvironmentChange() {
        guard lifecycleActive else { return }
        retry?.cancel(); retry = nil; retryCount = 0
        refreshRecords()
        if remoteOwnsListener() { recoveriesDeferredToRemote += 1; return }
        if connectIntent != nil {
            refreshServers()
            fail(generation, message: "Network changed. Check the Mac is awake and retry.", retryable: !requestAccepted)
            return
        }
        if connecting { fail(generation, message: "Network changed. Check the Mac is awake and retry.") }
        refreshServers()
        if let receiver {
            if let peer = selectedMac ?? preferences.string(forKey: "duo.selectedPairedMac"), let key = try? lookup(peer) {
                let keyLookup = lookup
                try? receiver.startPairedStream(key: key, identity: Self.identity(ownID, peer), onReady: nil, authorize: {
                    guard let current = try? keyLookup(peer) else { return false }
                    return Self.sameKey(current, key)
                })
            }
            retryBrowse(receiver: receiver)
        }
    }
    func suspendForSleep() {
        suspended = true; stopServers()
        serverStatus = "Mac asleep or session unavailable. Wake and unlock it before connecting."
    }
    func resumeAfterWake() { suspended = false; recoverAfterEnvironmentChange() }
    private func stopServers() {
        listeners.values.forEach { $0.cancel() }; listeners = [:]
        candidates.forEach { $0.cancel() }; candidates = []
    }
    func shutdown() {
        finishConnectIntent()
        lifecycleActive = false
        handler = nil
        recovery?.cancel(); retry?.cancel(); pathMonitor?.cancel(); pathMonitor = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }; observers = []
        stopServers(); browser?.cancel(); browser = nil; request?.cancel(); request = nil
        generation = UUID(); connecting = false; linkObservation = nil
    }
    func revoke(_ peer: String) {
        do { try erase(peer); didRevoke(peer) }
        catch { didRevoke(peer); status = "Access revoked locally. Keychain removal failed; unlock and retry removal." }
    }
    private func didRevoke(_ peer: String) {
        if awaitingPairedMac == peer { fail(generation, message: "Pairing revoked. Approve a new pairing on both devices to reconnect.") }
        refreshRecords(); onRevoked?(peer)
        if selectedMac == peer || preferences.string(forKey: "duo.selectedPairedMac") == peer {
            preferences.removeObject(forKey: "duo.selectedPairedMac")
            fail(generation, message: "Pairing revoked. Approve a new pairing on both devices to reconnect.")
            selectedMac = nil
        }
        macs.removeAll { fields($0)?.mac == peer || fields($0) == nil }
        refreshServers()
    }
    private func scheduleServerRetry() {
        guard retry == nil, !suspended, allowTrustedPhones else { return }
        retryCount = min(retryCount + 1, 5)
        let delay = UInt64(1 << retryCount) * 1_000_000_000
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            self.retry = nil; self.refreshServers()
        }
    }

    private func refreshServers() {
        stopServers()
        guard handler != nil else { return }
        guard allowTrustedPhones, !suspended else {
            serverStatus = "Trusted-phone connections are disabled or the Mac is asleep."
            return
        }
        serverStatus = "No paired-Mac service registered; pair a phone first."
        candidates.forEach { $0.cancel() }; candidates = []
        for peer in peers() {
            do {
                guard let key = try lookup(peer) else { continue }
                let parameters = PairedTransport.parameters(key: key, identity: Self.identity(ownID, peer))
                let direct = NWEndpoint.Port(rawValue: PairedTransport.directPort(ownID, peer))
                let server = try direct.flatMap { directPortTaken.contains(peer) ? nil : try NWListener(using: parameters, on: $0) }
                    ?? NWListener(using: parameters)
                var txt = NWTXTRecord(); txt["mac"] = ownID; txt["phone"] = peer; txt["name"] = serveName
                let state = availability() ?? "ready"
                txt["state"] = state
                txt["signature"] = Data(HMAC<SHA256>.authenticationCode(for: Self.advertisement(self.ownID, peer, serveName, state: state), using: key)).base64EncodedString()
                server.service = .init(name: DeviceNameText.truncated(serveName + " " + String(peer.prefix(6)), maxBytes: 60),
                                       type: Self.service, domain: PairingDiscovery.domain, txtRecord: txt)
                server.newConnectionHandler = { [weak self, weak server] c in
                    Task { @MainActor in
                        guard let self, let server, self.allowTrustedPhones, !self.suspended,
                              self.listeners[peer] === server, self.candidates.count < 8 else { c.cancel(); return }
                        self.candidates.append(c)
                        let expiry = Task { try? await Task.sleep(nanoseconds: 15_000_000_000); if !Task.isCancelled { c.cancel() } }
                        c.stateUpdateHandler = { [weak self] state in
                            if case .ready = state {
                                Task { @MainActor in
                                    defer { expiry.cancel(); c.cancel(); self?.candidates.removeAll { $0 === c } }
                                    guard let self else { return }
                                    do {
                                        var challenge = PairingChallenge(now: Date())
                                        try await Self.send(["nonce": challenge.nonce.base64EncodedString(), "mac": self.ownID, "name": self.serveName,
                                                             "remoteControlV1": self.remoteHandler != nil,
                                                             "widgetSnapshotV1": self.widgetSnapshotHandler != nil,
                                                             "trackpadOnlyV1": self.remoteHandler != nil], on: c)
                                        let message = try await Self.read(c)
                                        var purpose = PairingChallenge.Purpose.connect
                                        if let declared = message["purpose"] {
                                            guard let text = declared as? String, let value = PairingChallenge.Purpose(rawValue: text),
                                                  [.remoteStatus, .remoteDesktop, .remoteTrackpad, .widgetSnapshotV1].contains(value) else { throw RequestError.invalid }
                                            purpose = value
                                        }
                                        guard let proofText = message["proof"] as? String, let proof = Data(base64Encoded: proofText),
                                              challenge.verify(proof, key: key, purpose: purpose, macID: self.ownID, phoneID: peer, now: Date()) else { throw RequestError.invalid }
                                        // Re-check current trust after TLS/challenge. A captured key from a
                                        // retired listener must never authorize a revoked/disabled peer.
                                        guard self.allowTrustedPhones, !self.suspended, self.listeners[peer] === server,
                                              let current = try self.lookup(peer),
                                              Self.sameKey(current, key) else { throw RequestError.invalid }
                                        if purpose == .widgetSnapshotV1 {
                                            guard let handler = self.widgetSnapshotHandler else { throw RequestError.invalid }
                                            let reply = await handler(peer)
                                            guard Date() < challenge.expiresAt,
                                                  self.allowTrustedPhones, !self.suspended, self.listeners[peer] === server,
                                                  let current = try self.lookup(peer), Self.sameKey(current, key) else { throw RequestError.invalid }
                                            switch reply {
                                            case .success(let snapshot):
                                                try await Self.send(["bytes": snapshot.jpeg.count,
                                                                     "capturedAt": snapshot.capturedAt.timeIntervalSince1970],
                                                                    followedBy: snapshot.jpeg, on: c)
                                            case .failure(let failure):
                                                try await Self.send(["message": String(failure.message.prefix(200))], on: c)
                                            }
                                            return
                                        }
                                        if purpose == .remoteStatus {
                                            guard let handler = self.remoteHandler else { throw RequestError.invalid }
                                            let interface = c.currentPath?.availableInterfaces.first?.type
                                            try await Self.send(handler(peer, .init(interface: interface)).object, on: c)
                                            return
                                        }
                                        guard let port = message["port"] as? UInt16, let p = NWEndpoint.Port(rawValue: port),
                                              case .hostPort(let host, _) = c.endpoint else { throw RequestError.invalid }
                                        let endpoint = NWEndpoint.hostPort(host: host, port: p)
                                        if purpose == .remoteDesktop || purpose == .remoteTrackpad {
                                            guard let handler = self.remoteHandler,
                                                  let nonce = (message["session"] as? String).flatMap({ Data(base64Encoded: $0) }),
                                                  nonce.count == 16 else { throw RequestError.invalid }
                                            let mode: RemoteAccess.Mode = purpose == .remoteTrackpad ? .trackpad : .desktop
                                            try await Self.send(handler(peer, .init(desktop: (nonce, endpoint), mode: mode)).object, on: c)
                                            return
                                        }
                                        guard let receiverID = message["receiver"] as? String, !receiverID.isEmpty else { throw RequestError.invalid }
                                        let error = self.availability() ?? self.handler?(peer, receiverID, endpoint) ?? (self.handler == nil ? "Mac is unavailable." : nil)
                                        Log.info("trusted request: verified peer; accepted=\(error == nil), retryable=\(error.map(self.retryableRejection) ?? false)")
                                        try await Self.send(["accepted": error == nil, "message": error ?? "Starting the display…",
                                                             "retryable": error.map(self.retryableRejection) ?? false], on: c)
                                    } catch { /* Authentication or framing failure: close without starting capture. */ }
                                }
                            }
                        }
                        c.start(queue: .main)
                    }
                }
                server.stateUpdateHandler = { [weak self, weak server] state in
                    Task { @MainActor in
                        guard let self, let server, self.listeners[peer] === server else { return }
                        switch state {
                        case .waiting(let error), .failed(let error):
                            // Another process owns the pair-derived port: reopen at once on any free port.
                            if case .posix(.EADDRINUSE) = error, self.directPortTaken.insert(peer).inserted {
                                self.refreshServers(); return
                            }
                            self.serverStatus = DiscoveryGuidance.failure(error, on: .mac)
                            self.scheduleServerRetry()
                        default: break
                        }
                    }
                }
                server.serviceRegistrationUpdateHandler = { [weak self, weak server] change in
                    Task { @MainActor in
                        guard let self, let server, self.listeners[peer] === server else { return }
                        switch change {
                        case .add:
                            self.retry?.cancel(); self.retry = nil; self.retryCount = 0
                            self.serverStatus = "Paired-Mac Bonjour service registered."
                        case .remove:
                            self.serverStatus = "Paired-Mac Bonjour registration lost. Restoring discovery…"
                            self.scheduleServerRetry()
                        @unknown default: break
                        }
                    }
                }
                listeners[peer] = server; server.start(queue: .main)
            } catch { serverStatus = "Saved pairing keys unavailable. Unlock the Mac; secure discovery will retry automatically."; scheduleServerRetry() }
        }
    }

    func clearFailure() { lastFailure = nil }
    func retryBrowse(receiver: StreamReceiver) {
        guard !connecting else { return }
        browser?.cancel(); browser = nil; macs = []
        browse(receiver: receiver)
    }

    func browse(receiver: StreamReceiver) {
        observe(receiver); watchLifecycle(); refreshRecords()
        guard browser == nil else { return }
        let b = BonjourBrowser(type: Self.service)
        browser = b
        if !connecting && awaitingPairedMac == nil && !receiver.connected { status = rememberedPeers.isEmpty
            ? "No trusted Macs saved. Use First-time pairing below; Refresh Macs only searches already approved Macs."
            : DiscoveryGuidance.noTrustedMac }
        b.onResults = { [weak self, weak b] results in
            Task { @MainActor in
                guard let self, let b, self.browser === b else { return }
                self.macs = results.filter { self.fields($0)?.phone == self.ownID }
                for result in self.macs {
                    if let peer = self.fields(result) {
                        TrustedPeerRegistry.rememberName(self.name(result), peer: peer.mac, defaults: self.preferences)
                    }
                }
                self.refreshRecords()
                self.tryPairedConnection()
                if !self.connecting && self.awaitingPairedMac == nil && !receiver.connected {
                    self.status = self.rememberedPeers.isEmpty
                        ? "No trusted Macs saved. Use First-time pairing below; Refresh Macs only searches already approved Macs."
                        : (self.macs.isEmpty ? DiscoveryGuidance.noTrustedMac : "Paired Mac found. Tap Connect; its permissions and availability will be checked securely.")
                }
            }
        }
        b.onState = { [weak self, weak b] state in
            Task { @MainActor in
                guard let self, let b, self.browser === b else { return }
                self.browserDiagnostic = b.diagnostic
                switch state {
                case .failed(let error), .waiting(let error):
                    let guidance = DiscoveryGuidance.failure(error, on: .phone)
                    self.discoveryFailure = guidance
                    if self.connectIntent != nil && !self.requestAccepted {
                        self.fail(self.generation,message:guidance,retryable:Self.transient(error))
                    } else if !self.connecting { self.status = guidance }
                case .ready: self.discoveryFailure = nil
                default: break
                }
            }
        }
        b.start()
    }

    func name(_ result: NWBrowser.Result) -> String {
        if case .bonjour(let txt) = result.metadata, let name = txt["name"] { return name }
        if case .service(let name, _, _, _) = result.endpoint { return name }
        return "Mac"
    }
    private static func advertisement(_ mac: String, _ phone: String, _ name: String, state: String? = nil) -> Data {
        if let state { return try! JSONEncoder().encode(["SideExtend discovery v2", mac, phone, name, state]) }
        return try! JSONEncoder().encode(["SideExtend discovery v1", mac, phone, name])
    }
    nonisolated static func sameKey(_ a: SymmetricKey, _ b: SymmetricKey) -> Bool {
        let bytes = a.withUnsafeBytes { Data($0) }
        let tag = HMAC<SHA256>.authenticationCode(for: bytes, using: b)
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: b.withUnsafeBytes { Data($0) }, using: b)
    }
    func result(for peer: String) -> NWBrowser.Result? { macs.first { fields($0)?.mac == peer } }
    func availabilityLabel(for peer: String) -> String {
        guard let result = result(for: peer) else { return "Unavailable — the Mac may be asleep/offline, trusted connections disabled, or this pairing revoked. It must be awake, unlocked and running SideExtend on this network." }
        if case .bonjour(let txt) = result.metadata, let state = txt["state"] { return state == "ready" ? "Ready to connect" : state }
        return "Available — readiness checked when connecting"
    }
    func canConnect(to peer: String) -> Bool {
        guard let result = result(for: peer), !connecting else { return false }
        // TXT availability is a hint and can be stale after a permission change.
        // The authenticated request checks current readiness before starting capture.
        _ = result
        return true
    }

    /// Uses the verified LAN peer's TLS listener without touching the existing
    /// Extend connection intent. Old Macs omit the capability and return nil.
    func requestRemoteControl(from peer: String, desktop: (nonce: Data, port: NWEndpoint.Port)? = nil,
                              endpoint: NWEndpoint? = nil, wifiOnly: Bool = false,
                              mode: RemoteAccess.Mode = .desktop) async -> RemoteReply? {
        guard let destination = endpoint ?? result(for: peer)?.endpoint,
              let key = try? lookup(peer), !Task.isCancelled else { return nil }
        let parameters = PairedTransport.parameters(key: key, identity: Self.identity(ownID, peer))
        #if os(iOS)
        if wifiOnly { parameters.requiredInterfaceType = .wifi }
        #endif
        let connection = NWConnection(to: destination, using: parameters)
        let deadline = Task {
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            connection.cancel()
        }
        defer { deadline.cancel(); connection.cancel() }
        return await withTaskCancellationHandler(operation: {
            guard await Self.ready(connection), !Task.isCancelled else { return nil }
            do {
                let challenge = try await Self.read(connection)
                let purpose: PairingChallenge.Purpose = desktop == nil ? .remoteStatus :
                    mode == .trackpad ? .remoteTrackpad : .remoteDesktop
                guard challenge["remoteControlV1"] as? Bool == true, challenge["mac"] as? String == peer,
                      let nonce = (challenge["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }),
                      let proof = PairingChallenge.proof(key: key, nonce: nonce, purpose: purpose, macID: peer, phoneID: ownID),
                      let current = try lookup(peer), Self.sameKey(current, key) else { return nil }
                if mode == .trackpad && challenge["trackpadOnlyV1"] as? Bool != true {
                    return .init(error: "Update SideExtend on this Mac to use standalone Trackpad.", relay: nil)
                }
                var message: [String: Any] = ["purpose": purpose.rawValue, "proof": proof.base64EncodedString()]
                if let desktop { message["session"] = desktop.nonce.base64EncodedString(); message["port"] = Int(desktop.port.rawValue) }
                let sent = ProcessInfo.processInfo.systemUptime
                try await Self.send(message, on: connection)
                let response = try await Self.read(connection)
                let latencyMs = (ProcessInfo.processInfo.systemUptime - sent) * 1000
                guard !Task.isCancelled, let reply = RemoteReply.parse(response, latencyMs: latencyMs),
                      let trusted = try lookup(peer), Self.sameKey(trusted, key) else { return nil }
                return reply
            } catch { return nil }
        }, onCancel: { connection.cancel() })
    }

    /// A single read-only snapshot over the authenticated LAN connection.
    /// The image has a separate bound from the small JSON control messages.
    func requestWidgetSnapshot(from peer: String, endpoint: NWEndpoint? = nil) async throws -> MacWidgetSnapshot {
        let unreachable = MacWidgetSnapshot.Failure("Keep SideExtend open on your Mac and connect both devices to the same local network.")
        guard let destination = endpoint ?? result(for: peer)?.endpoint, let key = try? lookup(peer) else { throw unreachable }
        try Task.checkCancellation()
        let connection = NWConnection(to: destination, using: PairedTransport.parameters(key: key, identity: Self.identity(ownID, peer)))
        let deadline = Task {
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            connection.cancel()
        }
        defer { deadline.cancel(); connection.cancel() }
        return try await withTaskCancellationHandler(operation: {
            guard await Self.ready(connection) else { throw unreachable }
            let challenge = try await Self.read(connection)
            guard challenge["mac"] as? String == peer else { throw RequestError.invalid }
            guard challenge["widgetSnapshotV1"] as? Bool == true else {
                throw MacWidgetSnapshot.Failure("Update SideExtend on your Mac to refresh the widget preview.")
            }
            let purpose = PairingChallenge.Purpose.widgetSnapshotV1
            guard let nonce = (challenge["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let proof = PairingChallenge.proof(key: key, nonce: nonce, purpose: purpose, macID: peer, phoneID: ownID),
                  let current = try lookup(peer), Self.sameKey(current, key) else { throw RequestError.invalid }
            try Task.checkCancellation()
            try await Self.send(["purpose": purpose.rawValue, "proof": proof.base64EncodedString()], on: connection)
            let header = try await Self.read(connection)
            if let message = header["message"] as? String, !message.isEmpty, message.utf8.count <= 800 {
                throw MacWidgetSnapshot.Failure(message)
            }
            guard let count = header["bytes"] as? Int, (1...MacWidgetSnapshot.maxBytes).contains(count),
                  let timestamp = header["capturedAt"] as? Double, timestamp.isFinite,
                  abs(timestamp - Date().timeIntervalSince1970) <= 60 else { throw RequestError.invalid }
            let jpeg = try await Self.exact(connection, count: count)
            try Task.checkCancellation()
            guard let current = try lookup(peer), Self.sameKey(current, key),
                  let snapshot = MacWidgetSnapshot(jpeg: jpeg, capturedAt: Date(timeIntervalSince1970: timestamp))
            else { throw RequestError.invalid }
            return snapshot
        }, onCancel: { connection.cancel() })
    }

    static func ready(_ connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: connection.stateUpdateHandler = nil; continuation.resume(returning: true)
                case .waiting, .failed, .cancelled: connection.stateUpdateHandler = nil; continuation.resume(returning: false)
                default: break
                }
            }
            connection.start(queue: .main)
        }
    }
    /// Called only for the phone's explicit Connect intent after both code approvals.
    /// Discovery metadata never authorizes the connection: result() validates the
    /// saved key signature, and connectTrusted performs the encrypted challenge.
    @discardableResult
    func connectAfterPairing(_ peer: String, receiver: StreamReceiver) -> Bool {
        beginConnectIntent(peer, receiver: receiver)
    }
    /// One explicit intent owns discovery, transport retries and video wait.
    /// Each round discards cached Bonjour endpoints and still requires the
    /// stored-key signed result plus a fresh TLS/challenge exchange.
    @discardableResult
    private func beginConnectIntent(_ peer: String, receiver: StreamReceiver, onNearbyUnavailable: (() -> Void)? = nil) -> Bool {
        if remoteOwnsListener() { onLocalTakeover() }   // explicit local choice wins
        guard !connecting, awaitingPairedMac == nil, !receiver.connected else { return false }
        guard (try? lookup(peer)) != nil else {
            lastFailure = "Saved pairing key is unavailable. Unlock the phone or approve pairing again on both devices."; status = lastFailure!; return false
        }
        observe(receiver)
        connectIntent = UUID(); awaitingPairedMac = peer; intentRound = 0
        nearbyUnavailable = onNearbyUnavailable
        intentDeadline = ProcessInfo.processInfo.systemUptime + min(15,max(0.15,requestTimeout*3))
        lastFailure = nil
        refreshConnectIntent()
        return true
    }
    private func finishConnectIntent() {
        connectIntent = nil; awaitingPairedMac = nil; nearbyUnavailable = nil
        pairedWait?.cancel(); pairedWait = nil; intentRetry?.cancel(); intentRetry = nil
    }
    private func refreshConnectIntent() {
        guard let intent = connectIntent, let receiver, awaitingPairedMac != nil else { return }
        guard intentRound < 3, ProcessInfo.processInfo.systemUptime < intentDeadline else {
            fail(generation,message:"Mac not reachable. Keep both apps open on the same Wi-Fi, then tap Try again. If pairing was removed on the Mac, use Forget in Settings, then pair again.", retryable: true); return
        }
        intentRound += 1
        Log.info("trusted connect: refresh round \(intentRound) of3")
        // Keep the already-authenticated listener and its port stable across
        // retries; restarting the public receiver every round creates another
        // registration gap on the Mac's receiver browser.
        if intentRound == 1 { receiver.ensureListening() }
        browser?.cancel(); browser = nil; macs = []
        browse(receiver:receiver)
        status = intentRound == 1 ? "Finding your Mac…" : "Refreshing connection…"
        pairedWait?.cancel()
        let discoveryTimeout = max(0.001,min(5,requestTimeout,intentDeadline-ProcessInfo.processInfo.systemUptime))
        pairedWait = Task { [weak self] in
            try? await Task.sleep(nanoseconds:UInt64(discoveryTimeout*1_000_000_000))
            guard !Task.isCancelled,let self,self.connectIntent == intent,!self.connecting else { return }
            if self.tryDirectConnection() { return }
            self.fail(self.generation,message:"Mac not reachable. Keep both apps open on the same Wi-Fi, then tap Try again. If pairing was removed on the Mac, use Forget in Settings, then pair again.",retryable:true)
        }
    }

    /// Saved when a Mac is paired from its nearby QR code, for networks where Bonjour never reaches the phone.
    func rememberDirectHosts(_ hosts: [String], for peer: String) {
        preferences.set(hosts, forKey: Self.directHostsKey(peer))
    }
    static func directHostsKey(_ peer: String) -> String { "duo.directHosts." + peer }

    /// Dials the address from the pairing QR code on the pair-derived port when
    /// Bonjour found nothing. The same TLS key and challenge still authenticate it.
    private func tryDirectConnection() -> Bool {
        guard let peer = awaitingPairedMac, let receiver, !connecting,
              let hosts = preferences.stringArray(forKey: Self.directHostsKey(peer)),
              let invite = LocalPairingInvite(name: "", port: 1, hosts: hosts),
              let port = NWEndpoint.Port(rawValue: PairedTransport.directPort(ownID, peer)) else { return false }
        let local = LocalPairingInvite.hosts(fromCandidates: RemoteAccessClient.localCandidates(port: 0))
        pairedWait?.cancel(); pairedWait = nil
        Log.info("trusted connect: no Bonjour result; dialing the address saved from the pairing QR code")
        connectTrusted(endpoint: .hostPort(host: .init(invite.preferredHost(localAddresses: local)), port: port),
                       macID: peer, receiver: receiver)
        return true
    }
    private func tryPairedConnection() {
        guard connectIntent != nil, intentRetry == nil, let peer = awaitingPairedMac,
              let result = result(for:peer), !connecting, let receiver else { return }
        pairedWait?.cancel(); pairedWait = nil
        connectTrusted(endpoint:result.endpoint,macID:peer,receiver:receiver)
    }
    @discardableResult
    func connectPeer(_ peer: String, onNearbyUnavailable: (() -> Void)? = nil) -> Bool {
        guard let receiver else { return false }
        return beginConnectIntent(peer, receiver: receiver, onNearbyUnavailable: onNearbyUnavailable)
    }
    private func fields(_ result: NWBrowser.Result) -> (mac: String, phone: String)? {
        guard case .bonjour(let txt) = result.metadata, let mac = txt["mac"], let phone = txt["phone"],
              let name = txt["name"], let signature = txt["signature"], let bytes = Data(base64Encoded: signature),
              let key = try? lookup(mac),
              HMAC<SHA256>.isValidAuthenticationCode(bytes, authenticating: Self.advertisement(mac, phone, name, state: txt["state"]), using: key) else { return nil }
        return (mac, phone)
    }

    @discardableResult
    func connect(_ result: NWBrowser.Result) -> Bool {
        guard !connecting, awaitingPairedMac == nil else { return false }
        guard let peer = fields(result), peer.phone == ownID else {
            lastFailure = "This Mac could not be verified. Approve matching pairing codes on both devices."; status = lastFailure!; return false
        }
        return connectPeer(peer.mac)
    }

    func connectTrusted(endpoint: NWEndpoint, macID: String, receiver: StreamReceiver) {
        guard !connecting else { return }
        observe(receiver)
        lastFailure = nil
        do {
            guard let key = try lookup(macID) else { lastFailure = "Pair with this Mac first."; status = lastFailure!; return }
            preferences.set(macID, forKey: "duo.selectedPairedMac")
            selectedMac = macID
            connecting = true; requestAccepted = false; status = "Connecting securely…"
            let token = UUID(); generation = token
            let c = NWConnection(to: endpoint, using: PairedTransport.parameters(key: key, identity: Self.identity(ownID, macID)))
            request = c
            let keyLookup = lookup
            try receiver.startPairedStream(key: key, identity: Self.identity(ownID, macID), onReady: { [weak self] port in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    c.stateUpdateHandler = { [weak self] state in
                        if case .ready = state {
                            Task { @MainActor in
                                guard let self, self.generation == token else { c.cancel(); return }
                                do {
                                    let challenge = try await Self.read(c)
                                    guard challenge["mac"] as? String == macID,
                                          let n = challenge["nonce"] as? String, let nonce = Data(base64Encoded: n),
                                          let proof = PairingChallenge.proof(key: key, nonce: nonce, purpose: .connect, macID: macID, phoneID: self.ownID) else { throw RequestError.invalid }
                                    try await Self.send(["proof": proof.base64EncodedString(), "port": Int(port.rawValue), "receiver": StreamReceiver.installID], on: c)
                                    let response = try await Self.read(c)
                                    guard self.generation == token else { return }
                                    let message = response["message"] as? String ?? "Connection failed. Retry."
                                    guard response["accepted"] as? Bool == true else { self.fail(token, message: message, retryable: response["retryable"] as? Bool == true); return }
                                    self.requestAccepted = true
                                    Log.info("trusted connect: request accepted; waiting for video")
                                    self.status = message
                                    c.cancel(); self.request = nil
                                    Task { [weak self] in
                                        try? await Task.sleep(nanoseconds: UInt64((self?.requestTimeout ?? 15) * 1_000_000_000))
                                        guard let self, self.generation == token, !receiver.link.phase.isStreaming else { return }
                                        self.fail(token, message: "The Mac did not start video. Wake and unlock it, check capture/control permissions, then retry.")
                                    }
                                } catch { self.fail(token, message: "Mac unreachable or authentication failed. Tap Try again.", retryable: Self.transient(error)) }
                            }
                        } else {
                            switch state {
                            case .failed(let error), .waiting(let error):
                                Task { @MainActor in self?.fail(token, message: "Mac unreachable or pairing key rejected. Check that it is awake, unlocked and running SideExtend on this network, then tap Try again.", retryable: Self.transient(error)) }
                            default: break
                            }
                        }
                    }
                    c.start(queue: .main)
                }
            }, authorize: {
                guard let current = try? keyLookup(macID) else { return false }
                return Self.sameKey(current, key)
            })
            let preAcceptanceTimeout = connectIntent == nil ? requestTimeout
                : max(0.001,min(requestTimeout,intentDeadline-ProcessInfo.processInfo.systemUptime))
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(preAcceptanceTimeout * 1_000_000_000))
                guard let self, self.generation == token, self.connecting, !self.requestAccepted else { return }
                self.fail(token, message: "Connection timed out. Check the Mac and tap Try again.", retryable: true)
            }
        } catch { fail(generation, message: "Pairing key or secure listener unavailable. Unlock and retry.") }
    }
    private func observe(_ receiver: StreamReceiver) {
        self.receiver = receiver
        linkObservation = receiver.$link.receive(on: DispatchQueue.main).sink { [weak self] link in
            Task { @MainActor in
                guard let self, receiver.link == link else { return }
                if link.phase.isStreaming {
                    self.finishConnectIntent(); self.generation = UUID(); self.request?.cancel(); self.request = nil
                    self.connecting = false; self.lastFailure = nil
                    self.hasStreamed = true
                    self.status = "Connected via " + link.phase.fullLabel
                } else if link.phase.isInTransition {
                    self.status = link.phase.fullLabel
                } else if link.phase == .disconnected, self.hasStreamed {
                    self.hasStreamed = false
                    self.status = "Disconnected. Choose Connect to try again."
                }
            }
        }
    }
    func cancel() { finishConnectIntent(); fail(generation, message: "Connection cancelled."); lastFailure = nil }
    private func fail(_ token: UUID, message: String, retryable: Bool = false) {
        guard generation == token else { return }
        let accepted = requestAccepted
        generation = UUID(); request?.cancel(); request = nil; hasStreamed = false
        connecting = false; requestAccepted = false
        pairedWait?.cancel(); pairedWait = nil
        if retryable, !accepted, let intent = connectIntent, intentRound < 3,
           ProcessInfo.processInfo.systemUptime < intentDeadline,
           let peer = awaitingPairedMac, (try? lookup(peer)) != nil {
            browser?.cancel(); browser = nil; macs = []
            status = "Refreshing connection…"; lastFailure = nil
            intentRetry?.cancel()
            let delay = min(intentRound == 1 ? 0.5 : 1.5,max(0,intentDeadline-ProcessInfo.processInfo.systemUptime))
            intentRetry = Task { [weak self] in
                try? await Task.sleep(nanoseconds:UInt64(delay*1_000_000_000))
                guard !Task.isCancelled,let self,self.connectIntent == intent else { return }
                self.intentRetry = nil; self.refreshConnectIntent()
            }
            Log.info("trusted connect: transient failure; bounded refresh scheduled")
        } else {
            let fallback = retryable && !accepted ? nearbyUnavailable : nil
            receiver?.disconnectPairedStream(stopListening: true)
            finishConnectIntent()
            status = message
            lastFailure = fallback == nil ? message : nil
            if let fallback {
                Log.info("trusted connect: nearby transport unavailable; trying relay")
                fallback()
            } else {
                Log.info("trusted connect: stopped; actionable failure")
            }
        }
    }
    private static func transient(_ error: Error) -> Bool {
        if let error = error as? RequestError { if case .closed = error { return true }; return false }
        guard let error = error as? NWError, !DiscoveryGuidance.isPolicyDenied(error) else { return false }
        switch error {
        case .dns: return true
        case .posix(let code):
            return [.ECONNREFUSED,.ECONNRESET,.ENETDOWN,.ENETUNREACH,.EHOSTUNREACH,.ETIMEDOUT,.EADDRNOTAVAIL,.ENOTCONN,.EPIPE].contains(code)
        case .tls: return false // Wrong/revoked keys and protocol failures are never retried blindly.
        default: return false
        }
    }
    enum RequestError: Error { case invalid, closed }
    static func send(_ object: [String: Any], followedBy payload: Data? = nil, on c: NWConnection) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        var size = UInt32(data.count).bigEndian; var frame = Data(bytes: &size, count: 4); frame.append(data)
        if let payload { frame.append(payload) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            c.send(content: frame, completion: .contentProcessed { e in if let e { continuation.resume(throwing: e) } else { continuation.resume() } })
        }
    }
    static func read(_ c: NWConnection) async throws -> [String: Any] {
        let header = try await exact(c, count: 4)
        let count = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard count > 0, count <= 4096 else { throw RequestError.invalid }
        let data = try await exact(c, count: count)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw RequestError.invalid }
        return object
    }
    private static func exact(_ c: NWConnection, count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            c.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: RequestError.closed) }
            }
        }
    }
}
