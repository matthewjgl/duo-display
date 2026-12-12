import XCTest
import Network
import CryptoKit
import AVFoundation
import Combine

/// Remote Control: key separation, sealed signalling, QR invitations, source
/// switching order/gate, scoped preferences, the reference relay, and REAL
/// end-to-end sessions (StreamReceiver + relay + TLS) on loopback. Loopback
/// evidence only: no internet path, NAT, cellular or physical device involved.
final class RemoteAccessTests: XCTestCase {
    private let pairKey = SymmetricKey(data: Data(repeating: 7, count: 32))
    static let session = Data(repeating: 5, count: 16)

    // MARK: Keys and transport

    func testPurposeKeysAreSeparatedAndRoutesArePseudonymous() {
        let a = RemoteAccess.Keys(pairingKey: pairKey)
        let b = RemoteAccess.Keys(pairingKey: SymmetricKey(data: Data(repeating: 8, count: 32)))
        let raw = { (k: SymmetricKey) in k.withUnsafeBytes { Data($0) } }
        XCTAssertEqual(Set([raw(a.transport), raw(a.signal), raw(a.route), raw(pairKey)]).count, 4)
        XCTAssertNotEqual(a.macRoute, a.phoneRoute)
        XCTAssertNotEqual(a.macRoute, b.macRoute)
        XCTAssertEqual(a.macRoute, RemoteAccess.Keys(pairingKey: pairKey).macRoute, "stable per pair")
        XCTAssertTrue(RemoteWire.validToken(a.macRoute)); XCTAssertEqual(a.macRoute.count, 32)
        XCTAssertNotEqual(a.relayTag(nonce: Data(repeating: 1, count: 16)), a.relayTag(nonce: Data(repeating: 2, count: 16)))
    }

    func testSessionModesUseDifferentTLSKeysForTheSamePairAndAttempt() {
        let desktop = RemoteAccess.sessionKey(pairingKey: pairKey, session: Self.session)
        let secondDisplay = RemoteAccess.sessionKey(pairingKey: pairKey, session: Self.session, mode: .secondDisplay)
        let trackpad = RemoteAccess.sessionKey(pairingKey: pairKey, session: Self.session, mode: .trackpad)
        XCTAssertFalse(TrustedConnections.sameKey(desktop, secondDisplay))
        XCTAssertFalse(TrustedConnections.sameKey(desktop, trackpad))
        XCTAssertFalse(TrustedConnections.sameKey(secondDisplay, trackpad))
        let original = HKDF<SHA256>.deriveKey(inputKeyMaterial: RemoteAccess.Keys(pairingKey: pairKey).transport,
            salt: Self.session, info: Data("SideExtend remote session v1".utf8), outputByteCount: 32)
        XCTAssertTrue(TrustedConnections.sameKey(desktop, original))
    }

    func testSessionTransportReachesPeerToPeerWiFiWithoutDroppingTLS() {
        for mode in [RemoteAccess.Mode.desktop, .trackpad] {
            let p = RemoteAccess.transportParameters(pairingKey: pairKey, identity: "phone:mac", session: Self.session, mode: mode)
            XCTAssertTrue(p.includePeerToPeer, "\(mode) must reach the peer over AWDL when the AP isolates clients")
            XCTAssertTrue(p.defaultProtocolStack.applicationProtocols.contains { $0 is NWProtocolTLS.Options }, "\(mode) stays TLS-PSK")
        }
    }

