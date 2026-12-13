import Foundation
import Network
import CryptoKit

/// Session logic of the Mac side of Remote Control, independent of capture.
///
/// The Mac app injects the real stream (MacSender in `.remote`); tests inject a
/// controllable TLS stream. Every asynchronous callback carries the attempt it
/// belongs to and is ignored unless that attempt is still current, and every
/// resource of an attempt (loopback port, accepted local dials, direct-candidate
/// probes, fallback timers, splices, stream) is owned by the attempt and torn
/// down exactly once when it ends.
@MainActor
final class RemoteHostCoordinator {
    struct Peer: Equatable { let id: String; let name: String }
    struct StreamRequest {
        let peer: Peer
        let nonce: Data
        let endpoint: NWEndpoint
        let attempt: UInt64
        let mode: RemoteAccess.Mode
        let localDesktop: Bool
    }
    /// Events a stream reports back; the coordinator checks the attempt.
    struct StreamEvents { let established: (NWEndpoint.Port) -> Void; let ended: (String) -> Void }
    struct Handle {
        let stop: () -> Void
        var lock: (() -> Void)? = nil
    }
    enum Path: String { case connecting, usb, direct, relay }
    struct Active: Equatable { let peer: Peer; var path: Path; let started: Date; let attempt: UInt64 }

    struct Dependencies {
        var ownID: String
        var server: () -> RemoteAccess.Server?
        var peers: () -> [Peer]
        /// Throw only for a temporarily inaccessible key store. A missing or
        /// invalid key is nil and never authorizes a mailbox or a session.
        var key: (String) throws -> SymmetricKey?
        var allowed: (String) -> Bool
        /// nil when the Mac can serve a session; otherwise a short reason for the phone
        /// (locked, missing permission, asleep...). Never unlocks or bypasses anything.
        var availability: () -> String?
        /// True when macOS reports the current user session is locked. Checked only
        /// after pairing and peer authorization succeed so unpaired/revoked peers
        /// never learn lock state.
        var isSessionLocked: () -> Bool = { false }
        var startStream: (StreamRequest, StreamEvents) -> Handle
        var directWindow: TimeInterval = 1.2
        var directAuthenticationTimeout: TimeInterval = 2
        var establishTimeout: TimeInterval = 45
        var mailboxRetry: TimeInterval = 5
        var mailboxRegistrationTimeout: TimeInterval = 8
        var mailboxHeartbeatInterval: TimeInterval = 20
        var mailboxHeartbeatTimeout: TimeInterval = 8
        /// While a session is live, availability is re-checked at this interval;
        /// lock / logout / revoked capture or control permission ends it.
        var monitorInterval: TimeInterval = 2
        var trackpadAvailability: (() -> String?)? = nil
        /// The phone's paired TLS listener on this Mac, which answers
        /// `widgetSnapshotV1`. nil when it isn't listening.
        var previewPort: (String) -> NWEndpoint.Port? = { _ in nil }
        var previewTimeout: TimeInterval = 15
        /// This Mac's private LAN addresses, offered in probeOK.
        var lanAddresses: () -> [String] = { [] }
    }

    private(set) var active: Active?
    private(set) var mailboxStates: [String: String] = [:]
    private(set) var waitingForPairingKeys = false
    var onChange: (() -> Void)?
    private var deps: Dependencies
    private var mailboxes: [String: RemoteMailbox] = [:]
    private var registrationDeadlines: [String: Task<Void, Never>] = [:]
    private var heartbeats: [String: Task<Void, Never>] = [:]
    private var replay: [String: RemoteReplayGuard] = [:]
    private var reopen: [String: Task<Void, Never>] = [:]
    private var reopenAttempts: [String: Int] = [:]
    private var keyRetry: Task<Void, Never>?
    private var enabled = false
    private var attemptCounter: UInt64 = 0
    private var session: Session?
    /// At most one relayed preview exchange per phone. It never touches the
    /// Remote Control session or its listener ownership.
    private var previews: [String: RemoteSplice] = [:]

    /// One loopback dial, together with its current path and proof deadline.
    private final class Carrier {
        let local: NWConnection
        var probes: [NWConnection] = []
        var splice: RemoteSplice?
        var deadline: Task<Void, Never>?
        var authenticated = false

