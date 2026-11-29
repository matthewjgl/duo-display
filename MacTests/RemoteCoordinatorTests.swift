import XCTest
import Network
import CryptoKit
import AVFoundation

/// Codex R1 item 5: drive the ACTUAL coordinators (RemoteHostCoordinator on the
/// Mac side, RemoteAccessClient + real StreamReceiver on the phone side) across
/// the reference broker/relay on loopback. Only capture/injection is replaced by
/// a controllable fake stream (a TLS client speaking the sender protocol); the
/// physical MacSender capture and CGEvent injection remain unverified here.
@MainActor
final class RemoteCoordinatorTests: XCTestCase {
    func testMailboxRetriesSpreadOutAndStayBounded() {
        XCTAssertEqual(RemoteHostCoordinator.mailboxRetryDelay(base: 5, attempt: 0, jitter: 1), 5)
        XCTAssertEqual(RemoteHostCoordinator.mailboxRetryDelay(base: 5, attempt: 1, jitter: 1), 10)
        XCTAssertEqual(RemoteHostCoordinator.mailboxRetryDelay(base: 5, attempt: 2, jitter: 1), 20)
        XCTAssertEqual(RemoteHostCoordinator.mailboxRetryDelay(base: 5, attempt: 8, jitter: 1), 60)
        XCTAssertEqual(RemoteHostCoordinator.mailboxRetryDelay(base: 5, attempt: 8, jitter: 0), 45)
    }

    private let pairKey = SymmetricKey(data: Data(repeating: 21, count: 32))
    private let macID = UUID().uuidString, phoneID = UUID().uuidString
    private var relay: RemoteRelayServer?
    private var rustProcess: Process?
    private func stopRelay() { relay?.stop(); relay = nil; rustProcess?.terminate(); rustProcess?.waitUntilExit(); rustProcess = nil }
    /// Set SIDEEXTEND_RUST_RELAY (xcodebuild: TEST_RUNNER_SIDEEXTEND_RUST_RELAY) to run this
    /// whole suite against the deployable Rust relay instead of the Swift reference.
    static var rustBinary: String? { ProcessInfo.processInfo.environment["SIDEEXTEND_RUST_RELAY"] }
    private var address: RemoteAccess.Server!
    private var cleanups: [() -> Void] = []
    private var frame: Data!

