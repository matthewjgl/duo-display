import XCTest
import Network
import CryptoKit
import AVFoundation
import Combine

/// The Mac app's session coordinator, replaced by a scripted paired-TLS sender:
/// the production handler (`PhoneConnectRouting.handle`) decides; `start` opens
/// the stream. No reverse `_opensidecar` record exists, no owner capture/input.
@MainActor private final class ScriptedStreamHost: PhoneConnectHost {
    var phoneConnectCaptureAllowed = true
    var phoneConnectInputAllowed = true
    var bindings: [String: String] = [:]
    var covering: PhoneConnectRouting.Existing?
    var starts: [(receiverID: String, peer: String, endpoint: NWEndpoint, viaLegacy: Bool)] = []
    var logs: [String] = []
    let start: (NWEndpoint) -> Void
    init(start: @escaping (NWEndpoint) -> Void) { self.start = start }
    func legacyServiceVisible(receiverID: String) -> Bool { false }
    func coveringSession(receiverID: String) -> PhoneConnectRouting.Existing? { covering }
    func boundPeer(receiverID: String) -> String? { bindings[receiverID] }
    func recordBinding(receiverID: String, peer: String) { bindings[receiverID] = peer }
    func endSession(id: String) { covering = nil }
    func startPhoneInitiated(receiverID: String, peer: String, endpoint: NWEndpoint, viaLegacyService: Bool, preferVerifiedUSB: Bool) {
        starts.append((receiverID, peer, endpoint, viaLegacyService))
        covering = .init(id: PairedWiFiRoute.sessionPrefix + receiverID, failed: false, onUSB: false, peer: peer,
                         pending: true, endpoint: endpoint)
        start(endpoint)
    }
    func logPhoneConnect(_ line: String) { logs.append(line) }
}