        init(_ local: NWConnection) { self.local = local }

        func cancel() {
            deadline?.cancel(); deadline = nil
            probes.forEach { $0.cancel() }; probes = []
            splice?.cancel(); splice = nil
            local.cancel()
        }
    }

    /// Everything one attempt owns.
    private final class Session {
        let attempt: UInt64, peer: Peer, nonce: Data, tag: String, candidates: [String]
        let mode: RemoteAccess.Mode
        let requiresTailscale: Bool
        var local = false
        var wired = false
        var port: RemoteLoopbackPort?
        var carrier: Carrier?
        var pendingWiFiStream: NWConnection?
        var relayOnly = false
        var tasks: [Task<Void, Never>] = []
        var stream: Handle?
        var ended = false
        init(attempt: UInt64, peer: Peer, nonce: Data, tag: String, candidates: [String], mode: RemoteAccess.Mode,
             requiresTailscale: Bool) {
            self.attempt = attempt; self.peer = peer; self.nonce = nonce; self.tag = tag; self.candidates = candidates
            self.mode = mode
            self.requiresTailscale = requiresTailscale
        }
        func tearDown() {
            guard !ended else { return }
            ended = true
            tasks.forEach { $0.cancel() }; tasks = []
            carrier?.cancel(); carrier = nil
            pendingWiFiStream?.cancel(); pendingWiFiStream = nil
            port?.cancel(); port = nil
            stream?.stop(); stream = nil
        }
    }

    init(_ deps: Dependencies) { self.deps = deps }

    // MARK: Mailboxes

    func setEnabled(_ on: Bool) { enabled = on; on ? refresh() : shutdown(reason: "Remote Control is off.") }

