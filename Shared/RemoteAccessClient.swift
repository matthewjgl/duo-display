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
        case failed(String)
    }
    var isConnecting: Bool {
        switch phase {
        case .connecting, .reconnecting: return true
        default: return false
        }
    }

    var isPairing: Bool { pairSession != nil || link != nil }

    func clearFailure() {
        if case .failed = phase { phase = .idle }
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
        var key: (String) -> SymmetricKey? = { try? SecurePairingKeyStore.load(peerID: $0) }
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
        var noRouteRetries = 4
        var noRouteDelay: TimeInterval = 2
        /// Direct-path candidates offered to the Mac (tests can disable them).
        var candidates: (UInt16) -> [String] = { RemoteAccessClient.localCandidates(port: $0) }
        var tailscaleCandidates: (UInt16) -> [String] = { RemoteAccessClient.localCandidates(port: $0, tailscaleOnly: true) }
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
    }

    @Published private(set) var phase: Phase = .idle
    /// The Mac the current attempt is for (UI progress on the selected row only).
    @Published private(set) var activeMacID: String?
    var activeMode: RemoteAccess.Mode? { attempt?.mode }
    var activeRoute: DesktopConnectionRoute? { attempt?.route }
    @Published private(set) var pairingStatus: String?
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

    /// Everything one connect attempt owns; torn down exactly once.
    private final class Attempt {
        let id = UUID(), macID: String, name: String, nonce: Data, keys: RemoteAccess.Keys
        let mode: RemoteAccess.Mode
        let route: DesktopConnectionRoute?
        var supportProbe: Data?
        var extensionConfirmed = false
        var mailbox: RemoteMailbox?
        var splice: RemoteSplice?
        var listenerPort: NWEndpoint.Port?
        var registered = false, sent = false, accepted = false
        var noRoute = 0
        var mailboxRetries = 0
        var rearms = 0
        var relayBusy = false
        var replay = RemoteReplayGuard()
        var tasks: [Task<Void, Never>] = []
        var ended = false
        var local = false
        var triedLocal = false
        var canFallBackToDirect = false
        init(macID: String, name: String, nonce: Data, keys: RemoteAccess.Keys, mode: RemoteAccess.Mode, route: DesktopConnectionRoute?) {
            self.macID = macID; self.name = name; self.nonce = nonce; self.keys = keys
            self.mode = mode
            self.route = route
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
        let nearby = trusted.rememberedPeers.map(\.id).filter { trusted.result(for: $0) != nil }
        let remote = remoteMacIDs
        widgetChecks = widgetChecks.filter { remote.contains($0.key) || nearby.contains($0.key) }
        for id in Array(availabilityChecks.keys) where !remote.contains(id) { finishAvailabilityCheck(id) }
        availability = availability.filter { remote.contains($0.key) }
        relayLatencyMs = relayLatencyMs.filter { remote.contains($0.key) }
        for id in Array(localChecks.keys) where !nearby.contains(id) { localChecks.removeValue(forKey: id)?.cancel() }
        localAvailability = localAvailability.filter { nearby.contains($0.key) }
        localLatencyMs = localLatencyMs.filter { nearby.contains($0.key) }
        macStatus = macStatus.filter { nearby.contains($0.key) }
        for id in nearby where localChecks[id] == nil {
            if localAvailability[id] == nil { localAvailability[id] = .checking }
            let generation = availabilityGeneration
            localChecks[id] = Task { [weak self] in
                let response = await trusted.requestRemoteControl(from: id, wifiOnly: true)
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
        for id in remote where availabilityChecks[id] == nil {
            guard let key = deps.key(id), let relay = server(for: id) else { continue }
            checkAvailability(id, server: relay, key: key)
        }
    }

    func stopAvailabilityChecks(invalidate: Bool = false) {
        availabilityGeneration = UUID()
        localChecks.values.forEach { $0.cancel() }; localChecks = [:]
        for id in Array(availabilityChecks.keys) { finishAvailabilityCheck(id) }
        if invalidate { availability = [:]; localAvailability = [:]; relayLatencyMs = [:]; localLatencyMs = [:]; macStatus = [:] }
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
            case .probeOK: finish(response.reason.map(Availability.unavailable) ?? .online)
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
        let parameters = NWParameters.tcp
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
        if let reason = status.reason, let pending, isCurrent(pending), case .connecting = phase {
            fail(reason)
        }
    }

    // MARK: Connect

    func connect(macID: String, name: String, receiver: StreamReceiver, mode: RemoteAccess.Mode = .desktop,
                 route: DesktopConnectionRoute? = nil) {
        guard mode != .trackpad || route == .wifi else { return }
        stopAvailabilityChecks()
        cancelPairing()
        if attempt != nil { end(restoreLocal: false) }
        let trusted = deps.trusted()
        let nearby = trusted.result(for: macID) != nil
        guard let key = deps.key(macID) else { phase = .failed("This Mac is no longer paired. Pair again with its QR code."); return }
        switch route {
        case .wifi, .usb: break
        case .awayFromHome:
            guard server(for: macID) != nil else { phase = .failed("Set up Away from Home in SideExtend on your Mac."); return }
        case nil:
            guard (nearby && mode == .desktop) || server(for: macID) != nil else { phase = .failed("Find this Mac on the same Wi-Fi or set up Away from Home on your Mac."); return }
        }
        self.receiver = receiver
        let a = newAttempt(macID: macID, name: name, key: key, mode: mode, route: route)
        if route == .wifi || route == .usb {
            a.local = true
            if route == .wifi && !nearby {
                discoverWiFiMac(for: a, receiver: receiver, key: key)
            } else {
                if route == .usb { startCableAvailability() }
                beginStreamAttempt(a, receiver: receiver, key: key)
            }
        } else if route == nil && nearby && mode == .desktop {
            a.triedLocal = true
            phase = .connecting(name, .local)
            a.tasks.append(Task { [weak self, weak a] in
                let reply = await trusted.requestRemoteControl(from: macID)
                guard let self, let a, self.isCurrent(a), !Task.isCancelled else { return }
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
        trusted.retryBrowse(receiver: receiver)
        let deadline = ProcessInfo.processInfo.systemUptime + deps.wifiDiscoveryTimeout
        a.tasks.append(Task { [weak self, weak a] in
            guard let self, let a else { return }
            while self.isCurrent(a), !Task.isCancelled {
                if trusted.result(for: a.macID) != nil {
                    self.beginStreamAttempt(a, receiver: receiver, key: key)
                    return
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    self.fail(trusted.discoveryFailure ??
                        "The iPhone couldn’t find this Mac on Wi-Fi. Check SideExtend’s Local Network access on both devices, then try again.")
                    return
                }
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            }
        })
    }

    private func newAttempt(macID: String, name: String, key: SymmetricKey, mode: RemoteAccess.Mode = .desktop,
                            route: DesktopConnectionRoute? = nil) -> Attempt {
        let a = Attempt(macID: macID, name: name, nonce: RemoteSignal.freshNonce(), keys: RemoteAccess.Keys(pairingKey: key), mode: mode, route: route)
        attempt = a; activeMacID = macID
        return a
    }

    private func beginStreamAttempt(_ a: Attempt, receiver: StreamReceiver, key: SymmetricKey) {
        let macID = a.macID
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
        let preferredPort = a.route == .usb ? nil : PhoneStreamingOptions.load(from: deps.defaults).preferredPort
        var requiredInterface: NWInterface.InterfaceType? = a.route == .usb || a.route == .awayFromHome ? .loopback : nil
        #if os(iOS)
        if a.route == .wifi { requiredInterface = .wifi }
        #endif
        do {
            try receiver.startPairedStream(key: key, identity: TrustedConnections.identity(ownID, macID), onReady: { [weak self, weak a] port in
                Task { @MainActor in
                    guard let self, let a, self.isCurrent(a) else { return }
                    a.listenerPort = port
                    if let server {
                        self.sendRequestIfReady(a)
                        self.armRelay(a, server: server)
                    } else if a.route != .usb { self.sendLocalRequest(a, port: port) }
                }
            }, authorize: { [deps] in
                guard let current = deps.key(macID) else { return false }
                return TrustedConnections.sameKey(current, key)
            }, remote: true, remoteSession: a.nonce, preferredPort: preferredPort, remoteMode: a.mode,
               requiredInterface: requiredInterface, exclusiveRemote: a.route != nil, onFailure: { [weak self, weak a] error in
                Task { @MainActor in
                    guard let self, let a, self.isCurrent(a) else { return }
                    if let preferredPort, error == .posix(.EADDRINUSE) {
                        self.fail("Port \(preferredPort) is in use. Set Direct port to Auto in Advanced settings, then try again.")
                    } else {
                        self.fail("The iPhone could not open its secure connection. Reopen SideExtend and try again.")
                    }
                }
            })
        } catch { fail("Couldn’t prepare a secure connection. Unlock the phone and try again."); return }
        if a.route == .usb {
            a.tasks.append(Task { [weak self, weak a] in
                do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
                guard let self, let a, self.isCurrent(a), case .connecting(_, .request) = self.phase else { return }
                self.fail("USB wasn’t verified. Use a data cable, unlock both devices, and make sure SideExtend is up to date on the Mac.")
            })
        }
        let timeout = deps.connectTimeout
        a.tasks.append(Task { [weak self, weak a] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, let a, self.isCurrent(a), case .connecting = self.phase else { return }
            if a.route == .usb {
                self.fail("Couldn’t start Remote Control over USB. Keep the cable connected, unlock both devices, and try again.")
            } else if a.accepted {
                self.fail(a.mode == .trackpad ? "Trackpad didn’t start. Keep SideExtend open on the Mac and try again." :
                    "The Mac accepted but the stream didn’t start. Try again; if it repeats, restart SideExtend on the Mac.")
            } else if !a.registered && !a.local {
                if self.switchToNearbyMac(a) { return }
                self.fail("The relay is unreachable. On the same Wi-Fi, open SideExtend on your Mac and tap Connect again.")
            } else {
                self.fail("The Mac didn’t respond. Make sure it is awake, SideExtend is open and Remote Control is on.")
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
        a.tasks.append(Task { [weak self, weak a] in
            let response = await trusted.requestRemoteControl(from: peer, desktop: (nonce, port), wifiOnly: wifiOnly, mode: mode)
            guard let self, let a, self.isCurrent(a), !Task.isCancelled, case .connecting = self.phase else { return }
            guard let response else { self.fail("Couldn’t reach your Mac on Wi-Fi. Leave SideExtend open on both devices and try again."); return }
            if let error = response.error { self.fail(error); return }
            a.accepted = true
            self.phase = .connecting(a.name, .stream)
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
            guard a.noRoute <= self.deps.noRouteRetries else {
                self.fail("The Mac isn’t reachable right now. Check that it is awake, SideExtend is open and Remote Control is on."); return
            }
            let delay = self.deps.noRouteDelay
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
        guard a.route == nil, a.mode == .desktop, let receiver, deps.trusted().result(for: a.macID) != nil else { return false }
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
        if a.mode == .secondDisplay && !a.extensionConfirmed {
            let nonce = RemoteSignal.freshNonce()
            a.supportProbe = nonce
            let probe = RemoteSignal(kind: .probe, from: ownID, to: a.macID, nonce: nonce, timestamp: Date().timeIntervalSince1970)
            if let sealed = try? probe.seal(keys: a.keys, route: a.keys.macRoute) { box.send(to: a.keys.macRoute, sealed) }
            return
        }
        var candidates: [String] = []
        if a.route != .awayFromHome {
            let settings = PhoneStreamingOptions.load(from: deps.defaults)
            let preferred = settings.preferTailscale ? deps.tailscaleCandidates(port.rawValue) : []
            candidates = preferred.isEmpty ? deps.candidates(port.rawValue) : preferred
        }
        let signal = RemoteSignal(kind: a.mode == .secondDisplay ? .extend : .connect, from: ownID, to: a.macID, nonce: a.nonce,
                                  timestamp: Date().timeIntervalSince1970,
                                  candidates: candidates)
        if let sealed = try? signal.seal(keys: a.keys, route: a.keys.macRoute) { box.send(to: a.keys.macRoute, sealed) }
    }

    /// Relay leg into the per-attempt listener; re-armed while the attempt lives
    /// so the Mac's redial after a network blip finds a fresh leg.
    private func armRelay(_ a: Attempt, server: RemoteAccess.Server) {
        guard isCurrent(a), a.splice == nil, let port = a.listenerPort else { return }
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
            if let reason = signal.reason { fail(reason); return }
            guard signal.kind == .probeOK, signal.supportsSecondDisplay == true else {
                fail("Update SideExtend on your Mac to use Second Display away from home."); return
            }
            a.extensionConfirmed = true
            a.sent = false
            sendRequestIfReady(a)
            return
        }
        guard signal.replyTo == a.nonce else { return }
        switch signal.kind {
        case .accepted:
            a.accepted = true
            if case .connecting(let n, _) = phase { phase = .connecting(n, .stream) }
        case .declined: fail(signal.reason ?? "The Mac declined Remote Control.")
        case .connect, .extend, .probe, .probeOK: break
        }
    }

    private func observe(_ a: Attempt) {
        guard let receiver else { return }
        // Strict: only the session adopted on THIS attempt's listener counts.
        let live = receiver.connected && receiver.remoteSession && receiver.remoteSessionID == a.nonce &&
            (a.mode != .trackpad || receiver.trackpadOnlySessionID == a.nonce)
        if receiver.connected && !receiver.remoteSession {
            // USB or local Wi-Fi took the receiver deliberately: step aside, don't disturb it.
            end(restoreLocal: false); phase = .idle; return
        }
        switch phase {
        case .connecting, .reconnecting:
            if live { phase = .connected(a.name); a.tasks.removeAll { $0.isCancelled } }
        case .connected(let n):
            guard !live else { return }
            guard PhoneStreamingOptions.load(from: deps.defaults).autoReconnect else {
                fail(disconnectMessage(for: a.route) ?? "The connection to the Mac was lost. Tap Connect to try again.")
                return
            }
            phase = .reconnecting(n)
            a.rearms = 0
            a.relayBusy = false
            // Network.framework may preserve a half-closed TCP leg after the
            // interface changes. Detach it before opening the replacement.
            let retiredSplice = a.splice
            a.splice = nil
            retiredSplice?.cancel()
            if !a.local, let server = server(for: a.macID) { armRelay(a, server: server) }
            let timeout = deps.reconnectTimeout
            a.tasks.append(Task { [weak self, weak a] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled, let self, let a, self.isCurrent(a), case .reconnecting = self.phase else { return }
                self.fail(self.disconnectMessage(for: a.route) ?? "The connection to the Mac was lost.")
            })
        default: break
        }
    }

    private func fail(_ message: String) {
        end(restoreLocal: true)
        phase = .failed(message)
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
    func cancel() { end(restoreLocal: true); phase = .idle }

    private func end(restoreLocal: Bool) {
        guard let a = attempt else { return }
        attempt = nil; activeMacID = nil
        a.tearDown()
        if restoreLocal { restoreCount += 1; deps.restoreLocal(receiver, deps.trusted()) }
        // Stepping aside (USB/local takeover, sleep): the remote listener must not stay
        // open, or the Mac's normal redial would be re-adopted over the new session.
        else { receiver?.stopRemoteListener() }
    }
    /// The phone's own session controls (Disconnect): retire the remote attempt FIRST so
    /// nothing reconnects or re-arms, then disconnect and restore LAN exactly once.
    var ownsSession: Bool { attempt != nil }
    func userDisconnect(completion: (() -> Void)? = nil) {
        guard attempt != nil else { completion?(); return }
        receiver?.resetInputs()
        end(restoreLocal: true); phase = .idle
        completion?()
    }
    /// Lock / terminate: end without touching the LAN listener (the existing
    /// sleep/wake path owns it from here).
    func endForSleep() { guard attempt != nil else { return }; receiver?.resetInputs(); end(restoreLocal: false); phase = .idle }
    /// A deliberate local Connect: end the remote attempt; LAN code owns the listener now.
    func takeover() { guard attempt != nil else { return }; end(restoreLocal: false); phase = .idle }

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

    /// Non-loopback IPv4 and global IPv6 addresses with the remote listener port.
    nonisolated static func localCandidates(port: UInt16, tailscaleOnly: Bool = false) -> [String] {
        var result: [(address: String, rank: Int)] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = item.pointee.ifa_addr, (item.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  (item.pointee.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            let interface = String(cString: item.pointee.ifa_name)
            guard let rank = directCandidateRank(address: text, interface: interface, tailscaleOnly: tailscaleOnly) else { continue }
            let entry = family == AF_INET6 ? "[\(text)]:\(port)" : "\(text):\(port)"
            if !result.contains(where: { $0.address == entry }) { result.append((entry, rank)) }
        }
        return result.sorted { $0.rank < $1.rank }.prefix(6).map(\.address)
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
        if address.lowercased().hasPrefix("fd7a:115c:a1e0:") { return true }
        let octets = address.split(separator: ".", omittingEmptySubsequences: false)
        let parts = octets.compactMap { UInt8($0) }
        return octets.count == 4 && parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }
}