@MainActor
final class TrustedConnectionTests: XCTestCase {
    func testDirectDesktopMovesVideoAndInputWhileTheInterfaceIsBusy() async throws {
        let key = SymmetricKey(size: .bits256)
        let suite = "DirectDesktop-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let mac = TrustedConnections(ownID: "mac", lookup: { $0 == "phone" ? key : nil },
                                     peers: { ["phone"] }, preferences: defaults, publishService: { _, _ in })
        let phone = TrustedConnections(ownID: "phone", lookup: { $0 == "mac" ? key : nil },
                                       peers: { ["mac"] }, preferences: defaults)
        var carrier: NWConnection?
        defer {
            carrier?.cancel()
            mac.shutdown()
            phone.shutdown()
            defaults.removePersistentDomain(forName: suite)
        }
        mac.remoteHandler = { peer, request in
            XCTAssertEqual(peer, "phone")
            XCTAssertTrue(request.streamOnControl)
            return .init(error: nil, relay: nil, attachWiFiStream: { carrier = $0 })
        }
        mac.serve(name: "Direct desktop test") { _, _, _ in "Unexpected display request" }
        for _ in 0..<100 {
            if mac.listeningPort(for: "phone") != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let port = try XCTUnwrap(mac.listeningPort(for: "phone"))
        let reply = await phone.requestRemoteControl(from: "mac", desktop: (Data(repeating: 1, count: 16), port),
                                                     endpoint: .hostPort(host: "127.0.0.1", port: port),
                                                     streamOnControl: true)
        let client = try XCTUnwrap(reply?.controlStream)
        defer { client.cancel() }
        for _ in 0..<100 {
            if carrier != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let server = try XCTUnwrap(carrier)
        Self.exchangeWhileMainIsBusy(server: server, client: client)
    }

    // Deliberately keep the main thread occupied, just as a synchronous layout
    // pass would. Both directions of the established stream must still progress.
    private nonisolated static func exchangeWhileMainIsBusy(server: NWConnection, client: NWConnection) {
        dispatchPrecondition(condition: .onQueue(.main))
        let video = Data(repeating: 0xA5, count: 16_384)
        let input = Data([0x01])
        let finished = DispatchSemaphore(value: 0)
        server.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, _ in
            if data == input { finished.signal() }
        }
        client.receive(minimumIncompleteLength: video.count, maximumLength: video.count) { data, _, _, _ in
            if data == video { client.send(content: input, completion: .contentProcessed { _ in }) }
        }
        server.send(content: video, completion: .contentProcessed { _ in })
        XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)
    }

    func testSecondDisplayUsesAnotherQRAddressAndStopsAtAuthenticatedRefusal() async throws {
        let macID = UUID().uuidString, phoneID = UUID().uuidString
        let key = SymmetricKey(size: .bits256)
        let prefs = try XCTUnwrap(UserDefaults(suiteName: "SavedDisplay-\(UUID())"))
        let phone = TrustedConnections(ownID: phoneID, lookup: { $0 == macID ? key : nil },
                                       peers: { [macID] }, preferences: prefs)
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "QA")
        let listener = try NWListener(using: PairedTransport.parameters(key: key, identity: PairedTransport.identity(macID, phoneID)),
                                      on: try XCTUnwrap(NWEndpoint.Port(rawValue: PairedTransport.directPort(macID, phoneID))))
        let listening = expectation(description: "TLS listener without a Bonjour advertisement")
        listener.stateUpdateHandler = { state in
            if case .ready = state { listening.fulfill() }
            if case .failed(let error) = state { XCTFail("\(error)"); listening.fulfill() }
        }
        let refusal = "This Mac already has a display session."
        var requests = 0
        listener.newConnectionHandler = { c in
            Task { @MainActor in
                defer { c.cancel() }
                guard await TrustedConnections.ready(c) else { return }
                var challenge = PairingChallenge(now: .now)
                try? await TrustedConnections.send(["mac": macID, "nonce": challenge.nonce.base64EncodedString()], on: c)
                // The address probe sends no request. Only the chosen endpoint
                // receives the display command.
                guard let message = try? await TrustedConnections.read(c) else { return }
                let proof = (message["proof"] as? String).flatMap { Data(base64Encoded: $0) }
                guard let proof, challenge.verify(proof, key: key, purpose: .connect, macID: macID,
                                                  phoneID: phoneID, now: .now) else { return XCTFail("Missing paired display proof") }
                requests += 1
                try? await TrustedConnections.send(["accepted": false, "message": refusal], on: c)
            }
        }
        defer { phone.shutdown(); receiver.stop(); listener.cancel() }
        listener.start(queue: .main)
        await fulfillment(of: [listening], timeout: 3)
        phone.rememberDirectHosts(["192.0.2.171", "127.0.0.1"], for: macID)
        XCTAssertTrue(phone.connectAfterPairing(macID, receiver: receiver))
        let end = Date().addingTimeInterval(8)
        while phone.lastFailure == nil && Date() < end { try await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertEqual(phone.lastFailure, refusal)
        XCTAssertNil(phone.result(for: macID))
        XCTAssertNil(phone.awaitingPairedMac)
        XCTAssertEqual(requests, 1)
    }

    func testWidgetSnapshotNeedsAFreshPairedLANProofAndStartsNoSession() async throws {
        let key = SymmetricKey(size: .bits256)
        let suite = "WidgetSnapshotAuthorization-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let mac = TrustedConnections(ownID: "mac", lookup: { $0 == "phone" ? key : nil },
                                     peers: { ["phone"] }, preferences: preferences)
        let phone = TrustedConnections(ownID: "phone", lookup: { $0 == "mac" ? key : nil },
                                       preferences: preferences)
        let wrongKey = SymmetricKey(size: .bits256)
        let untrusted = TrustedConnections(ownID: "phone", lookup: { _ in wrongKey }, preferences: preferences)
        defer { mac.shutdown(); phone.shutdown(); untrusted.shutdown(); preferences.removePersistentDomain(forName: suite) }
        let image = try XCTUnwrap(MacScreenPreview.fixtureImage())
        let jpeg = try XCTUnwrap(MacScreenPreview.jpeg(image))
        XCTAssertGreaterThan(jpeg.count, 4096, "The JPEG travels outside the existing bounded JSON frame")
        // Whole seconds: the header carries the time as a JSON number, which need not
        // round-trip a sub-second Date bit for bit.
        let capturedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let snapshot = try XCTUnwrap(MacWidgetSnapshot(jpeg: jpeg, capturedAt: capturedAt))
        var requests = 0
        var allowed = true
        mac.widgetSnapshotHandler = { peer in
            XCTAssertEqual(peer, "phone")
            requests += 1
            return allowed ? .success(snapshot) : .failure(.init("Snapshots are turned off."))
        }
        mac.serve(name: "Widget snapshot test") { _, _, _ in
            XCTFail("Snapshot refresh must not authorize a display session")
            return "Unexpected display request"
        }
        for _ in 0..<100 {
            if mac.listeningPort(for: "phone") != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let port = try XCTUnwrap(mac.listeningPort(for: "phone"))
        XCTAssertEqual(port.rawValue, PairedTransport.directPort("mac", "phone"),
                       "A QR-paired phone dials this pair-derived port when Bonjour is blocked")
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        phone.rememberDirectHosts(["127.0.0.1"], for: "mac")
        XCTAssertNil(phone.result(for: "mac"))
        let received = try await phone.requestWidgetSnapshot(from: "mac")
        XCTAssertEqual(received, snapshot)
        XCTAssertEqual(requests, 1)
        do {
            _ = try await untrusted.requestWidgetSnapshot(from: "mac", endpoint: endpoint)
            XCTFail("A different pairing key cannot reach the snapshot handler")
        } catch {
            XCTAssertEqual(requests, 1)
        }
        allowed = false
        do {
            _ = try await phone.requestWidgetSnapshot(from: "mac")
            XCTFail("The phone should receive a denial without image bytes")
        } catch {
            XCTAssertEqual(error as? MacWidgetSnapshot.Failure, .init("Snapshots are turned off."))
            XCTAssertEqual(requests, 2)
        }
    }

    func testRemoteStatusReplyRoundTripsMacStatusAndOlderRepliesParseEmpty() throws {
        func wire(_ reply: TrustedConnections.RemoteReply) throws -> TrustedConnections.RemoteReply {
            let data = try JSONSerialization.data(withJSONObject: reply.object)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap(TrustedConnections.RemoteReply.parse(object))
        }
        let laptop = MacStatusReport(battery: .init(percent: 92, charging: true), link: .wifi(generation: "6E"))
        XCTAssertEqual(try wire(.init(error: nil, relay: nil, status: laptop)).status, laptop)
        let desktop = MacStatusReport(link: .ethernet)
        XCTAssertEqual(try wire(.init(error: nil, relay: nil, status: desktop)).status, desktop)
        let declined = try wire(.init(error: "Remote Control is off for this phone on the Mac.", relay: nil, status: laptop))
        XCTAssertEqual(declined.error, "Remote Control is off for this phone on the Mac.")
        XCTAssertEqual(declined.status, laptop)

        let older = try XCTUnwrap(TrustedConnections.RemoteReply.parse(["accepted": true]))
        XCTAssertNil(older.status.battery, "a Mac without the fields reports no battery")
        XCTAssertNil(older.status.link, "a Mac without the fields reports no link")
        let malformed = try XCTUnwrap(TrustedConnections.RemoteReply.parse(
            ["accepted": true, "battery": 140, "charging": true, "link": "fiber", "wifiGeneration": "6E"]))
        XCTAssertEqual(malformed.status, MacStatusReport())
        let unknownGeneration = try XCTUnwrap(TrustedConnections.RemoteReply.parse(
            ["accepted": true, "link": "wifi", "wifiGeneration": "9"]))
        XCTAssertEqual(unknownGeneration.status.link, .wifi(generation: nil))
        XCTAssertNil(TrustedConnections.RemoteReply.parse(["battery": 50]), "a reply without accepted is invalid")
    }

    /// The integration stream starts with an actual TCP pairing exchange and
    /// matching-code approval on both coordinators. Secrets are injected into
    /// the subsequent app transport, rather than stored in the real Keychain.
    private func approvedPairKey() async throws -> SymmetricKey {
        var macKey: SymmetricKey?, phoneKey: SymmetricKey?
        let mac = PairingApprovalCoordinator(ownID: "mac", save: { macKey = $0; XCTAssertEqual($1,"phone") })
        let phone = PairingApprovalCoordinator(ownID: "phone", save: { phoneKey = $0; XCTAssertEqual($1,"mac") })
        let listener = try NWListener(using: .tcp)
        let ready = expectation(description: "first-pair listener")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        var server: PairingExchange?
        let both = expectation(description: "both explicit approvals persisted"); both.expectedFulfillmentCount = 2
        listener.newConnectionHandler = { c in
            Task { @MainActor in
                let exchange = PairingExchange(connection:c, coordinator:mac, ownID:"mac", name:"QA Mac", initiator:false)
                server = exchange
                exchange.onPrompt = { if phone.prompt != nil { XCTAssertEqual(phone.prompt?.code, mac.prompt?.code); mac.approve(); phone.approve() } }
                exchange.onComplete = { _,_ in both.fulfill() }
                exchange.onFailure = { XCTFail("Pairing failed: \($0)") }
                exchange.start()
            }
        }
        listener.start(queue:.main); await fulfillment(of:[ready],timeout:5)
        let c = NWConnection(host:"127.0.0.1",port:try XCTUnwrap(listener.port),using:.tcp)
        let exchange = PairingExchange(connection:c,coordinator:phone,ownID:"phone",name:"QA Phone",initiator:true)
        exchange.onPrompt = { if mac.prompt != nil { XCTAssertEqual(phone.prompt?.code, mac.prompt?.code); mac.approve(); phone.approve() } }
        exchange.onComplete = { _,_ in both.fulfill() }
        exchange.onFailure = { XCTFail("Pairing failed: \($0)") }
        exchange.start(); await fulfillment(of:[both],timeout:5)
        listener.cancel(); c.cancel(); server?.cancel()
        let key = try XCTUnwrap(macKey)
        XCTAssertTrue(TrustedConnections.sameKey(key,try XCTUnwrap(phoneKey)))
        return key
    }
    func testMissingStoredKeyCannotMisindexAnotherPeersListener() async throws {
        let key = SymmetricKey(size: .bits256)
        let mac = TrustedConnections(ownID: "mac", lookup: { $0 == "phone" ? key : nil }, peers: { ["missing", "phone"] })
        mac.serve(name: "QA key lookup") { _, _, _ in XCTFail("No request was authorized"); return "Unavailable" }
        for _ in 0..<100 {
            if mac.listeningPort(for: "phone") != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(mac.listeningPort(for: "missing"))
        XCTAssertNotNil(mac.listeningPort(for: "phone"))
    }

    private func waitUntil(_ seconds: Double = 6, _ predicate: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !predicate() && Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// Pair ports fall inside the ephemeral range, so start from a pair whose port is free.
    private func pairWithFreePort() async throws -> (mac: String, phone: String, port: NWEndpoint.Port) {
        for _ in 0..<20 {
            let mac = UUID().uuidString, phone = UUID().uuidString
            let port = try XCTUnwrap(NWEndpoint.Port(rawValue: PairedTransport.directPort(mac, phone)))
            if await TrustedConnections.portIsFree(port) { return (mac, phone, port) }
        }
        throw XCTSkip("No free pair port found")
    }

    /// A phone paired by address dials the pair-derived port when Bonjour is blocked.
    func testHeldPairPortFallsBackThenReturnsOnceTheBlockerIsGone() async throws {
        let key = SymmetricKey(size: .bits256)
        let (macID, phoneID, pairPort) = try await pairWithFreePort()
        let suite = "PairPortRecovery-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let mac = TrustedConnections(ownID: macID, lookup: { $0 == phoneID ? key : nil }, peers: { [phoneID] },
                                     preferences: preferences, pairPortRetry: 0.1)
        let phone = TrustedConnections(ownID: phoneID, lookup: { $0 == macID ? key : nil }, preferences: preferences)
        let blocker = try NWListener(using: .tcp, on: pairPort)
        defer { blocker.cancel(); mac.shutdown(); phone.shutdown(); preferences.removePersistentDomain(forName: suite) }
        blocker.newConnectionHandler = { $0.cancel() }
        blocker.start(queue: .main)
        try await waitUntil { if case .ready = blocker.state { return true }; return false }
        mac.serve(name: "Pair port QA") { _, _, _ in "Unavailable" }
        try await waitUntil { mac.listeningPort(for: phoneID) != nil }
        let fallback = try XCTUnwrap(mac.listeningPort(for: phoneID), "A held pair port must not leave the phone unserved")
        XCTAssertNotEqual(fallback, pairPort)
        phone.rememberDirectHosts(["127.0.0.1"], for: macID)

        blocker.cancel()
        try await waitUntil(20) { mac.listeningPort(for: phoneID) == pairPort }
        XCTAssertEqual(mac.listeningPort(for: phoneID), pairPort, "The Mac returns to the pair port once it is free")
        let reached = await phone.verifiedSavedEndpoint(for: macID, before: ProcessInfo.processInfo.systemUptime + 3)
        XCTAssertEqual(reached, .hostPort(host: "127.0.0.1", port: pairPort))
    }

    /// WIFI-01: retain the authenticated address across launches without Bonjour.
    func testVerifiedWiFiAddressStaysAvailableAfterDiscoveryGoesQuiet() async throws {
        let lanHosts = LocalPairingInvite.hosts(fromCandidates: RemoteAccessClient.localCandidates(port: 0, scope: .nearbyPairing))
        guard let lan = lanHosts.first(where: { IPv4Address($0) != nil && LocalPairingInvite.addressRank($0) == 0 && !$0.hasPrefix("100.") })
        else { throw XCTSkip("This Mac has no private IPv4 LAN address to dial") }
        let key = SymmetricKey(size: .bits256)
        let (macID, phoneID, pairPort) = try await pairWithFreePort()
        let suites = (0..<3).map { "LearnedWiFiAddress-\($0)-\(UUID())" }
        let (macPreferences, phonePreferences, strangerPreferences) = try (XCTUnwrap(UserDefaults(suiteName: suites[0])),
                                                                          XCTUnwrap(UserDefaults(suiteName: suites[1])),
                                                                          XCTUnwrap(UserDefaults(suiteName: suites[2])))
        let mac = TrustedConnections(ownID: macID, lookup: { $0 == phoneID ? key : nil }, peers: { [phoneID] },
                                     preferences: macPreferences, publishService: { _, _ in })
        let phone = TrustedConnections(ownID: phoneID, lookup: { $0 == macID ? key : nil }, preferences: phonePreferences)
        let wrongKey = SymmetricKey(size: .bits256)
        let stranger = TrustedConnections(ownID: phoneID, lookup: { _ in wrongKey }, preferences: strangerPreferences)
        defer {
            mac.shutdown(); phone.shutdown(); stranger.shutdown()
            suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        }
        mac.serve(name: "Learned address QA") { _, _, _ in "Unavailable" }
        try await waitUntil { mac.listeningPort(for: phoneID) == pairPort }
        XCTAssertEqual(mac.listeningPort(for: phoneID), pairPort)
        // The address a Bonjour record resolved to during an earlier session.
        let resolved = NWEndpoint.hostPort(host: .init(lan), port: pairPort)
        func deadline() -> TimeInterval { ProcessInfo.processInfo.systemUptime + 3 }
        XCTAssertEqual(phone.wifiControlEndpoints(for: macID), [], "No discovery and nothing saved at pairing")

        let refused = await stranger.verifiedWiFiEndpoint(for: macID, candidates: [resolved], before: deadline())
        XCTAssertNil(refused, "A different pairing key fails TLS")
        XCTAssertEqual(stranger.wifiControlEndpoints(for: macID), [], "An unauthenticated connection teaches no address")

        let verified = await phone.verifiedWiFiEndpoint(for: macID, candidates: [resolved], before: deadline())
        XCTAssertEqual(verified?.candidate, resolved)
        // Bonjour has gone quiet: nothing is discovered, yet the Mac stays reachable.
        XCTAssertNil(phone.result(for: macID))
        XCTAssertEqual(phone.wifiControlEndpoints(for: macID), [resolved])
        let relaunched = TrustedConnections(ownID: phoneID, lookup: { $0 == macID ? key : nil },
                                            peers: { [macID] }, preferences: phonePreferences, erase: { _ in })
        defer { relaunched.shutdown() }
        let again = await relaunched.verifiedSavedEndpoint(for: macID, before: deadline())
        XCTAssertEqual(again, resolved)

        // QR alternatives survive. The address that worked moves to the front once.
        let alternatives = ["192.0.2.171", "198.51.100.7", "203.0.113.9"]
        phone.rememberDirectHosts(alternatives + [lan], for: macID)
        let reverified = await phone.verifiedWiFiEndpoint(for: macID, candidates: [resolved], before: deadline())
        XCTAssertEqual(reverified?.candidate, resolved)
        XCTAssertEqual(phonePreferences.stringArray(forKey: TrustedConnections.directHostsKey(macID)), [lan] + alternatives)
        relaunched.revoke(macID)
        XCTAssertTrue(relaunched.wifiControlEndpoints(for: macID).isEmpty)
    }

    func testOnlyRoutableLANAddressesAreLearned() {
        func learned(_ host: NWEndpoint.Host) -> String? { TrustedConnections.learnableWiFiHost(.hostPort(host: host, port: 5000)) }
        XCTAssertEqual(learned("192.168.1.20"), "192.168.1.20")
        XCTAssertEqual(learned("10.0.0.5"), "10.0.0.5")
        XCTAssertEqual(learned("fd12:3456:789a::1"), "fd12:3456:789a::1")
        XCTAssertEqual(learned("2001:db8::7"), "2001:db8::7")
        XCTAssertEqual(learned("::ffff:192.168.1.20"), "192.168.1.20")
        for excluded: NWEndpoint.Host in ["127.0.0.1", "::1", "169.254.10.20", "fe80::1", "fe80::1%lo0", "2001:db8::7%lo0",
                                          "100.64.0.1", "100.97.57.116", "100.127.255.254", "fd7a:115c:a1e0::1",
                                          "0.0.0.0", "224.0.0.251", "relay.example.com"] {
            XCTAssertNil(learned(excluded), "\(excluded)")
        }
        XCTAssertNil(TrustedConnections.learnableWiFiHost(.service(name: "Mac", type: "_duoconnect._tcp", domain: "local.", interface: nil)))
    }

    /// Foreground returns, wake and path changes refresh the listeners. A refresh keeps
    /// a listener that still matches; a new key, new advertised state or removed pairing replaces it.
    func testRefreshKeepsAMatchingListenerAndItsRequestButReplacesChangedTrust() async throws {
        var key = SymmetricKey(size: .bits256), paired = true, state: String?
        let (macID, phoneID, _) = try await pairWithFreePort()
        let suite = "ListenerRefresh-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let mac = TrustedConnections(ownID: macID, lookup: { paired && $0 == phoneID ? key : nil },
                                     peers: { paired ? [phoneID] : [] }, preferences: preferences)
        let phone = TrustedConnections(ownID: phoneID, lookup: { $0 == macID ? key : nil }, preferences: preferences)
        defer { mac.shutdown(); phone.shutdown(); preferences.removePersistentDomain(forName: suite) }
        func served() -> NWEndpoint? { mac.listeningPort(for: phoneID).map { .hostPort(host: "127.0.0.1", port: $0) } }
        let image = try XCTUnwrap(MacScreenPreview.fixtureImage())
        let jpeg = try XCTUnwrap(MacScreenPreview.jpeg(image))
        let capturedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let snapshot = try XCTUnwrap(MacWidgetSnapshot(jpeg: jpeg, capturedAt: capturedAt))
        var held: CheckedContinuation<Void, Never>?
        var holdNext = true
        mac.widgetSnapshotHandler = { _ in
            if holdNext { holdNext = false; await withCheckedContinuation { held = $0 } }
            return .success(snapshot)
        }
        mac.serve(name: "Refresh QA", availability: { state }) { _, _, _ in "Unavailable" }
        try await waitUntil { served() != nil }
        let first = try XCTUnwrap(served())

        let inFlight = Task { try await phone.requestWidgetSnapshot(from: macID, endpoint: first) }
        try await waitUntil { held != nil }
        XCTAssertNotNil(held, "The request reached the handler")
        mac.recoverAfterEnvironmentChange()
        XCTAssertEqual(served(), first, "A matching listener stays up through a refresh")
        held?.resume()
        let delivered = try await inFlight.value
        XCTAssertEqual(delivered, snapshot, "An authenticated request in flight survives the refresh")

        key = SymmetricKey(size: .bits256)
        mac.recoverAfterEnvironmentChange()
        XCTAssertNil(mac.listeningPort(for: phoneID), "A rotated key retires the old listener")
        try await waitUntil { served() != nil }
        let rotated = try await phone.requestWidgetSnapshot(from: macID, endpoint: try XCTUnwrap(served()))
        XCTAssertEqual(rotated, snapshot)

        state = "Screen Recording permission needed"
        mac.recoverAfterEnvironmentChange()
        XCTAssertNil(mac.listeningPort(for: phoneID), "A changed advertised state replaces the signed record")
        try await waitUntil { served() != nil }
        XCTAssertNotNil(served())

        paired = false
        mac.recoverAfterEnvironmentChange()
        XCTAssertNil(mac.listeningPort(for: phoneID), "A removed pairing has no listener")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(mac.listeningPort(for: phoneID))
    }

    /// A long-lived listener accepts at most 8 connections at once. Failed handshakes
    /// must free their place, or the listener eventually refuses its own phone.
    func testFailedHandshakesDoNotUseUpALongLivedListener() async throws {
        let key = SymmetricKey(size: .bits256)
        let (macID, phoneID, _) = try await pairWithFreePort()
        let suite = "CandidateLimit-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let mac = TrustedConnections(ownID: macID, lookup: { $0 == phoneID ? key : nil }, peers: { [phoneID] },
                                     preferences: preferences)
        let phone = TrustedConnections(ownID: phoneID, lookup: { $0 == macID ? key : nil }, preferences: preferences)
        let wrongKey = SymmetricKey(size: .bits256)
        let stranger = TrustedConnections(ownID: phoneID, lookup: { _ in wrongKey }, preferences: preferences)
        defer { mac.shutdown(); phone.shutdown(); stranger.shutdown(); preferences.removePersistentDomain(forName: suite) }
        let image = try XCTUnwrap(MacScreenPreview.fixtureImage())
        let jpeg = try XCTUnwrap(MacScreenPreview.jpeg(image))
        let snapshot = try XCTUnwrap(MacWidgetSnapshot(jpeg: jpeg, capturedAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))))
        mac.widgetSnapshotHandler = { _ in .success(snapshot) }
        mac.serve(name: "Candidate QA") { _, _, _ in "Unavailable" }
        try await waitUntil { mac.listeningPort(for: phoneID) != nil }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(mac.listeningPort(for: phoneID)))
        for _ in 0..<10 {
            do { _ = try await stranger.requestWidgetSnapshot(from: macID, endpoint: endpoint); XCTFail("A wrong key must not be answered") } catch {}
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let delivered = try await phone.requestWidgetSnapshot(from: macID, endpoint: endpoint)
        XCTAssertEqual(delivered, snapshot, "The paired phone is still admitted after failed handshakes")
    }
    func testPhoneRequestStartsAuthenticatedReceiverAndCarriesTouch() async throws {
        let key = try await approvedPairKey()
        let mac = TrustedConnections(ownID: "mac", lookup: { _ in key }, peers: { ["phone"] })
        let phone = TrustedConnections(ownID: "phone", lookup: { _ in key }, peers: { ["mac"] })
        defer { mac.shutdown(); phone.shutdown() }
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "QA")
        var liveSpeed = 4
        receiver.trackpadSpeedLevel = { liveSpeed }
        receiver.gesturePreferences = { var p = TrackpadGesturePreferences();p.enabled = true;return p }
        let shortcutDelivered = expectation(description:"shortcut over authenticated streaming session")
        var gestureGate = TrackpadGestureAdmission()
        let keyboard = expectation(description:"Unicode keyboard input over authenticated stream")
        let speedUpdates = expectation(description:"all speed levels over one live stream"); speedUpdates.expectedFulfillmentCount = 1
        let focus = KeyboardFocusReport(token:"fixture-field",kind:.editable,interaction:1,phoneIntent:true,region:CGRect(x:0.2,y:0.75,width:0.65,height:0.06))
        var keyboardGate = KeyboardAdmission()
        var speedDisplacement = 0.0
        var speedMoves = 0
        var keyboardPackets: [Int:Int] = [:]
        let rejection = expectation(description:"rejected keyboard input surfaces failure")
        let missingAck = expectation(description:"missing keyboard ack surfaces uncertainty without resend")
        let keyboardErrors = receiver.$keyboardError.sink { error in
            if error?.contains("focus or access changed") == true { rejection.fulfill() }
            if error?.contains("was not confirmed") == true { missingAck.fulfill() }
        }
        var keyboardSent = false
        let keyboardSubscription = receiver.$keyboardPresentation.sink { state in
            if state.visible && !keyboardSent {
                keyboardSent = true
                Task { @MainActor in
                    receiver.sendKeyboard(.text,text:"日本語 👨‍👩‍👧‍👦 e\u{301}")
                }
            }
        }
        let layoutApplied = expectation(description:"authenticated arrangement applies and reads back actual simulated layout")
        let layoutUndone = expectation(description:"authenticated undo restores simulated layout")
        let mainDisplay = PhoneDisplay(id:1,identity:"fixture-main",name:"Mac main display",frame:CGRect(x:0,y:0,width:1000,height:800),scale:2,rotation:0,mode:1,mirrored:false)
        let phoneDisplay = PhoneDisplay(id:2,identity:"fixture-phone",name:"Phone",frame:CGRect(x:1000,y:0,width:400,height:600),scale:2,rotation:0,mode:1,mirrored:false)
        var world = PhoneDisplayTopology(main:1,displays:[mainDisplay,phoneDisplay])
        let originalLayout = world
        var configurationCalls = 0,resetPackets = 0,arrangementStage = 0
        let arrangement = PhoneArrangementController(read:{world},configure:{ before,desired in
            XCTAssertEqual(world,before); world = desired; configurationCalls += 1
        },settleNanoseconds:0)
        let arrangementContext = PhoneArrangementController.Context(session:"fixture-stream",target:2,unavailable:nil)
        let arrangementCapability = receiver.$macSupportsArrangement.sink { supported in
            if supported { Task { @MainActor in receiver.watchPhoneArrangement(true) } }
        }
        let arrangementUpdates = receiver.$phoneArrangement.sink { report in
            guard let report else { return }
            if arrangementStage == 0 {
                arrangementStage = 1
                XCTAssertNotNil(PhoneArrangementGeometry.origin(.left,topology:report.topology,target:2))
                Task { @MainActor in receiver.arrangePhone(.left,revision:report.revision) }
            } else if arrangementStage == 1 && report.applied {
                arrangementStage = 2; XCTAssertTrue(report.canUndo)
                XCTAssertEqual(report.topology.displays[1].frame.minX,-400)
                XCTAssertEqual(report.topology.displays[0],mainDisplay)
                layoutApplied.fulfill()
                Task { @MainActor in receiver.arrangePhone(undo:true,revision:report.revision) }
            } else if arrangementStage == 2 && report.applied && !report.canUndo {
                arrangementStage = 3; XCTAssertEqual(report.topology,originalLayout); layoutUndone.fulfill()
            }
        }
        let stream = expectation(description: "authenticated stream hello")
        let userClosing = expectation(description:"explicit user disconnect announces closing")
        let input = expectation(description: "touch on authenticated stream")
        let relativeInput = expectation(description: "relative input carried by authenticated video session")
        let reset = expectation(description: "input reset carried by same secure session")
        var pointer = CGPoint(x: 95, y: 30)
        var posted: [CGEvent] = []
        let injector = InputInjector(displayID: CGMainDisplayID(), cursorProvider: { pointer },
            displaysProvider: { [CGRect(x:0,y:0,width:100,height:100), CGRect(x:100,y:0,width:100,height:100)] },
            post: { posted.append($0); pointer = $0.location })
        let inputSubscription = receiver.$macSupportsTrackpad.sink { supported in
            if supported {
                Task { @MainActor in
                    receiver.sendTrackpad(.dragBegan)
                    receiver.sendTrackpad(.move(20, 0))
                    receiver.resetInputs()
                    for level in 1...7 { liveSpeed = level; receiver.sendTrackpad(.move(1,0)) }
                    liveSpeed = 4
                }
            }
        }
        let video = expectation(description: "H264 delivered and receiver format decoded")
        let subscription = receiver.$videoSize.sink { size in
            if size.width == 640 && size.height == 360 { video.fulfill() }
        }
        let frame = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/paired-frame.h264"))
        var sender: NWConnection?
        var requests = 0
        var requestedPorts:[NWEndpoint.Port] = []
        func read(_ c: NWConnection) {
            c.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, error in
                guard error == nil, let header, header.count == 4 else { return }
                let count = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
                guard count > 0, count < 65536 else { return }
                c.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                    guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                    if object["type"] as? String == "hello" {
                        stream.fulfill()
                        let welcome = Data("{\"type\":\"welcome\",\"pv\":7,\"min\":1,\"trackpad\":true,\"keyboard\":true,\"displayArrangement\":true,\"shortcutGestures\":true}".utf8)
                        var welcomeLength = UInt32(welcome.count).bigEndian
                        var welcomePacket = Data(bytes: &welcomeLength, count: 4); welcomePacket.append(welcome)
                        c.send(content: welcomePacket, completion: .contentProcessed { _ in })
                        var length = UInt32(frame.count).bigEndian
                        var packet = Data(bytes: &length, count: 4); packet.append(frame)
                        c.send(content: packet, completion: .contentProcessed { _ in })
                        Task { @MainActor in receiver.sendTouch(phase: "began", x: 0.5, y: 0.5) }
                    }
                    if object["type"] as? String == "touch" { input.fulfill() }
                    if object["type"] as? String == WireMessage.closing { userClosing.fulfill() }
                    if object["type"] as? String == "trackpadGesture" {
                        let request = try! JSONDecoder().decode(TrackpadGestureRequest.self,from:data)
                        XCTAssertTrue(gestureGate.accept(request,authenticated:true,now:ProcessInfo.processInfo.systemUptime))
                        var keys:[CGEvent] = []
                        XCTAssertTrue(injector.handleGestureShortcut(request.shortcut,post:{keys.append($0)},secureInput:false))
                        XCTAssertEqual(keys.map(\.type),[.keyDown,.keyUp])
                        XCTAssertEqual(keys.first?.getIntegerValueField(.keyboardEventKeycode),126)
                        let ack = try! JSONSerialization.data(withJSONObject:["type":"trackpadGestureResult","id":request.id,"accepted":true])
                        var length = UInt32(ack.count).bigEndian
                        var packet = Data(bytes:&length,count:4);packet.append(ack)
                        c.send(content:packet,completion:.contentProcessed{_ in})
                        shortcutDelivered.fulfill()
                    }
                    if object["type"] as? String == PointerWire.sync { XCTFail("no pointer session without the Mac's capability") }
                    if object["type"] as? String == "trackpad" {
                        // This Mac's welcome offers no pointerAck: the legacy wire is unchanged.
                        XCTAssertNil(object["q"]); XCTAssertNil(object["n"]); XCTAssertNil(object["ex"]); XCTAssertNil(object["pid"])
                        let action = object["action"] as? String ?? ""
                        injector.handleTrackpad(action: action, dx: object["dx"] as? Double ?? 0, dy: object["dy"] as? Double ?? 0)
                        if action == "move" {
                            if speedMoves == 0 {
                                XCTAssertEqual(posted.last?.type, .leftMouseDragged)
                                XCTAssertEqual(posted.last?.location, CGPoint(x:95 + 20 * TrackpadSpeed.gains[TrackpadSpeed.defaultLevel-1],y:30))
                                relativeInput.fulfill()
                            } else {
                                // Socket backpressure may combine adjacent moves. Verify all
                                // seven live gains arrive exactly once in total, not packet count.
                                speedDisplacement += object["dx"] as? Double ?? 0
                                XCTAssertLessThanOrEqual(speedDisplacement,TrackpadSpeed.gains.reduce(0,+))
                                if speedDisplacement == TrackpadSpeed.gains.reduce(0,+) { speedUpdates.fulfill() }
                            }
                            speedMoves += 1
                        }
                    }
                    if object["type"] as? String == "phoneArrangement" {
                        let request = try! JSONDecoder().decode(PhoneArrangementRequest.self,from:data)
                        Task { @MainActor in
                            let report:PhoneArrangementReport
                            if request.action == .subscribe { report = arrangement.snapshot(arrangementContext) }
                            else if request.action == .unsubscribe { return }
                            else { report = await arrangement.handle(request,context:arrangementContext,stillCurrent:{true}) }
                            var response = try! JSONSerialization.jsonObject(with:JSONEncoder().encode(report)) as! [String:Any]
                            response["type"] = "phoneArrangementState"; response["requestID"] = request.requestID
                            let payload = try! JSONSerialization.data(withJSONObject:response)
                            var size = UInt32(payload.count).bigEndian
                            var packet = Data(bytes:&size,count:4); packet.append(payload)
                            c.send(content:packet,completion:.contentProcessed { _ in })
                        }
                    }
                    if object["type"] as? String == "keyboardInput" {
                        let command = try! JSONDecoder().decode(KeyboardCommand.self,from:data)
                        keyboardPackets[command.sequence,default:0] += 1
                        XCTAssertTrue(keyboardGate.accept(command,focus:focus,authenticated:true))
                        if command.sequence == 1 {
                            XCTAssertEqual(command.text,"日本語 👨‍👩‍👧‍👦 e\u{301}")
                            keyboard.fulfill()
                        }
                        if command.sequence < 3 { // Simulate uncertain or interrupted delivery for later keys.
                            let ack = try! JSONSerialization.data(withJSONObject:["type":"keyboardAck","sequence":command.sequence,"focus":command.focus,"accepted":command.sequence == 1])
                            var ackLength = UInt32(ack.count).bigEndian
                            var ackPacket = Data(bytes:&ackLength,count:4); ackPacket.append(ack)
                            c.send(content:ackPacket,completion:.contentProcessed { _ in })
                        }
                    }
                    if object["type"] as? String == "inputReset" {
                        injector.releaseAll(); resetPackets += 1
                        if resetPackets == 1 {
                            XCTAssertEqual(posted.last?.type, .leftMouseUp); reset.fulfill()
                            // A deliberate edit follows drag cleanup; do not race an
                            // automatic keyboard open against the drag that dismisses it.
                        var focusObject = try! JSONSerialization.jsonObject(with:JSONEncoder().encode(focus)) as! [String:Any]
                        focusObject["type"] = "keyboardFocus"
                        let focusData = try! JSONSerialization.data(withJSONObject:focusObject)
                        var focusLength = UInt32(focusData.count).bigEndian
                        var focusPacket = Data(bytes:&focusLength,count:4); focusPacket.append(focusData)
                        c.send(content:focusPacket,completion:.contentProcessed { _ in })

                        }
                    }
                    Task { @MainActor in read(c) }
                }
            }
        }
        let host = ScriptedStreamHost { endpoint in
            let unregistered = NWEndpoint.service(name:"not-registered-"+UUID().uuidString,type:"_duostream._tcp",domain:"local.",interface:nil)
            let direct = TrustedSessionRouting.initialEndpoint(phoneInitiated:true,verifiedEndpoint:endpoint,discoveryEndpoint:unregistered)
            XCTAssertEqual(direct,endpoint,"Do not replace an authenticated reachable address with unregistered Bonjour")
            let c = NWConnection(to: direct, using: PairedTransport.parameters(key: key, identity: TrustedConnections.identity("mac", "phone")))
            sender = c
            c.stateUpdateHandler = { if case .ready = $0 { Task { @MainActor in read(c) } } }
            c.start(queue: .main)
        }
        mac.serve(name: "QA Mac",retryableRejection:{$0 == TrustedConnections.receiverDiscoveryPending}) { peer, id, endpoint in
            requests += 1
            XCTAssertEqual(peer, "phone"); XCTAssertEqual(id, StreamReceiver.installID)
            if case .hostPort(_,let port) = endpoint {requestedPorts.append(port)}
            // Transient retry coverage (e.g. an older Mac's retryable refusal): the
            // phone retries on the same paired listener/port. Test-injected only.
            if requests < 3 {return TrustedConnections.receiverDiscoveryPending}
            // Production decision, with NO reverse legacy `_opensidecar` record.
            return PhoneConnectRouting.handle(host: host, peer: peer, receiverID: id, endpoint: endpoint)
        }
        // Real Bonjour discovery of the persistent trusted service, with no
        // first-pairing advertiser/window and no Mac-side Connect interaction.
        XCTAssertFalse(PairingDiscovery.shared.isAdvertising)
        phone.browse(receiver: receiver)
        for _ in 0..<250 {
            if phone.result(for: "mac") != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(phone.result(for: "mac"), phone.status)
        XCTAssertEqual(phone.availabilityLabel(for: "mac"), "Ready to connect")
        phone.connectAfterPairing("mac", receiver: receiver)
        phone.connectPeer("mac")
        await fulfillment(of: [stream, input, video, relativeInput, reset, speedUpdates, keyboard, layoutApplied, layoutUndone], timeout: 8)
        for _ in 0..<50 {
            if receiver.keyboardPendingCount == 0 { break }
            try await Task.sleep(nanoseconds:20_000_000)
        }
        XCTAssertEqual(receiver.keyboardPendingCount,0)
        XCTAssertEqual(configurationCalls,2)
        XCTAssertNil(receiver.keyboardError)
        XCTAssertTrue(receiver.macSupportsShortcutGestures)
        receiver.sendTrackpad(.swipe(4,.up))
        await fulfillment(of:[shortcutDelivered],timeout:3)
        for _ in 0..<50 {
            if receiver.gestureStatus?.hasPrefix("Shortcut sent") == true { break }
            try await Task.sleep(nanoseconds:20_000_000)
        }
        XCTAssertTrue(receiver.gestureStatus?.hasPrefix("Shortcut sent") == true)
        XCTAssertEqual(requests, 3, "Two explicit transient rejections, then one accepted session; repeated taps add no requests")
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(host.starts.first?.viaLegacy, false, "authenticated endpoint, no reverse Bonjour")
        XCTAssertEqual(host.starts.first?.peer, "phone")
        XCTAssertEqual(host.starts.first?.receiverID, StreamReceiver.installID)
        XCTAssertEqual(host.bindings[StreamReceiver.installID], "phone")
        XCTAssertEqual(host.logs, ["trusted request: route connect(authenticated-endpoint)"])
        XCTAssertEqual(Set(requestedPorts).count,1,"Retries preserve one paired listener/port, avoiding route/session churn")
        receiver.sendKeyboard(.enter)
        await fulfillment(of:[rejection],timeout:5)
        XCTAssertFalse(receiver.keyboardPresentation.visible)
        receiver.showPhoneKeyboard(); receiver.sendKeyboard(.backspace)
        await fulfillment(of:[missingAck],timeout:5)
        XCTAssertFalse(receiver.keyboardPresentation.visible)
        XCTAssertEqual(receiver.keyboardPendingCount,0)
        XCTAssertEqual(keyboardPackets,[1:1,2:1,3:1],"An uncertain key must never be resent automatically")
        receiver.showPhoneKeyboard(); receiver.sendKeyboard(.text,text:"pending")
        XCTAssertEqual(receiver.keyboardPendingCount,1)
        receiver.resetPhoneKeyboardSession() // exact cleanup invoked by socket adoption, even without connected=false
        XCTAssertEqual(receiver.keyboardPendingCount,0)
        XCTAssertFalse(receiver.macSupportsKeyboard); XCTAssertNil(receiver.keyboardPresentation.focus)
        XCTAssertTrue(receiver.keyboardError?.contains("Connection changed") == true)
        receiver.sendTrackpad(.dragBegan)
        let userDisconnected = expectation(description:"user disconnect completes and returns to selection")
        receiver.disconnectForUser { userDisconnected.fulfill() }
        await fulfillment(of:[userClosing,userDisconnected],timeout:5)
        XCTAssertFalse(receiver.connected)
        XCTAssertFalse(receiver.pairedSession)
        XCTAssertFalse(receiver.keyboardPresentation.visible)
        XCTAssertEqual(posted.last?.type,.leftMouseUp,"Disconnect releases the owned drag before closing")
        subscription.cancel(); inputSubscription.cancel(); keyboardSubscription.cancel(); keyboardErrors.cancel(); arrangementCapability.cancel(); arrangementUpdates.cancel()
        sender?.cancel(); phone.cancel()
        let stopped = expectation(description: "receiver stopped")
        receiver.stop { stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 5)
    }
}