    override func setUp() async throws {
        try await startRelay(port: 0)
        frame = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/paired-frame.h264"))
    }
    override func tearDown() async throws {
        cleanups.reversed().forEach { $0() }; cleanups = []
        stopRelay()
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    private func startRelay(port: UInt16, busy: Bool = false, webSocket: Bool = false) async throws {
        if let binary = Self.rustBinary {
            let p = Process(); p.executableURL = URL(fileURLWithPath: binary)
            p.arguments = ["--listen", "127.0.0.1:\(port)", "--stats-secs", "3600"] + (busy ? ["--budget-gib", "0"] : [])
                + (webSocket ? ["--websocket-listen", "127.0.0.1:0"] : [])
            let out = Pipe(); p.standardOutput = out
            try p.run(); rustProcess = p
            func readAddress() throws -> String {
                var bytes = Data()
                while let byte = try out.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte.first != 10 {
                    bytes.append(byte)
                }
                let line = String(decoding: bytes, as: UTF8.self)
                return try XCTUnwrap(line.split(separator: " ").last.map(String.init), "relay did not report a listener")
            }
            let tcpAddress = try readAddress()
            let endpoint = webSocket ? "ws://\(try readAddress())/v1/relay" : tcpAddress
            address = try XCTUnwrap(RemoteAccess.Server(endpoint))
            return
        }
        var limits = RemoteRelayServer.Limits(); limits.refuseRelays = busy
        let server = try RemoteRelayServer(port: port, limits: limits)
        let bound: UInt16 = try await withCheckedThrowingContinuation { c in
            var once = false
            server.start { p in if !once { once = true; c.resume(returning: p) } }
        }
        relay = server; address = RemoteAccess.Server(host: "127.0.0.1", port: bound)!
    }
    private func until(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end { try await Task.sleep(nanoseconds: 25_000_000) }
    }

    // MARK: Fake Mac stream (stands in for MacSender(.remote))

    final class FakeStream {
        var connection: NWConnection?
        var stopped = false, hellos = 0, trackpadDX = 0.0, stops = 0
        var trackpadActions: [String] = []
        var acceptsPress = true
        let request: RemoteHostCoordinator.StreamRequest
        let events: RemoteHostCoordinator.StreamEvents
        let params: NWParameters
        let frame: Data
        init(_ r: RemoteHostCoordinator.StreamRequest, _ e: RemoteHostCoordinator.StreamEvents, params: NWParameters, frame: Data) {
            request = r; events = e; self.params = params; self.frame = frame
        }
        func dial() {
            guard !stopped else { return }
            let c = NWConnection(to: request.endpoint, using: params)
            connection = c
            var framing = InputControlFrames()
            func send(_ object: [String: Any]) {
                let body = try! JSONSerialization.data(withJSONObject: object)
                var n = UInt32(body.count).bigEndian; var p = Data(bytes: &n, count: 4); p.append(body)
                c.send(content: p, completion: .contentProcessed { _ in })
            }
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
                    Task { @MainActor in
                        guard let self, self.connection === c else { return }
                        for payload in (data.flatMap { try? framing.append($0) } ?? []) {
                            guard let o = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { continue }
                            if o["type"] as? String == "hello", o["session"] as? String == self.request.mode.rawValue {
                                self.hellos += 1
                                send(["type": WireMessage.welcome, "pv": WireProtocol.version, "trackpad": true,
                                      "session": self.request.mode.rawValue, "privacyScreen": self.request.mode == .desktop])
                                if self.request.mode != .trackpad {
                                    var n = UInt32(self.frame.count).bigEndian; var p = Data(bytes: &n, count: 4); p.append(self.frame)
                                    c.send(content: p, completion: .contentProcessed { _ in })
                                }
                                if case .hostPort(_, let port)? = c.currentPath?.localEndpoint {
                                    self.events.established(port)
                                }
                            }
                            if o["type"] as? String == "trackpad", let action = o["action"] as? String {
                                self.trackpadActions.append(action)
                                if action == "move" { self.trackpadDX += o["dx"] as? Double ?? 0 }
                                if self.request.mode == .trackpad, let id = o["feedbackID"] as? Int {
                                    send(["type": "trackpadFeedback", "id": id, "accepted": self.acceptsPress])
                                }
                            }
                            if o["type"] as? String == "inputReset" { self.trackpadActions.append("reset") }
                        }
                        if done || error != nil { self.redial() } else { read() }
                    }
                }
            }
            c.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.connection === c else { return }
                    switch state {
                    case .ready: read()
                    case .failed, .waiting: self.redial()
                    default: break
                    }
                }
            }
            c.start(queue: .main)
        }
        /// Like MacSender: a dropped link is redialed (fresh carrier from the coordinator).
        func redial() {
            guard !stopped else { return }
            connection?.cancel(); connection = nil
            Task { @MainActor in try? await Task.sleep(nanoseconds: 300_000_000); self.dial() }
        }
        func drop() { connection?.cancel(); redial() }
        func stop() { stops += 1; stopped = true; connection?.cancel(); connection = nil }
    }

    // MARK: Fixtures

    private struct Host { let coordinator: RemoteHostCoordinator; var streams: [FakeStream] }
    private var streams: [FakeStream] = []
    private var allowed = true
    private var availability: String?
    private var pairingKeyAvailable = true
    private struct TemporarilyUnavailableKey: Error {}

    private func makeHost(peers: [(String, SymmetricKey)]? = nil, retry: TimeInterval = 0.4,
                          hasRelay: Bool = true, registrationTimeout: TimeInterval = 8,
                          heartbeatInterval: TimeInterval = 20, heartbeatTimeout: TimeInterval = 8,
                          trackpadAvailability: (() -> String?)? = nil) -> RemoteHostCoordinator {
        let list = peers ?? [(phoneID, pairKey)]
        let coordinator = RemoteHostCoordinator(.init(
            ownID: macID,
            server: { [unowned self] in hasRelay ? self.address : nil },
            peers: { list.map { .init(id: $0.0, name: "Phone \($0.0)") } },
            key: { [unowned self] id in
                guard let key = list.first(where: { $0.0 == id })?.1 else { return nil }
                guard self.pairingKeyAvailable else { throw TemporarilyUnavailableKey() }
                return key
            },
            allowed: { [unowned self] _ in self.allowed },
            availability: { [unowned self] in self.availability },
            startStream: { [unowned self] request, events in
                let key = list.first { $0.0 == request.peer.id }!.1
                let stream = FakeStream(request, events, params: RemoteAccess.transportParameters(
                    pairingKey: key, identity: TrustedConnections.identity(self.macID, request.peer.id), session: request.nonce, mode: request.mode), frame: self.frame)
                self.streams.append(stream); stream.dial()
                return .init(stop: { stream.stop() })
            },
            directWindow: 0.4, establishTimeout: 15, mailboxRetry: retry,
            mailboxRegistrationTimeout: registrationTimeout, mailboxHeartbeatInterval: heartbeatInterval,
            mailboxHeartbeatTimeout: heartbeatTimeout, trackpadAvailability: trackpadAvailability))
        cleanups.append { coordinator.shutdown(reason: "test end") }
        return coordinator
    }

    private var lastTrusted: TrustedConnections?
    /// Force the relay path (no direct candidates offered).
    private var noDirect = false
    /// Phone side with the REAL LAN coordinator (TrustedConnections) sharing the receiver.
    private func makePhone(id: String? = nil, key: SymmetricKey? = nil, relay: Bool = true, macs: [String: SymmetricKey]? = nil,
                           candidates: ((UInt16) -> [String])? = nil, relayLegTimeout: TimeInterval = 30,
                           preferences: UserDefaults? = nil, wifiDiscoveryTimeout: TimeInterval = 5,
                           restored: @escaping () -> Void = {}) throws -> (RemoteAccessClient, StreamReceiver, UserDefaults) {
        let defaults = try XCTUnwrap(preferences ?? UserDefaults(suiteName: "RemoteCoord-\(UUID().uuidString)"))
        let keys = macs ?? [macID: key ?? pairKey]
        if relay { defaults.set(keys.mapValues { _ in address.text }, forKey: RemoteAccessClient.serversKey) }
        defaults.set(Array(keys.keys), forKey: "duo.securePeers.v1")
        defaults.set(macID, forKey: "duo.selectedPairedMac")
        let phone = id ?? phoneID
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Coord QA")
        receiver.trackpadSpeedLevel = { 4 }
        let trusted = TrustedConnections(ownID: phone, lookup: { keys[$0] }, peers: { Array(keys.keys) }, preferences: defaults)
        trusted.browse(receiver: receiver)
        lastTrusted = trusted
        let client = RemoteAccessClient(.init(ownID: { phone }, key: { keys[$0] }, trusted: { trusted },
                                              restoreLocal: { r, t in restored(); r?.disconnectForUser(); t.recoverAfterEnvironmentChange() },
                                              connectTimeout: 12, reconnectTimeout: 2, wifiDiscoveryTimeout: wifiDiscoveryTimeout,
                                              noRouteRetries: 8, noRouteDelay: 0.4,
                                              candidates: candidates ?? { [noDirect] port in noDirect ? [] : RemoteAccessClient.localCandidates(port: port) },
                                              relayLegTimeout: relayLegTimeout, busyGrace: 3, defaults: defaults,
                                              cableControlPort: .any))
        cleanups.append { client.cancel(); client.stopCableAvailability(); trusted.shutdown(); receiver.stop() }
        return (client, receiver, defaults)
    }

    private func connected(_ c: RemoteAccessClient) -> Bool { if case .connected = c.phase { return true }; return false }
    private func failure(_ c: RemoteAccessClient) -> String? { if case .failed(let m) = c.phase { return m }; return nil }

    private func makeTrustedLANHost(_ remote: RemoteHostCoordinator, staleStatusRelay: RemoteAccess.Server? = nil,
                                    status: ((NWInterface.InterfaceType?) -> MacStatusReport)? = nil) throws -> TrustedConnections {
        let prefs = try XCTUnwrap(UserDefaults(suiteName: "RemoteLAN-\(UUID().uuidString)"))
        let host = TrustedConnections(ownID: macID, lookup: { [phoneID, pairKey] in $0 == phoneID ? pairKey : nil },
                                      peers: { [phoneID] in [phoneID] }, preferences: prefs)
        host.remoteHandler = { peer, request in
            var reply = remote.handleLocal(peer, request: request)
            if let staleStatusRelay, request.desktop == nil, reply.error == nil {
                return .init(error: nil, relay: staleStatusRelay)
            }
            if let status, request.desktop == nil { reply.status = status(request.interface) }
            return reply
        }
        host.serve(name: "Remote LAN \(macID.prefix(8))") { _, _, _ in
            XCTFail("Remote checks and sessions must not start an extended display")
            return "Unexpected extended session"
        }
        cleanups.append { host.shutdown() }
        return host
    }

    func testExistingPairStartsRemoteDesktopOverWiFiWithNoRelayAndRejectsReplay() async throws {
        let mac = makeHost(hasRelay: false); mac.setEnabled(true)
        _ = try makeTrustedLANHost(mac)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "LANFallback-\(UUID().uuidString)"))
        let old = "wss://old-relay.invalid/v1/relay"
        defaults.set([macID: old], forKey: RemoteAccessClient.serversKey)
        let (client, receiver, _) = try makePhone(relay: false, preferences: defaults)
        let trusted = try XCTUnwrap(lastTrusted)
        try await until { trusted.result(for: self.macID) != nil }
        XCTAssertNotNil(trusted.result(for: macID))
        client.refreshAvailability()
        try await until { client.localAvailability[self.macID] == .local }
        XCTAssertEqual(client.localAvailability[macID], .local)
        XCTAssertTrue(streams.isEmpty, "checking availability never starts capture")
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize == CGSize(width: 640, height: 360) }
        XCTAssertTrue(receiver.remoteSession)
        XCTAssertEqual(mac.active?.path, .direct)
        XCTAssertEqual(client.server(for: macID)?.text, old, "a local route never overwrites the saved internet address")
        receiver.sendTrackpad(.move(2, 0))
        try await until { (self.streams.last?.trackpadDX ?? 0) >= 2 }
        let stream = try XCTUnwrap(streams.last)
        XCTAssertGreaterThanOrEqual(stream.trackpadDX, 2)
        let replay = TrustedConnections.RemoteRequest(desktop: (stream.request.nonce, stream.request.endpoint))
        XCTAssertNil(mac.handleLocal(phoneID, request: replay).error)
        XCTAssertEqual(streams.count, 1, "a repeated request cannot create another stream")
        mac.endSession("test disconnect")
        XCTAssertNotNil(mac.handleLocal(phoneID, request: replay).error)
        XCTAssertEqual(streams.count, 1)
    }

    func testLANStatusCarriesMacStatusAndMeasuredRoundTrip() async throws {
        let mac = makeHost(hasRelay: false); mac.setEnabled(true)
        let report = MacStatusReport(battery: .init(percent: 64, charging: true), link: .wifi(generation: "6E"))
        var interfaces: [NWInterface.InterfaceType?] = []
        _ = try makeTrustedLANHost(mac, status: { interfaces.append($0); return report })
        let (client, _, _) = try makePhone(relay: false)
        let trusted = try XCTUnwrap(lastTrusted)
        try await until { trusted.result(for: self.macID) != nil }
        client.refreshAvailability()
        try await until { client.localAvailability[self.macID] == .local && client.macStatus[self.macID] != nil }
        XCTAssertEqual(client.macStatus[macID], report)
        XCTAssertNotNil(interfaces.last.flatMap { $0 }, "the Mac sees the interface the authenticated request used")
        let latency = try XCTUnwrap(client.localLatencyMs[macID])
        XCTAssertGreaterThan(latency, 0)
        XCTAssertLessThan(latency, 3000, "one proof-to-reply round trip, bounded by the request deadline")
        XCTAssertTrue(streams.isEmpty, "a status check never starts capture")
        client.stopAvailabilityChecks(invalidate: true)
        XCTAssertNil(client.macStatus[macID])
        XCTAssertNil(client.localLatencyMs[macID])
    }

    func testExplicitRoutesStayOnNetworkOrRelayWithBothAvailable() async throws {
        let mac = makeHost(); mac.setEnabled(true)
        _ = try makeTrustedLANHost(mac)
        var candidateRequests = 0
        let (client, receiver, _) = try makePhone(candidates: { port in
            candidateRequests += 1
            return ["127.0.0.1:\(port)"]
        })
        let trusted = try XCTUnwrap(lastTrusted)
        try await until { trusted.result(for: self.macID) != nil && mac.mailboxStates[self.phoneID] == "Reachable" }
        client.refreshAvailability()
        try await until { client.localAvailability[self.macID] == .local && client.availability[self.macID] == .online }
        XCTAssertEqual(client.localAvailability[macID], .local)
        XCTAssertEqual(client.availability[macID], .online)
        XCTAssertNotNil(client.relayLatencyMs[macID], "an online relay probe records its round trip")
        XCTAssertTrue(streams.isEmpty)

        client.connect(macID: macID, name: "Studio", receiver: receiver, route: .wifi)
        try await until { self.connected(client) && mac.active?.path == .direct }
        XCTAssertTrue(connected(client)); XCTAssertEqual(mac.active?.path, .direct)
        client.cancel(); mac.endSession("reset for relay")
        try await until { !receiver.connected }

        client.connect(macID: macID, name: "Studio", receiver: receiver, route: .awayFromHome)
        try await until { self.connected(client) && mac.active?.path == .relay }
        XCTAssertTrue(connected(client)); XCTAssertEqual(mac.active?.path, .relay)
        XCTAssertEqual(candidateRequests, 0)
    }

    func testWiFiTapFindsPairedMacThatAdvertisesAfterTheTap() async throws {
        let mac = makeHost(); mac.setEnabled(true)
        let (client, receiver, _) = try makePhone()
        let trusted = try XCTUnwrap(lastTrusted)
        XCTAssertNil(trusted.result(for: macID))

        client.connect(macID: macID, name: "Studio", receiver: receiver, route: .wifi)
        XCTAssertEqual(client.phase, .connecting("Studio", .local))
        XCTAssertTrue(streams.isEmpty)
        _ = try makeTrustedLANHost(mac)
        try await until { self.connected(client) && mac.active?.path == .direct }
        XCTAssertEqual(client.activeRoute, .wifi)
    }

    func testStandaloneTrackpadUsesPairedWiFiWithoutVideoAndConfirmsPressFeedback() async throws {
        availability = "Screen Recording is disabled"
        let mac = makeHost(hasRelay: false, trackpadAvailability: { nil })
        mac.setEnabled(true)
        _ = try makeTrustedLANHost(mac)
        let (client, receiver, _) = try makePhone(relay: false)
        var feedback: [PhoneInputFeedback] = []
        receiver.inputFeedback = { feedback.append($0) }
        client.connect(macID: macID, name: "Studio", receiver: receiver, mode: .trackpad, route: .wifi)
        try await until { self.connected(client) && mac.active?.path == .direct }
        let stream = try XCTUnwrap(streams.last)
        XCTAssertTrue(connected(client))
        XCTAssertEqual(client.activeRoute, .wifi)
        XCTAssertEqual(stream.request.mode, .trackpad)
        XCTAssertEqual(receiver.trackpadOnlySessionID, client.attemptNonce)
        XCTAssertEqual(receiver.videoSize, .zero)
        XCTAssertFalse(receiver.sessionAudio)

        stream.acceptsPress = false
        receiver.sendTrackpad(.click(1))
        try await until { stream.trackpadActions == ["click"] }
        stream.acceptsPress = true
        receiver.sendTrackpad(.secondaryClick)
        receiver.sendTrackpad(.dragBegan)
        try await until { feedback.count == 2 }
        receiver.sendTrackpad(.move(3, 0))
        receiver.sendTrackpad(.dragEnded)
        receiver.sendTrackpad(.scroll(0, 3))
        receiver.sendTrackpad(.dragBegan)
        receiver.sendTrackpad(.dragEnded)
        receiver.sendTrackpad(.click(2))
        try await until { feedback.count == 3 }
        XCTAssertEqual(feedback, [.secondaryClick, .hold, .click], "An already released hold must not vibrate.")
        XCTAssertEqual(stream.trackpadActions, ["click", "secondaryClick", "dragBegan", "move", "dragEnded", "scroll",
                                                "dragBegan", "dragEnded", "click"])
        receiver.resetInputs()
        try await until { stream.trackpadActions.last == "reset" }
        XCTAssertEqual(stream.trackpadActions.last, "reset")
        client.userDisconnect()
        try await until { !receiver.connected }
        XCTAssertNil(receiver.trackpadOnlySessionID)
    }

    func testStandaloneTrackpadDeclinesWhenMacInputPermissionIsUnavailable() async throws {
        let mac = makeHost(hasRelay: false, trackpadAvailability: { "Allow input control on the Mac." })
        mac.setEnabled(true)
        _ = try makeTrustedLANHost(mac)
        let (client, receiver, _) = try makePhone(relay: false)
        client.connect(macID: macID, name: "Studio", receiver: receiver, mode: .trackpad, route: .wifi)
        try await until { self.failure(client) != nil }
        XCTAssertEqual(failure(client), "Allow input control on the Mac.")
        XCTAssertFalse(receiver.connected)
        XCTAssertTrue(streams.isEmpty)
    }

    func testWiFiTapReportsMissingMacWithoutConnectingThroughReachableRelay() async throws {
        let mac = makeHost(); mac.setEnabled(true)
        let (client, receiver, _) = try makePhone(wifiDiscoveryTimeout: 0.3)
        try await until { mac.mailboxStates[self.phoneID] == "Reachable" }

        client.connect(macID: macID, name: "Studio", receiver: receiver, route: .wifi)
        try await until { self.failure(client) != nil }
        XCTAssertTrue(try XCTUnwrap(failure(client)).contains("Wi-Fi"))
        XCTAssertFalse(receiver.connected)
        XCTAssertTrue(streams.isEmpty)
    }

    func testExplicitAwayFromHomeDoesNotStartNearbyCaptureWithoutRelay() async throws {
        let mac = makeHost(hasRelay: false); mac.setEnabled(true)
        _ = try makeTrustedLANHost(mac)
        let (client, receiver, _) = try makePhone(relay: false)
        let trusted = try XCTUnwrap(lastTrusted)
        try await until { trusted.result(for: self.macID) != nil }
        XCTAssertNotNil(trusted.result(for: macID))
        client.connect(macID: macID, name: "Studio", receiver: receiver, route: .awayFromHome)
        XCTAssertNotNil(failure(client)); XCTAssertTrue(streams.isEmpty)
    }

    func testUSBRouteRequiresPairProofAndExplicitIntentThenCarriesEncryptedVideo() async throws {
        let mac = makeHost(hasRelay: false); mac.setEnabled(true)
        let (client, receiver, _) = try makePhone(relay: false)
        client.startCableAvailability()
        try await until(3) { client.listeningCablePort != nil }
        let controlPort = try XCTUnwrap(client.listeningCablePort)
        func open(_ port: NWEndpoint.Port) async throws -> NWConnection {
            let c = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            let deadline = Task { try? await Task.sleep(nanoseconds: 1_000_000_000); if !Task.isCancelled { c.cancel() } }
            defer { deadline.cancel() }
            guard await TrustedConnections.ready(c) else { c.cancel(); throw TrustedConnections.RequestError.closed }
            return c
        }
        func poll(key: SymmetricKey) async throws -> RemoteCableControl.Intent? {
            let socket = try await open(controlPort)
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                socket.cancel()
            }
            defer { deadline.cancel(); socket.cancel() }
            return try await RemoteCableControl.poll(on: socket, mac: macID, key: { $0 == self.phoneID ? key : nil },
                                                     availability: { mac.cableAvailability(for: $0) })
        }
        XCTAssertNil(client.cableAvailability(for: macID))
        client.connect(macID: macID, name: "Studio", receiver: receiver, route: .usb)
        XCTAssertEqual(client.phase, .connecting("Studio", .request))
        let wrongKey = try? await poll(key: SymmetricKey(size: .bits256))
        XCTAssertNil(wrongKey)
        XCTAssertNil(client.cableAvailability(for: macID))
        XCTAssertTrue(streams.isEmpty, "the tap still requires authenticated cable proof")

        var intent: RemoteCableControl.Intent?
        for _ in 0..<10 {
            intent = try await poll(key: pairKey)
            if intent != nil { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let request = try XCTUnwrap(intent)
        XCTAssertEqual(request.nonce, client.attemptNonce)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: request.port))
        var cableAttached = true
        mac.handleCable(request.peer, nonce: request.nonce) {
            guard cableAttached else { throw TrustedConnections.RequestError.closed }
            return try await open(port)
        }
        try await until { self.connected(client) && receiver.videoSize == CGSize(width: 640, height: 360) && mac.active?.path == .usb }
        XCTAssertTrue(connected(client)); XCTAssertEqual(mac.active?.path, .usb)
        XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))
        receiver.sendTrackpad(.move(2, 0))
        try await until { (self.streams.last?.trackpadDX ?? 0) >= 2 }
        XCTAssertGreaterThanOrEqual(streams.last?.trackpadDX ?? 0, 2)
        cableAttached = false
        streams.last?.drop()
        try await until(5) { self.failure(client) != nil }
        XCTAssertTrue(failure(client)?.contains("USB connection lost") == true)
        XCTAssertEqual(streams.count, 1)
        let statusOnly = try await poll(key: pairKey)
        XCTAssertNil(statusOnly, "a status poll after disconnect cannot start another desktop")
    }

    func testAuthenticatedNearbyMacMigratesSavedRelayWithoutQRAndPersistsIt() async throws {
        let mac = makeHost(); mac.setEnabled(true)
        let lan = try makeTrustedLANHost(mac)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RemoteMigration-\(UUID().uuidString)"))
        let old = "wss://old-relay.invalid/v1/relay"
        defaults.set([macID: old], forKey: RemoteAccessClient.serversKey)
        let (client, receiver, _) = try makePhone(relay: false, preferences: defaults)
        let trusted = try XCTUnwrap(lastTrusted)
        let expected = try XCTUnwrap(address)
        try await until { trusted.result(for: self.macID) != nil && mac.mailboxStates[self.phoneID] == "Reachable" }
        let port = try XCTUnwrap(lan.listeningPort(for: phoneID))
        let wrong = TrustedConnections(ownID: phoneID, lookup: { _ in SymmetricKey(size: .bits256) }, peers: { [] })
        let rejected = await wrong.requestRemoteControl(from: macID, endpoint: .hostPort(host: "127.0.0.1", port: port))
        XCTAssertNil(rejected)
        XCTAssertEqual(client.server(for: macID)?.text, old)
        client.refreshAvailability()
        try await until { client.server(for: self.macID) == expected }
        XCTAssertEqual(client.server(for: macID), expected)
        XCTAssertTrue(streams.isEmpty)
        let (restarted, _, _) = try makePhone(relay: false, preferences: defaults)
        XCTAssertEqual(restarted.server(for: macID), expected)
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize == CGSize(width: 640, height: 360) }
        XCTAssertTrue(connected(client))
        XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))
    }

    func testUnreachableRelayReportedByNearbyMacFallsBackToDirectDesktop() async throws {
        let mac = makeHost(hasRelay: false); mac.setEnabled(true)
        let relay = try XCTUnwrap(RemoteAccess.Server("wss://unreachable-relay.invalid/v1/relay"))
        _ = try makeTrustedLANHost(mac, staleStatusRelay: relay)
        let (client, receiver, _) = try makePhone(relay: false)
        let trusted = try XCTUnwrap(lastTrusted)
        try await until { trusted.result(for: self.macID) != nil }
        XCTAssertNotNil(trusted.result(for: macID))
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize == CGSize(width: 640, height: 360) }
        XCTAssertTrue(connected(client))
        XCTAssertTrue(receiver.remoteSession)
        XCTAssertEqual(mac.active?.path, .direct)
        XCTAssertEqual(streams.count, 1)
    }

    // MARK: Tests

    func testFullSessionThroughCoordinatorsCarriesVideoAndInput() async throws {
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize == CGSize(width: 640, height: 360) }
        XCTAssertTrue(connected(client)); XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))
        XCTAssertTrue(receiver.remoteSession)
        XCTAssertNotNil(host.active); XCTAssertNotEqual(host.active?.path, .connecting)
        receiver.sendTrackpad(.move(2, 0))
        try await until { (self.streams.last?.trackpadDX ?? 0) >= 2 }
        XCTAssertGreaterThanOrEqual(streams.last?.trackpadDX ?? 0, 2, "input reached the Mac stream through the coordinators")
    }

    func testSecondDisplayViaRelayKeepsItsModeThroughStreamAndReconnect() async throws {
        noDirect = true
        let host = makeHost()
        host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver, mode: .secondDisplay)
        try await until { self.connected(client) && receiver.videoSize != .zero }
        let stream = try XCTUnwrap(streams.last)
        XCTAssertEqual(stream.request.mode, .secondDisplay)
        XCTAssertEqual(host.active?.path, .relay)
        XCTAssertTrue(receiver.remoteSecondDisplay)
        XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))
        receiver.sendTrackpad(.move(2, 0))
        try await until { stream.trackpadDX >= 2 }
        XCTAssertGreaterThanOrEqual(stream.trackpadDX, 2)
        stream.drop()
        try await until { stream.hellos >= 2 && self.connected(client) }
        XCTAssertGreaterThanOrEqual(stream.hellos, 2)
        XCTAssertTrue(receiver.remoteSecondDisplay)
        XCTAssertEqual(streams.count, 1)
        client.cancel()
        XCTAssertEqual(client.phase, .idle)
    }

    func testSecondDisplayOnAnOlderMacRequestsUpdateWithoutStartingDesktop() async throws {
        let keys = RemoteAccess.Keys(pairingKey: pairKey)
        let oldMac = RemoteMailbox(server: address, route: keys.macRoute)
        defer { oldMac.cancel() }
        var registered = false
        var replay = RemoteReplayGuard()
        var received: [RemoteSignal.Kind] = []
        oldMac.onRegistered = { registered = true }
        oldMac.onMessage = { [weak oldMac] payload in
            guard let request = try? RemoteSignal.open(payload, keys: keys, route: keys.macRoute,
                expectFrom: self.phoneID, expectTo: self.macID, replay: &replay) else { return }
            received.append(request.kind)
            guard request.kind == .probe else { return }
            let response = RemoteSignal(kind: .probeOK, from: self.macID, to: self.phoneID,
                nonce: RemoteSignal.freshNonce(), timestamp: Date().timeIntervalSince1970, replyTo: request.nonce)
            if let sealed = try? response.seal(keys: keys, route: keys.phoneRoute) {
                oldMac?.send(to: keys.phoneRoute, sealed)
            }
        }
        oldMac.start()
        try await until { registered }
        XCTAssertTrue(registered)
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver, mode: .secondDisplay)
        try await until { if case .failed = client.phase { return true }; return false }
        XCTAssertEqual(received, [.probe])
        XCTAssertEqual(client.phase, .failed("Update SideExtend on your Mac to use Second Display away from home."))
        XCTAssertFalse(receiver.connected)
    }

    /// Optional public TLS smoke test against an isolated relay provisioned for QA.
    /// Only generated test identities, a synthetic video fixture and test input leave the Mac.
    func testNewQRPairStreamsViaRelayAndRecoversAfterCarrierLoss() async throws {
        try await verifyNewQRPairStreamsViaRelayAndRecoversAfterCarrierLoss()
    }

    func testNewQRPairStreamsThroughWebSocketGatewayAndRecovers() async throws {
        let environment = ProcessInfo.processInfo.environment
        let qaResolver = environment["SIDEEXTEND_QA_RELAY_DOH"] == "1"
        if qaResolver {
            // A recently published temporary QA name can be negatively cached by
            // the Mac's normal resolver. This affects only the test process.
            let resolver = URL(string: "https://cloudflare-dns.com/dns-query")!
            NWParameters.PrivacyContext.default.requireEncryptedNameResolution(true,
                fallbackResolver: .https(resolver, serverAddresses: [.hostPort(host: "1.1.1.1", port: 443)]))
        }
        defer {
            if qaResolver { NWParameters.PrivacyContext.default.requireEncryptedNameResolution(false, fallbackResolver: nil) }
        }
        if let endpoint = environment["SIDEEXTEND_QA_PUBLIC_RELAY"] {
            let server = try XCTUnwrap(RemoteAccess.Server(endpoint), "Expected a WSS relay URL")
            XCTAssertEqual(server.webSocketURL?.scheme, "wss")
            stopRelay()
            address = server
        } else {
            try XCTSkipUnless(Self.rustBinary != nil, "Set SIDEEXTEND_RUST_RELAY for the gateway integration")
            stopRelay()
            try await startRelay(port: 0, webSocket: true)
        }
        try await verifyNewQRPairStreamsViaRelayAndRecoversAfterCarrierLoss()
    }

    private func verifyNewQRPairStreamsViaRelayAndRecoversAfterCarrierLoss() async throws {
        let probe = RemoteRelayProbe(server: address)
        var relayReached: Bool?
        probe.start { relayReached = $0 }
        try await until(6) { relayReached != nil }
        XCTAssertEqual(relayReached, true, "a real relay must acknowledge the throwaway registration")

        let mac = try qrMac(legTimeout: 10)
        let (phoneApproval, phoneSaved) = qrPhone()
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: "QR-Relay-\(UUID().uuidString)"))
        let pairing = RemoteAccessClient(.init(
            ownID: { self.phoneID }, key: { _ in nil }, trusted: { TrustedConnections(ownID: self.phoneID) },
            restoreLocal: { _, _ in }, pairingCoordinator: { phoneApproval }, pairLegTimeout: 10,
            defaults: testDefaults))
        cleanups.append { pairing.cancelPairing() }
        mac.session.start()
        pairing.pair(scanned: mac.invite.url.absoluteString, deviceName: "Phone")
        try await until(10) { mac.coordinator.prompt != nil && phoneApproval.prompt != nil }
        let macCode = try XCTUnwrap(mac.coordinator.prompt?.code)
        XCTAssertEqual(macCode, phoneApproval.prompt?.code)
        XCTAssertNil(mac.saved())
        XCTAssertNil(phoneSaved())
        XCTAssertNil(pairing.server(for: macID), "scanning a code must not save a relay before approval")
        XCTAssertNil(testDefaults.dictionary(forKey: RemoteAccessClient.serversKey))
        mac.coordinator.approve(); phoneApproval.approve()
        try await until { mac.saved() != nil && phoneSaved() != nil && pairing.server(for: self.macID) != nil }
        let macKey = try XCTUnwrap(mac.saved()), phoneKey = try XCTUnwrap(phoneSaved())
        XCTAssertTrue(TrustedConnections.sameKey(macKey, phoneKey))
        XCTAssertEqual(pairing.server(for: macID), address)

        let host = makeHost(peers: [(phoneID, macKey)])
        host.setEnabled(true)
        try await until { host.mailboxStates[self.phoneID] == "Reachable" }
        XCTAssertEqual(host.mailboxStates[phoneID], "Reachable")
        // A fresh phone coordinator must load the endpoint saved by QR pairing.
        // Do not seed a second server preference when simulating app relaunch.
        let (client, receiver, _) = try makePhone(key: phoneKey, relay: false, candidates: { _ in [] }, preferences: testDefaults)
        XCTAssertEqual(client.server(for: macID), address)
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize == CGSize(width: 640, height: 360) }
        XCTAssertTrue(connected(client))
        XCTAssertTrue(receiver.remoteSession)
        XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))
        XCTAssertEqual(host.active?.path, .relay)
        let stream = try XCTUnwrap(streams.last)
        receiver.sendTrackpad(.move(2, 0))
        try await until { stream.trackpadDX >= 2 }
        XCTAssertGreaterThanOrEqual(stream.trackpadDX, 2)

        let attempt = client.attemptNonce
        stream.drop()
        try await until { self.connected(client) && stream.hellos >= 2 }
        XCTAssertTrue(connected(client))
        XCTAssertGreaterThanOrEqual(stream.hellos, 2)
        XCTAssertEqual(client.attemptNonce, attempt)
        receiver.sendTrackpad(.move(3, 0))
        try await until { stream.trackpadDX >= 5 }
        XCTAssertGreaterThanOrEqual(stream.trackpadDX, 5, "input resumes after authentication on the new carrier")

        client.userDisconnect()
        XCTAssertEqual(client.server(for: macID), address)
        host.shutdown(reason: "test Mac app restart")
        let restartedHost = makeHost(peers: [(phoneID, macKey)])
        restartedHost.setEnabled(true)
        try await until { restartedHost.mailboxStates[self.phoneID] == "Reachable" }
        let (reopenedPhone, restartedReceiver, _) = try makePhone(
            key: phoneKey, relay: false, candidates: { _ in [] }, preferences: testDefaults)
        XCTAssertEqual(reopenedPhone.remoteMacIDs, [macID], "the saved Mac is listed after restarting the app")
        reopenedPhone.connect(macID: macID, name: "Studio", receiver: restartedReceiver)
        try await until { self.connected(reopenedPhone) && restartedReceiver.videoSize == CGSize(width: 640, height: 360) }
        XCTAssertTrue(connected(reopenedPhone), "restart requires no new scan or approval")
        XCTAssertNotEqual(reopenedPhone.attemptNonce, attempt)
        XCTAssertEqual(restartedHost.active?.path, .relay)
        let restartedStream = try XCTUnwrap(streams.last)
        XCTAssertFalse(restartedStream === stream)
        restartedReceiver.sendTrackpad(.move(4, 0))
        try await until { restartedStream.trackpadDX >= 4 }
        XCTAssertGreaterThanOrEqual(restartedStream.trackpadDX, 4)
    }

    func testRelayProbeTimesOutOnReachableListenerWithWrongRegistrationAndCanCancel() async throws {
        let listening = expectation(description: "test listener ready")
        let registrationSent = expectation(description: "probe sent a registration over TCP")
        registrationSent.expectedFulfillmentCount = 2
        let listener = try NWListener(using: .tcp, on: .any)
        var sockets: [NWConnection] = []
        listener.stateUpdateHandler = { if case .ready = $0 { listening.fulfill() } }
        listener.newConnectionHandler = { connection in
            sockets.append(connection)
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, _, _ in
                connection.send(content: Data("REG 00000000000000000000000000000000\n".utf8),
                                completion: .contentProcessed { _ in })
                registrationSent.fulfill()
            }
        }
        listener.start(queue: .main)
        defer { listener.cancel(); sockets.forEach { $0.cancel() } }
        await fulfillment(of: [listening], timeout: 2)
        let port = try XCTUnwrap(listener.port).rawValue
        let server = try XCTUnwrap(RemoteAccess.Server(host: "127.0.0.1", port: port))

        let probe = RemoteRelayProbe(server: server), cancelled = RemoteRelayProbe(server: server)
        var reachable: Bool?
        probe.start(timeout: 1) { reachable = $0 }
        cancelled.start(timeout: 1) { _ in XCTFail("cancelled probes cannot update the UI") }
        await fulfillment(of: [registrationSent], timeout: 1)
        cancelled.cancel()
        try await until(2) { reachable != nil }
        XCTAssertEqual(reachable, false)
    }

    func testDirectAddressThatDoesNotCompletePairHandshakeFallsBackToRelay() async throws {
        let ready = expectation(description: "stale address listener ready")
        let probe = expectation(description: "direct route sent a handshake to the stale address")
        var pending: [NWConnection] = []
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            // A reachable socket with no SideExtend peer behind it. Keep TCP
            // open, so reachability alone cannot establish the session.
            pending.append(connection)
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                if data?.isEmpty == false { probe.fulfill() }
            }
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.start(queue: .main)
        defer { listener.cancel(); pending.forEach { $0.cancel() } }
        await fulfillment(of: [ready], timeout: 3)
        let stalePort = try XCTUnwrap(listener.port?.rawValue)
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone(candidates: { _ in ["127.0.0.1:\(stalePort)"] })
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        await fulfillment(of: [probe], timeout: 3)
        XCTAssertEqual(host.active?.path, .connecting, "TCP alone never authenticates the remote session")
        try await until(5) {
            self.connected(client) && receiver.videoSize == CGSize(width: 640, height: 360)
        }
        XCTAssertTrue(connected(client))
        XCTAssertEqual(host.active?.path, .relay)
        XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))
        receiver.sendTrackpad(.move(2, 0))
        try await until(1) { (self.streams.last?.trackpadDX ?? 0) >= 2 }
        XCTAssertGreaterThanOrEqual(streams.last?.trackpadDX ?? 0, 2)
    }

    func testRemoteDirectConnectionRecoversThroughRelayAfterPathLoss() async throws {
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone(candidates: { ["127.0.0.1:\($0)"] })
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && host.active?.path == .direct }
        XCTAssertEqual(host.active?.path, .direct)
        let nonce = client.attemptNonce
        streams.last?.drop()
        try await until(4) { self.connected(client) && host.active?.path == .relay }
        XCTAssertEqual(host.active?.path, .relay)
        XCTAssertEqual(client.attemptNonce, nonce, "recovery keeps the verified pairing and remote attempt")
        XCTAssertGreaterThanOrEqual(streams.last?.hellos ?? 0, 2)
    }

    func testRemoteHopReopensExpiredStandbyRelayDuringHandoff() async throws {
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone(candidates: { ["127.0.0.1:\($0)"] }, relayLegTimeout: 0.6)
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && host.active?.path == .direct }
        XCTAssertEqual(host.active?.path, .direct)
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertTrue(connected(client), "expiring an unused relay leg does not interrupt the direct stream")
        streams.last?.drop()
        try await until(4) { self.connected(client) && host.active?.path == .relay }
        XCTAssertEqual(host.active?.path, .relay)
        XCTAssertTrue(connected(client))
    }

    func testCancelThenRetrySamePeerRetiresOldAttemptCompletely() async throws {
        var restored = 0
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone(restored: { restored += 1 })
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        let firstAttempt = try XCTUnwrap(host.active?.attempt), firstNonce = client.attemptNonce
        client.cancel()
        XCTAssertEqual(restored, 1, "local listener restored exactly once on cancel")
        XCTAssertEqual(client.phase, .idle)
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && (host.active?.attempt ?? 0) > firstAttempt }
        XCTAssertTrue(connected(client))
        XCTAssertGreaterThan(host.active?.attempt ?? 0, firstAttempt)
        XCTAssertNotEqual(client.attemptNonce, firstNonce)
        XCTAssertEqual(streams.first?.stops, 1, "old attempt's stream stopped when the same phone retried")
        XCTAssertTrue(streams.first?.stopped == true)
        // A late redial of the old stream can never reach the new attempt.
        streams.first?.stopped = false; streams.first?.dial()
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(streams.first?.hellos, 1, "old-attempt stream (old TLS session key) is not admitted")
        streams.first?.stop()
    }

    func testRepliesForAnotherAttemptAreIgnoredAndCurrentDeclineApplies() async throws {
        // No host: the client waits; we inject sealed replies into its mailbox.
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { client.attemptNonce != nil }
        try await Task.sleep(nanoseconds: 400_000_000)
        let keys = RemoteAccess.Keys(pairingKey: pairKey)
        let injector = RemoteMailbox(server: address, route: keys.macRoute)
        injector.start(); cleanups.append { injector.cancel() }
        try await until { injector.registered }
        let other = RemoteSignal(kind: .declined, from: macID, to: phoneID, nonce: RemoteSignal.freshNonce(),
                                 timestamp: Date().timeIntervalSince1970, reason: "old attempt", replyTo: RemoteSignal.freshNonce())
        injector.send(to: keys.phoneRoute, try other.seal(keys: keys, route: keys.phoneRoute))
        let wrongKey = RemoteAccess.Keys(pairingKey: SymmetricKey(data: Data(repeating: 3, count: 32)))
        let forged = RemoteSignal(kind: .declined, from: macID, to: phoneID, nonce: RemoteSignal.freshNonce(),
                                  timestamp: Date().timeIntervalSince1970, reason: "forged", replyTo: client.attemptNonce)
        injector.send(to: keys.phoneRoute, try forged.seal(keys: wrongKey, route: keys.phoneRoute))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(failure(client), "a valid reply to another attempt, or a forged one, changes nothing")
        let current = RemoteSignal(kind: .declined, from: macID, to: phoneID, nonce: RemoteSignal.freshNonce(),
                                   timestamp: Date().timeIntervalSince1970, reason: "The Mac is locked.", replyTo: client.attemptNonce)
        let sealed = try current.seal(keys: keys, route: keys.phoneRoute)
        injector.send(to: keys.phoneRoute, sealed)
        try await until { self.failure(client) != nil }
        XCTAssertEqual(failure(client), "The Mac is locked.")
    }

    func testBusyLockedAndDisabledAreDeclinedWithGuidance() async throws {
        let otherKey = SymmetricKey(data: Data(repeating: 22, count: 32))
        let host = makeHost(peers: [(phoneID, pairKey), ("phone-U", otherKey)]); host.setEnabled(true)
        try await until { host.mailboxStates.values.filter { $0 == "Reachable" }.count == 2 }
        let (first, r1, _) = try makePhone()
        first.connect(macID: macID, name: "Studio", receiver: r1)
        try await until { self.connected(first) }
        let (second, r2, _) = try makePhone(id: "phone-U", key: otherKey)
        second.connect(macID: macID, name: "Studio", receiver: r2)
        try await until { self.failure(second) != nil }
        XCTAssertEqual(failure(second)?.contains("already in a Remote Control session"), true)
        XCTAssertTrue(connected(first), "the active session is untouched by a second phone")
        first.cancel(); host.endSession("test")

        availability = "The Mac is locked. Unlock it at the Mac, then try again."
        let (locked, r3, _) = try makePhone()
        locked.connect(macID: macID, name: "Studio", receiver: r3)
        try await until { self.failure(locked) != nil }
        XCTAssertEqual(failure(locked), availability); XCTAssertNil(host.active)

        availability = nil; allowed = false
        let (off, r4, _) = try makePhone()
        off.connect(macID: macID, name: "Studio", receiver: r4)
        try await until { self.failure(off) != nil }
        XCTAssertEqual(failure(off)?.contains("turned off"), true); XCTAssertNil(host.active)
    }

    func testMacMailboxRegisteringLateIsReachedAndUnreachableMacFailsBounded() async throws {
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await Task.sleep(nanoseconds: 1_000_000_000)   // several NOROUTE retries
        XCTAssertNil(failure(client))
        let host = makeHost(); host.setEnabled(true)
        try await until { self.connected(client) }
        XCTAssertTrue(connected(client), "request retried until the Mac's mailbox registered")
        client.cancel(); host.shutdown(reason: "test")

        let (lonely, r2, _) = try makePhone()
        lonely.connect(macID: macID, name: "Studio", receiver: r2)
        try await until { self.failure(lonely) != nil }
        XCTAssertEqual(failure(lonely)?.contains("isn’t reachable"), true, "bounded retries, actionable message")
    }

    func testRelayRestartReopensMacMailbox() async throws {
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let port = address.port
        stopRelay()
        try await until { host.mailboxStates[phoneID] != "Reachable" }
        XCTAssertNotEqual(host.mailboxStates[phoneID], "Reachable")
        try await startRelay(port: port)
        try await until(8) { host.mailboxStates[phoneID] == "Reachable" }
        XCTAssertEqual(host.mailboxStates[phoneID], "Reachable", "mailbox reopened after the service restarted")
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        XCTAssertTrue(connected(client))
    }

    func testMacStartsBeforeRelayAndConnectsWithSavedPairing() async throws {
        let savedAddress = try XCTUnwrap(address)
        stopRelay()
        let host = makeHost()
        host.setEnabled(true)
        try await until { host.mailboxStates[self.phoneID] == "Offline" || host.mailboxStates[self.phoneID] == "Waiting for network" }
        XCTAssertNotEqual(host.mailboxStates[phoneID], "Reachable")

        try await startRelay(port: savedAddress.port)
        XCTAssertEqual(address, savedAddress)
        try await until { host.mailboxStates[self.phoneID] == "Reachable" }
        XCTAssertEqual(host.mailboxStates[phoneID], "Reachable")
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize.width == 640 }
        XCTAssertTrue(connected(client))
        XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))
    }

    func testSavedPhoneCanConnectAgainAfterMacHostRelaunch() async throws {
        let host = makeHost()
        host.setEnabled(true)
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize.width == 640 }
        XCTAssertTrue(connected(client))
        let firstAttempt = try XCTUnwrap(client.attemptNonce)

        client.cancel()
        host.shutdown(reason: "Mac relaunch")
        let relaunchedHost = makeHost()
        relaunchedHost.setEnabled(true)
        try await until { relaunchedHost.mailboxStates[self.phoneID] == "Reachable" }
        XCTAssertEqual(client.remoteMacIDs, [macID])
        XCTAssertEqual(relaunchedHost.mailboxStates[phoneID], "Reachable")

        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize.width == 640 }
        XCTAssertTrue(connected(client))
        XCTAssertNotEqual(client.attemptNonce, firstAttempt)
        let stream = try XCTUnwrap(streams.last)
        receiver.sendTrackpad(.move(2, 0))
        try await until { stream.trackpadDX >= 2 }
        XCTAssertGreaterThanOrEqual(stream.trackpadDX, 2)
    }

    func testMacRetriesWhenConnectedRelayNeverAcknowledgesRegistration() async throws {
        let healthyAddress = try XCTUnwrap(address)
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "Silent relay is listening")
        var sockets: [NWConnection] = []
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { socket in
            Task { @MainActor in
                sockets.append(socket)
                socket.start(queue: .main)
            }
            // Hold the TCP connection open without acknowledging SXS1.
        }
        listener.start(queue: .main)
        defer { listener.cancel(); sockets.forEach { $0.cancel() } }
        await fulfillment(of: [ready], timeout: 3)
        address = RemoteAccess.Server(host: "127.0.0.1", port: try XCTUnwrap(listener.port).rawValue)
        let host = makeHost(retry: 0.3, registrationTimeout: 0.25)
        host.setEnabled(true)
        try await until(3) { host.mailboxStates[self.phoneID] == "Registration timed out" }
        XCTAssertEqual(host.mailboxStates[phoneID], "Registration timed out")
        try await until(3) { sockets.count >= 2 }
        XCTAssertGreaterThanOrEqual(sockets.count, 2, "an open socket without REG must be retried")

        host.setEnabled(false)
        let stoppedAttempts = sockets.count
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(sockets.count, stoppedAttempts, "disabling cancels the registration deadline and retries")
        XCTAssertEqual(host.mailboxCount, 0)
        address = healthyAddress
        host.setEnabled(true)
        try await until { host.mailboxStates[self.phoneID] == "Reachable" }
        XCTAssertEqual(host.mailboxStates[phoneID], "Reachable")
    }

    func testMacNetworkRecoveryReRegistersWithoutRestartingLiveStream() async throws {
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[self.phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        let attempt = try XCTUnwrap(host.active?.attempt)
        let stream = try XCTUnwrap(streams.last)
        host.recoverRelayReachability()
        XCTAssertEqual(host.mailboxStates[phoneID], "Connecting")
        try await until { host.mailboxStates[self.phoneID] == "Reachable" }
        XCTAssertEqual(host.mailboxStates[phoneID], "Reachable")
        XCTAssertEqual(host.active?.attempt, attempt)
        XCTAssertEqual(streams.count, 1)
        receiver.sendTrackpad(.move(2, 0))
        try await until { stream.trackpadDX >= 2 }
        XCTAssertGreaterThanOrEqual(stream.trackpadDX, 2)
    }

    func testStartupRetriesTemporaryKeychainFailureWithoutAllowingAccess() async throws {
        pairingKeyAvailable = false
        let host = makeHost()
        host.setEnabled(true)
        XCTAssertTrue(host.waitingForPairingKeys)
        XCTAssertEqual(host.mailboxCount, 0)
        XCTAssertNotNil(host.handleLocal(phoneID, request: .init(desktop: nil)).error)

        pairingKeyAvailable = true
        try await until { host.mailboxStates[self.phoneID] == "Reachable" }
        XCTAssertEqual(host.mailboxStates[phoneID], "Reachable")
        XCTAssertFalse(host.waitingForPairingKeys)
        XCTAssertNil(host.handleLocal(phoneID, request: .init(desktop: nil)).error)
    }

    func testMacRecoversWhenRegisteredRelaySilentlyStopsForwarding() async throws {
        let healthyAddress = try XCTUnwrap(address)
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "Blackhole relay is listening")
        let route = RemoteAccess.Keys(pairingKey: pairKey).macRoute
        let registration = Data("SXS1 \(route)\n".utf8)
        var sockets: [NWConnection] = []
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { socket in
            Task { @MainActor in
                sockets.append(socket)
                socket.start(queue: .main)
                socket.receive(minimumIncompleteLength: registration.count, maximumLength: registration.count) { data, _, _, _ in
                    guard data == registration else { return }
                    socket.send(content: Data("REG \(route)\n".utf8), completion: .contentProcessed { _ in })
                    // Keep TCP alive while withholding all future messages.
                }
            }
        }
        listener.start(queue: .main)
        defer { listener.cancel(); sockets.forEach { $0.cancel() } }
        await fulfillment(of: [ready], timeout: 3)
        address = RemoteAccess.Server(host: "127.0.0.1", port: try XCTUnwrap(listener.port).rawValue)
        let host = makeHost(retry: 0.2, heartbeatInterval: 0.3, heartbeatTimeout: 0.3)
        var states: [String] = []
        host.onChange = { [weak host, phoneID] in
            if let state = host?.mailboxStates[phoneID] { states.append(state) }
        }
        host.setEnabled(true)
        try await until { host.mailboxStates[self.phoneID] == "Reachable" }
        XCTAssertEqual(host.mailboxStates[phoneID], "Reachable")
        address = healthyAddress
        try await until(4) { states.contains("Waiting for relay") && host.mailboxStates[self.phoneID] == "Reachable" }
        XCTAssertTrue(states.contains("Waiting for relay"), "the dead route must stop looking reachable")
        XCTAssertEqual(host.mailboxStates[phoneID], "Reachable")

        states.removeAll()
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize.width == 640 }
        XCTAssertTrue(connected(client))
        XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertFalse(states.contains("Waiting for relay"), "the healthy relay must echo heartbeats")
        XCTAssertEqual(host.mailboxCount, 1)
    }

    func testDroppedStreamReconnectsAndHostShutdownFailsCleanly() async throws {
        var restored = 0
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone(restored: { restored += 1 })
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        let originalAttempt = client.attemptNonce
        streams.last?.drop()
        try await until(5) { if case .reconnecting = client.phase { return true }; return false }
        try await until(8) { self.connected(client) && (self.streams.last?.hellos ?? 0) >= 2 }
        XCTAssertTrue(connected(client), "same attempt reconnected after a dropped link")
        XCTAssertEqual(client.attemptNonce, originalAttempt)
        XCTAssertGreaterThanOrEqual(streams.last?.hellos ?? 0, 2)
        receiver.sendTrackpad(.move(2, 0))
        try await until { (self.streams.last?.trackpadDX ?? 0) >= 2 }
        XCTAssertGreaterThanOrEqual(streams.last?.trackpadDX ?? 0, 2)

        host.shutdown(reason: "Mac quit")
        XCTAssertEqual(host.liveResourceCount, 0); XCTAssertNil(host.active); XCTAssertEqual(host.mailboxCount, 0)
        XCTAssertTrue(streams.last?.stopped == true)
        try await until(6) { self.failure(client) != nil }
        XCTAssertEqual(failure(client), "The connection to the Mac was lost.")
        XCTAssertEqual(restored, 1)
    }

    func testInitialConnectToleratesTemporarilyUnavailableRelay() async throws {
        noDirect = true
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        XCTAssertEqual(host.mailboxStates[phoneID], "Reachable")
        let port = address.port
        let (client, receiver, _) = try makePhone()
        stopRelay()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        let originalAttempt = try XCTUnwrap(client.attemptNonce)
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertNil(failure(client))
        try await startRelay(port: port)
        try await until { self.connected(client) && receiver.videoSize == CGSize(width: 640, height: 360) }
        XCTAssertTrue(connected(client), "the original Connect tap survives a short relay outage")
        XCTAssertEqual(client.attemptNonce, originalAttempt)
        XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))
    }

    func testPhoneCanDisableAutomaticRemoteReconnect() async throws {
        noDirect = true
        var restored = 0
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, defaults) = try makePhone(restored: { restored += 1 })
        var settings = PhoneStreamingOptions()
        settings.autoReconnect = false
        defaults.set(settings.encoded, forKey: PhoneStreamingOptions.key)
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        XCTAssertTrue(connected(client))
        streams.last?.drop()
        try await until(5) { self.failure(client) != nil }
        XCTAssertEqual(failure(client), "The connection to the Mac was lost. Tap Connect to try again.")
        XCTAssertEqual(restored, 1)
    }

    func testFixedRemotePortConflictGivesActionableFailure() async throws {
        let occupied = try NWListener(using: .tcp)
        defer { occupied.cancel() }
        let ready = expectation(description: "local fixture reserves a port")
        occupied.newConnectionHandler = { $0.cancel() }
        occupied.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        occupied.start(queue: .main)
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(occupied.port?.rawValue)
        let (client, receiver, defaults) = try makePhone()
        var settings = PhoneStreamingOptions()
        settings.directPort = Int(port)
        defaults.set(settings.encoded, forKey: PhoneStreamingOptions.key)
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until(4) { self.failure(client) != nil }
        XCTAssertEqual(failure(client), "Port \(port) is in use. Set Direct port to Auto in Advanced settings, then try again.")
    }

    // MARK: Existing pairing: link a scanned relay without re-pairing

    func testSavedMacAvailabilityIsAuthenticatedAndDoesNotStartOrReplaceAStream() async throws {
        let host = makeHost()
        let (client, receiver, _) = try makePhone(candidates: { _ in [] })
        client.refreshAvailability()
        try await until { client.availability[self.macID]?.title.contains("Mac unavailable") == true }
        XCTAssertTrue(client.availability[macID]?.title.contains("Mac unavailable") == true)
        XCTAssertTrue(streams.isEmpty)

        let locked = "Unlock the Mac to use Remote Control."
        availability = locked
        host.setEnabled(true)
        try await until { host.mailboxStates[self.phoneID] == "Reachable" }
        client.refreshAvailability()
        try await until { client.availability[self.macID] == .unavailable(locked) }
        XCTAssertEqual(client.availability[macID], .unavailable(locked))
        XCTAssertTrue(streams.isEmpty)

        availability = nil
        client.refreshAvailability()
        try await until { client.availability[self.macID] == .online }
        XCTAssertEqual(client.availability[macID], .online)
        XCTAssertTrue(streams.isEmpty)

        client.refreshAvailability()  // Connect must retire the overlapping check.
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) && receiver.videoSize == CGSize(width: 640, height: 360) }
        client.refreshAvailability()  // Checking must not take over the session mailbox.
        XCTAssertTrue(connected(client))
        XCTAssertEqual(streams.count, 1)
        XCTAssertEqual(host.active?.path, .relay)
    }

    private func invite(macID: String? = nil) -> String {
        RemoteInvitation(macID: macID ?? self.macID, macName: "Studio", server: address, invitation: Data(repeating: 1, count: 16),
                         commitment: Data(repeating: 2, count: 32), expires: Date().timeIntervalSince1970 + 120).url.absoluteString
    }

    func testExistingPairLinksRelayOnlyAfterKeyProofAndNeverTouchesTheKey() async throws {
        let host = makeHost()
        let (client, _, defaults) = try makePhone(relay: false)
        XCTAssertTrue(client.remoteMacIDs.isEmpty)
        client.linkTimeout = 0.8
        client.pair(scanned: invite(), deviceName: "Phone")
        try await until(3) { client.pairingStatus?.contains("Nothing was changed") == true }
        XCTAssertEqual(client.pairingStatus?.contains("Remote Control is on"), true)
        XCTAssertNil(client.server(for: macID), "an inactive host cannot link an existing pairing")
        XCTAssertEqual(host.mailboxCount, 0)

        host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        client.linkTimeout = 4
        client.pair(scanned: invite(), deviceName: "Phone")
        try await until { client.server(for: self.macID) != nil }
        XCTAssertEqual(client.server(for: macID), address)
        XCTAssertEqual(client.pairingStatus?.contains("existing pairing was kept"), true)
        XCTAssertEqual((defaults.dictionary(forKey: RemoteAccessClient.serversKey) as? [String: String])?[macID], address.text)
    }

    func testExistingPairWithWrongKeyOrCancelledLinkSavesNothing() async throws {
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        // Phone holds a DIFFERENT key for this Mac ID (re-paired elsewhere / impostor QR).
        let (wrong, _, defaults) = try makePhone(key: SymmetricKey(data: Data(repeating: 99, count: 32)), relay: false)
        wrong.linkTimeout = 1.5
        wrong.pair(scanned: invite(), deviceName: "Phone")
        try await until(4) { wrong.pairingStatus?.contains("Nothing was changed") == true }
        XCTAssertNil(wrong.server(for: macID)); XCTAssertNil(defaults.dictionary(forKey: RemoteAccessClient.serversKey))

        let (cancelled, _, d2) = try makePhone(relay: false)
        cancelled.pair(scanned: invite(), deviceName: "Phone")
        cancelled.cancelPairing()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(cancelled.server(for: macID), "a cancelled link never commits")
        XCTAssertNil(d2.dictionary(forKey: RemoteAccessClient.serversKey))
    }

    // MARK: LAN/remote listener ownership and strict attempt binding

    func testLANRecoveryDuringRemoteNeverStealsTheListenerAndLANIsRestoredOnce() async throws {
        var restored = 0
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone(restored: { restored += 1 })
        let trusted = try XCTUnwrap(lastTrusted)
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        // While connecting AND while live: foreground / wake / path change recovery.
        trusted.recoverAfterEnvironmentChange()
        try await until { self.connected(client) }
        trusted.recoverAfterEnvironmentChange(); trusted.recoverAfterEnvironmentChange()
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertGreaterThanOrEqual(trusted.recoveriesDeferredToRemote, 3)
        XCTAssertTrue(connected(client)); XCTAssertTrue(receiver.remoteSession)
        let state = receiver.pairedListenerState()
        XCTAssertTrue(state.remote); XCTAssertEqual(state.session, client.attemptNonce, "remote listener untouched")
        receiver.sendTrackpad(.move(1, 0))
        try await until { (self.streams.last?.trackpadDX ?? 0) >= 1 }
        XCTAssertGreaterThanOrEqual(streams.last?.trackpadDX ?? 0, 1, "live session still carries input after recovery calls")
        client.cancel()
        try await until { !receiver.pairedListenerState().remote && receiver.pairedListenerState().exists }
        XCTAssertEqual(restored, 1, "LAN restored exactly once")
        XCTAssertFalse(receiver.pairedListenerState().remote, "back on the LAN listener")
        trusted.recoverAfterEnvironmentChange()
        XCTAssertEqual(restored, 1)
    }

    func testRetryWhileOldSessionAdoptedNeverCountsTheOldSession() async throws {
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        let old = try XCTUnwrap(receiver.remoteSessionID)
        client.connect(macID: macID, name: "Studio", receiver: receiver)   // retry without cancel
        let new = try XCTUnwrap(client.attemptNonce)
        XCTAssertNotEqual(old, new)
        var sawFalseConnected = false
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            if connected(client) {
                if receiver.remoteSessionID != new { sawFalseConnected = true }
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(sawFalseConnected, "the old adopted session never marks the new attempt connected")
        XCTAssertTrue(connected(client)); XCTAssertEqual(receiver.remoteSessionID, new)
    }

    func testDifferentMacReplacesAttemptStrictly() async throws {
        let otherMac = "mac-2", otherKey = SymmetricKey(data: Data(repeating: 31, count: 32))
        let host = makeHost(); host.setEnabled(true)
        let host2 = RemoteHostCoordinator(.init(ownID: otherMac, server: { [unowned self] in self.address },
            peers: { [.init(id: self.phoneID, name: "Phone")] }, key: { [phoneID] in $0 == phoneID ? otherKey : nil },
            allowed: { _ in true }, availability: { nil },
            startStream: { [unowned self] request, events in
                let stream = FakeStream(request, events, params: RemoteAccess.transportParameters(pairingKey: otherKey,
                    identity: TrustedConnections.identity(otherMac, request.peer.id), session: request.nonce, mode: request.mode), frame: self.frame)
                self.streams.append(stream); stream.dial(); return .init(stop: { stream.stop() })
            }, directWindow: 0.4, establishTimeout: 15, mailboxRetry: 0.4))
        cleanups.append { host2.shutdown(reason: "end") }
        host2.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" && host2.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone(macs: [macID: pairKey, otherMac: otherKey])
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        client.connect(macID: otherMac, name: "Office", receiver: receiver)
        let nonce = try XCTUnwrap(client.attemptNonce)
        try await until { self.connected(client) && receiver.remoteSessionID == nonce }
        XCTAssertTrue(connected(client)); XCTAssertEqual(receiver.remoteSessionID, nonce)
        XCTAssertEqual(receiver.pairedListenerState().session, nonce)
        XCTAssertEqual(streams.first?.hellos, 1, "first Mac's stream was retired, not re-admitted")
    }

    func testUSBOrLocalTakeoverEndsRemoteWithoutDisturbingTheLocalSession() async throws {
        var restored = 0
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone(restored: { restored += 1 })
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        // A USB-equivalent plain session (loopback via usbmux) is adopted by the receiver.
        let plainPort = ReceiverRobustnessTests.freePort()
        receiver.start(port: plainPort)
        try await until { receiver.discoveryDiagnostic.contains("registered") }
        let usb = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: plainPort)!, using: .tcp)
        usb.stateUpdateHandler = { state in
            if case .ready = state {
                let hello = try! JSONSerialization.data(withJSONObject: ["type": WireMessage.welcome, "pv": WireProtocol.version])
                var n = UInt32(hello.count).bigEndian; var p = Data(bytes: &n, count: 4); p.append(hello)
                usb.send(content: p, completion: .contentProcessed { _ in })
            }
        }
        usb.start(queue: .main); cleanups.append { usb.cancel() }
        try await until { client.phase == .idle }
        XCTAssertEqual(client.phase, .idle, "remote attempt stepped aside")
        XCTAssertEqual(restored, 0, "the local session was not disconnected by a LAN restore")
        XCTAssertFalse(receiver.remoteSession)
    }

    // MARK: Actual exit paths and platform consent

    func testUserDisconnectRetiresRemoteFirstAndRestoresLANOnce() async throws {
        var restored = 0
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone(restored: { restored += 1 })
        let trusted = try XCTUnwrap(lastTrusted)
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        var done = false
        client.userDisconnect { done = true }          // what the Settings Disconnect button calls
        XCTAssertTrue(done); XCTAssertEqual(client.phase, .idle); XCTAssertFalse(client.ownsSession)
        XCTAssertFalse(trusted.remoteOwnsListener(), "ownership released immediately")
        try await Task.sleep(nanoseconds: 2_500_000_000)   // longer than reconnectTimeout
        XCTAssertEqual(client.phase, .idle, "no reconnecting/re-arm after a user disconnect")
        XCTAssertEqual(restored, 1, "LAN restored exactly once")
        XCTAssertFalse(receiver.pairedListenerState().remote)
        XCTAssertFalse(receiver.remoteSession)

        // Lock path: ends the attempt but leaves the listener to the sleep/wake path.
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        client.endForSleep()
        XCTAssertEqual(client.phase, .idle); XCTAssertEqual(restored, 1, "sleep does not restore LAN itself")
    }

    func testMacSideEndsSessionOnLockOrConsentLossAndTellsThePhone() async throws {
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        // The Mac locks mid-session (also covers logout / revoked capture or control permission).
        availability = "The Mac is locked. Unlock it at the Mac, then try again."
        try await until(6) { self.failure(client) != nil }
        XCTAssertEqual(failure(client), availability, "phone learns the real reason at once")
        XCTAssertNil(host.active); XCTAssertEqual(host.liveResourceCount, 0)
        XCTAssertTrue(streams.last?.stopped == true, "stream (capture/input/curtain/keep-awake owner) stopped")

        // Capture ended on the Mac (Stop Sharing / capture error): stream reports ended.
        availability = nil
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        streams.last?.events.ended("Screen sharing was stopped on the Mac.")
        try await until(6) { self.failure(client) != nil }
        XCTAssertEqual(failure(client), "Screen sharing was stopped on the Mac.")
        XCTAssertNil(host.active)
    }

    func testChangingTheRelayRetiresOldMailboxesAndUsesTheNewService() async throws {
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let oldRelay = relay, oldAddress = address!, oldProcess = rustProcess
        try await startRelay(port: 0)                         // the new service (address changes)
        XCTAssertNotEqual(oldAddress, address)
        host.shutdown(reason: "Relay service changed."); host.setEnabled(true)   // what RemoteAccessHost.setServer does
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        try await Task.sleep(nanoseconds: 200_000_000)
        if let oldRelay { XCTAssertEqual(oldRelay.snapshot().open, 0, "no socket left on the old relay") }
        let (client, receiver, _) = try makePhone()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until { self.connected(client) }
        XCTAssertTrue(connected(client))
        oldRelay?.stop(); oldProcess?.terminate()
    }

    func testExhaustedRelayStopsWithCapacityGuidanceInsteadOfRetrying() async throws {
        stopRelay(); try await startRelay(port: 0, busy: true)
        noDirect = true
        let host = makeHost(); host.setEnabled(true)
        try await until { host.mailboxStates[phoneID] == "Reachable" }
        let (client, receiver, _) = try makePhone()
        let started = Date()
        client.connect(macID: macID, name: "Studio", receiver: receiver)
        try await until(10) { self.failure(client) != nil }
        XCTAssertEqual(failure(client), RemoteSplice.busyGuidance, "capacity refusal is explicit, not a generic timeout")
        XCTAssertLessThan(Date().timeIntervalSince(started), 9, "no 45 s re-arm loop")
        XCTAssertNil(host.active, "the Mac stops redialing into a full service")
        XCTAssertEqual(host.liveResourceCount, 0)
    }

    // MARK: QR first pairing through the REAL wrappers (Mac session + phone client)

    private struct QRMac {
        let session: RemoteQRPairingSession; let invite: RemoteInvitation
        let coordinator: PairingApprovalCoordinator; let saved: () -> SymmetricKey?; let completed: () -> String?
    }
    private func qrMac(legTimeout: TimeInterval = 2) throws -> QRMac {
        var saved: SymmetricKey?, completed: String?
        let coordinator = PairingApprovalCoordinator(ownID: macID, alreadyTrusted: { _ in false }, save: { k, _ in saved = k })
        let prepared = try PairingExchange.PreparedOpening(ownID: macID, name: "Studio", initiator: false)
        let invite = RemoteInvitation(macID: macID, macName: "Studio", server: address, invitation: RemoteSignal.freshNonce(),
                                      commitment: prepared.commitment, expires: Date().timeIntervalSince1970 + 300)
        let session = RemoteQRPairingSession(.init(server: address, tag: invite.relayTag, role: .mac(prepared), ownID: macID,
                                                   name: "Studio", coordinator: coordinator, legTimeout: legTimeout,
                                                   canRearm: { true }))
        session.onComplete = { completed = $0 }
        cleanups.append { session.cancel() }
        return QRMac(session: session, invite: invite, coordinator: coordinator, saved: { saved }, completed: { completed })
    }
    /// Phone-side approval coordinator with an in-memory save (never the Keychain).
    private func qrPhone() -> (PairingApprovalCoordinator, () -> SymmetricKey?) {
        var saved: SymmetricKey?
        let coordinator = PairingApprovalCoordinator(ownID: phoneID, alreadyTrusted: { _ in false }, save: { k, _ in saved = k })
        return (coordinator, { saved })
    }

    func testMacQRWaitsBeyondFiveSecondsAndLegExpiryThenPairsWithBothApprovals() async throws {
        let mac = try qrMac(legTimeout: 2)
        mac.session.start()
        try await Task.sleep(nanoseconds: 6_500_000_000)       // > 5 s commit deadline, > 2 leg windows
        XCTAssertFalse(mac.session.exchangeStarted, "no strict exchange before a phone joins")
        XCTAssertGreaterThanOrEqual(mac.session.legsArmed, 3, "unjoined legs re-armed for the unexpired QR")
        let (phoneCoordinator, phoneSaved) = qrPhone()
        let injected = RemoteAccessClient(.init(ownID: { self.phoneID }, key: { _ in nil },
                                                trusted: { TrustedConnections(ownID: "qr-phone2") }, restoreLocal: { _, _ in },
                                                pairingCoordinator: { phoneCoordinator }, pairLegTimeout: 4,
                                                defaults: UserDefaults(suiteName: "QR2-\(UUID().uuidString)")!))
        cleanups.append { injected.cancelPairing() }
        injected.pair(scanned: mac.invite.url.absoluteString, deviceName: "Phone")
        try await until(8) { mac.coordinator.prompt != nil && phoneCoordinator.prompt != nil }
        XCTAssertNotNil(mac.coordinator.prompt); XCTAssertEqual(mac.coordinator.prompt?.code, phoneCoordinator.prompt?.code)
        XCTAssertNil(mac.saved(), "nothing saved before both approvals")
        mac.coordinator.approve(); phoneCoordinator.approve()
        try await until { mac.saved() != nil && phoneSaved() != nil && mac.completed() != nil }
        let a = try XCTUnwrap(mac.saved()), b = try XCTUnwrap(phoneSaved())
        XCTAssertTrue(TrustedConnections.sameKey(a, b))
        XCTAssertEqual(mac.completed(), phoneID)
        XCTAssertEqual(injected.server(for: macID), address, "relay remembered for this Mac only after pairing")
    }

    func testCancelledInviteIsDeadNewInviteWorksAndPhoneCancelRetry() async throws {
        let old = try qrMac(); old.session.start()
        try await Task.sleep(nanoseconds: 300_000_000)
        old.session.cancel()
        let fresh = try qrMac(); fresh.session.start()
        var phoneCoordinator = PairingApprovalCoordinator(ownID: phoneID, alreadyTrusted: { _ in false }, save: { _, _ in })
        let client = RemoteAccessClient(.init(ownID: { self.phoneID }, key: { _ in nil }, trusted: { TrustedConnections(ownID: "qr-phone3") },
                                              restoreLocal: { _, _ in }, pairingCoordinator: { phoneCoordinator }, pairLegTimeout: 1.5,
                                              defaults: UserDefaults(suiteName: "QR3-\(UUID().uuidString)")!))
        cleanups.append { client.cancelPairing() }
        client.pair(scanned: old.invite.url.absoluteString, deviceName: "Phone")
        // A cancelled QR can never pair. Depending on whether the relay had noticed the
        // closed Mac leg, the phone reports "couldn't reach" or "interrupted": both fail.
        let failed = { (t: String?) in t?.contains("Couldn’t reach") == true || t?.contains("interrupted") == true }
        try await until(5) { failed(client.pairingStatus) }
        XCTAssertTrue(failed(client.pairingStatus), "status=\(client.pairingStatus ?? "nil")")
        XCTAssertNil(phoneCoordinator.prompt, "no code prompt for a cancelled invitation")
        XCTAssertNil(old.coordinator.prompt)
        // Phone cancel then immediate retry on the valid invite: only the retry acts.
        client.pair(scanned: fresh.invite.url.absoluteString, deviceName: "Phone")
        client.cancelPairing()
        phoneCoordinator = PairingApprovalCoordinator(ownID: phoneID, alreadyTrusted: { _ in false }, save: { _, _ in })
        client.pair(scanned: fresh.invite.url.absoluteString, deviceName: "Phone")
        try await until(8) { fresh.coordinator.prompt != nil && phoneCoordinator.prompt != nil }
        XCTAssertEqual(fresh.coordinator.prompt?.code, phoneCoordinator.prompt?.code)
        XCTAssertNil(old.coordinator.prompt)
    }
}