    /// (Re)open mailboxes for exactly the trusted, allowed peers.
    func refresh() {
        guard enabled else { closeMailboxes(); onChange?(); return }
        var keys: [String: SymmetricKey] = [:]
        var needsKeyRetry = false
        for peer in deps.peers() where deps.allowed(peer.id) {
            do { keys[peer.id] = try deps.key(peer.id) }
            catch { needsKeyRetry = true }
        }
        if let peer = session?.peer.id, keys[peer] == nil {
            endSession("Remote access for this device was turned off.")
        }
        guard let server = deps.server() else { closeMailboxes(); onChange?(); return }
        updateKeyRetry(needsKeyRetry)
        for peer in mailboxes.keys where keys[peer] == nil {
            retireMailbox(peer); mailboxStates[peer] = nil
        }
        for (peer, retry) in reopen where keys[peer] == nil {
            retry.cancel(); reopen[peer] = nil; mailboxStates[peer] = nil
        }
        reopenAttempts = reopenAttempts.filter { keys[$0.key] != nil }
        for (peer, key) in keys where mailboxes[peer] == nil && reopen[peer] == nil {
            let box = RemoteMailbox(server: server, route: RemoteAccess.Keys(pairingKey: key).macRoute)
            box.onMessage = { [weak self, weak box] payload in
                guard let self, let box, self.mailboxes[peer] === box else { return }
                self.receive(payload, from: peer)
            }
            box.onRegistered = { [weak self, weak box] in
                guard let self, let box, self.mailboxes[peer] === box else { return }
                self.registrationDeadlines.removeValue(forKey: peer)?.cancel()
                self.reopenAttempts[peer] = nil
                self.startHeartbeat(for: peer, box: box)
                self.mailboxStates[peer] = "Reachable"; self.onChange?()
            }
            box.onState = { [weak self, weak box] state in
                guard let self, let box, self.mailboxes[peer] === box else { return }
                switch state {
                case .failed, .cancelled: self.mailboxStates[peer] = "Offline"; self.scheduleReopen(peer)
                case .waiting: self.mailboxStates[peer] = "Waiting for network"; self.scheduleReopen(peer)
                default: break
                }
                self.onChange?()
            }
            mailboxes[peer] = box
            mailboxStates[peer] = "Connecting"
            let timeout = deps.mailboxRegistrationTimeout
            registrationDeadlines[peer] = Task { [weak self, weak box] in
                do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) } catch { return }
                guard let self, let box, self.mailboxes[peer] === box, !box.registered else { return }
                // A proxy can open a socket without completing relay registration.
                self.mailboxStates[peer] = "Registration timed out"
                self.scheduleReopen(peer)
                self.onChange?()
            }
            box.start()
        }
        onChange?()
    }

    private func scheduleReopen(_ peer: String) {
        retireMailbox(peer)
        guard reopen[peer] == nil else { return }
        let attempt = reopenAttempts[peer, default: 0]
        reopenAttempts[peer] = min(attempt + 1, 8)
        let delay = Self.mailboxRetryDelay(base: deps.mailboxRetry, attempt: attempt, jitter: .random(in: 0...1))
        reopen[peer] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.reopen[peer] = nil
            self.refresh()
        }
    }

    nonisolated static func mailboxRetryDelay(base: TimeInterval, attempt: Int, jitter: Double) -> TimeInterval {
        min(60, base * pow(2, Double(attempt))) * (0.75 + 0.25 * jitter)
    }

    private func retireMailbox(_ peer: String) {
        registrationDeadlines.removeValue(forKey: peer)?.cancel()
        heartbeats.removeValue(forKey: peer)?.cancel()
        mailboxes.removeValue(forKey: peer)?.cancel()
    }

    private func startHeartbeat(for peer: String, box: RemoteMailbox) {
        guard heartbeats[peer] == nil else { return }
        let interval = deps.mailboxHeartbeatInterval, timeout = deps.mailboxHeartbeatTimeout
        heartbeats[peer] = Task { [weak self, weak box] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000)) } catch { return }
                guard let box else { return }
                box.sendHeartbeat()
                do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) } catch { return }
                guard box.isAwaitingHeartbeat else { continue }
                guard let self, self.mailboxes[peer] === box else { return }
                self.mailboxStates[peer] = "Waiting for relay"
                self.scheduleReopen(peer)
                self.onChange?()
                return
            }
        }
    }

    private func updateKeyRetry(_ needed: Bool) {
        waitingForPairingKeys = needed
        guard needed else { keyRetry?.cancel(); keyRetry = nil; return }
        guard keyRetry == nil else { return }
        let delay = deps.mailboxRetry
        keyRetry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            guard let self else { return }
            self.keyRetry = nil
            self.refresh()
        }
    }

    private func closeMailboxes() {
        updateKeyRetry(false)
        registrationDeadlines.values.forEach { $0.cancel() }; registrationDeadlines = [:]
        heartbeats.values.forEach { $0.cancel() }; heartbeats = [:]
        mailboxes.values.forEach { $0.cancel() }; mailboxes = [:]; mailboxStates = [:]
        reopen.values.forEach { $0.cancel() }; reopen = [:]
        reopenAttempts = [:]
    }

    /// On wake or a real network path change the old mailbox can still look
    /// registered. Reopen signalling only; let a live stream keep its carrier.
    func recoverRelayReachability() {
        guard enabled else { return }
        closeMailboxes()
        refresh()
    }

    func shutdown(reason: String) {
        endSession(reason); closeMailboxes()
        previews.values.forEach { $0.cancel() }; previews = [:]
        onChange?()
    }

    func endLocalSession() {
        if session?.local == true, session?.wired == false { endSession("Trusted-phone connections were turned off on the Mac.") }
    }

    /// Called immediately when macOS reports the session locked. Notifies the
    /// live authenticated stream, stops capture and input, and ends the session.
    func notifySessionLocked() {
        guard let current = session else { return }
        current.stream?.lock?()
        endSession(RemoteAccess.macLockedReason, tellPhone: true, macLocked: true)
    }

    /// Called only after the LAN control listener verifies the current pair
    /// key and the fresh purpose-specific challenge. The address is the
    /// authenticated socket's actual peer, with the requested listener port.
    func handleLocal(_ peerID: String, request: TrustedConnections.RemoteRequest) -> TrustedConnections.RemoteReply {
        guard (try? deps.key(peerID)) != nil, let peer = deps.peers().first(where: { $0.id == peerID }) else {
            return .init(error: "Remote Control is off for this phone on the Mac.", relay: nil)
        }
        guard enabled else {
            return .init(error: "On the Mac, open SideExtend → Remote Control and turn on Allow Remote Control.", relay: nil)
        }
        guard deps.allowed(peerID) else {
            return .init(error: "On the Mac, open SideExtend → Remote Control and allow this phone under Devices.", relay: nil)
        }
        let relay = mailboxStates[peerID] == "Reachable" ? deps.server() : nil
        if deps.isSessionLocked() {
            return .init(error: RemoteAccess.macLockedReason, relay: relay, macLocked: true)
        }
        if let error = availability(for: request.mode) {
            return .init(error: error, relay: relay, macLocked: error == RemoteAccess.macLockedReason)
        }
        if let current = session, current.peer.id != peerID {
            return .init(error: "This Mac is already in a Remote Control session with another device.", relay: relay)
        }
        guard let desktop = request.desktop else { return .init(error: nil, relay: relay) }
        guard desktop.nonce.count == 16 else { return .init(error: "Invalid Remote Control request.", relay: nil) }
        if let current = session, current.local, current.nonce == desktop.nonce {
            let error = current.mode == request.mode ? nil : "That connection attempt requested a different mode. Try again."
            return .init(error: error, relay: relay)
        }
        var state = replay[peerID] ?? RemoteReplayGuard()
        guard state.admit(desktop.nonce, now: Date().timeIntervalSince1970) else {
            return .init(error: "That Remote Control attempt expired. Tap Connect to try again.", relay: relay)
        }
        replay[peerID] = state
        if session != nil { endSession("Replaced by a newer request from the same phone.") }
        let session = makeSession(peer: peer, nonce: desktop.nonce, tag: "", candidates: [], mode: request.mode)
        session.local = true
        if request.streamOnControl {
            monitor(session)
            let attempt = session.attempt
            return .init(error: nil, relay: relay, attachWiFiStream: { [weak self] connection in
                guard let self, self.isCurrent(attempt), let session = self.session else { connection.cancel(); return }
                self.serveWiFiControlStream(connection, session: session)
            })
        }
        serveStream(session, at: desktop.endpoint)
        monitor(session)
        return .init(error: nil, relay: relay)
    }

    private func serveWiFiControlStream(_ connection: NWConnection, session: Session) {
        session.pendingWiFiStream = connection
        let attempt = session.attempt
        do {
            session.port = try RemoteLoopbackPort(onConnection: { @Sendable [weak self] local in
                Task { @MainActor in
                    guard let self, self.isCurrent(attempt), let current = self.session,
                          let network = current.pendingWiFiStream else { local.cancel(); return }
                    current.pendingWiFiStream = nil
                    let carrier = Carrier(local)
                    current.carrier = carrier
                    carrier.splice = RemoteSplice.direct(remote: network, local: local) { [weak self] _, _ in
                        guard let self, self.isCurrent(attempt) else { return }
                        self.endSession("The Wi-Fi stream connection closed.")
                    }
                }
            }, onReady: { @Sendable [weak self] port in
                Task { @MainActor in
                    guard let self, self.isCurrent(attempt), let current = self.session, current.stream == nil else { return }
                    self.serveStream(current, at: .hostPort(host: "127.0.0.1", port: port))
                }
            })
        } catch {
            endSession("Could not open a local port for the Wi-Fi stream.")
        }
    }

    func cableAvailability(for peerID: String) -> String? {
        handleLocal(peerID, request: .init()).error
    }

    private func availability(for mode: RemoteAccess.Mode) -> String? {
        if mode == .trackpad, let check = deps.trackpadAvailability { return check() }
        return deps.availability()
    }

    func ownsCable(peer: String, nonce: Data) -> Bool {
        guard let session else { return false }
        return session.wired && session.peer.id == peer && session.nonce == nonce
    }

    /// The caller has authenticated the phone's intent over a physically
    /// attached, OS-trusted usbmux socket. Tunnel end-to-end stream TLS over
    /// the cable. There is no network fallback from this session.
    func handleCable(_ peerID: String, nonce: Data, open: @escaping () async throws -> NWConnection) {
        guard nonce.count == 16, cableAvailability(for: peerID) == nil,
              let peer = deps.peers().first(where: { $0.id == peerID }) else { return }
        if let session, session.wired && session.peer.id == peerID && session.nonce == nonce { return }
        var state = replay[peerID] ?? RemoteReplayGuard()
        guard state.admit(nonce, now: Date().timeIntervalSince1970) else { return }
        replay[peerID] = state
        if session != nil { endSession("Replaced by a newer request from the same phone.") }
        let s = makeSession(peer: peer, nonce: nonce, tag: "", candidates: [])
        s.local = true; s.wired = true
        let attempt = s.attempt
        do {
            s.port = try RemoteLoopbackPort(onConnection: { [weak self] local in
                Task { @MainActor in
                    guard let self, self.isCurrent(attempt), let current = self.session else { local.cancel(); return }
                    current.carrier?.cancel()
                    let carrier = Carrier(local)
                    current.carrier = carrier
                    do {
                        let usb = try await open()
                        guard self.isCurrent(attempt), self.session?.carrier === carrier else { usb.cancel(); local.cancel(); return }
                        carrier.splice = RemoteSplice.direct(remote: usb, local: local)
                    } catch { local.cancel() }
                }
            }, onReady: { [weak self] port in
                Task { @MainActor in
                    guard let self, self.isCurrent(attempt), let current = self.session, current.stream == nil else { return }
                    self.serveStream(current, at: .hostPort(host: "127.0.0.1", port: port))
                }
            })
        } catch { endSession("Could not open a local port for USB Remote Control."); return }
        monitor(s)
    }

    // MARK: Signals

    private func receive(_ payload: String, from peerID: String) {
        guard enabled, let key = try? deps.key(peerID) else { return }
        let keys = RemoteAccess.Keys(pairingKey: key)
        var state = replay[peerID] ?? RemoteReplayGuard()
        defer { replay[peerID] = state }
        guard let signal = try? RemoteSignal.open(payload, keys: keys, route: keys.macRoute, expectFrom: peerID,
                                                  expectTo: deps.ownID, replay: &state) else { return }
        if signal.kind == .probe {
            // Existing-pair relay link: prove key possession for this nonce; start nothing.
            if deps.allowed(peerID) {
                let locked = deps.isSessionLocked()
                let unavailable = locked ? RemoteAccess.macLockedReason : (deps.availability() ?? session.flatMap { current in
                    current.peer.id == peerID ? nil : "The Mac is in a Remote Control session with another device."
                })
                let isLocked = locked || unavailable == RemoteAccess.macLockedReason
                reply(.probeOK, to: peerID, keys: keys, request: signal.nonce, reason: unavailable, macLocked: isLocked ? true : nil)
            }
            else { reply(.declined, to: peerID, keys: keys, request: signal.nonce, reason: "Remote Control is turned off for this phone on the Mac.") }
            return
        }
        if signal.kind == .preview {
            carryPreview(for: peerID, keys: keys, request: signal.nonce)
            return
        }
        guard let mode = signal.kind.requestedMode else { return }
        guard deps.allowed(peerID) else {
            reply(.declined, to: peerID, keys: keys, request: signal.nonce, reason: "Remote Control is turned off for this phone on the Mac."); return
        }
        if deps.isSessionLocked() {
            reply(.declined, to: peerID, keys: keys, request: signal.nonce, reason: RemoteAccess.macLockedReason, macLocked: true); return
        }
        if let reason = availability(for: mode) {
            reply(.declined, to: peerID, keys: keys, request: signal.nonce, reason: reason,
                  macLocked: reason == RemoteAccess.macLockedReason ? true : nil); return
        }
        if let current = session, current.peer.id != peerID {
            reply(.declined, to: peerID, keys: keys, request: signal.nonce, reason: "This Mac is already in a Remote Control session with another device."); return
        }
        // Same phone again (retry after cancel/network change): the new attempt replaces the old.
        if session != nil { endSession("Replaced by a newer request from the same phone.") }
        let peer = deps.peers().first { $0.id == peerID } ?? Peer(id: peerID, name: "Phone")
        start(peer: peer, keys: keys, signal: signal, mode: mode)
    }

    private func reply(_ kind: RemoteSignal.Kind, to peer: String, keys: RemoteAccess.Keys, request: Data,
                       reason: String? = nil, requiresTailscale: Bool = false, macLocked: Bool? = nil) {
        let signal = RemoteSignal(kind: kind, from: deps.ownID, to: peer, nonce: RemoteSignal.freshNonce(),
                                  timestamp: Date().timeIntervalSince1970, reason: reason, replyTo: request,
                                  supportsSecondDisplay: kind == .probeOK ? true : nil,
                                  supportsTrackpad: kind == .probeOK ? true : nil,
                                  supportsPreview: kind == .probeOK ? true : nil, requiresTailscale: requiresTailscale,
                                  macLocked: macLocked, lanAddresses: kind == .probeOK ? deps.lanAddresses() : [],
                                  lanPort: kind == .probeOK ? deps.previewPort(peer)?.rawValue : nil)
        guard let sealed = try? signal.seal(keys: keys, route: keys.phoneRoute) else { return }
        mailboxes[peer]?.send(to: keys.phoneRoute, sealed)
    }

    /// Pipes one TLS connection from the phone, through the relay, to the
    /// phone's own paired listener. The listener then runs the usual PSK
    /// handshake, challenge proof and screen-preview checks; the relay and
    /// this splice only carry ciphertext.
    private func carryPreview(for peerID: String, keys: RemoteAccess.Keys, request: Data) {
        guard deps.allowed(peerID) else {
            reply(.declined, to: peerID, keys: keys, request: request,
                  reason: "Remote Control is turned off for this phone on the Mac."); return
        }
        guard let server = deps.server(), let port = deps.previewPort(peerID) else {
            reply(.declined, to: peerID, keys: keys, request: request,
                  reason: "Screen previews aren’t available on this Mac right now. Keep SideExtend open and try again."); return
        }
        previews.removeValue(forKey: peerID)?.cancel()
        let local = NWConnection(to: .hostPort(host: "127.0.0.1", port: port), using: .tcp)
        previews[peerID] = RemoteSplice.relay(server: server, tag: keys.relayTag(nonce: request), role: .mac, local: local,
                                              timeout: deps.previewTimeout, onEnd: { [weak self] splice, _ in
            Task { @MainActor in
                guard let self, self.previews[peerID] === splice else { return }
                self.previews[peerID] = nil
            }
        })
        reply(.accepted, to: peerID, keys: keys, request: request)
    }

    // MARK: Attempt lifecycle

    private func start(peer: Peer, keys: RemoteAccess.Keys, signal: RemoteSignal, mode: RemoteAccess.Mode) {
        guard let server = deps.server() else { return }
        let s = makeSession(peer: peer, nonce: signal.nonce, tag: keys.relayTag(nonce: signal.nonce), candidates: signal.candidates,
                            mode: mode, requiresTailscale: signal.requiresTailscale)
        let attempt = s.attempt
        do {
            s.port = try RemoteLoopbackPort(onConnection: { [weak self] local in
                Task { @MainActor in
                    guard let self, self.isCurrent(attempt) else { local.cancel(); return }
                    self.carry(local, server: server, attempt: attempt)
                }
            }, onReady: { [weak self] port in
                Task { @MainActor in
                    guard let self, self.isCurrent(attempt), let s = self.session, s.stream == nil else { return }
                    self.serveStream(s, at: .hostPort(host: "127.0.0.1", port: port))
                }
            })
        } catch { endSession("Could not open a local port for Remote Control."); return }
        reply(.accepted, to: peer.id, keys: keys, request: signal.nonce, requiresTailscale: s.requiresTailscale)
        monitor(s)
    }

    private func makeSession(peer: Peer, nonce: Data, tag: String, candidates: [String],
                             mode: RemoteAccess.Mode = .desktop, requiresTailscale: Bool = false) -> Session {
        attemptCounter &+= 1
        let new = Session(attempt: attemptCounter, peer: peer, nonce: nonce, tag: tag, candidates: candidates,
                          mode: mode, requiresTailscale: requiresTailscale)
        session = new
        active = Active(peer: peer, path: .connecting, started: Date(), attempt: new.attempt)
        return new
    }

    private func serveStream(_ session: Session, at endpoint: NWEndpoint) {
        let attempt = session.attempt
        let request = StreamRequest(peer: session.peer, nonce: session.nonce, endpoint: endpoint,
                                    attempt: attempt, mode: session.mode,
                                    localDesktop: session.local && !session.wired && session.mode != .trackpad)
        session.stream = deps.startStream(request, StreamEvents(
            established: { [weak self] port in Task { @MainActor in self?.established(attempt, clientPort: port) } },
            ended: { [weak self] reason in Task { @MainActor in
                guard let self, self.isCurrent(attempt) else { return }
                self.endSession(reason, tellPhone: true)
            } }))
    }

    private func monitor(_ s: Session) {
        let attempt = s.attempt, peer = s.peer
        let interval = deps.monitorInterval
        s.tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self, self.isCurrent(attempt) else { return }
                if self.deps.isSessionLocked() { self.notifySessionLocked(); return }
                if let reason = self.availability(for: s.mode) {
                    if reason == RemoteAccess.macLockedReason { self.notifySessionLocked(); return }
                    self.endSession(reason, tellPhone: true); return
                }
                if !self.deps.allowed(peer.id) || (try? self.deps.key(peer.id)) == nil {
                    self.endSession("Remote Control was turned off for this phone on the Mac.", tellPhone: true); return
                }
            }
        })
        let timeout = deps.establishTimeout
        s.tasks.append(Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isCurrent(attempt), self.active?.path == .connecting else { return }
            self.endSession("The phone did not finish connecting.")
        })
        onChange?()
    }

    private func isCurrent(_ attempt: UInt64) -> Bool { session?.attempt == attempt && session?.ended == false }

    private func established(_ attempt: UInt64, clientPort: NWEndpoint.Port) {
        guard isCurrent(attempt), var a = active else { return }
        if session?.wired == true {
            guard let carrier = session?.carrier, carrier.splice != nil,
                  case .hostPort(_, let port) = carrier.local.endpoint, port == clientPort else { return }
            a.path = .usb; active = a; onChange?()
            return
        }
        if session?.local == true {
            a.path = .direct; active = a; onChange?()
            return
        }
        guard let carrier = session?.carrier,
              case .hostPort(_, let remotePort) = carrier.local.endpoint, remotePort == clientPort,
              let splice = carrier.splice else { return }
        carrier.authenticated = true
        carrier.deadline?.cancel(); carrier.deadline = nil
        a.path = splice.isDirect ? .direct : .relay
        active = a
        // Publish repeated hellos so a replacement phone socket also sees its path.
        onChange?()
    }

    /// One local dial from the stream → first direct candidate that answers in
    /// the window, else the relay. All probes/timers belong to the attempt.
    private func carry(_ local: NWConnection, server: RemoteAccess.Server, attempt: UInt64) {
        guard let s = session, s.attempt == attempt else { local.cancel(); return }
        if !s.requiresTailscale, s.carrier?.splice?.isDirect == true { s.relayOnly = true }
        s.carrier?.cancel()
        let carrier = Carrier(local)
        s.carrier = carrier
        let tag = s.tag
        let requiresTailscale = s.requiresTailscale
        let directUnavailable = { [weak self, weak carrier] in
            guard let self, let carrier, self.isCurrent(attempt), self.session?.carrier === carrier else { return }
            if requiresTailscale {
                self.endSession("Couldn’t reach this iPhone over Tailscale. Check Tailscale on both devices and try again.", tellPhone: true)
                return
            }
            carrier.splice = RemoteSplice.relay(server: server, tag: tag, role: .mac, local: carrier.local,
                                                onEnd: { [weak self, weak carrier] splice, reason in
                Task { @MainActor in
                    guard reason == RemoteSplice.busyReason, let self, let carrier, self.isCurrent(attempt),
                          self.session?.carrier === carrier, carrier.splice === splice else { return }
                    self.endSession(RemoteSplice.busyGuidance, tellPhone: true)     // stop redialing into a full service
                }
            })
        }
        let localTailnetAddresses = requiresTailscale ? RemoteAccessClient.localCandidates(port: 1, scope: .tailscale)
            .compactMap { RemoteAccess.Server($0)?.host } : []
        let probes = s.candidates.compactMap(RemoteAccess.Server.init).prefix(6).compactMap { candidate -> NWConnection? in
            let parameters = RemoteAccess.lowLatencyTCPParameters()
            if requiresTailscale {
                guard candidate.webSocketURL == nil, RemoteAccess.isTailscaleAddress(candidate.host),
                      let localHost = localTailnetAddresses.first(where: { $0.contains(":") == candidate.host.contains(":") })
                else { return nil }
                parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(localHost), port: .any)
            }
            return NWConnection(to: candidate.endpoint, using: parameters)
        }
        guard !s.relayOnly, !probes.isEmpty else { directUnavailable(); return }
        for probe in probes {
            carrier.probes.append(probe)
            probe.stateUpdateHandler = { [weak self, weak carrier, weak probe] state in
                guard case .ready = state else { return }
                Task { @MainActor in
                    guard let self, let carrier, let probe, self.isCurrent(attempt),
                          self.session?.carrier === carrier, carrier.splice == nil else { return }
                    carrier.deadline?.cancel()
                    carrier.probes.filter { $0 !== probe }.forEach { $0.cancel() }
                    carrier.probes.removeAll()
                    probe.stateUpdateHandler = nil
                    self.beginDirect(probe, carrier: carrier, attempt: attempt)
                }
            }
            probe.start(queue: .main)
        }
        let window = requiresTailscale ? max(5, deps.directWindow) : deps.directWindow
        carrier.deadline = Task { [weak self, weak carrier] in
            try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
            guard !Task.isCancelled, let self, let carrier, self.isCurrent(attempt),
                  self.session?.carrier === carrier, carrier.splice == nil else { return }
            carrier.probes.forEach { $0.cancel() }; carrier.probes = []
            directUnavailable()
        }
    }

    private func beginDirect(_ probe: NWConnection, carrier: Carrier, attempt: UInt64) {
        carrier.splice = RemoteSplice.direct(remote: probe, local: carrier.local) { [weak self, weak carrier] splice, _ in
            Task { @MainActor in
                guard let self, let carrier, self.isCurrent(attempt), let session = self.session,
                      session.carrier === carrier, carrier.splice === splice else { return }
                if !session.requiresTailscale { session.relayOnly = true }
                carrier.cancel()
            }
        }
        let timeout = session?.requiresTailscale == true ? max(5, deps.directAuthenticationTimeout) : deps.directAuthenticationTimeout
        carrier.deadline = Task { [weak self, weak carrier] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, let carrier, self.isCurrent(attempt), let session = self.session,
                  session.carrier === carrier, !carrier.authenticated else { return }
            // TCP reachability is tentative. The sender must open a fresh TLS transcript after a failed dial.
            if !session.requiresTailscale { session.relayOnly = true }
            carrier.cancel()
        }
    }

    /// `tellPhone`: send a sealed decline bound to the attempt nonce, so the phone
    /// shows the actual reason (locked, Stop Sharing, capture failed) at once.
    func endSession(_ reason: String, tellPhone: Bool = false, macLocked: Bool = false) {
        guard let s = session else { active = nil; return }
        if tellPhone, let key = try? deps.key(s.peer.id) {
            reply(.declined, to: s.peer.id, keys: RemoteAccess.Keys(pairingKey: key), request: s.nonce,
                  reason: reason, macLocked: macLocked ? true : nil)
        }
        session = nil; active = nil
        s.tearDown()
        Log.info("remote session \(s.attempt) ended: \(reason)")
        onChange?()
    }

    /// Privileged control (Privacy Screen, consent withdrawal) is honoured only from
    /// the EXACT stream serving the live attempt. A request queued by an older or
    /// cancelled stream must never change the current session (or global state).
    nonisolated static func acceptsControl(fromCurrentStream: Bool, requestAttempt: UInt64, activeAttempt: UInt64?) -> Bool {
        fromCurrentStream && activeAttempt == requestAttempt
    }

    // MARK: Test observability
    var liveResourceCount: Int {
        guard let s = session else { return 0 }
        let transportCount = s.carrier.map { $0.probes.count + ($0.splice == nil ? 1 : 2) } ?? 0
        return transportCount + s.tasks.count + (s.port == nil ? 0 : 1)
    }
    var mailboxCount: Int { mailboxes.count }
}