    @MainActor
    func testAdvertisedPeerToPeerStreamAcceptsThePairedSession() async throws {
        let identity = "peer-to-peer-test"
        let nonce = RemoteSignal.freshNonce()
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone",
                                      fallbackServiceName: "Peer-to-peer test")
        defer { receiver.stop() }
        let listening = expectation(description: "secure listener ready")
        var port: NWEndpoint.Port?
        try receiver.startPairedStream(key: pairKey, identity: identity, onReady: { value in
            port = value
            listening.fulfill()
        }, remote: true, remoteSession: nonce, advertisePeerToPeer: true)
        await fulfillment(of: [listening], timeout: 5)
        let address = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(port))
        XCTAssertEqual(RemoteAccess.localStreamEndpoint(peer: address, session: nonce, advertised: true,
                                                        interfaceName: "en0"), address)
        XCTAssertEqual(RemoteAccess.localStreamEndpoint(peer: address, session: nonce, advertised: false,
                                                        interfaceName: "awdl0"), address)

        let endpoint = RemoteAccess.localStreamEndpoint(peer: address, session: nonce, advertised: true, interfaceName: "awdl0")
        guard case .service = endpoint else { return XCTFail("peer-to-peer control must select the advertised stream") }
        let mac = NWConnection(to: endpoint, using: RemoteAccess.transportParameters(
            pairingKey: pairKey, identity: identity, session: nonce))
        defer { mac.cancel() }
        let connected = expectation(description: "established the session TLS over Bonjour")
        mac.stateUpdateHandler = { state in if case .ready = state { connected.fulfill() } }
        mac.start(queue: .main)
        await fulfillment(of: [connected], timeout: 10)
        let tls = try XCTUnwrap(mac.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)
        XCTAssertEqual(sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata).rawValue,
                       RemoteAccess.cipherSuite)
    }

    func testPublicRelayRequiresValidatedOuterTLSAndOnlyLoopbackIsPlain() {
        func usesTLS(_ p: NWParameters) -> Bool {
            p.defaultProtocolStack.applicationProtocols.contains { $0 is NWProtocolTLS.Options }
        }
        XCTAssertTrue(usesTLS(RemoteAccess.Server("relay.sideextend.com:443")!.outerParameters()))
        XCTAssertTrue(usesTLS(RemoteAccess.Server("203.0.113.9:443")!.outerParameters()), "an IP literal is not loopback")
        XCTAssertTrue(usesTLS(RemoteAccess.Server("[2001:db8::1]:443")!.outerParameters()))
        XCTAssertFalse(usesTLS(RemoteAccess.Server("127.0.0.1:47800")!.outerParameters()))
        XCTAssertFalse(usesTLS(RemoteAccess.Server("[::1]:47800")!.outerParameters()))
        XCTAssertTrue(RemoteAccess.Server("localhost:1")!.isLoopback)
        XCTAssertFalse(RemoteAccess.Server("localhost.evil.example:443")!.isLoopback)
    }

    func testServerAddressParsing() {
        XCTAssertEqual(RemoteAccess.Server("relay.example.com:443")?.port, 443)
        XCTAssertEqual(RemoteAccess.Server("[2001:db8::1]:8443")?.host, "2001:db8::1")
        XCTAssertEqual(RemoteAccess.Server("[2001:db8::1]:8443")?.text, "[2001:db8::1]:8443")
        XCTAssertNil(RemoteAccess.Server("relay.example.com"))
        XCTAssertNil(RemoteAccess.Server("bad host:1"))
        XCTAssertNil(RemoteAccess.Server(":1"))
        XCTAssertNil(RemoteAccess.Server("a:0"))
    }

    func testWebSocketRelayRequiresTLSOffLoopbackAndRejectsAmbiguousURLs() throws {
        let secure = try XCTUnwrap(RemoteAccess.Server("wss://relay.example.com/v1/relay"))
        XCTAssertEqual(secure.port, 443)
        let protocols = secure.outerParameters().defaultProtocolStack.applicationProtocols
        XCTAssertTrue(protocols.first is NWProtocolWebSocket.Options)
        XCTAssertTrue(protocols.contains { $0 is NWProtocolTLS.Options })
        let local = try XCTUnwrap(RemoteAccess.Server("ws://127.0.0.1:8080/v1/relay"))
        XCTAssertTrue(local.isLoopback)
        XCTAssertFalse(local.outerParameters().defaultProtocolStack.applicationProtocols.contains { $0 is NWProtocolTLS.Options })
        for address in ["ws://relay.example.com/v1/relay", "ws://localhost.example.com/v1/relay",
                        "wss://user@relay.example.com/v1/relay", "wss://relay.example.com/v1/relay#fragment",
                        "wss://relay.example.com/v1/relay?token=x", "wss://relay.example.com/other",
                        "wss://relay.example.com:65536/v1/relay"] {
            XCTAssertNil(RemoteAccess.Server(address), address)
        }
    }

    // MARK: Sealed signals

    private func connect(_ now: TimeInterval, nonce: Data = RemoteSignal.freshNonce()) -> RemoteSignal {
        RemoteSignal(kind: .connect, from: "phone-1", to: "mac-1", nonce: nonce, timestamp: now, candidates: ["10.0.0.2:5000"])
    }

    func testSignalRoundTripAndRejections() throws {
        let keys = RemoteAccess.Keys(pairingKey: pairKey)
        let now = 1_800_000_000.0
        var guardState = RemoteReplayGuard()
        let sealed = try connect(now).seal(keys: keys, route: keys.macRoute)
        XCTAssertFalse(sealed.contains("phone-1"), "identities are not visible to the service")
        let opened = try RemoteSignal.open(sealed, keys: keys, route: keys.macRoute, expectFrom: "phone-1", expectTo: "mac-1", replay: &guardState, now: now + 5)
        XCTAssertEqual(opened.kind, .connect); XCTAssertEqual(opened.candidates, ["10.0.0.2:5000"])
        XCTAssertFalse(opened.requiresTailscale)
        XCTAssertThrowsError(try RemoteSignal.open(sealed, keys: keys, route: keys.macRoute, expectFrom: "phone-1", expectTo: "mac-1", replay: &guardState, now: now + 6)) {
            XCTAssertEqual($0 as? RemoteSignal.Failure, .replayed)
        }
        var fresh = RemoteReplayGuard()
        let other = RemoteAccess.Keys(pairingKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
        XCTAssertThrowsError(try RemoteSignal.open(sealed, keys: other, route: keys.macRoute, expectFrom: "phone-1", expectTo: "mac-1", replay: &fresh, now: now)) {
            XCTAssertEqual($0 as? RemoteSignal.Failure, .wrongKeyOrRoute)
        }
        XCTAssertThrowsError(try RemoteSignal.open(sealed, keys: keys, route: keys.phoneRoute, expectFrom: "phone-1", expectTo: "mac-1", replay: &fresh, now: now)) {
            XCTAssertEqual($0 as? RemoteSignal.Failure, .wrongKeyOrRoute, "a box sealed for one mailbox can't be replayed into another")
        }
        let late = try connect(now - 120).seal(keys: keys, route: keys.macRoute)
        XCTAssertThrowsError(try RemoteSignal.open(late, keys: keys, route: keys.macRoute, expectFrom: "phone-1", expectTo: "mac-1", replay: &fresh, now: now)) {
            XCTAssertEqual($0 as? RemoteSignal.Failure, .expired)
        }
        let forged = try RemoteSignal(kind: .connect, from: "phone-2", to: "mac-1", nonce: RemoteSignal.freshNonce(), timestamp: now).seal(keys: keys, route: keys.macRoute)
        XCTAssertThrowsError(try RemoteSignal.open(forged, keys: keys, route: keys.macRoute, expectFrom: "phone-1", expectTo: "mac-1", replay: &fresh, now: now)) {
            XCTAssertEqual($0 as? RemoteSignal.Failure, .wrongPeer)
        }
        var bytes = Data(base64Encoded: sealed)!; bytes[bytes.count - 1] ^= 1
        XCTAssertThrowsError(try RemoteSignal.open(bytes.base64EncodedString(), keys: keys, route: keys.macRoute, expectFrom: "phone-1", expectTo: "mac-1", replay: &fresh, now: now))
        XCTAssertThrowsError(try RemoteSignal.open(String(repeating: "A", count: 9000), keys: keys, route: keys.macRoute, expectFrom: "phone-1", expectTo: "mac-1", replay: &fresh, now: now))
    }

    func testTailscaleRequirementIsCarriedInTheSealedRequest() throws {
        let keys = RemoteAccess.Keys(pairingKey: pairKey)
        let now = 1_800_000_000.0
        var request = connect(now)
        request.requiresTailscale = true
        request.candidates = ["100.64.0.1:5000"]
        let sealed = try request.seal(keys: keys, route: keys.macRoute)
        var replay = RemoteReplayGuard()
        XCTAssertEqual(try RemoteSignal.open(sealed, keys: keys, route: keys.macRoute, expectFrom: "phone-1",
                                              expectTo: "mac-1", replay: &replay, now: now), request)
    }

    func testTailnetListenerCandidatesRequireNumericVPNAddresses() {
        XCTAssertNil(RemoteAccessClient.tailnetListenerHost(from: ["127.0.0.1:9", "100.128.0.1:9", "192.168.1.9:9",
                                                                   "wss://100.64.0.1/v1/relay", "[fd7a:115c:a1e0:fake::1]:9"]))
        XCTAssertEqual(RemoteAccessClient.tailnetListenerHost(from: ["[FD7A:115C:A1E0::1]:9"]), "FD7A:115C:A1E0::1")
        XCTAssertEqual(RemoteAccessClient.tailnetListenerHost(from: ["[fd7a:115c:a1e0::1]:9", "100.127.255.255:9"]), "100.127.255.255")
    }

    // MARK: QR invitation

    func testInvitationRoundTripExpiryAndMalformed() throws {
        let now = 1_800_000_000.0
        let invite = RemoteInvitation(macID: "mac-1", macName: "Studio Mac", server: RemoteAccess.Server("relay.example.com:443")!,
                                      invitation: Data(repeating: 3, count: 16), commitment: Data(repeating: 4, count: 32), expires: now + 300)
        let parsed = try RemoteInvitation.parse(invite.url.absoluteString, now: now)
        XCTAssertEqual(parsed, invite)
        XCTAssertNotEqual(invite.mailbox, invite.relayTag)
        XCTAssertThrowsError(try RemoteInvitation.parse(invite.url.absoluteString, now: now + 301)) { XCTAssertEqual($0 as? RemoteInvitation.Failure, .expired) }
        let tooLong = RemoteInvitation(macID: "m", macName: "n", server: invite.server, invitation: invite.invitation,
                                       commitment: invite.commitment, expires: now + 3600)
        XCTAssertThrowsError(try RemoteInvitation.parse(tooLong.url.absoluteString, now: now), "an invitation may not outlive 5 minutes")
        XCTAssertThrowsError(try RemoteInvitation.parse("https://example.com/pair", now: now))
        XCTAssertThrowsError(try RemoteInvitation.parse(invite.url.absoluteString.replacingOccurrences(of: "v=1", with: "v=3"), now: now)) {
            XCTAssertEqual($0 as? RemoteInvitation.Failure, .unsupported)
        }
        XCTAssertThrowsError(try RemoteInvitation.parse(invite.url.absoluteString.replacingOccurrences(of: "v=1", with: "v=2"), now: now)) {
            XCTAssertEqual($0 as? RemoteInvitation.Failure, .malformed)
        }
        let relay = try XCTUnwrap(RemoteAccess.Server("wss://relay.example.com/v1/relay"))
        let ws = RemoteInvitation(macID: invite.macID, macName: invite.macName, server: relay,
                                  invitation: invite.invitation, commitment: invite.commitment, expires: invite.expires)
        XCTAssertEqual(try RemoteInvitation.parse(ws.url.absoluteString, now: now).server, relay)
        XCTAssertThrowsError(try RemoteInvitation.parse(ws.url.absoluteString.replacingOccurrences(of: "v=2", with: "v=1"), now: now))
    }

    // MARK: Source switching order (review item 1) and gate (item 2)

    func testSequencerSerializesCoalescesAndIgnoresStaleCompletions() {
        var s = ViewSourceSequencer<DisplayViewID>(confirmed: 1)
        XCTAssertNil(s.request(1), "already showing")
        XCTAssertEqual(s.request(2), 2)
        XCTAssertNil(s.request(3)); XCTAssertNil(s.request(4)); XCTAssertEqual(s.pending, 4, "newest request wins")
        XCTAssertNil(s.finish(3, success: true), "completion for a target that was never in flight")
        XCTAssertEqual(s.confirmed, 1)
        XCTAssertEqual(s.finish(2, success: true), 4)
        XCTAssertEqual(s.confirmed, 2); XCTAssertEqual(s.inFlight, 4)
        XCTAssertNil(s.finish(2, success: true), "old task completing after a newer selection changes nothing")
        XCTAssertNil(s.finish(4, success: true)); XCTAssertEqual(s.confirmed, 4); XCTAssertNil(s.inFlight)
        XCTAssertEqual(s.request(5), 5, "idle: starts immediately")
        XCTAssertEqual(s.inFlight, 5)
    }

    func testSequencerRevertsOnceOnFailureAndHonoursPendingAfterFailure() {
        var s = ViewSourceSequencer<DisplayViewID>(confirmed: 1)
        XCTAssertEqual(s.request(2), 2)
        XCTAssertEqual(s.finish(2, success: false), 1, "re-apply the verified source")
        XCTAssertTrue(s.reverting)
        XCTAssertNil(s.finish(1, success: false), "a failing revert does not loop")
        XCTAssertEqual(s.confirmed, 1); XCTAssertNil(s.inFlight)
        XCTAssertEqual(s.request(3), 3); XCTAssertNil(s.request(2))
        XCTAssertEqual(s.finish(3, success: false), 2, "a pending user choice takes precedence over revert")
        XCTAssertEqual(s.finish(2, success: true), nil); XCTAssertEqual(s.confirmed, 2)
        s.reset(confirmed: 9)
        XCTAssertEqual(s, ViewSourceSequencer<DisplayViewID>(confirmed: 9), "capture restart discards in-flight work")
        XCTAssertNil(s.request(9)); XCTAssertEqual(s.request(9, force: true), 9, "forced refit of the same display")
    }

    func testGateNeverAcceptsMissingOrMismatchedMetadata() {
        var gate = SourceConfirmationGate()
        XCTAssertEqual(gate.evaluate(screenRect: nil), .pass, "no change in progress")
        let target = CGRect(x: -2560, y: -111, width: 2560, height: 1440)
        gate.arm(target)
        XCTAssertEqual(gate.evaluate(screenRect: nil), .drop, "missing metadata is never accepted")
        XCTAssertEqual(gate.evaluate(screenRect: CGRect(x: 0, y: 0, width: 2056, height: 1329)), .drop, "old source")
        XCTAssertEqual(gate.evaluate(screenRect: target.offsetBy(dx: 0.5, dy: 0)), .drop)
        XCTAssertTrue(gate.armed, "no amount of dropped frames confirms by itself")
        XCTAssertEqual(gate.evaluate(screenRect: target), .confirm)
        XCTAssertEqual(gate.evaluate(screenRect: nil), .pass)
        gate.arm(target); gate.disarm()
        XCTAssertEqual(gate.evaluate(screenRect: nil), .pass, "a failed/timeout change disarms (and the sequencer reverts)")
    }

    func testDisplayPreferencesAreScopedPerMacAndMode() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RemoteScope-\(UUID().uuidString)"))
        DisplayViewPreference(follow: true, selection: "UUID-A").save(scope: "macA:phone|extend", defaults)
        XCTAssertEqual(DisplayViewPreference.load(scope: "macA:phone|extend", defaults), DisplayViewPreference(follow: true, selection: "UUID-A"))
        XCTAssertEqual(DisplayViewPreference.load(scope: "macB:phone|extend", defaults), DisplayViewPreference(follow: false, selection: nil))
        XCTAssertEqual(DisplayViewPreference.load(scope: "macA:phone|remote", defaults), DisplayViewPreference(follow: false, selection: nil))
        XCTAssertFalse(DisplayViewPreference.scopedKey(DisplayViewPreference.followKey, scope: "macA:phone|extend").contains("macA"))
    }

    // MARK: Reference relay

    private func startRelay(_ limits: RemoteRelayServer.Limits = .init()) async throws -> (RemoteRelayServer, RemoteAccess.Server) {
        let server = try RemoteRelayServer(limits: limits)
        let port: UInt16 = try await withCheckedThrowingContinuation { c in
            var done = false
            server.start { p in if !done { done = true; c.resume(returning: p) } }
        }
        return (server, RemoteAccess.Server(host: "127.0.0.1", port: port)!)
    }

    @MainActor
    func testRelayDeliversSealedMailAndSplicesOpaqueBytes() async throws {
        let (server, address) = try await startRelay()
        defer { server.stop() }
        let keys = RemoteAccess.Keys(pairingKey: pairKey)
        let mac = RemoteMailbox(server: address, route: keys.macRoute)
        let got = expectation(description: "mail")
        var payload: String?
        mac.onMessage = { payload = $0; got.fulfill() }
        mac.start()
        try await Task.sleep(nanoseconds: 200_000_000)
        let phone = RemoteMailbox(server: address, route: keys.phoneRoute)
        phone.start()
        try await Task.sleep(nanoseconds: 200_000_000)
        let sealed = try connect(Date().timeIntervalSince1970).seal(keys: keys, route: keys.macRoute)
        phone.send(to: keys.macRoute, sealed)
        await fulfillment(of: [got], timeout: 5)
        XCTAssertEqual(payload, sealed)
        mac.cancel(); phone.cancel()

        // Two outbound legs with one tag become one byte pipe.
        let echo = expectation(description: "spliced bytes")
        let local = try RemoteLoopbackPort(onConnection: { c in
            c.start(queue: .main)
            c.receive(minimumIncompleteLength: 5, maximumLength: 5) { d, _, _, _ in
                if d == Data("hello".utf8) { c.send(content: Data("world".utf8), completion: .contentProcessed { _ in }) }
            }
        }, onReady: { _ in })
        try await Task.sleep(nanoseconds: 200_000_000)
        let a = RemoteSplice.relay(server: address, tag: "aa11bb22cc33dd44", role: .mac,
                                   local: NWConnection(host: "127.0.0.1", port: local.listener.port!, using: .tcp))
        let b2 = NWConnection(to: address.endpoint, using: .tcp)
        b2.start(queue: .main)
        b2.send(content: Data("SXR1 aa11bb22cc33dd44 phone\nhello".utf8), completion: .contentProcessed { _ in })
        var received = Data()
        func read() {
            b2.receive(minimumIncompleteLength: 1, maximumLength: 64) { d, _, _, _ in
                if let d { received.append(d) }
                if received == Data("OK\nworld".utf8) { echo.fulfill() } else { read() }
            }
        }
        read()
        await fulfillment(of: [echo], timeout: 5)
        a.cancel(); b2.cancel(); local.cancel()
        XCTAssertEqual(server.snapshot().relaysJoined, 1)
        XCTAssertGreaterThan(server.snapshot().bytesSpliced, 0)
    }

    @MainActor
    func testRelayRejectsGarbageDuplicateRolesAndExpiresUnmatchedLegs() async throws {
        var limits = RemoteRelayServer.Limits(); limits.relayPairTimeout = 0.3
        let (server, address) = try await startRelay(limits)
        defer { server.stop() }
        for header in ["GET / HTTP/1.1\n", "SXR1 nothex! mac\n", "SXR1 aa11bb22cc33dd44 root\n", "SXS1 ../../etc\n"] {
            let c = NWConnection(to: address.endpoint, using: .tcp); c.start(queue: .main)
            c.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
        }
        let first = NWConnection(to: address.endpoint, using: .tcp); first.start(queue: .main)
        first.send(content: Data("SXR1 ffffeeeeddddcccc mac\n".utf8), completion: .contentProcessed { _ in })
        try await Task.sleep(nanoseconds: 100_000_000)
        let dup = NWConnection(to: address.endpoint, using: .tcp); dup.start(queue: .main)
        dup.send(content: Data("SXR1 ffffeeeeddddcccc mac\n".utf8), completion: .contentProcessed { _ in })
        try await Task.sleep(nanoseconds: 700_000_000)
        let stats = server.snapshot()
        XCTAssertGreaterThanOrEqual(stats.rejected, 4)
        XCTAssertEqual(stats.relaysJoined, 0)
        XCTAssertEqual(stats.relaysExpired, 1, "the replacing leg expires; the replaced one was closed")
        first.cancel(); dup.cancel()
    }

    // MARK: End-to-end remote session over the relay (real receiver, real TLS)

    /// Fake Mac: a TLS client dialing a loopback port whose accepted bytes are
    /// carried by the relay to the phone's REMOTE listener. Mirrors what
    /// RemoteAccessHost + MacSender(.remote) do; MacSender itself is not in the
    /// test bundle, so its session-mode refusal is covered by build + review.
    @MainActor
    private func remoteSession(clientParameters: (SymmetricKey, String) -> NWParameters,
                               welcomeSession: String? = RemoteAccess.sessionValue,
                               expectHello: Bool = true,
                               onHello: @escaping ([String: Any], NWConnection) -> Void = { _, _ in })
        async throws -> (receiver: StreamReceiver, mac: NWConnection, cleanup: () -> Void, helloSeen: XCTestExpectation) {
        let (relay, address) = try await startRelay()
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Remote QA")
        let identity = "mac-qa:phone-qa"
        let tag = RemoteAccess.Keys(pairingKey: pairKey).relayTag(nonce: Self.session)
        let ready = expectation(description: "remote listener")
        var listenerPort: NWEndpoint.Port?
        try receiver.startPairedStream(key: pairKey, identity: identity, onReady: { listenerPort = $0; ready.fulfill() }, remote: true, remoteSession: Self.session)
        await fulfillment(of: [ready], timeout: 5)
        let phoneSplice = RemoteSplice.relay(server: address, tag: tag, role: .phone,
                                             local: NWConnection(host: "127.0.0.1", port: try XCTUnwrap(listenerPort), using: .tcp))
        var macSplice: RemoteSplice?
        let port = expectation(description: "mac loopback")
        var loopbackPort: NWEndpoint.Port?
        let macLoopback = try RemoteLoopbackPort(onConnection: { local in
            Task { @MainActor in macSplice = RemoteSplice.relay(server: address, tag: tag, role: .mac, local: local) }
        }, onReady: { p in loopbackPort = p; port.fulfill() })
        await fulfillment(of: [port], timeout: 5)
        let mac = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(loopbackPort), using: clientParameters(pairKey, identity))
        let helloSeen = expectation(description: "remote hello")
        helloSeen.assertForOverFulfill = false
        helloSeen.isInverted = !expectHello
        var framing = InputControlFrames()
        func read() {
            mac.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
                Task { @MainActor in
                    if let data, let frames = try? framing.append(data) {
                        for payload in frames {
                            guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { continue }
                            if object["type"] as? String == "hello" {
                                helloSeen.fulfill()
                                var welcome: [String: Any] = ["type": WireMessage.welcome, "pv": WireProtocol.version, "trackpad": true,
                                                              "displayViews": false, "privacyScreen": true]
                                if let welcomeSession { welcome["session"] = welcomeSession }
                                let body = try! JSONSerialization.data(withJSONObject: welcome)
                                var n = UInt32(body.count).bigEndian; var packet = Data(bytes: &n, count: 4); packet.append(body)
                                mac.send(content: packet, completion: .contentProcessed { _ in })
                            }
                            onHello(object, mac)
                        }
                    }
                    if !done && error == nil { read() }
                }
            }
        }
        mac.stateUpdateHandler = { state in if case .ready = state { Task { @MainActor in read() } } }
        mac.start(queue: .main)
        let cleanup = { mac.cancel(); phoneSplice.cancel(); macSplice?.cancel(); macLoopback.cancel(); receiver.stop(); relay.stop() }
        return (receiver, mac, cleanup, helloSeen)
    }

    @MainActor
    func testRemoteSessionOverRelayCarriesForwardSecretTLSVideoAndInputAndIsNeverUSB() async throws {
        let frame = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/paired-frame.h264"))
        let trackpad = expectation(description: "trackpad input reached the Mac over the relay")
        var movedX = 0.0
        var sentVideo = false
        let session = try await remoteSession(clientParameters: { RemoteAccess.transportParameters(pairingKey: $0, identity: $1, session: Self.session) },
            onHello: { object, mac in
                if object["type"] as? String == "hello" {
                    XCTAssertEqual(object["session"] as? String, RemoteAccess.sessionValue, "remote listener announces the remote session")
                    if !sentVideo {
                        sentVideo = true
                        var n = UInt32(frame.count).bigEndian; var packet = Data(bytes: &n, count: 4); packet.append(frame)
                        mac.send(content: packet, completion: .contentProcessed { _ in })
                    }
                }
                if object["type"] as? String == "trackpad", object["action"] as? String == "move" {
                    movedX += object["dx"] as? Double ?? 0
                    if movedX >= 3 { trackpad.fulfill() }
                }
            })
        defer { session.cleanup() }
        await fulfillment(of: [session.helloSeen], timeout: 10)
        // Negotiated suite on the Mac side: ECDHE-PSK only.
        let metadata = session.mac.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        let suite = metadata.map { sec_protocol_metadata_get_negotiated_tls_ciphersuite($0.securityProtocolMetadata).rawValue }
        XCTAssertEqual(suite, RemoteAccess.cipherSuite)
        var decoded = false
        let videoSeen = session.receiver.$videoSize.sink { if $0.width == 640 && $0.height == 360 { decoded = true } }
        for _ in 0..<300 where !(session.receiver.macSupportsTrackpad && decoded && session.receiver.remoteSession) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        videoSeen.cancel()
        XCTAssertTrue(decoded, "real H.264 frame decoded after crossing the relay")
        XCTAssertTrue(session.receiver.remoteSession)
        XCTAssertTrue(session.receiver.macSupportsPrivacyScreen)
        XCTAssertNotEqual(session.receiver.link.phase.fullLabel, "USB Direct", "a loopback relay splice is never the USB cable")
        session.receiver.trackpadSpeedLevel = { 4 }
        session.receiver.sendTrackpad(.move(3, 0))
        await fulfillment(of: [trackpad], timeout: 5)
    }

    @MainActor
    func testRemoteListenerRejectsLANSuitePlaintextAndWrongKeyThroughTheRelay() async throws {
        let wrongKey = SymmetricKey(data: Data(repeating: 1, count: 32))
        typealias Make = (SymmetricKey, String) -> NWParameters
        let lan: Make = { key, identity in PairedTransport.parameters(key: key, identity: identity) }
        let plain: Make = { _, _ in NWParameters.tcp }
        let wrong: Make = { _, identity in RemoteAccess.transportParameters(pairingKey: wrongKey, identity: identity, session: Self.session) }
        let other: Make = { key, _ in RemoteAccess.transportParameters(pairingKey: key, identity: "someone:else", session: Self.session) }
        let staleAttempt: Make = { key, identity in RemoteAccess.transportParameters(pairingKey: key, identity: identity, session: Data(repeating: 9, count: 16)) }
        let cases: [(String, Make)] = [("old LAN suite 0x00A8 (downgrade)", lan),
                                       ("plaintext TCP over loopback (USB-exception shape)", plain),
                                       ("wrong pairing key", wrong), ("right key, other identity", other),
                                       ("right key and peer, previous/other attempt", staleAttempt)]
        for (name, parameters) in cases {
            let session = try await remoteSession(clientParameters: parameters, expectHello: false)
            await fulfillment(of: [session.helloSeen], timeout: 2)
            XCTAssertFalse(session.receiver.connected, name)
            XCTAssertFalse(session.receiver.remoteSession, name)
            session.cleanup()
        }
    }

    @MainActor
    func testPhoneClosesWhenMacDoesNotDeclareTheRemoteSession() async throws {
        let session = try await remoteSession(clientParameters: { RemoteAccess.transportParameters(pairingKey: $0, identity: $1, session: Self.session) },
                                              welcomeSession: nil)
        defer { session.cleanup() }
        await fulfillment(of: [session.helloSeen], timeout: 10)
        for _ in 0..<100 where session.receiver.connected { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(session.receiver.connected, "a Mac answering a remote transport as a local session is refused")
        XCTAssertFalse(session.receiver.macSupportsTrackpad)
    }

    // MARK: QR first pairing over the relay

    @MainActor
    private func qrPair(phoneExpects commitmentOverride: Data? = nil) async throws
        -> (macKey: SymmetricKey?, phoneKey: SymmetricKey?, macPrompt: String?, phonePrompt: String?, phoneFailed: Bool) {
        let (relay, address) = try await startRelay()
        defer { relay.stop() }
        var macSaved: SymmetricKey?, phoneSaved: SymmetricKey?
        let macCoordinator = PairingApprovalCoordinator(ownID: "mac-qr", alreadyTrusted: { _ in false }, save: { k, _ in macSaved = k })
        let phoneCoordinator = PairingApprovalCoordinator(ownID: "phone-qr", alreadyTrusted: { _ in false }, save: { k, _ in phoneSaved = k })
        let prepared = try PairingExchange.PreparedOpening(ownID: "mac-qr", name: "Studio Mac", initiator: false)
        let invite = RemoteInvitation(macID: "mac-qr", macName: "Studio Mac", server: address,
                                      invitation: Data(repeating: 6, count: 16), commitment: prepared.commitment,
                                      expires: Date().timeIntervalSince1970 + 300)
        let scanned = try RemoteInvitation.parse(invite.url.absoluteString)
        var splices: [RemoteSplice] = []
        func side(role: RemoteSplice.Role, make: @escaping (NWConnection) -> PairingExchange) async throws -> (PairingExchange, RemoteLoopbackPort) {
            var exchange: PairingExchange?
            let ready = expectation(description: "\(role) port")
            let port = try RemoteLoopbackPort(onConnection: { local in
                Task { @MainActor in splices.append(RemoteSplice.relay(server: address, tag: scanned.relayTag, role: role, local: local)) }
            }, onReady: { p in
                Task { @MainActor in exchange = make(NWConnection(host: "127.0.0.1", port: p, using: .tcp)); ready.fulfill() }
            })
            await fulfillment(of: [ready], timeout: 5)
            return (exchange!, port)
        }
        var phoneFailed = false
        let (macExchange, macPort) = try await side(role: .mac) {
            PairingExchange(connection: $0, coordinator: macCoordinator, ownID: "mac-qr", name: "Studio Mac", initiator: false, prepared: prepared)
        }
        let (phoneExchange, phonePort) = try await side(role: .phone) {
            PairingExchange(connection: $0, coordinator: phoneCoordinator, ownID: "phone-qr", name: "Phone", initiator: true,
                            expectedPeerCommitment: commitmentOverride ?? scanned.commitment)
        }
        phoneExchange.onFailure = { _ in phoneFailed = true }
        macExchange.start(timeout: 20); phoneExchange.start(timeout: 20)
        for _ in 0..<250 where !(macCoordinator.prompt != nil && phoneCoordinator.prompt != nil) && !phoneFailed {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let codes = (macCoordinator.prompt?.code, phoneCoordinator.prompt?.code)
        if codes.0 != nil && codes.1 != nil {
            macCoordinator.approve(); phoneCoordinator.approve()
            for _ in 0..<250 where macSaved == nil || phoneSaved == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        macExchange.cancel(); phoneExchange.cancel(); splices.forEach { $0.cancel() }; macPort.cancel(); phonePort.cancel()
        return (macSaved, phoneSaved, codes.0, codes.1, phoneFailed)
    }

    @MainActor
    func testQRPairingOverRelayBindsTheScannedMacKeyAndNeedsBothApprovals() async throws {
        let ok = try await qrPair()
        XCTAssertNotNil(ok.macPrompt); XCTAssertEqual(ok.macPrompt, ok.phonePrompt, "both devices show the same code")
        let mac = try XCTUnwrap(ok.macKey), phone = try XCTUnwrap(ok.phoneKey)
        XCTAssertTrue(TrustedConnections.sameKey(mac, phone), "both sides saved the same pair key only after approval")

        // A relay/MITM presenting any other committed key is refused before reveal.
        let attacked = try await qrPair(phoneExpects: Data(repeating: 0xAB, count: 32))
        XCTAssertTrue(attacked.phoneFailed)
        XCTAssertNil(attacked.phonePrompt); XCTAssertNil(attacked.phoneKey); XCTAssertNil(attacked.macKey)
    }

    // MARK: Splice callback ownership (Codex R3: no late registration, exactly-once delivery)

    @MainActor
    func testSpliceCallbacksAreFixedBeforeStartAndDeliveredOnceOnMain() async throws {
        var limits = RemoteRelayServer.Limits(); limits.refuseRelays = true
        let (busyRelay, busyAddress) = try await startRelay(limits)
        var ends: [(Bool, String)] = [], joins = 0
        let ended = expectation(description: "end once")
        var made: RemoteSplice?
        let local = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        made = RemoteSplice.relay(server: busyAddress, tag: "abcdefabcdefabcd", role: .phone, local: local,
                                  onJoined: { _ in joins += 1 },
                                  onEnd: { splice, reason in
                                      ends.append((Thread.isMainThread && splice === made, reason)); ended.fulfill()
                                  })
        await fulfillment(of: [ended], timeout: 5)
        try await Task.sleep(nanoseconds: 300_000_000)
        made?.cancel(); made?.cancel()                    // repeated cancel after end: no second delivery
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(ends.count, 1); XCTAssertEqual(ends.first?.0, true, "main thread + identity")
        XCTAssertEqual(ends.first?.1, RemoteSplice.busyReason, "fast BUSY is explicit")
        XCTAssertEqual(joins, 0)
        busyRelay.stop()

        // Successful join: join once, then end once on cancel.
        let (relay, address) = try await startRelay()
        defer { relay.stop() }
        let port = expectation(description: "port"); var echoPort: NWEndpoint.Port?
        let echo = try RemoteLoopbackPort(onConnection: { $0.start(queue: .main) }, onReady: { echoPort = $0; port.fulfill() })
        defer { echo.cancel() }
        await fulfillment(of: [port], timeout: 5)
        var joinedOnMain = false, endCount = 0
        let joined = expectation(description: "joined")
        let a = RemoteSplice.relay(server: address, tag: "1234123412341234", role: .mac,
                                   local: NWConnection(host: "127.0.0.1", port: echoPort!, using: .tcp),
                                   onJoined: { _ in joinedOnMain = Thread.isMainThread; joined.fulfill() },
                                   onEnd: { _, _ in endCount += 1 })
        let b = RemoteSplice.relay(server: address, tag: "1234123412341234", role: .phone,
                                   local: NWConnection(host: "127.0.0.1", port: echoPort!, using: .tcp))
        await fulfillment(of: [joined], timeout: 5)
        a.cancel(); b.cancel()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(joinedOnMain); XCTAssertEqual(endCount, 1)
    }

    func testPrivilegedControlOnlyFromTheCurrentStreamAndAttempt() {
        XCTAssertTrue(RemoteHostCoordinator.acceptsControl(fromCurrentStream: true, requestAttempt: 7, activeAttempt: 7))
        XCTAssertFalse(RemoteHostCoordinator.acceptsControl(fromCurrentStream: false, requestAttempt: 7, activeAttempt: 7),
                       "an older sender's queued request is rejected even if attempt numbers collide")
        XCTAssertFalse(RemoteHostCoordinator.acceptsControl(fromCurrentStream: true, requestAttempt: 6, activeAttempt: 7),
                       "a request from a previous attempt cannot touch the new session")
        XCTAssertFalse(RemoteHostCoordinator.acceptsControl(fromCurrentStream: true, requestAttempt: 7, activeAttempt: nil),
                       "after cancel/revoke there is no live attempt to act on")
    }
}
