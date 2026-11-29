import XCTest
import CryptoKit
import Network

/// Build 21 regression: an authenticated phone-initiated request was refused
/// with the retryable "Phone discovery is still pending" whenever the Mac saw
/// no reverse legacy `_opensidecar` Bonjour record — even though the request
/// had already proven the pairing key and carried a reachable stream endpoint.
///
/// These tests drive the REAL production handler (`PhoneConnectRouting.handle`,
/// the body of the app's `TrustedConnections.serve` handler) over the real
/// TLS-PSK + HMAC trusted request path, with an injected recording host in
/// place of the Mac app's session coordinator: no Bonjour receiver record, no
/// capture, no virtual display, no pointer or keyboard input.
private final class RoutingVault {
    private let lock = NSLock()
    private var entries: [String: SymmetricKey]
    init(_ entries: [String: SymmetricKey]) { self.entries = entries }
    func load(_ id: String) -> SymmetricKey? { lock.lock(); defer { lock.unlock() }; return entries[id] }
    func ids() -> [String] { lock.lock(); defer { lock.unlock() }; return Array(entries.keys) }
    func set(_ id: String, _ key: SymmetricKey?) { lock.lock(); defer { lock.unlock() }; entries[id] = key }
}

@MainActor private final class RecordingHost: PhoneConnectHost {
    struct Start: Equatable { let receiverID: String; let peer: String; let endpoint: NWEndpoint; let viaLegacy: Bool }
    var phoneConnectCaptureAllowed = true
    var phoneConnectInputAllowed = true
    var legacyIDs: Set<String> = []                 // empty: NO reverse Bonjour record at all
    var bindings: [String: String] = [:]
    var sessions: [String: PhoneConnectRouting.Existing] = [:]   // by receiver ID
    var starts: [Start] = []
    var verifiedUSBPreferences: [Bool] = []
    var ended: [String] = []
    var logs: [String] = []
    func legacyServiceVisible(receiverID: String) -> Bool { legacyIDs.contains(receiverID) }
    func coveringSession(receiverID: String) -> PhoneConnectRouting.Existing? { sessions[receiverID] }
    func boundPeer(receiverID: String) -> String? { bindings[receiverID] }
    func recordBinding(receiverID: String, peer: String) { bindings[receiverID] = peer }
    func endSession(id: String) { ended.append(id); sessions = sessions.filter { $0.value.id != id } }
    func startPhoneInitiated(receiverID: String, peer: String, endpoint: NWEndpoint, viaLegacyService: Bool, preferVerifiedUSB: Bool) {
        verifiedUSBPreferences.append(preferVerifiedUSB)
        starts.append(.init(receiverID: receiverID, peer: peer, endpoint: endpoint, viaLegacy: viaLegacyService))
        // Model the coordinator: a pending session now covers this receiver.
        sessions[receiverID] = .init(id: viaLegacyService ? "wifi:QA" : PairedWiFiRoute.sessionPrefix + receiverID,
                                     failed: false, onUSB: false, peer: peer, pending: true, endpoint: endpoint)
    }
    func logPhoneConnect(_ line: String) { logs.append(line) }
}

@MainActor
final class PhoneConnectRoutingTests: XCTestCase {
    private let receiverID = "6E1C0B0A-7A0B-4C55-9C3A-2F7E5D0B1A11"

    func testCablePreferenceRequiresAPreviouslyBoundReceiver() {
        let peer = UUID().uuidString
        let host = RecordingHost()
        let endpoint = NWEndpoint.hostPort(host: "192.0.2.10", port: 9100)
        XCTAssertNil(PhoneConnectRouting.handle(host: host, peer: peer, receiverID: receiverID, endpoint: endpoint))
        XCTAssertEqual(host.verifiedUSBPreferences, [false])
        host.sessions = [:]
        XCTAssertNil(PhoneConnectRouting.handle(host: host, peer: peer, receiverID: receiverID, endpoint: endpoint))
        XCTAssertEqual(host.verifiedUSBPreferences, [false, true])
        XCTAssertNotNil(PhoneConnectRouting.handle(host: host, peer: UUID().uuidString,
                                                  receiverID: receiverID, endpoint: endpoint))
        XCTAssertEqual(host.verifiedUSBPreferences, [false, true])
    }

    // MARK: Policy

    private func context(legacy: Bool = false, bound: String? = nil, existing: PhoneConnectRouting.Existing? = nil,
                         capture: Bool = true, input: Bool = true) -> PhoneConnectRouting.Context {
        .init(captureAllowed: capture, inputAllowed: input, legacyServiceVisible: legacy, boundPeer: bound,
              existing: existing, requestedEndpoint: .hostPort(host: "192.0.2.10", port: 9100))
    }

