import Foundation
import Network
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

/// Phone side of Remote Control: connect to an already-paired Mac from any
/// network, and account-free QR first pairing.
///
/// The phone's paired TLS listener is switched to the REMOTE purpose (ECDHE-PSK
/// suite, remote key, no Bonjour). The relay leg is spliced into that listener
/// over loopback, so admission is the same authenticated paired path as Wi-Fi;
/// a loopback address never grants the USB exception (StreamReceiver.adopt).
@MainActor
final class RemoteAccessClient: ObservableObject {
    static let shared = RemoteAccessClient()

    enum Phase: Equatable {
        case idle
        case connecting(String, Stage)
        case connected(String)
        case reconnecting(String)
        case macLocked(LockedMacSessionState)
        case failed(String, wifiCode: WiFiSupportCode? = nil)
    }

    enum WiFiSupportCode: String {
        case macNotFound = "WIFI-01"
        case macNotVerified = "WIFI-02"
        case requestUnanswered = "WIFI-03"
        case streamDidNotStart = "WIFI-04"
        case closedDuringSetup = "WIFI-05"
        case requestRejected = "WIFI-06"
        case phoneSetupFailed = "WIFI-07"
        case macAsleep = "WIFI-08"
        case connectionLost = "WIFI-09"
    }
    var isConnecting: Bool {
        switch phase {
        case .connecting, .reconnecting: return true
        default: return false
        }
    }

    var isPairing: Bool { pairSession != nil || link != nil }

    func clearFailure() {
        if case .failed = phase {
            failedWiFiMacID = nil
            phase = .idle
        }
    }

    enum Stage: String, Equatable { case local = "Checking your Mac on Wi-Fi…", relay = "Contacting the relay service…", request = "Asking the Mac…", stream = "Starting the secure stream…" }
    enum Availability: Equatable {
        case checking, online, local, unavailable(String)

        var title: String {
            switch self {
            case .checking: return "Checking availability…"
            case .online: return "Online"
            case .local: return "Ready on this network"
            case .unavailable(let reason): return reason
            }
        }
    }

    struct Dependencies {
        var ownID: () -> String = { PairingApprovalCoordinator.localID }
        var key: @Sendable (String) -> SymmetricKey? = { try? SecurePairingKeyStore.load(peerID: $0) }
        /// Return the phone to its normal local (Wi-Fi/USB) listener.
        /// The LAN coordinator that must not fight Remote Control for the listener.
        var trusted: @MainActor () -> TrustedConnections = { TrustedConnections.shared }
        /// Return the phone to its normal local listener (called once per attempt end).
        var restoreLocal: @MainActor (StreamReceiver?, TrustedConnections) -> Void = { receiver, trusted in
            receiver?.disconnectForUser()
            trusted.recoverAfterEnvironmentChange()
        }
        var connectTimeout: TimeInterval = 45
        var reconnectTimeout: TimeInterval = RemoteAccess.reconnectTimeout
        var wifiDiscoveryTimeout: TimeInterval = 5
        /// Unverified LAN addresses from the visible pairing advertisement for a Mac name.
        var wifiAddressHints: @MainActor (String, TimeInterval) async -> [String] = {
            await PairingDiscovery.shared.addressHints(forMacNamed: $0, before: $1)
        }
        var noRouteRetries = 4
        var noRouteDelay: TimeInterval = 2
        /// Direct-path candidates offered to the Mac (tests can disable them).
        var candidates: (UInt16) -> [String] = { RemoteAccessClient.localCandidates(port: $0) }
        var tailscaleCandidates: (UInt16) -> [String] = { RemoteAccessClient.localCandidates(port: $0, scope: .tailscale) }
        /// Re-arms of an unmatched relay leg before giving up (exponential backoff).
        var maxRelayRearms = 8
        var relayLegTimeout: TimeInterval = 30
        /// After a BUSY refusal, how long a direct path may still win.
        var busyGrace: TimeInterval = 6
        /// Approval/Keychain coordinator for QR pairing (tests inject one with a fake save).
        var pairingCoordinator: @MainActor () -> PairingApprovalCoordinator = { .shared }
        var pairLegTimeout: TimeInterval = 30
        var defaults: UserDefaults = .standard
        var cableControlPort: NWEndpoint.Port = RemoteCableControl.port
        var biometricApprover: any BiometricApproving = SystemBiometricApprover()
        var lockPollInterval: TimeInterval = 1.5
    }

    var biometricCapability: BiometricCapability { deps.biometricApprover.capability() }

    @Published private(set) var phase: Phase = .idle
    /// The Mac the current attempt is for (UI progress on the selected row only).
    @Published private(set) var activeMacID: String?
    var activeMode: RemoteAccess.Mode? { attempt?.mode }
    var activeRoute: DesktopConnectionRoute? { attempt?.route }
    var isRecoveringConnection: Bool { attempt?.recoveryDeadline != nil }
    var waitingForMacWake: Bool { attempt?.wakeNotice == true }
    private(set) var failedWiFiMacID: String?
    @Published private(set) var pairingStatus: String?
    @Published private(set) var wifiDiagnostic = "Wi-Fi / LAN: no connection attempt yet"
    /// Relay per paired Mac (each QR carries its Mac's relay); never one global value.
    @Published private(set) var servers: [String: String] = [:]
    @Published private(set) var availability: [String: Availability] = [:]
    @Published private(set) var localAvailability: [String: Availability] = [:]
    /// The latest result of each availability check, ready or not, for the widgets.
    @Published private(set) var widgetChecks: [String: [MacHomeWidgetState.Route: MacHomeWidgetState.Check]] = [:]
    /// Round trips of the last successful checks, kept beside their availability.
    @Published private(set) var relayLatencyMs: [String: Double] = [:]
    @Published private(set) var localLatencyMs: [String: Double] = [:]
    /// Battery and link from the Mac's last LAN status reply.
    @Published private(set) var macStatus: [String: MacStatusReport] = [:]
    @Published private var cableStatus: [String: Availability] = [:]
    /// Whether each Mac's last relay probe said it answers `preview` requests.
    private(set) var relayPreviewSupport: [String: Bool] = [:]
    /// LAN addresses each Mac sent over Away from Home. Unverified hints.
    private(set) var relayLANAddresses: [String: [String]] = [:]
    private var relayLANPorts: [String: UInt16] = [:]
    /// Macs with a relayed screen-preview request in flight. The request owns
    /// the phone's relay mailbox until it ends.
    private var relayedPreviews: Set<String> = []
    static let serversKey = "duo.remote.servers.v1"

    private let deps: Dependencies
    private weak var receiver: StreamReceiver?
    private var attempt: Attempt?
    private var pairSession: RemoteQRPairingSession?
    private var availabilityChecks: [String: (mailbox: RemoteMailbox, deadline: Task<Void, Never>)] = [:]
    private var localChecks: [String: Task<Void, Never>] = [:]
    private var availabilityGeneration = UUID()
    private var cableListener: NWListener?
    private var cableConnections: [NWConnection] = []
    private var cableExpiry: [String: Task<Void, Never>] = [:]
    private var macUnlockPollTask: Task<Void, Never>?
    private var macUnlockPollMailbox: RemoteMailbox?
    private static let quickConnectAttemptTimeout: TimeInterval = 8

    /// Everything one connect attempt owns; torn down exactly once.
    @MainActor private final class Attempt {
        let id = UUID(), macID: String, name: String, nonce: Data, keys: RemoteAccess.Keys
        let mode: RemoteAccess.Mode
        let route: DesktopConnectionRoute?
        let requireTailscale: Bool
        /// Remaining routes for an automatic connection request.
        /// Nil means this attempt was started for a single route.
        let fallbackRoutes: [DesktopConnectionRoute]?
        var supportProbe: Data?
        var remoteModeConfirmed = false
        var mailbox: RemoteMailbox?
        var splice: RemoteSplice?
        var listenerPort: NWEndpoint.Port?
        var tailnetHost: String?
        var localEndpoint: NWEndpoint?
        var wifiStreamOnControl = false
        var recoveryDeadline: TimeInterval?
        var wakeNotice = false
        var registered = false, sent = false, accepted = false
        var noRoute = 0
        var mailboxRetries = 0
        var rearms = 0
        var relayBusy = false
        var replay = RemoteReplayGuard()
        var tasks: [Task<Void, Never>] = []
        var ended = false
        var local = false
        var requiresTailscale: Bool { requireTailscale && !local }
        var waitsForFirstFrame: Bool { mode != .trackpad && (fallbackRoutes != nil || (route == .wifi && mode == .desktop)) }
        var triedLocal = false
        var canFallBackToDirect = false
        init(macID: String, name: String, nonce: Data, keys: RemoteAccess.Keys, mode: RemoteAccess.Mode,
             route: DesktopConnectionRoute?, requireTailscale: Bool, fallbackRoutes: [DesktopConnectionRoute]?) {
            self.macID = macID; self.name = name; self.nonce = nonce; self.keys = keys
            self.mode = mode
            self.route = route
            self.requireTailscale = requireTailscale
            self.fallbackRoutes = fallbackRoutes
        }
        func tearDown() {
            guard !ended else { return }
            ended = true
            tasks.forEach { $0.cancel() }; tasks = []
            splice?.cancel(); splice = nil
            mailbox?.cancel(); mailbox = nil
        }
    }

    private(set) var restoreCount = 0
    init(_ deps: Dependencies = Dependencies()) {
        self.deps = deps
        let trusted = deps.trusted()
        trusted.remoteOwnsListener = { [weak self] in self?.attempt != nil }
        trusted.onLocalTakeover = { [weak self] in self?.takeover() }
        servers = deps.defaults.dictionary(forKey: Self.serversKey) as? [String: String] ?? [:]
    }

    func server(for macID: String) -> RemoteAccess.Server? { servers[macID].flatMap(RemoteAccess.Server.init) }
    /// Macs this phone can reach remotely (paired AND relay known).
    var remoteMacIDs: Set<String> { Set(servers.keys.filter { server(for: $0) != nil && deps.key($0) != nil }) }
    private func remember(server: RemoteAccess.Server, for macID: String) {
        guard servers[macID] != server.text else { return }
        finishAvailabilityCheck(macID)
        availability.removeValue(forKey: macID)
        relayLatencyMs.removeValue(forKey: macID)
        servers[macID] = server.text; deps.defaults.set(servers, forKey: Self.serversKey)
    }
    var ownID: String { deps.ownID() }
    private func isCurrent(_ a: Attempt) -> Bool { attempt === a && !a.ended }