    func testMissingLegacyBonjourRecordNoLongerBlocksAnAuthenticatedRequest() {
        XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context()),
                       .connect(viaLegacyService: false, replacing: nil))
        XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context(legacy: true)),
                       .connect(viaLegacyService: true, replacing: nil), "a visible record is still used")
        for decision in [PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context())] {
            if case .reject(let m, _) = decision { XCTAssertNotEqual(m, TrustedConnections.receiverDiscoveryPending) }
        }
    }

    func testPermissionsIdentityBindingAndUSBStillRefuse() {
        XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context(capture: false)),
                       .reject(PhoneConnectRouting.Copy.screenRecording, bindingVerified: false))
        XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context(input: false)),
                       .reject(PhoneConnectRouting.Copy.inputControl, bindingVerified: false))
        for bad in ["", " padded", String(repeating: "x", count: 300)] {
            XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: bad, context: context()),
                           .reject(PhoneConnectRouting.Copy.invalidReceiver, bindingVerified: false))
        }
        XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context(bound: "peer-B")),
                       .reject(PhoneConnectRouting.Copy.otherPairing, bindingVerified: false),
                       "a receiver ID bound to another pairing is never taken over")
        let usb = PhoneConnectRouting.Existing(id: "usb:1", failed: false, onUSB: true, peer: "peer-A", pending: false, endpoint: nil)
        XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context(existing: usb)),
                       .reject(PhoneConnectRouting.Copy.streamingOverUSB, bindingVerified: true))
    }

    func testExistingSessionReuseReplaceAndFailedCorpse() {
        let ep = NWEndpoint.hostPort(host: "192.0.2.10", port: 9100)
        let pending = PhoneConnectRouting.Existing(id: "wifi:paired:x", failed: false, onUSB: false, peer: "peer-A", pending: true, endpoint: ep)
        XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context(existing: pending)), .reuse)
        let moved = PhoneConnectRouting.Existing(id: "wifi:paired:x", failed: false, onUSB: false, peer: "peer-A", pending: true,
                                                 endpoint: .hostPort(host: "192.0.2.10", port: 9200))
        XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context(existing: moved)),
                       .connect(viaLegacyService: false, replacing: "wifi:paired:x"))
        let failed = PhoneConnectRouting.Existing(id: "wifi:paired:x", failed: true, onUSB: true, peer: "peer-A", pending: false, endpoint: nil)
        XCTAssertEqual(PhoneConnectRouting.decide(peer: "peer-A", receiverID: receiverID, context: context(existing: failed)),
                       .connect(viaLegacyService: false, replacing: nil), "a failed corpse never blocks")
    }

    func testDiagnosticsAreSpecificAndCarryNoIdentifiers() {
        let lines = [PhoneConnectRouting.Decision.connect(viaLegacyService: false, replacing: nil), .connect(viaLegacyService: true, replacing: "id"),
                     .reuse, .reject(PhoneConnectRouting.Copy.otherPairing, bindingVerified: false),
                     .reject(PhoneConnectRouting.Copy.screenRecording, bindingVerified: false), .reject("x", bindingVerified: false)]
            .map(PhoneConnectRouting.diagnostic)
        XCTAssertEqual(lines, ["connect(authenticated-endpoint)", "connect(legacy-bonjour,replacing)", "reuse-pending-session",
                               "reject(receiver-bound-to-other-pairing)", "reject(screen-recording)", "reject(other)"])
    }

    func testDirectRouteSessionIdentityIsStableAndAliasIsTheMacsOwn() {
        let plain = PairedWiFiRoute(receiverID: receiverID, peer: "p", sessionAlias: nil)
        XCTAssertEqual(plain.sessionID, "wifi:paired:" + receiverID)
        XCTAssertEqual(PairedWiFiRoute(receiverID: receiverID, peer: "p", sessionAlias: "wifi:Matthew’s iPhone").sessionID,
                       "wifi:Matthew’s iPhone", "an earlier verified session keeps its display identity")
        XCTAssertNotEqual(plain, PairedWiFiRoute(receiverID: receiverID, peer: "other", sessionAlias: nil))
    }

    func testPhoneCopyNamesTheKnownReasonInsteadOfTheGenericLine() {
        let generic = "Couldn’t connect. Try again or check Diagnostics."
        let pending = PhoneErrorCopy.summary(TrustedConnections.receiverDiscoveryPending)
        XCTAssertNotEqual(pending, generic); XCTAssertTrue(pending.contains("Update SideExtend on the Mac"))
        for message in [PhoneConnectRouting.Copy.screenRecording, PhoneConnectRouting.Copy.inputControl,
                        PhoneConnectRouting.Copy.otherPairing, PhoneConnectRouting.Copy.streamingOverUSB,
                        PhoneConnectRouting.Copy.invalidReceiver,
                        "Mac session unavailable. Wake and unlock the Mac before connecting."] {
            XCTAssertNotEqual(PhoneErrorCopy.summary(message), generic, message)
        }
        XCTAssertEqual(PhoneErrorCopy.summary("Something unexpected"), generic)
    }

    // MARK: USB → Wi-Fi handoff with no reverse Bonjour

    private func handoff(_ change: (inout PairedWiFiHandoff.Inputs) -> Void = { _ in }) -> PairedWiFiHandoff.Inputs {
        var i = PairedWiFiHandoff.Inputs(sessionDeviceID: receiverID, sessionPeer: "peer-A", wirelessAllowed: true,
                                         routeReceiverID: receiverID, routePeer: "peer-A",
                                         routeEndpoint: .hostPort(host: "192.0.2.10", port: 9100), keyPresent: true, revoked: false)
        change(&i); return i
    }
    /// Direct paired session → upgraded to USB → cable pulled, no legacy record visible.
    private func unplug(_ inputs: PairedWiFiHandoff.Inputs) -> (TransportFailover.Action, NWEndpoint?) {
        let direct = PairedWiFiHandoff.endpoint(inputs)
        let action = TransportFailover.decide(autoConnectEnabled: true, sessionOnUSB: true, sessionUDID: "udid-1",
                                              attachedUDIDs: [], wifiServiceVisible: false || direct != nil)
        return (action, direct)
    }

    func testDirectPairedSessionReturnsFromUSBToItsAuthenticatedWiFiRoute() {
        let (action, endpoint) = unplug(handoff())
        XCTAssertEqual(action, .switchToWiFi)
        XCTAssertEqual(endpoint, .hostPort(host: "192.0.2.10", port: 9100))
        // Cable still attached: nothing moves.
        XCTAssertEqual(TransportFailover.decide(autoConnectEnabled: true, sessionOnUSB: true, sessionUDID: "udid-1",
                                                attachedUDIDs: ["udid-1"], wifiServiceVisible: true), TransportFailover.Action.none)
    }

    func testRevokedDisabledMismatchedOrMissingRouteNeverHandsOff() {
        let cases: [(String, PairedWiFiHandoff.Inputs)] = [
            ("revoked", handoff { $0.revoked = true }),
            ("key removed (forgotten / re-paired)", handoff { $0.keyPresent = false }),
            ("wireless handoff disabled for the device", handoff { $0.wirelessAllowed = false }),
            ("no remembered authenticated route", handoff { $0.routeEndpoint = nil; $0.routeReceiverID = nil; $0.routePeer = nil }),
            ("route belongs to another pairing", handoff { $0.routePeer = "peer-B" }),
            ("session has no paired peer (USB-only trust)", handoff { $0.sessionPeer = nil }),
            ("different receiver identity", handoff { $0.routeReceiverID = "OTHER-RECEIVER" }),
            ("session identity unknown", handoff { $0.sessionDeviceID = nil }),
        ]
        for (name, inputs) in cases {
            let (action, endpoint) = unplug(inputs)
            XCTAssertNil(endpoint, name); XCTAssertEqual(action, .waitForWiFi, name)
        }
    }

    // MARK: Real trusted request path (TLS-PSK + HMAC), no reverse Bonjour

    private func prefs() -> UserDefaults { UserDefaults(suiteName: "DuoPhoneRoutingTests." + UUID().uuidString)! }
    private func mac(_ id: String, _ vault: RoutingVault) -> TrustedConnections {
        let defaults = prefs()
        return TrustedConnections(ownID: id, lookup: { vault.load($0) }, peers: { vault.ids() }, preferences: defaults,
                                  erase: { vault.set($0, nil); TrustedPeerRegistry.markRevoked($0, defaults: defaults) })
    }
    private func eventually(_ predicate: () -> Bool, seconds: Double = 6) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if predicate() { return true }; try await Task.sleep(nanoseconds: 25_000_000) }
        return predicate()
    }
    private func send(_ object: [String: Any], _ c: NWConnection) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        var n = UInt32(data.count).bigEndian; var packet = Data(bytes: &n, count: 4); packet.append(data)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            c.send(content: packet, completion: .contentProcessed { error in if let error { cont.resume(throwing: error) } else { cont.resume() } })
        }
    }
    private func read(_ c: NWConnection) async throws -> [String: Any] {
        func exact(_ n: Int) async throws -> Data {
            try await withCheckedThrowingContinuation { cont in
                c.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data, data.count == n { cont.resume(returning: data) }
                    else { cont.resume(throwing: TrustedConnections.RequestError.closed) }
                }
            }
        }
        let h = try await exact(4); let n = h.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        return try JSONSerialization.jsonObject(with: try await exact(n)) as! [String: Any]
    }
    private func socket(key: SymmetricKey, identity: String, port: NWEndpoint.Port) async throws -> NWConnection {
        let c = NWConnection(host: "127.0.0.1", port: port, using: PairedTransport.parameters(key: key, identity: identity))
        let ready = expectation(description: "TLS ready")
        c.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        c.start(queue: .main); await fulfillment(of: [ready], timeout: 5)
        return c
    }
    /// One phone request: TLS with `key`, prove with `proofKey`, claim receiver/port.
    private func request(key: SymmetricKey, proofKey: SymmetricKey? = nil, mid: String, pid: String, port: NWEndpoint.Port,
                         receiver: String, streamPort: Int = 9100) async throws -> [String: Any] {
        let c = try await socket(key: key, identity: TrustedConnections.identity(mid, pid), port: port); defer { c.cancel() }
        let challenge = try await read(c)
        let proof = try XCTUnwrap(PairingChallenge.proof(key: proofKey ?? key, nonce: Data(base64Encoded: challenge["nonce"] as! String)!,
                                                         purpose: .connect, macID: mid, phoneID: pid))
        try await send(["proof": proof.base64EncodedString(), "receiver": receiver, "port": streamPort], c)
        return try await read(c)
    }

    func testAuthenticatedRequestWithoutReverseBonjourStartsDirectPairedSession() async throws {
        let key = SymmetricKey(size: .bits256), mid = UUID().uuidString, pid = UUID().uuidString
        let server = mac(mid, RoutingVault([pid: key])); defer { server.shutdown() }
        let host = RecordingHost()
        server.serve(name: "Routing QA", retryableRejection: { $0 == TrustedConnections.receiverDiscoveryPending }) { peer, receiver, endpoint in
            PhoneConnectRouting.handle(host: host, peer: peer, receiverID: receiver, endpoint: endpoint)
        }
        let listening = try await eventually { server.listeningPort(for: pid) != nil }; XCTAssertTrue(listening)
        let port = try XCTUnwrap(server.listeningPort(for: pid))
        let response = try await request(key: key, mid: mid, pid: pid, port: port, receiver: receiverID)
        XCTAssertEqual(response["accepted"] as? Bool, true, "\(response)")
        XCTAssertEqual(response["retryable"] as? Bool, false)
        XCTAssertEqual(host.starts.count, 1)
        let start = try XCTUnwrap(host.starts.first)
        XCTAssertFalse(start.viaLegacy, "no reverse Bonjour record was needed")
        XCTAssertEqual(start.peer, pid, "the authenticated pairing peer, not a claimed name")
        XCTAssertEqual(start.receiverID, receiverID)
        // Endpoint = the request socket's own host + the phone's stream port.
        guard case .hostPort(let h, let p) = start.endpoint else { return XCTFail("endpoint \(start.endpoint)") }
        XCTAssertEqual(p.rawValue, 9100); XCTAssertTrue("\(h)".contains("127.0.0.1"), "\(h)")
        XCTAssertEqual(host.bindings[receiverID], pid)
        XCTAssertEqual(host.logs, ["trusted request: route connect(authenticated-endpoint)"])

        // Retry while that session is pending on the same route: reused, never a second pipeline.
        let again = try await request(key: key, mid: mid, pid: pid, port: port, receiver: receiverID)
        XCTAssertEqual(again["accepted"] as? Bool, true); XCTAssertEqual(host.starts.count, 1)
        // The phone's stream port changed (receiver restarted): old session retired, one replacement.
        let moved = try await request(key: key, mid: mid, pid: pid, port: port, receiver: receiverID, streamPort: 9200)
        XCTAssertEqual(moved["accepted"] as? Bool, true)
        XCTAssertEqual(host.ended, ["wifi:paired:" + receiverID]); XCTAssertEqual(host.starts.count, 2)
    }

    func testConcurrentRequestsStartExactlyOneSession() async throws {
        let key = SymmetricKey(size: .bits256), mid = UUID().uuidString, pid = UUID().uuidString
        let server = mac(mid, RoutingVault([pid: key])); defer { server.shutdown() }
        let host = RecordingHost()
        server.serve(name: "Concurrent QA") { peer, receiver, endpoint in
            PhoneConnectRouting.handle(host: host, peer: peer, receiverID: receiver, endpoint: endpoint)
        }
        let listening = try await eventually { server.listeningPort(for: pid) != nil }; XCTAssertTrue(listening)
        let port = try XCTUnwrap(server.listeningPort(for: pid)), rid = receiverID
        async let a = request(key: key, mid: mid, pid: pid, port: port, receiver: rid)
        async let b = request(key: key, mid: mid, pid: pid, port: port, receiver: rid)
        let (ra, rb) = try await (a, b)
        XCTAssertEqual(ra["accepted"] as? Bool, true); XCTAssertEqual(rb["accepted"] as? Bool, true)
        XCTAssertEqual(host.starts.count, 1, "main-actor serialized: the second request reuses the first")
    }

    func testWrongKeyRevokedPeerAndForeignBindingNeverStartAnything() async throws {
        let key = SymmetricKey(size: .bits256), mid = UUID().uuidString, pid = UUID().uuidString
        let vault = RoutingVault([pid: key])
        let server = mac(mid, vault); defer { server.shutdown() }
        let host = RecordingHost()
        var handled = 0
        server.serve(name: "Rejection QA") { peer, receiver, endpoint in
            handled += 1
            return PhoneConnectRouting.handle(host: host, peer: peer, receiverID: receiver, endpoint: endpoint)
        }
        let listening = try await eventually { server.listeningPort(for: pid) != nil }; XCTAssertTrue(listening)
        let port = try XCTUnwrap(server.listeningPort(for: pid))
        // Right TLS key, wrong proof key: closed before the handler.
        do { _ = try await request(key: key, proofKey: SymmetricKey(size: .bits256), mid: mid, pid: pid, port: port, receiver: receiverID)
             XCTFail("wrong proof must not be answered") } catch {}
        XCTAssertEqual(handled, 0)
        // Receiver ID bound to another pairing: explicit, non-retryable refusal; nothing started.
        host.bindings[receiverID] = "another-peer"
        let foreign = try await request(key: key, mid: mid, pid: pid, port: port, receiver: receiverID)
        XCTAssertEqual(foreign["accepted"] as? Bool, false); XCTAssertEqual(foreign["retryable"] as? Bool, false)
        XCTAssertEqual(foreign["message"] as? String, PhoneConnectRouting.Copy.otherPairing)
        XCTAssertEqual(host.bindings[receiverID], "another-peer", "binding never silently overwritten")
        // Key rotated after TLS (re-pair/revoke): closed without admission.
        host.bindings = [:]
        let c = try await socket(key: key, identity: TrustedConnections.identity(mid, pid), port: port); defer { c.cancel() }
        let challenge = try await read(c)
        vault.set(pid, SymmetricKey(size: .bits256))
        let stale = PairingChallenge.proof(key: key, nonce: Data(base64Encoded: challenge["nonce"] as! String)!, purpose: .connect, macID: mid, phoneID: pid)!
        try await send(["proof": stale.base64EncodedString(), "receiver": receiverID, "port": 9100], c)
        do { _ = try await read(c); XCTFail("changed key must close without admission") } catch {}
        // Revoked: the listener is retired; no further request can reach the handler.
        server.revoke(pid); XCTAssertNil(server.listeningPort(for: pid))
        XCTAssertEqual(handled, 1); XCTAssertTrue(host.starts.isEmpty)
    }

    func testCancelledRequestBeforeProofStartsNothingAndAFreshRequestStillWorks() async throws {
        let key = SymmetricKey(size: .bits256), mid = UUID().uuidString, pid = UUID().uuidString
        let server = mac(mid, RoutingVault([pid: key])); defer { server.shutdown() }
        let host = RecordingHost()
        server.serve(name: "Cancel QA") { peer, receiver, endpoint in
            PhoneConnectRouting.handle(host: host, peer: peer, receiverID: receiver, endpoint: endpoint)
        }
        let listening = try await eventually { server.listeningPort(for: pid) != nil }; XCTAssertTrue(listening)
        let port = try XCTUnwrap(server.listeningPort(for: pid))
        let c = try await socket(key: key, identity: TrustedConnections.identity(mid, pid), port: port)
        _ = try await read(c); c.cancel()                       // phone cancelled mid-request
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(host.starts.isEmpty)
        let ok = try await request(key: key, mid: mid, pid: pid, port: port, receiver: receiverID)
        XCTAssertEqual(ok["accepted"] as? Bool, true); XCTAssertEqual(host.starts.count, 1)
    }
}