    /// Saved Macs prove they are online with the same nonce-bound exchange used
    /// to link an existing pairing. These checks never reserve a stream.
    func refreshAvailability() {
        guard attempt == nil, link == nil, pairSession == nil else { return }
        let trusted = deps.trusted()
        let nearby = trusted.rememberedPeers.map(\.id).filter { trusted.hasLocalEndpoint(for: $0) }
        let remote = remoteMacIDs
        widgetChecks = widgetChecks.filter { remote.contains($0.key) || nearby.contains($0.key) }
        for id in Array(availabilityChecks.keys) where !remote.contains(id) { finishAvailabilityCheck(id) }
        availability = availability.filter { remote.contains($0.key) }
        relayLatencyMs = relayLatencyMs.filter { remote.contains($0.key) }
        relayLANAddresses = relayLANAddresses.filter { remote.contains($0.key) }
        relayLANPorts = relayLANPorts.filter { remote.contains($0.key) }
        for id in Array(localChecks.keys) where !nearby.contains(id) { localChecks.removeValue(forKey: id)?.cancel() }
        localAvailability = localAvailability.filter { nearby.contains($0.key) }
        localLatencyMs = localLatencyMs.filter { nearby.contains($0.key) }
        macStatus = macStatus.filter { nearby.contains($0.key) }
        for id in nearby where localChecks[id] == nil {
            if localAvailability[id] == nil { localAvailability[id] = .checking }
            let generation = availabilityGeneration
            localChecks[id] = Task { [weak self] in
                let response = await trusted.localControlStatus(for: id)
                guard let self, !Task.isCancelled, self.availabilityGeneration == generation, self.attempt == nil else { return }
                self.localChecks[id] = nil
                if let relay = response?.relay { self.remember(server: relay, for: id) }
                if let response { self.localAvailability[id] = response.error.map(Availability.unavailable) ?? .local }
                else { self.localAvailability[id] = .unavailable("Couldn’t verify this Mac on your local network.") }
                self.localLatencyMs[id] = response?.error == nil ? response?.latencyMs : nil
                self.macStatus[id] = response?.status
                self.widgetChecks[id, default: [:]][.wifi] = .init(ready: response != nil && response?.error == nil, at: .now)
            }
        }
        for id in remote where availabilityChecks[id] == nil && !relayedPreviews.contains(id) {
            guard let key = deps.key(id), let relay = server(for: id) else { continue }
            checkAvailability(id, server: relay, key: key)
        }
    }

    /// Whether a screen preview can travel over Away from Home: a relay is
    /// set up for this Mac and the person hasn't limited Away from Home to Tailscale.
    func canRelayPreview(for macID: String) -> Bool {
        server(for: macID) != nil && deps.key(macID) != nil && !deps.defaults.bool(forKey: RemoteAccess.requireTailscaleKey)
    }

    /// Captures one still over a paired connection. A failed transport can
    /// fall back to another route. A refusal from the Mac ends the request.
    func requestScreenSnapshot(for macID: String) async throws -> MacWidgetSnapshot {
        let trusted = deps.trusted()
        let canRelay = canRelayPreview(for: macID)
        let deadline = ProcessInfo.processInfo.systemUptime + (canRelay ? 1 : 2)
        while !trusted.hasLocalEndpoint(for: macID), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        func local() async throws -> MacWidgetSnapshot {
            Log.info("preview refresh: asking the Mac over Wi-Fi / LAN")
            return try await trusted.requestWidgetSnapshot(from: macID)
        }
        func relay() async throws -> MacWidgetSnapshot {
            Log.info("preview refresh: asking the Mac over Away from Home")
            return try await requestRelayedScreenSnapshot(for: macID)
        }

        if canRelay, trusted.result(for: macID) == nil, localAvailability[macID] != .local {
            do { return try await relay() }
            catch let remoteFailure as MacWidgetSnapshot.Failure
                where (remoteFailure.isTransportFailure || remoteFailure.kind == .unsupported)
                    && trusted.hasLocalEndpoint(for: macID) {
                do { return try await local() }
                catch let localFailure as MacWidgetSnapshot.Failure where localFailure.isTransportFailure {
                    throw remoteFailure
                }
            }
        }
        do { return try await local() }
        catch let failure as MacWidgetSnapshot.Failure where failure.isTransportFailure {
            if canRelay { return try await relay() }
            if server(for: macID) != nil, deps.defaults.bool(forKey: RemoteAccess.requireTailscaleKey) {
                throw MacWidgetSnapshot.Failure(
                    "Screen previews need Wi-Fi / LAN when Require Tailscale for Away from Home is on.", kind: .unreachable)
            }
            throw failure
        }
    }

    /// Joins a loopback connection to this phone's paired listener on the Mac.
    /// The exchange uses the usual TLS-PSK `widgetSnapshotV1` request, so the relay only carries
    /// ciphertext. The request is a sealed signal on the existing mailbox.
    private func requestRelayedScreenSnapshot(for macID: String) async throws -> MacWidgetSnapshot {
        let unreachable = MacWidgetSnapshot.Failure(
            "Your Mac didn’t answer over Remote Access. Check that it’s awake, SideExtend is open and Remote Control is on.",
            kind: .unreachable)
        let unsupported = MacWidgetSnapshot.Failure(
            "Update SideExtend on your Mac to refresh the screen preview over Remote Access.", kind: .unsupported)
        guard canRelayPreview(for: macID), let server = server(for: macID), let key = deps.key(macID) else { throw unreachable }
        guard attempt == nil, link == nil, pairSession == nil, !relayedPreviews.contains(macID) else {
            throw MacWidgetSnapshot.Failure("SideExtend is busy connecting. Try again in a moment.", kind: .changed)
        }
        relayedPreviews.insert(macID)
        finishAvailabilityCheck(macID)
        let keys = RemoteAccess.Keys(pairingKey: key)
        let me = ownID, nonce = RemoteSignal.freshNonce()
        let probe = relayPreviewSupport[macID] == true ? nil : RemoteSignal.freshNonce()
        let box = RemoteMailbox(server: server, route: keys.phoneRoute)
        var splice: RemoteSplice?
        var port: RemoteLoopbackPort?
        defer {
            box.cancel(); splice?.cancel(); port?.cancel()
            relayedPreviews.remove(macID)
        }

        // 1. Ask the Mac, on the sealed mailbox, to join a relay leg to its listener.
        let answer = OneShot<Result<Void, MacWidgetSnapshot.Failure>>()
        var replay = RemoteReplayGuard()
        let send: (RemoteSignal.Kind, Data) -> Void = { [weak box] kind, nonce in
            let request = RemoteSignal(kind: kind, from: me, to: macID, nonce: nonce, timestamp: Date().timeIntervalSince1970)
            if let sealed = try? request.seal(keys: keys, route: keys.macRoute) { box?.send(to: keys.macRoute, sealed) }
        }
        box.onRegistered = {
            if let probe { send(.probe, probe) }
            else { send(.preview, nonce) }
        }
        box.onMessage = { [weak self] payload in
            guard let reply = try? RemoteSignal.open(payload, keys: keys, route: keys.phoneRoute, expectFrom: macID,
                                                     expectTo: me, replay: &replay) else { return }
            if let probe, reply.replyTo == probe, reply.kind == .probeOK {
                let supported = reply.supportsPreview == true
                self?.relayPreviewSupport[macID] = supported
                if supported { send(.preview, nonce) }
                else { answer.resolve(.failure(unsupported)) }
                return
            }
            guard reply.replyTo == nonce || (probe != nil && reply.replyTo == probe && reply.kind == .declined) else { return }
            switch reply.kind {
            case .accepted: answer.resolve(.success(()))
            case .declined: answer.resolve(.failure(.init(reply.reason ?? unreachable.message)))
            default: break
            }
        }
        box.onNoRoute = { route in if route == keys.macRoute { answer.resolve(.failure(unreachable)) } }
        box.onState = { state in
            switch state {
            case .waiting, .failed:
                answer.resolve(.failure(.init("The relay is unreachable. Check your internet connection and try again.",
                                              kind: .unreachable)))
            default: break
            }
        }
        let accepted = try await answer.wait(timeout: 8, start: { box.start() }) {
            .failure(.init("Your Mac didn’t answer in time. Keep SideExtend open on your Mac and try again.", kind: .timedOut))
        }
        try accepted.get()
        try Task.checkCancellation()

        // 2. A loopback port for the TLS client; its one connection rides the relay.
        let ready = OneShot<NWEndpoint.Port?>()
        let tag = keys.relayTag(nonce: nonce)
        let relayLegTimeout = deps.relayLegTimeout
        port = try RemoteLoopbackPort(onConnection: { connection in
            Task { @MainActor in
                guard splice == nil else { connection.cancel(); return }
                splice = RemoteSplice.relay(server: server, tag: tag, role: .phone, local: connection,
                                            timeout: relayLegTimeout)
            }
        }, onReady: { ready.resolve($0) })
        guard let local = try await ready.wait(timeout: 2, start: {}, otherwise: { nil }) else { throw unreachable }
        do {
            return try await deps.trusted().requestWidgetSnapshot(from: macID, endpoint: .hostPort(host: "127.0.0.1", port: local))
        } catch let failure as MacWidgetSnapshot.Failure where failure.kind == .unreachable {
            throw unreachable
        }
    }

    func stopAvailabilityChecks(invalidate: Bool = false) {
        availabilityGeneration = UUID()
        localChecks.values.forEach { $0.cancel() }; localChecks = [:]
        for id in Array(availabilityChecks.keys) { finishAvailabilityCheck(id) }
        if invalidate { availability = [:]; localAvailability = [:]; relayLatencyMs = [:]; localLatencyMs = [:]; macStatus = [:]; relayLANAddresses = [:]; relayLANPorts = [:] }
    }

    private func finishAvailabilityCheck(_ id: String) {
        guard let check = availabilityChecks.removeValue(forKey: id) else { return }
        check.deadline.cancel()
        check.mailbox.cancel()
    }

    private func checkAvailability(_ id: String, server: RemoteAccess.Server, key: SymmetricKey) {
        let keys = RemoteAccess.Keys(pairingKey: key)
        let box = RemoteMailbox(server: server, route: keys.phoneRoute)
        let me = ownID, nonce = RemoteSignal.freshNonce()
        var replay = RemoteReplayGuard()
        var probeSent: TimeInterval?
        if availability[id] == nil { availability[id] = .checking }
        let finish: (Availability) -> Void = { [weak self, weak box] status in
            guard let self, let box, self.availabilityChecks[id]?.mailbox === box else { return }
            self.finishAvailabilityCheck(id)
            self.availability[id] = status
            self.relayLatencyMs[id] = status == .online ? probeSent.map { (ProcessInfo.processInfo.systemUptime - $0) * 1000 } : nil
            self.widgetChecks[id, default: [:]][.relay] = .init(ready: status == .online, at: .now)
        }
        box.onRegistered = { [weak box] in
            probeSent = ProcessInfo.processInfo.systemUptime
            let request = RemoteSignal(kind: .probe, from: me, to: id, nonce: nonce, timestamp: Date().timeIntervalSince1970)
            if let sealed = try? request.seal(keys: keys, route: keys.macRoute) { box?.send(to: keys.macRoute, sealed) }
        }
        box.onMessage = { payload in
            guard let response = try? RemoteSignal.open(payload, keys: keys, route: keys.phoneRoute,
                                                         expectFrom: id, expectTo: me, replay: &replay),
                  response.replyTo == nonce else { return }
            switch response.kind {
            case .probeOK:
                self.relayPreviewSupport[id] = response.supportsPreview == true
                self.storeRelayLAN(response, for: id)
                finish(response.reason.map(Availability.unavailable) ?? .online)
            case .declined: finish(.unavailable(response.reason ?? "Remote Control unavailable"))
            default: break
            }
        }
        box.onNoRoute = { route in
            if route == keys.macRoute { finish(.unavailable("Mac unavailable. Check that it’s awake and Remote Control is on.")) }
        }
        box.onState = { state in
            switch state {
            case .waiting, .failed: finish(.unavailable("Relay unavailable. Check your internet connection."))
            default: break
            }
        }
        let deadline = Task {
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            finish(.unavailable("Couldn’t verify the Mac right now."))
        }
        availabilityChecks[id] = (box, deadline)
        box.start()
    }

    func cableAvailability(for id: String) -> Availability? { cableStatus[id] }
    var listeningCablePort: NWEndpoint.Port? {
        guard let port = cableListener?.port, port != .any else { return nil }
        return port
    }

    /// Receives status from the Mac through usbmux. Loopback limits exposure;
    /// the bidirectional, challenge-bound pair proof authorizes the operation.
    func startCableAvailability() {
        guard cableListener == nil else { return }
        let parameters = RemoteAccess.lowLatencyTCPParameters()
        parameters.requiredInterfaceType = .loopback
        guard let listener = try? NWListener(using: parameters, on: deps.cableControlPort) else { return }
        cableListener = listener
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            Task { @MainActor in
                guard let self, let listener, self.cableListener === listener,
                      self.cableConnections.count < 8, DirectCable.isLoopback(connection.endpoint) else {
                    connection.cancel(); return
                }
                self.cableConnections.append(connection)
                connection.start(queue: .main)
                let deadline = Task {
                    do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                    connection.cancel()
                }
                defer {
                    deadline.cancel(); connection.cancel()
                    self.cableConnections.removeAll { $0 === connection }
                }
                try? await self.exchangeCableStatus(on: connection, listener: listener)
            }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard case .failed = state else { return }
            Task { @MainActor in
                guard let self, let listener, self.cableListener === listener else { return }
                self.stopCableAvailability()
            }
        }
        listener.start(queue: .main)
    }

    func stopCableAvailability() {
        cableListener?.cancel(); cableListener = nil
        cableConnections.forEach { $0.cancel() }; cableConnections = []
        cableExpiry.values.forEach { $0.cancel() }; cableExpiry = [:]
        cableStatus = [:]
    }

    private func exchangeCableStatus(on connection: NWConnection, listener: NWListener) async throws {
        let greeting = try await TrustedConnections.read(connection)
        guard let mac = greeting["mac"] as? String, let key = deps.key(mac) else { return }
        let nonce = RemoteSignal.freshNonce(), me = ownID, keys = RemoteCableControl.keys(key)
        try await TrustedConnections.send(["phone": me, "challenge": nonce.base64EncodedString()], on: connection)
        let proof = try await TrustedConnections.read(connection)
        var replay = RemoteReplayGuard()
        guard cableListener === listener, let current = deps.key(mac), TrustedConnections.sameKey(current, key),
              let sealed = proof["proof"] as? String,
              let status = try? RemoteSignal.open(sealed, keys: keys, route: keys.phoneRoute,
                                                  expectFrom: mac, expectTo: me, replay: &replay),
              status.kind == .probe, status.replyTo == nonce else { return }
        cableStatus[mac] = status.reason.map(Availability.unavailable) ?? .local
        cableExpiry[mac]?.cancel()
        cableExpiry[mac] = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(RemoteCableControl.freshness * 1_000_000_000)) } catch { return }
            self?.cableStatus.removeValue(forKey: mac)
            self?.cableExpiry.removeValue(forKey: mac)
        }
        let pending = attempt.flatMap { $0.macID == mac && $0.route == .usb && !$0.ended ? $0 : nil }
        var reply = RemoteSignal(kind: .probeOK, from: me, to: mac, nonce: RemoteSignal.freshNonce(),
                                 timestamp: Date().timeIntervalSince1970, replyTo: status.nonce)
        if status.reason == nil, let pending, let port = pending.listenerPort {
            reply.nonce = pending.nonce
            reply.candidates = [String(port.rawValue)]
            if case .connecting = phase { phase = .connecting(pending.name, .stream) }
        }
        try await TrustedConnections.send(["proof": reply.seal(keys: keys, route: keys.macRoute)], on: connection)
        if case .macLocked(let state) = phase, state.macID == mac, state.route == .usb {
            if status.reason == nil && status.macLocked != true {
                markMacUnlocked(macID: mac)
            } else if let reason = status.reason, status.macLocked != true, reason != RemoteAccess.macLockedReason {
                stopMacUnlockPolling()
                phase = .failed(reason)
            }
            return
        }
        if let reason = status.reason, let pending, isCurrent(pending), case .connecting = phase {
            if status.macLocked == true || reason == RemoteAccess.macLockedReason {
                enterMacLocked(from: pending, interrupted: false)
            } else {
                fail(reason)
            }
        }
    }

    // MARK: Connect

    func connect(macID: String, name: String, receiver: StreamReceiver, mode: RemoteAccess.Mode = .desktop,
                 route: DesktopConnectionRoute? = nil) {
        startConnection(macID: macID, name: name, receiver: receiver, mode: mode, route: route, fallbackRoutes: nil)
    }

    func connectQuickly(macID: String, name: String, receiver: StreamReceiver,
                        startingWith route: DesktopConnectionRoute, tryWiFiAfterUSB: Bool = true) {
        var remaining: [DesktopConnectionRoute] = []
        if route == .usb && tryWiFiAfterUSB { remaining.append(.wifi) }
        if route != .awayFromHome && server(for: macID) != nil { remaining.append(.awayFromHome) }
        startConnection(macID: macID, name: name, receiver: receiver, mode: .desktop, route: route, fallbackRoutes: remaining)
    }

    func connectTrackpad(macID: String, name: String, receiver: StreamReceiver) {
        let fallback: [DesktopConnectionRoute]? = server(for: macID) == nil ? nil : [.awayFromHome]
        startConnection(macID: macID, name: name, receiver: receiver, mode: .trackpad, route: .wifi, fallbackRoutes: fallback)
    }

    private func startConnection(macID: String, name: String, receiver: StreamReceiver, mode: RemoteAccess.Mode,
                                 route: DesktopConnectionRoute?, fallbackRoutes: [DesktopConnectionRoute]?) {
        guard receiver.requestSessionAccess() else { return }
        guard mode != .trackpad || route == .wifi || route == .awayFromHome else { return }
        stopMacUnlockPolling()
        failedWiFiMacID = nil
        stopAvailabilityChecks()
        cancelPairing()
        if attempt != nil { end(restoreLocal: false) }
        let trusted = deps.trusted()
        let service = trusted.result(for: macID)?.endpoint
        let nearby = service != nil
        guard let key = deps.key(macID) else { phase = .failed("This Mac is no longer paired. Pair again with its QR code."); return }
        switch route {
        case .wifi, .usb: break
        case .awayFromHome:
            guard server(for: macID) != nil else { phase = .failed("Set up Away from Home in SideExtend on your Mac."); return }
        case nil:
            guard (nearby && mode == .desktop) || server(for: macID) != nil else { phase = .failed("Find this Mac on the same Wi-Fi or set up Away from Home on your Mac."); return }
        }
        self.receiver = receiver
        let requireTailscale = (route == nil || route == .awayFromHome) && deps.defaults.bool(forKey: RemoteAccess.requireTailscaleKey)
        let a = newAttempt(macID: macID, name: name, key: key, mode: mode, route: route,
                           requireTailscale: requireTailscale, fallbackRoutes: fallbackRoutes)
        if route == .wifi {
            a.local = true
            discoverWiFiMac(for: a, receiver: receiver, key: key)
        } else if route == .usb {
            a.local = true
            receiver.releaseCable()   // the user chose the cable again
            startCableAvailability()
            beginStreamAttempt(a, receiver: receiver, key: key)
        } else if route == nil && nearby && mode == .desktop {
            a.triedLocal = true
            phase = .connecting(name, .local)
            a.tasks.append(Task { [weak self, weak a] in
                let reply = await trusted.requestRemoteControl(from: macID)
                guard let self, let a, self.isCurrent(a), !Task.isCancelled else { return }
                if reply?.macLocked == true || reply?.error == RemoteAccess.macLockedReason {
                    self.enterMacLocked(from: a, interrupted: false)
                    return
                }
                if let error = reply?.error { self.fail(error); return }
                if let relay = reply?.relay { self.remember(server: relay, for: macID) }
                a.canFallBackToDirect = reply?.relay != nil
                a.local = reply != nil && reply?.relay == nil
                self.beginStreamAttempt(a, receiver: receiver, key: key)
            })
        } else { beginStreamAttempt(a, receiver: receiver, key: key) }
    }

    private func discoverWiFiMac(for a: Attempt, receiver: StreamReceiver, key: SymmetricKey) {
        let trusted = deps.trusted()
        phase = .connecting(a.name, .local)
        wifiDiagnostic = a.recoveryDeadline == nil
            ? "Wi-Fi / LAN: looking for an authenticated local endpoint"
            : "Wi-Fi / LAN: finding the Mac again after the stream was lost"
        let deadline = a.recoveryDeadline ?? ProcessInfo.processInfo.systemUptime + deps.wifiDiscoveryTimeout
        a.tasks.append(Task { [weak self, weak a] in
            guard let self, let a else { return }
            // Starting this attempt cancels the availability check, and the
            // Mac's address may have changed, so ask the Mac again over the relay.
            let relayFetch = self.server(for: a.macID).map { server in
                Task { [weak self] in
                    let timeout = deadline - ProcessInfo.processInfo.systemUptime - 0.5
                    guard let self, timeout > 0.5,
                          let reply = await self.relayLANProbe(macID: a.macID, key: key, server: server, timeout: timeout),
                          self.isCurrent(a) else { return }
                    self.storeRelayLAN(reply, for: a.macID)
                }
            }
            defer { relayFetch?.cancel() }
            var nextProbe: [NWEndpoint: TimeInterval] = [:]
            var restartedBrowse = false
            var hints: [NWEndpoint] = []
            var nextHintLookup: TimeInterval = 0
            while self.isCurrent(a), !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline {
                var endpoints = trusted.wifiControlEndpoints(for: a.macID)
                let fromHints = endpoints.isEmpty
                if fromHints {
                    if ProcessInfo.processInfo.systemUptime >= nextHintLookup {
                        hints = await self.pairingServiceEndpoints(for: a, before: deadline)
                        guard self.isCurrent(a), !Task.isCancelled else { return }
                        nextHintLookup = ProcessInfo.processInfo.systemUptime + 1
                    }
                    endpoints = hints
                }
                let relayed = self.relayEndpoints(for: a).filter { !endpoints.contains($0) }
                endpoints += relayed
                let now = ProcessInfo.processInfo.systemUptime
                let candidates = endpoints.filter { (nextProbe[$0] ?? 0) <= now }
                if !candidates.isEmpty {
                    self.wifiDiagnostic = (fromHints ? "Wi-Fi / LAN pairing advertisement addresses: " : "Wi-Fi / LAN candidates: ")
                        + candidates.map(\.debugDescription).joined(separator: ", ")
                    if !relayed.isEmpty {
                        self.wifiDiagnostic += "\nAddresses from Away from Home: " + relayed.map(\.debugDescription).joined(separator: ", ")
                    }
                    let verified = await trusted.verifiedWiFiEndpoint(for: a.macID, candidates: candidates, before: deadline)
                    guard self.isCurrent(a), !Task.isCancelled else { return }
                    if let verified {
                        self.wifiDiagnostic += "\nVerified endpoint: \(verified.resolved.debugDescription)"
                        a.localEndpoint = verified.candidate
                        a.wifiStreamOnControl = verified.streamOnControl
                        self.beginStreamAttempt(a, receiver: receiver, key: key)
                        return
                    }
                    // A saved endpoint can become reachable again without
                    // any Bonjour change. Give a cold Wi-Fi link time to settle.
                    let retryAt = ProcessInfo.processInfo.systemUptime + (a.wakeNotice ? 2 : 0.75)
                    for endpoint in candidates { nextProbe[endpoint] = retryAt }
                }
                if !restartedBrowse && trusted.result(for: a.macID) == nil {
                    restartedBrowse = true
                    trusted.retryBrowse(receiver: receiver)
                }
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            }
            guard self.isCurrent(a), !Task.isCancelled else { return }
            self.wifiDiagnostic += nextProbe.isEmpty ? "\nNo verified Bonjour records or saved addresses" : "\nNo candidate passed authentication"
            let foundCandidate = !nextProbe.isEmpty
            let message = !foundCandidate
                ? "Couldn’t find your Mac on Wi-Fi. Open SideExtend on the Mac and check Local Network access."
                : "Found a Wi-Fi address, but couldn’t verify your Mac there. Make sure it’s awake and SideExtend is open."
            let code: WiFiSupportCode = a.wakeNotice ? .macAsleep
                : foundCandidate ? .macNotVerified : .macNotFound
            self.fail(a.wakeNotice ? "Your Mac went to sleep. Wake and unlock it, then try again."
                      : trusted.discoveryFailure ?? message, wifiCode: code, offerRemote: !a.wakeNotice)
        })
    }

    /// Without a signed record or saved address, the Mac's visible pairing
    /// advertisement can still say where it is. Its addresses get the pair
    /// port and must pass the same TLS check as any other candidate.
    private func pairingServiceEndpoints(for a: Attempt, before deadline: TimeInterval) async -> [NWEndpoint] {
        guard let port = NWEndpoint.Port(rawValue: PairedTransport.directPort(ownID, a.macID)) else { return [] }
        return await deps.wifiAddressHints(a.name, deadline).map { .hostPort(host: .init($0), port: port) }
    }

    /// The Mac's own LAN addresses, sent over Away from Home. They get the
    /// pair port and must pass the same TLS check as any other candidate.
    private func relayEndpoints(for a: Attempt) -> [NWEndpoint] {
        guard let port = NWEndpoint.Port(rawValue: relayLANPorts[a.macID] ?? PairedTransport.directPort(ownID, a.macID)) else { return [] }
        return (relayLANAddresses[a.macID] ?? []).map { .hostPort(host: .init($0), port: port) }
    }

    private func storeRelayLAN(_ reply: RemoteSignal, for macID: String) {
        relayLANAddresses[macID] = reply.lanAddresses
        relayLANPorts[macID] = reply.lanPort
    }

    /// One relay probe that asks the Mac for its LAN addresses. It starts
    /// nothing on the Mac. nil when no probeOK arrives in time.
    private func relayLANProbe(macID: String, key: SymmetricKey, server: RemoteAccess.Server,
                               timeout: TimeInterval) async -> RemoteSignal? {
        let keys = RemoteAccess.Keys(pairingKey: key)
        let nonce = RemoteSignal.freshNonce(), me = ownID
        let box = RemoteMailbox(server: server, route: keys.phoneRoute)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var finished = false
                var replay = RemoteReplayGuard()
                var deadline: Task<Void, Never>?
                @MainActor func finish(_ reply: RemoteSignal?) {
                    guard !finished else { return }
                    finished = true
                    deadline?.cancel()
                    box.cancel()
                    continuation.resume(returning: reply)
                }
                box.onRegistered = {
                    let probe = RemoteSignal(kind: .probe, from: me, to: macID, nonce: nonce, timestamp: Date().timeIntervalSince1970)
                    if let sealed = try? probe.seal(keys: keys, route: keys.macRoute) { box.send(to: keys.macRoute, sealed) }
                    else { finish(nil) }
                }
                box.onMessage = { payload in
                    guard let reply = try? RemoteSignal.open(payload, keys: keys, route: keys.phoneRoute,
                                                             expectFrom: macID, expectTo: me, replay: &replay),
                          reply.replyTo == nonce else { return }
                    finish(reply.kind == .probeOK ? reply : nil)
                }
                box.onNoRoute = { _ in finish(nil) }
                box.onState = { state in
                    switch state {
                    case .failed, .cancelled: finish(nil)
                    default: break
                    }
                }
                // Not a child task: it still ends the wait if the box never reports cancellation.
                deadline = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    finish(nil)
                }
                guard !Task.isCancelled else { finish(nil); return }
                box.start()
            }
        } onCancel: {
            Task { @MainActor in box.cancel() }
        }
    }

    private func newAttempt(macID: String, name: String, key: SymmetricKey, mode: RemoteAccess.Mode = .desktop,
                            route: DesktopConnectionRoute? = nil, requireTailscale: Bool = false,
                            fallbackRoutes: [DesktopConnectionRoute]? = nil) -> Attempt {
        let a = Attempt(macID: macID, name: name, nonce: RemoteSignal.freshNonce(), keys: RemoteAccess.Keys(pairingKey: key),
                        mode: mode, route: route, requireTailscale: requireTailscale, fallbackRoutes: fallbackRoutes)
        attempt = a; activeMacID = macID
        return a
    }

    private func beginStreamAttempt(_ a: Attempt, receiver: StreamReceiver, key: SymmetricKey) {
        let macID = a.macID
        if a.requiresTailscale {
            guard let host = Self.tailnetListenerHost(from: deps.tailscaleCandidates(1)) else {
                fail("Turn on Tailscale on your iPhone and sign in to the same Tailscale network as your Mac, then try again.")
                return
            }
            a.tailnetHost = host
        }
        let server = a.local ? nil : server(for: macID)
        if let server {
            phase = .connecting(a.name, .relay)
            openMailbox(for: a, server: server)
        } else if a.local {
            phase = .connecting(a.name, .request)
        } else {
            fail("No relay is available. On the same Wi-Fi, open SideExtend on the Mac and tap Connect again.")
            return
        }
        let preferredPort = a.route == .usb || a.wifiStreamOnControl ? nil : PhoneStreamingOptions.load(from: deps.defaults).preferredPort
        let loopbackOnly = a.route == .usb || a.wifiStreamOnControl || (a.route == .awayFromHome && !a.requiresTailscale)
        var requiredInterface: NWInterface.InterfaceType? = loopbackOnly ? .loopback : nil
        #if os(iOS)
        if a.route == .wifi && !a.wifiStreamOnControl { requiredInterface = .wifi }
        #endif
        do {
            receiver.onRemoteHostLocked = { [weak self, weak a] session in
                guard let self, let a, self.isCurrent(a), a.nonce == session else { return }
                let wasConnected: Bool
                if case .connected = self.phase { wasConnected = true } else { wasConnected = false }
                self.enterMacLocked(from: a, interrupted: wasConnected)
            }
            // These callbacks run on the video queue. Only the key check is
            // synchronous there. Session state belongs to the main actor.
            try receiver.startPairedStream(key: key, identity: TrustedConnections.identity(ownID, macID), onReady: { @Sendable [weak self, weak a] port in
                Task { @MainActor in
                    guard let self, let a, self.isCurrent(a) else { return }
                    a.listenerPort = port
                    if let server {
                        self.sendRequestIfReady(a)
                        self.armRelay(a, server: server)
                    } else if a.route != .usb { self.sendLocalRequest(a, port: port) }
                }
            }, authorize: { @Sendable [lookup = deps.key] in
                guard let current = lookup(macID) else { return false }
                return TrustedConnections.sameKey(current, key)
            }, remote: true, remoteSession: a.nonce, preferredPort: preferredPort, remoteMode: a.mode,
               requiredInterface: requiredInterface, exclusiveRemote: a.route != nil || a.requiresTailscale,
               advertisePeerToPeer: a.route == .wifi && !a.wifiStreamOnControl,
               tailnetHost: a.tailnetHost,
               onFailure: { @Sendable [weak self, weak a] error in
                Task { @MainActor in
                    guard let self, let a, self.isCurrent(a) else { return }
                    if let preferredPort, error == .posix(.EADDRINUSE) {
                        self.fail("Port \(preferredPort) is in use. Set Direct port to Auto in Advanced settings, then try again.",
                                  wifiCode: .phoneSetupFailed)
                    } else if a.requiresTailscale {
                        self.fail("The iPhone couldn’t open its Tailscale connection. Check that Tailscale is connected and try again.")
                    } else {
                        self.fail("The iPhone could not open its secure connection. Reopen SideExtend and try again.",
                                  wifiCode: .phoneSetupFailed)
                    }
                }
            })
        } catch {
            fail("Couldn’t prepare a secure connection. Unlock the phone and try again.", wifiCode: .phoneSetupFailed)
            return
        }
        if a.route == .usb {
            a.tasks.append(Task { [weak self, weak a] in
                do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
                guard let self, let a, self.isCurrent(a), case .connecting(_, .request) = self.phase else { return }
                self.fail("USB wasn’t verified. Use a data cable, unlock both devices, and make sure SideExtend is up to date on the Mac.",
                          retryRoute: true)
            })
        }
        // A Mac found at the end of discovery still needs time for the
        // separate authenticated stream handshake.
        let initialTimeout = a.fallbackRoutes?.isEmpty == false ? min(deps.connectTimeout, Self.quickConnectAttemptTimeout) : deps.connectTimeout
        let timeout = a.recoveryDeadline.map { max(3, $0 - ProcessInfo.processInfo.systemUptime) } ?? initialTimeout
        a.tasks.append(Task { [weak self, weak a] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, let a, self.isCurrent(a) else { return }
            if a.waitsForFirstFrame || a.mode == .trackpad { self.observe(a) }
            guard self.isCurrent(a), case .connecting = self.phase else { return }
            if a.route == .usb {
                self.fail("Couldn’t start Remote Control over USB. Keep the cable connected, unlock both devices, and try again.",
                          retryRoute: true)
            } else if a.accepted {
                if a.requiresTailscale {
                    self.fail("The Mac accepted the connection, but the stream didn’t start over Tailscale. Check that both devices are connected to the same Tailscale network and try again.")
                    return
                }
                if a.route == .wifi { self.wifiDiagnostic += "\nMac accepted the request; stream did not start" }
                self.fail(a.mode == .trackpad ? "Trackpad didn’t start. Keep SideExtend open on the Mac and try again." :
                    "The Mac accepted the connection, but the desktop stream didn’t start. Try again.",
                          wifiCode: .streamDidNotStart, offerRemote: true)
            } else if a.route == .wifi, a.fallbackRoutes?.isEmpty == false {
                self.wifiDiagnostic += "\nWi-Fi stream setup timed out"
                self.fail("The Mac didn’t respond to the Wi-Fi stream request.", wifiCode: .requestUnanswered, offerRemote: true)
            } else if !a.registered && !a.local {
                if self.switchToNearbyMac(a) { return }
                self.fail("The relay is unreachable. On the same Wi-Fi, open SideExtend on your Mac and tap Connect again.")
            } else if a.wakeNotice {
                self.fail("Your Mac went to sleep. Wake and unlock it, then try again.", wifiCode: .macAsleep)
            } else {
                self.fail("The Mac didn’t respond. Make sure it is awake, SideExtend is open and Remote Control is on.",
                          wifiCode: .requestUnanswered)
            }
        })
        a.tasks.append(Task { [weak self, weak a] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let self, let a, self.isCurrent(a) else { return }
                self.observe(a)
            }
        })
    }

    private func sendLocalRequest(_ a: Attempt, port: NWEndpoint.Port) {
        guard !a.sent else { return }
        a.sent = true
        let trusted = deps.trusted(), peer = a.macID, nonce = a.nonce, wifiOnly = a.route == .wifi, mode = a.mode
        let endpoint = a.localEndpoint
        let onControl = a.wifiStreamOnControl
        a.tasks.append(Task { [weak self, weak a] in
            let response = await trusted.requestRemoteControl(from: peer, desktop: (nonce, port), endpoint: endpoint,
                                                             wifiOnly: wifiOnly, peerToPeerStreamAdvertised: wifiOnly && !onControl,
                                                             streamOnControl: onControl, mode: mode)
            guard let self, let a, self.isCurrent(a), !Task.isCancelled, case .connecting = self.phase else {
                response?.controlStream?.cancel()
                return
            }
            guard let response else {
                if wifiOnly { self.wifiDiagnostic += "\nNo authenticated stream request reply" }
                self.fail("Your Mac answered the Wi-Fi check but didn’t respond to the stream request. Try again.",
                          wifiCode: .requestUnanswered, offerRemote: true)
                return
            }
            if response.macLocked || response.error == RemoteAccess.macLockedReason {
                self.enterMacLocked(from: a, interrupted: false)
                return
            }
            if let error = response.error { self.fail(error, wifiCode: .requestRejected); return }
            a.accepted = true
            self.phase = .connecting(a.name, .stream)
            if let carrier = response.controlStream {
                self.wifiDiagnostic += a.mode == .trackpad
                    ? "\nStarting Trackpad over the iPhone’s Wi-Fi connection"
                    : "\nStarting secure video over the iPhone’s Wi-Fi connection"
                a.splice = RemoteSplice.direct(remote: carrier, local: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) { [weak self, weak a] splice, _ in
                    guard let self, let a, self.isCurrent(a), a.splice === splice, case .connecting = self.phase else { return }
                    self.fail("The Wi-Fi connection closed before the stream started. Try again.",
                              wifiCode: .closedDuringSetup, offerRemote: true)
                }
            }
        })
    }

    private func openMailbox(for a: Attempt, server: RemoteAccess.Server) {
        let box = RemoteMailbox(server: server, route: a.keys.phoneRoute)
        a.mailbox = box
        box.onRegistered = { [weak self, weak a, weak box] in
            guard let self, let a, let box, self.isCurrent(a), a.mailbox === box else { return }
            a.registered = true
            self.sendRequestIfReady(a)
        }
        box.onMessage = { [weak self, weak a, weak box] payload in
            guard let self, let a, let box, self.isCurrent(a), a.mailbox === box else { return }
            self.receive(payload, attempt: a)
        }
        box.onNoRoute = { [weak self, weak a, weak box] route in
            guard let self, let a, let box, self.isCurrent(a), a.mailbox === box,
                  route == a.keys.macRoute, !a.accepted else { return }
            if self.switchToNearbyMac(a) { return }
            a.noRoute += 1
            guard a.wakeNotice || a.noRoute <= self.deps.noRouteRetries else {
                self.fail("The Mac isn’t reachable right now. Check that it is awake, SideExtend is open and Remote Control is on."); return
            }
            let delay = a.wakeNotice ? max(3, self.deps.noRouteDelay) : self.deps.noRouteDelay
            a.tasks.append(Task { [weak self, weak a, weak box] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self, let a, let box, self.isCurrent(a), a.mailbox === box, !a.accepted else { return }
                a.sent = false; self.sendRequestIfReady(a)
            })
        }
        box.onState = { [weak self, weak a, weak box] state in
            guard let self, let a, let box, self.isCurrent(a), a.mailbox === box,
                  case .connecting = self.phase, !a.accepted else { return }
            // A refused relay socket can remain waiting even after the same
            // endpoint starts listening. Reopen within the original deadline.
            switch state {
            case .waiting, .failed, .cancelled: self.retryMailbox(box, for: a, server: server)
            default: break
            }
        }
        box.start()
    }

    private func retryMailbox(_ box: RemoteMailbox, for a: Attempt, server: RemoteAccess.Server) {
        if switchToNearbyMac(a) { return }
        box.cancel(); a.mailbox = nil; a.registered = false; a.sent = false
        guard a.mailboxRetries < 5 else {
            fail("The relay is unreachable. On Wi-Fi, keep SideExtend open on the Mac. Away from home needs an active relay."); return
        }
        let delay = min(400 << a.mailboxRetries, 3_000)
        a.mailboxRetries += 1
        phase = .connecting(a.name, .relay)
        a.tasks.append(Task { [weak self, weak a] in
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
            guard !Task.isCancelled, let self, let a, self.isCurrent(a), case .connecting = self.phase, !a.accepted else { return }
            self.openMailbox(for: a, server: server)
        })
    }

    private func switchToNearbyMac(_ a: Attempt) -> Bool {
        guard !a.requiresTailscale, a.route == nil, a.mode == .desktop, let receiver,
              deps.trusted().result(for: a.macID) != nil else { return false }
        if a.canFallBackToDirect, let key = deps.key(a.macID) {
            end(restoreLocal: false)
            let local = newAttempt(macID: a.macID, name: a.name, key: key)
            local.local = true; local.triedLocal = true
            beginStreamAttempt(local, receiver: receiver, key: key)
        } else if !a.triedLocal {
            connect(macID: a.macID, name: a.name, receiver: receiver)
        } else { return false }
        return true
    }

    /// The request goes out only when BOTH the mailbox is registered (so the
    /// reply can arrive) and the per-attempt listener is ready.
    private func sendRequestIfReady(_ a: Attempt) {
        guard isCurrent(a), a.registered, let port = a.listenerPort, !a.sent, let box = a.mailbox else { return }
        a.sent = true
        if case .connecting(let n, .relay) = phase { phase = .connecting(n, .request) }
        if a.mode != .desktop && !a.remoteModeConfirmed {
            let nonce = RemoteSignal.freshNonce()
            a.supportProbe = nonce
            let probe = RemoteSignal(kind: .probe, from: ownID, to: a.macID, nonce: nonce, timestamp: Date().timeIntervalSince1970)
            if let sealed = try? probe.seal(keys: a.keys, route: a.keys.macRoute) { box.send(to: a.keys.macRoute, sealed) }
            return
        }
        var candidates: [String] = []
        if a.requiresTailscale {
            guard let host = a.tailnetHost, let endpoint = RemoteAccess.Server(host: host, port: port.rawValue) else {
                fail("The iPhone couldn’t prepare its Tailscale connection. Check that Tailscale is connected and try again.")
                return
            }
            candidates = [endpoint.text]
        } else if a.route != .awayFromHome {
            let settings = PhoneStreamingOptions.load(from: deps.defaults)
            let preferred = settings.preferTailscale ? deps.tailscaleCandidates(port.rawValue) : []
            candidates = preferred.isEmpty ? deps.candidates(port.rawValue) : preferred
        }
        let signal = RemoteSignal(kind: .init(mode: a.mode), from: ownID, to: a.macID, nonce: a.nonce,
                                  timestamp: Date().timeIntervalSince1970,
                                  candidates: candidates, requiresTailscale: a.requiresTailscale)
        if let sealed = try? signal.seal(keys: a.keys, route: a.keys.macRoute) { box.send(to: a.keys.macRoute, sealed) }
    }

    /// Relay leg into the per-attempt listener; re-armed while the attempt lives
    /// so the Mac's redial after a network blip finds a fresh leg.
    private func armRelay(_ a: Attempt, server: RemoteAccess.Server) {
        guard isCurrent(a), !a.requiresTailscale, a.splice == nil, let port = a.listenerPort else { return }
        let local = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        a.splice = RemoteSplice.relay(server: server, tag: a.keys.relayTag(nonce: a.nonce), role: .phone, local: local,
            timeout: deps.relayLegTimeout,
            onJoined: { [weak self, weak a] splice in Task { @MainActor in
                // Only the CURRENT attempt's CURRENT carrier may reset the counter.
                guard let self, let a, self.isCurrent(a), a.splice === splice else { return }
                a.rearms = 0
            } },
            onEnd: { [weak self, weak a] splice, reason in Task { @MainActor in
                self?.relayEnded(splice, reason: reason, attempt: a, server: server)
            } })
    }

    private func relayEnded(_ splice: RemoteSplice, reason: String, attempt: Attempt?, server: RemoteAccess.Server) {
        do {
            guard let a = attempt, isCurrent(a), a.splice === splice else { return }
            a.splice = nil
            // An authenticated stream can outlive an unused standby relay leg.
            // Reopen it when needed instead of spending retries during live video.
            if case .connected = phase { return }
            if reason == RemoteSplice.busyReason {
                // Capacity/budget refusal: never hammer the service. A direct path may
                // still connect; otherwise end with clear guidance.
                a.relayBusy = true
                let grace = self.deps.busyGrace
                a.tasks.append(Task { [weak self, weak a] in
                    try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                    guard !Task.isCancelled, let self, let a, self.isCurrent(a), a.relayBusy else { return }
                    if case .connected = self.phase { return }
                    self.fail(RemoteSplice.busyGuidance)
                })
                return
            }
            a.rearms += 1
            guard a.rearms <= self.deps.maxRelayRearms else {
                self.fail("Couldn’t reach the Mac through the relay service. Try again in a moment."); return
            }
            let delay = min(4.0, 0.3 * pow(2.0, Double(a.rearms - 1)))   // bounded exponential backoff
            a.tasks.append(Task { [weak self, weak a] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self, let a, self.isCurrent(a) else { return }
                if case .connected = self.phase { return }
                self.armRelay(a, server: server)
            })
        }
    }

    /// Replies count only for THIS attempt's request nonce.
    private func receive(_ payload: String, attempt a: Attempt) {
        guard let signal = try? RemoteSignal.open(payload, keys: a.keys, route: a.keys.phoneRoute, expectFrom: a.macID,
                                                  expectTo: ownID, replay: &a.replay) else { return }
        if let probe = a.supportProbe, signal.replyTo == probe {
            guard signal.kind == .probeOK || signal.kind == .declined else { return }
            a.supportProbe = nil
            if signal.macLocked == true || signal.reason == RemoteAccess.macLockedReason {
                enterMacLocked(from: a, interrupted: false)
                return
            }
            if signal.kind == .declined {
                fail(signal.reason ?? "The Mac declined Remote Control.")
                return
            }
            if a.mode == .trackpad {
                // A probe also reports desktop readiness, which can depend on Screen Recording.
                // The Trackpad request gets its own input-permission check on the Mac.
                guard signal.supportsTrackpad == true else {
                    fail("Update SideExtend on your Mac to use Trackpad away from home.")
                    return
                }
            } else {
                if let reason = signal.reason { fail(reason); return }
                guard signal.supportsSecondDisplay == true else {
                    fail("Update SideExtend on your Mac to use Second Display away from home.")
                    return
                }
            }
            a.remoteModeConfirmed = true
            a.sent = false
            sendRequestIfReady(a)
            return
        }
        guard signal.replyTo == a.nonce else { return }
        switch signal.kind {
        case .accepted:
            guard !a.requiresTailscale || signal.requiresTailscale else {
                fail("Update SideExtend on your Mac to require Tailscale for Away from Home.")
                return
            }
            a.accepted = true
            if case .connecting(let n, _) = phase { phase = .connecting(n, .stream) }
        case .declined:
            if signal.macLocked == true || signal.reason == RemoteAccess.macLockedReason {
                let wasConnected: Bool
                if case .connected = phase { wasConnected = true } else { wasConnected = false }
                enterMacLocked(from: a, interrupted: wasConnected)
            } else {
                fail(signal.reason ?? "The Mac declined Remote Control.")
            }
        case .connect, .extend, .trackpad, .probe, .probeOK, .preview: break
        }
    }

    private func observe(_ a: Attempt) {
        guard let receiver else { return }
        // Strict: only the session adopted on THIS attempt's listener counts.
        let live = (!a.requiresTailscale || a.accepted) &&
            receiver.connected && receiver.remoteSession && receiver.remoteSessionID == a.nonce &&
            (a.mode != .trackpad || receiver.trackpadOnlySessionID == a.nonce)
        if receiver.connected && !receiver.remoteSession {
            // USB or local Wi-Fi took the receiver deliberately: step aside, don't disturb it.
            end(restoreLocal: false); phase = .idle; return
        }
        switch phase {
        case .connecting, .reconnecting:
            if live && (!a.waitsForFirstFrame || receiver.link.phase.isStreaming) {
                a.recoveryDeadline = nil
                a.wakeNotice = false
                phase = .connected(a.name)
                a.tasks.removeAll { $0.isCancelled }
            }
        case .connected(let n):
            if receiver.consumeRemoteHostLocked(for: a.nonce) {
                enterMacLocked(from: a, interrupted: true)
                return
            }
            guard !live else { return }
            guard PhoneStreamingOptions.load(from: deps.defaults).autoReconnect else {
                fail(disconnectMessage(for: a.route) ?? "The connection to the Mac was lost. Tap Connect to try again.",
                     wifiCode: .connectionLost)
                return
            }
            a.wakeNotice = receiver.consumeRemoteHostSleep(for: a.nonce)
            phase = .reconnecting(n)
            a.rearms = 0
            a.relayBusy = false
            // Network.framework may preserve a half-closed TCP leg after the
            // interface changes. Detach it before opening the replacement.
            let retiredSplice = a.splice
            a.splice = nil
            retiredSplice?.cancel()
            if !a.local, let server = server(for: a.macID) { armRelay(a, server: server) }
            // A verified sleep notification is different from an unknown
            // outage. Give the user time to wake the Mac while we listen.
            let timeout = a.wakeNotice ? max(120, deps.reconnectTimeout) : deps.reconnectTimeout
            if (a.route == .wifi && a.local) || (a.route == .awayFromHome && !a.local) || a.requiresTailscale {
                // Let the existing Mac sender redial first. If the Mac lost
                // that sender, authenticate a new stream on the saved pairing.
                let deadline = ProcessInfo.processInfo.systemUptime + timeout
                let grace = min(a.route == .wifi ? 2 : 5, timeout / 4)
                a.tasks.append(Task { [weak self, weak a] in
                    do { try await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000)) } catch { return }
                    guard let self, let a, self.isCurrent(a), case .reconnecting = self.phase,
                          let receiver = self.receiver else { return }
                    guard let key = self.deps.key(a.macID) else {
                        self.fail("This Mac is no longer paired. Pair again with its QR code.")
                        return
                    }
                    self.end(restoreLocal: false)
                    let next = self.newAttempt(macID: a.macID, name: a.name, key: key, mode: a.mode, route: a.route,
                                               requireTailscale: a.requireTailscale)
                    next.local = a.local
                    next.recoveryDeadline = deadline
                    next.wakeNotice = a.wakeNotice
                    if next.local { self.discoverWiFiMac(for: next, receiver: receiver, key: key) }
                    else { self.beginStreamAttempt(next, receiver: receiver, key: key) }
                })
                return
            }
            a.tasks.append(Task { [weak self, weak a] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled, let self, let a, self.isCurrent(a), case .reconnecting = self.phase else { return }
                self.fail(self.disconnectMessage(for: a.route) ?? "The connection to the Mac was lost.")
            })
        default: break
        }
    }

    private func fail(_ message: String, wifiCode: WiFiSupportCode? = nil, offerRemote: Bool = false, retryRoute: Bool = false) {
        let wifiCode = attempt?.route == .wifi ? wifiCode : nil
        if let wifiCode { wifiDiagnostic += "\nWi-Fi support code: \(wifiCode.rawValue)" }
        if let attempt, (offerRemote || retryRoute), case .connecting = phase,
           let next = attempt.fallbackRoutes?.first, let receiver {
            if attempt.route == .wifi {
                let action = attempt.mode == .trackpad ? "Trackpad" : "Quick Connect"
                wifiDiagnostic += "\n\(action): trying \(next.title)"
            }
            startConnection(macID: attempt.macID, name: attempt.name, receiver: receiver, mode: attempt.mode,
                            route: next, fallbackRoutes: attempt.fallbackRoutes.map { Array($0.dropFirst()) })
            return
        }
        if offerRemote, let attempt, attempt.route == .wifi, attempt.mode == .desktop, server(for: attempt.macID) != nil {
            failedWiFiMacID = attempt.macID
        } else {
            failedWiFiMacID = nil
        }
        end(restoreLocal: true)
        phase = .failed(message, wifiCode: wifiCode)
        if failedWiFiMacID != nil { refreshAvailability() }
    }

    private func disconnectMessage(for route: DesktopConnectionRoute?) -> String? {
        switch route {
        case .usb: return "USB connection lost. Check the cable, unlock both devices, and try again."
        case .wifi: return "Wi-Fi connection lost. Join the same network as your Mac and try again."
        case .awayFromHome: return "Away from Home connection lost. Check your internet connection and try again."
        case nil: return nil
        }
    }

    /// Ends the attempt; returns the phone to its local listener.
    func cancel() {
        stopMacUnlockPolling()
        failedWiFiMacID = nil
        end(restoreLocal: true)
        phase = .idle
    }

    private func end(restoreLocal: Bool) {
        guard let a = attempt else { return }
        attempt = nil; activeMacID = nil
        a.tearDown()
        receiver?.onRemoteHostLocked = nil
        if restoreLocal { restoreCount += 1; deps.restoreLocal(receiver, deps.trusted()) }
        // Stepping aside (USB/local takeover, sleep): the remote listener must not stay
        // open, or the Mac's normal redial would be re-adopted over the new session.
        else { receiver?.stopRemoteListener() }
    }
    /// The phone's own session controls (Disconnect): retire the remote attempt FIRST so
    /// nothing reconnects or re-arms, then disconnect and restore LAN exactly once.
    var ownsSession: Bool {
        if attempt != nil { return true }
        if case .macLocked = phase { return true }
        return false
    }
    func userDisconnect(completion: (() -> Void)? = nil) {
        stopMacUnlockPolling()
        guard attempt != nil || ownsSession else { completion?(); return }
        receiver?.holdCable()
        receiver?.resetInputs()
        end(restoreLocal: true); phase = .idle
        completion?()
    }
    /// Lock / terminate: end without touching the LAN listener (the existing
    /// sleep/wake path owns it from here).
    func endForSleep() {
        stopMacUnlockPolling()
        guard attempt != nil || ownsSession else { return }
        receiver?.resetInputs(); end(restoreLocal: false); phase = .idle
    }
    /// A deliberate local Connect: end the remote attempt; LAN code owns the listener now.
    func takeover() {
        stopMacUnlockPolling()
        guard attempt != nil || ownsSession else { return }
        end(restoreLocal: false); phase = .idle
    }

    // MARK: Locked-Mac honest fallback & approval

    private func enterMacLocked(from a: Attempt, interrupted: Bool) {
        guard isCurrent(a) else { return }
        let state = LockedMacSessionState(
            macID: a.macID, name: a.name, mode: a.mode, route: a.route,
            fallbackRoutes: a.fallbackRoutes, interruptedActiveSession: interrupted)
        receiver?.resetInputs()
        end(restoreLocal: true)
        activeMacID = state.macID
        phase = .macLocked(state)
        startMacUnlockPolling(for: state)
    }

    private func stopMacUnlockPolling() {
        macUnlockPollTask?.cancel(); macUnlockPollTask = nil
        macUnlockPollMailbox?.cancel(); macUnlockPollMailbox = nil
    }

    private func startMacUnlockPolling(for initial: LockedMacSessionState) {
        stopMacUnlockPolling()
        if initial.route == .usb { startCableAvailability() }
        let pollInterval = max(0.05, deps.lockPollInterval)
        macUnlockPollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000)) } catch { return }
                guard let self, case .macLocked(let state) = self.phase, state.macID == initial.macID else { return }
                guard let key = self.deps.key(state.macID) else {
                    self.stopMacUnlockPolling()
                    self.activeMacID = nil
                    self.phase = .failed("This Mac is no longer paired. Pair again with its QR code.")
                    return
                }
                if state.macUnlocked { continue }
                if state.route == .usb {
                    if self.cableStatus[state.macID] == .local { self.markMacUnlocked(macID: state.macID) }
                    continue
                }
                let trusted = self.deps.trusted()
                let endpoints = trusted.wifiControlEndpoints(for: state.macID)
                let useLAN = state.route == .wifi || (state.route != .awayFromHome && !endpoints.isEmpty)
                if useLAN {
                    let destination = trusted.result(for: state.macID)?.endpoint ?? endpoints.first
                    let reply = await trusted.requestRemoteControl(from: state.macID, endpoint: destination, mode: state.mode)
                    guard !Task.isCancelled, case .macLocked(let current) = self.phase, current.macID == state.macID else { return }
                    guard let reply else { continue }
                    if reply.macLocked || reply.error == RemoteAccess.macLockedReason { continue }
                    if let error = reply.error {
                        self.stopMacUnlockPolling()
                        self.activeMacID = nil
                        self.phase = .failed(error)
                        return
                    }
                    self.markMacUnlocked(macID: state.macID)
                } else if let server = self.server(for: state.macID) {
                    let result = await self.probeMacUnlockOverRelay(macID: state.macID, key: key, server: server)
                    guard !Task.isCancelled, case .macLocked(let current) = self.phase, current.macID == state.macID else { return }
                    switch result {
                    case .unlocked:
                        self.markMacUnlocked(macID: state.macID)
                    case .stillLocked, .transient:
                        continue
                    case .failed(let reason):
                        self.stopMacUnlockPolling()
                        self.activeMacID = nil
                        self.phase = .failed(reason)
                        return
                    }
                }
            }
        }
    }

    private enum RelayUnlockProbeResult {
        case unlocked, stillLocked, transient, failed(String)
    }

    private func probeMacUnlockOverRelay(macID: String, key: SymmetricKey, server: RemoteAccess.Server) async -> RelayUnlockProbeResult {
        let keys = RemoteAccess.Keys(pairingKey: key)
        let nonce = RemoteSignal.freshNonce()
        let me = ownID
        let box = RemoteMailbox(server: server, route: keys.phoneRoute)
        macUnlockPollMailbox?.cancel()
        macUnlockPollMailbox = box
        defer {
            if macUnlockPollMailbox === box { macUnlockPollMailbox = nil }
            box.cancel()
        }
        return await withCheckedContinuation { continuation in
            var finished = false
            var replay = RemoteReplayGuard()
            var deadline: Task<Void, Never>?
            @MainActor func finish(_ result: RelayUnlockProbeResult) {
                guard !finished else { return }
                finished = true
                deadline?.cancel()
                box.cancel()
                continuation.resume(returning: result)
            }
            box.onRegistered = {
                let probe = RemoteSignal(kind: .probe, from: me, to: macID, nonce: nonce, timestamp: Date().timeIntervalSince1970)
                if let sealed = try? probe.seal(keys: keys, route: keys.macRoute) {
                    box.send(to: keys.macRoute, sealed)
                } else {
                    finish(.transient)
                }
            }
            box.onMessage = { payload in
                guard let reply = try? RemoteSignal.open(payload, keys: keys, route: keys.phoneRoute,
                                                         expectFrom: macID, expectTo: me, replay: &replay),
                      reply.replyTo == nonce else { return }
                if reply.macLocked == true || reply.reason == RemoteAccess.macLockedReason {
                    finish(.stillLocked)
                } else if reply.kind == .declined {
                    finish(.failed(reply.reason ?? "The Mac declined Remote Control."))
                } else if reply.kind == .probeOK {
                    if let reason = reply.reason { finish(.failed(reason)) }
                    else { finish(.unlocked) }
                }
            }
            box.onNoRoute = { _ in finish(.transient) }
            box.onState = { state in
                switch state {
                case .failed, .cancelled: finish(.transient)
                default: break
                }
            }
            deadline = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                finish(.transient)
            }
            box.start()
        }
    }

    private func markMacUnlocked(macID: String) {
        guard case .macLocked(var state) = phase, state.macID == macID else { return }
        guard deps.key(macID) != nil else {
            stopMacUnlockPolling()
            activeMacID = nil
            phase = .failed("This Mac is no longer paired. Pair again with its QR code.")
            return
        }
        state.macUnlocked = true
        phase = .macLocked(state)
        if state.readyToResume {
            resumeLockedMacSession(state)
        }
    }

    /// Explicit user approval on this iPhone to resume SideExtend once macOS reports unlocked.
    /// Uses Face ID or Touch ID when supported and enrolled; otherwise records explicit manual approval.
    /// Never unlocks the Mac or collects a Mac password.
    func approveLockedMacConnection() async {
        guard case .macLocked(var state) = phase else { return }
        guard deps.key(state.macID) != nil else {
            stopMacUnlockPolling()
            activeMacID = nil
            phase = .failed("This Mac is no longer paired. Pair again with its QR code.")
            return
        }
        let capability = deps.biometricApprover.capability()
        if capability.isBiometric {
            let result = await deps.biometricApprover.approve(macName: state.name)
            guard case .macLocked(var current) = phase, current.macID == state.macID else { return }
            guard deps.key(current.macID) != nil else {
                stopMacUnlockPolling()
                activeMacID = nil
                phase = .failed("This Mac is no longer paired. Pair again with its QR code.")
                return
            }
            switch result {
            case .approved:
                current.connectionApproved = true
                current.approvalNotice = nil
                phase = .macLocked(current)
                if current.readyToResume { resumeLockedMacSession(current) }
            case .cancelled(let message), .failed(let message), .unavailable(let message):
                current.connectionApproved = false
                current.approvalNotice = message
                phase = .macLocked(current)
            }
        } else {
            state.connectionApproved = true
            state.approvalNotice = nil
            phase = .macLocked(state)
            if state.readyToResume { resumeLockedMacSession(state) }
        }
    }

    private func resumeLockedMacSession(_ state: LockedMacSessionState) {
        guard state.readyToResume, let receiver, deps.key(state.macID) != nil else { return }
        stopMacUnlockPolling()
        startConnection(macID: state.macID, name: state.name, receiver: receiver,
                        mode: state.mode, route: state.route, fallbackRoutes: state.fallbackRoutes)
    }

    // Test observability
    var attemptNonce: Data? { attempt?.nonce }

    // MARK: QR pairing

    func pair(scanned text: String, deviceName: String) {
        guard attempt == nil else { return }
        stopAvailabilityChecks()
        cancelPairing()
        let invite: RemoteInvitation
        do { invite = try RemoteInvitation.parse(text) }
        catch RemoteInvitation.Failure.expired { pairingStatus = "This QR code has expired. Show a new one on the Mac."; return }
        catch { pairingStatus = "This isn’t a SideExtend pairing code."; return }
        if let key = deps.key(invite.macID) {
            // Already paired: keep the key and settings; only learn the relay after
            // the Mac proves (sealed reply to our nonce) it holds the SAME key there.
            linkExisting(invite, key: key); return
        }
        pairingStatus = "Contacting \(invite.macName)…"
        let session = RemoteQRPairingSession(.init(server: invite.server, tag: invite.relayTag,
                                                   role: .phone(expectedCommitment: invite.commitment),
                                                   ownID: ownID, name: deviceName, coordinator: deps.pairingCoordinator(),
                                                   legTimeout: deps.pairLegTimeout))
        session.onPrompt = { [weak self] in self?.pairingStatus = "Check that both devices show the same code, then approve on both." }
        session.onComplete = { [weak self, weak session] _ in
            guard let self, let session, self.pairSession === session else { return }
            self.remember(server: invite.server, for: invite.macID)
            self.pairSession = nil
            self.pairingStatus = "Paired with \(invite.macName). You can connect while the Mac is awake, Remote Control is on, and its relay is available."
        }
        session.onFailure = { [weak self, weak session] message in
            guard let self, let session, self.pairSession === session else { return }
            self.pairSession = nil; self.pairingStatus = message
        }
        pairSession = session
        session.start()
    }

    private var link: (mailbox: RemoteMailbox, tasks: [Task<Void, Never>])?
    var linkTimeout: TimeInterval = 20

    private func linkExisting(_ invite: RemoteInvitation, key: SymmetricKey) {
        let keys = RemoteAccess.Keys(pairingKey: key)
        let nonce = RemoteSignal.freshNonce()
        let me = ownID
        var replay = RemoteReplayGuard()
        var sent = false, tries = 0
        pairingStatus = "Checking \(invite.macName) on its relay service…"
        let box = RemoteMailbox(server: invite.server, route: keys.phoneRoute)
        let send = { [weak box] in
            let probe = RemoteSignal(kind: .probe, from: me, to: invite.macID, nonce: nonce, timestamp: Date().timeIntervalSince1970)
            if let sealed = try? probe.seal(keys: keys, route: keys.macRoute) { box?.send(to: keys.macRoute, sealed) }
        }
        box.onRegistered = { if !sent { sent = true; send() } }
        box.onNoRoute = { [weak self] route in
            guard let self, self.link?.mailbox === box, route == keys.macRoute else { return }
            tries += 1
            guard tries <= self.deps.noRouteRetries else { return }
            let delay = self.deps.noRouteDelay
            self.link?.tasks.append(Task { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)); if !Task.isCancelled { send() } })
        }
        box.onMessage = { [weak self] payload in
            guard let self, self.link?.mailbox === box,
                  let reply = try? RemoteSignal.open(payload, keys: keys, route: keys.phoneRoute, expectFrom: invite.macID,
                                                     expectTo: me, replay: &replay),
                  reply.replyTo == nonce else { return }     // wrong key / other nonce: ignored
            switch reply.kind {
            case .probeOK:
                self.remember(server: invite.server, for: invite.macID)
                self.endLink(); self.pairingStatus = "Remote Control is ready for \(invite.macName). Your existing pairing was kept."
            case .declined:
                self.endLink(); self.pairingStatus = reply.reason ?? "The Mac declined Remote Control for this phone."
            default: break
            }
        }
        let timeout = linkTimeout
        let expiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, self.link?.mailbox === box else { return }
            self.endLink()
            self.pairingStatus = "Couldn’t verify \(invite.macName) on that relay. Nothing was changed. Make sure Remote Control is on and the Mac is awake."
        }
        link = (box, [expiry])
        box.start()
    }
    private func endLink() { link?.tasks.forEach { $0.cancel() }; link?.mailbox.cancel(); link = nil }

    func cancelPairing(keepStatus: Bool = false) {
        endLink()
        pairSession?.cancel(); pairSession = nil
        if !keepStatus { pairingStatus = nil }
    }

    // MARK: Direct candidates

    enum CandidateScope { case remote, tailscale, nearbyPairing }

    /// One address of an up, non-loopback interface, as read from getifaddrs.
    struct InterfaceAddress: Equatable {
        var interface: String
        var address: String
        /// Broadcast-capable and not point-to-point: a shared LAN segment.
        var lan: Bool
    }

    nonisolated static func localCandidates(port: UInt16, scope: CandidateScope = .remote) -> [String] {
        candidates(from: interfaceAddresses(), port: port, scope: scope)
    }

    /// Private LAN addresses of this device's shared-segment interfaces.
    nonisolated static func localLANAddresses() -> [String] {
        PairingDiscovery.addressHints(from: interfaceAddresses()
            .filter { $0.lan && !isVirtualizationInterface($0.interface) }.map(\.address))
    }

    nonisolated static func interfaceAddresses() -> [InterfaceAddress] {
        var addresses: [InterfaceAddress] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = item.pointee.ifa_flags
            guard let sa = item.pointee.ifa_addr, (flags & UInt32(IFF_UP)) != 0,
                  (flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            addresses.append(.init(interface: String(cString: item.pointee.ifa_name), address: String(cString: host),
                                   lan: (flags & UInt32(IFF_BROADCAST)) != 0 && (flags & UInt32(IFF_POINTOPOINT)) == 0))
        }
        return addresses
    }

    nonisolated static func candidates(from addresses: [InterfaceAddress], port: UInt16, scope: CandidateScope) -> [String] {
        var result: [(address: String, rank: Int, virtual: Bool)] = []
        for item in addresses {
            let rank: Int?
            switch scope {
            case .nearbyPairing:
                rank = item.lan ? LocalPairingInvite.addressRank(item.address) : nil
            case .remote, .tailscale:
                rank = directCandidateRank(address: item.address, interface: item.interface, tailscaleOnly: scope == .tailscale)
            }
            guard let rank else { continue }
            let entry = item.address.contains(":") ? "[\(item.address)]:\(port)" : "\(item.address):\(port)"
            if !result.contains(where: { $0.address == entry }) {
                result.append((entry, rank, scope == .nearbyPairing && isVirtualizationInterface(item.interface)))
            }
        }
        // A VM host bridge is unreachable from a phone. Offer it only when it is the sole path.
        if result.contains(where: { !$0.virtual }) { result.removeAll(where: \.virtual) }
        return result.sorted { $0.rank < $1.rank }.prefix(6).map(\.address)
    }

    /// macOS virtualization host interfaces: vmnet/vmenet and the bridge100+ that
    /// Virtualization.framework and Internet Sharing create. bridge0 is Thunderbolt Bridge.
    nonisolated static func isVirtualizationInterface(_ name: String) -> Bool {
        if name.hasPrefix("vmenet") || name.hasPrefix("vmnet") { return true }
        guard name.hasPrefix("bridge"), let index = Int(name.dropFirst("bridge".count)) else { return false }
        return index >= 100
    }

    nonisolated static func directCandidateRank(address: String, interface: String, tailscaleOnly: Bool) -> Int? {
        if isTailscaleAddress(address) {
            return interface.hasPrefix("utun") ? (tailscaleOnly ? 0 : 2) : nil
        }
        guard !tailscaleOnly else { return nil }
        if let ipv6 = IPv6Address(address) {
            // Only global unicast. A scope ID is local to the phone.
            guard !address.contains("%"), ipv6.rawValue.first.map({ $0 & 0xe0 == 0x20 }) == true else { return nil }
            return 0
        }
        guard let ipv4 = IPv4Address(address), !interface.hasPrefix("pdp_ip") else { return nil }
        let bytes = Array(ipv4.rawValue)
        guard bytes[0] > 0, bytes[0] < 224, bytes[0] != 127,
              !(bytes[0] == 169 && bytes[1] == 254),
              !(bytes[0] == 192 && bytes[1] == 0 && bytes[2] == 0) else { return nil }
        return 1
    }

    nonisolated static func isTailscaleAddress(_ address: String) -> Bool {
        RemoteAccess.isTailscaleAddress(address)
    }

    nonisolated static func tailnetListenerHost(from candidates: [String]) -> String? {
        let hosts = candidates.compactMap { candidate -> String? in
            guard let endpoint = RemoteAccess.Server(candidate), endpoint.webSocketURL == nil,
                  RemoteAccess.isTailscaleAddress(endpoint.host) else { return nil }
            return endpoint.host
        }
        return hosts.first { IPv4Address($0) != nil } ?? hosts.first
    }
}

/// A value delivered once from callbacks on any queue, awaited with a timeout.
final class OneShot<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    private var waiter: CheckedContinuation<Value, Never>?

    func resolve(_ new: Value) {
        lock.lock()
        guard value == nil else { lock.unlock(); return }
        value = new
        let pending = waiter; waiter = nil
        lock.unlock()
        pending?.resume(returning: new)
    }

    /// Calls `start` once waiting, then returns the first resolved value, or
    /// `otherwise()` when `timeout` passes or the task is cancelled.
    func wait(timeout: TimeInterval, start: () -> Void, otherwise: @escaping () -> Value) async throws -> Value {
        let deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) } catch { return }
            self?.resolve(otherwise())
        }
        defer { deadline.cancel() }
        let result: Value = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let value { lock.unlock(); continuation.resume(returning: value); return }
                waiter = continuation
                lock.unlock()
                start()
            }
        } onCancel: { [weak self] in self?.resolve(otherwise()) }
        try Task.checkCancellation()
        return result
    }
}
