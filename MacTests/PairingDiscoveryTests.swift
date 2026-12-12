import XCTest
import AppKit
import Combine
import Network
import CryptoKit
import dnssd

@MainActor
final class PairingDiscoveryTests: XCTestCase {
    func testEmptyGuidanceDoesNotDiagnosePermissionDenial() {
        XCTAssertTrue(DiscoveryGuidance.noPairableMac.contains("1.0.3 (6)"))
        XCTAssertTrue(DiscoveryGuidance.noPairableMac.contains("Pair a phone"))
        XCTAssertTrue(DiscoveryGuidance.noPairableMac.contains("USB cable alone"))
        XCTAssertTrue(DiscoveryGuidance.noPairableMac.contains("does not prove permission was denied"))
    }
    func testOnlyPolicyDenialGetsConfirmedPermissionGuidance() {
        let denied = DiscoveryGuidance.failure(.dns(Int32(kDNSServiceErr_PolicyDenied)), on: .phone)
        XCTAssertTrue(denied.contains("iOS denied"))
        let unknown = DiscoveryGuidance.failure(.posix(.ENETDOWN), on: .phone)
        XCTAssertTrue(unknown.contains("cause is not confirmed"))
        XCTAssertFalse(unknown.contains("iOS denied"))
        XCTAssertTrue(DiscoveryGuidance.failure(.dns(Int32(kDNSServiceErr_PolicyDenied)), on: .mac).contains("macOS denied"))
    }
    func testDiagnosticsIncludesActualLocalVersionWithoutPeerSecrets() {
        XCTAssertEqual(DiscoveryGuidance.localVersion(["CFBundleShortVersionString":"1.0", "CFBundleVersion":"6"]), "1.0 (6)")
        let discovery = PairingDiscovery()
        XCTAssertTrue(discovery.diagnostics.contains("_duopair._tcp / local."))
        XCTAssertFalse(discovery.isAdvertising)
    }
    func testRetryAndStopDiscardOldBrowserCallbacks() async throws {
        let discovery = PairingDiscovery(hintDelay: 0.02)
        discovery.browse(); discovery.browse(); discovery.stop()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(discovery.browserState, "Not searching")
        XCTAssertTrue(discovery.macs.isEmpty)
        XCTAssertFalse(discovery.isAdvertising)
    }
    func testActualBonjourAdvertisementIsFoundThenRemoved() async throws {
        let mac = PairingDiscovery()
        let phone = PairingDiscovery(hintDelay: 0.02)
        defer { mac.stop(); phone.stop() }
        let name = "Duo Discovery QA " + UUID().uuidString.prefix(8)
        phone.browse()
        mac.advertise(name: name)
        XCTAssertFalse(mac.isAdvertising, "Starting a listener does not mean Bonjour registration succeeded")
        func found() -> Bool {
            phone.macs.contains { if case .service(let n, let type, let domain, _) = $0.endpoint {
                return n == name && type == PairingDiscovery.service && domain == PairingDiscovery.domain
            }; return false }
        }
        for _ in 0..<250 {
            if mac.isAdvertising && found() { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(mac.isAdvertising, mac.diagnostics + " " + mac.status)
        XCTAssertTrue(found(), phone.diagnostics + " " + phone.status)
        mac.stop()
        for _ in 0..<150 {
            if !found() { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(found(), "Discovery loss must remove the pairing row")
        XCTAssertFalse(mac.isAdvertising)
    }
    func testNearbyQRCodeReachesThePairingListenerWithoutBonjour() async throws {
        let mac = PairingDiscovery(watchesPath: false)
        let phone = PairingDiscovery(watchesPath: false)
        defer { phone.cancelPairing(); mac.stop(); phone.stop() }
        mac.advertise(name: "Duo QR QA " + UUID().uuidString.prefix(8), persistent: true)
        for _ in 0..<250 where mac.listenerPort == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        let port = try XCTUnwrap(mac.listenerPort, mac.diagnostics)
        let invite = try XCTUnwrap(LocalPairingInvite(LocalPairingInvite(name: "QA Mac", port: port, hosts: ["127.0.0.1"])!.text))
        XCTAssertTrue(phone.macs.isEmpty, "The phone never browsed, so only the QR address can reach the Mac")
        var macStarted = false
        let watch = mac.$isPairing.sink { if $0 { macStarted = true } }
        defer { watch.cancel() }
        XCTAssertTrue(phone.pair(invite: invite, name: "QA Phone", localAddresses: ["127.0.0.1"]))
        XCTAssertTrue(phone.isPairing)
        for _ in 0..<250 where !macStarted { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(macStarted, "The Mac must accept the directly dialed pairing connection. mac=\(mac.status) phone=\(phone.status)")
    }
    func testReturningToMacKeepsTheDisplayedQRReachable() async throws {
        let mac = PairingDiscovery(watchesPath: false)
        defer { mac.stop() }
        mac.advertise(name: "SideExtend QR " + UUID().uuidString.prefix(6), persistent: true)
        for _ in 0..<250 where !mac.isAdvertising || mac.listenerPort == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let port = try XCTUnwrap(mac.listenerPort.flatMap(NWEndpoint.Port.init(rawValue:)))
        mac.recover() // Called when the owner brings the QR window to the front.
        XCTAssertTrue(mac.isAdvertising, "Returning to an open Mac must not withdraw its healthy advertisement")
        let phone = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { phone.cancel() }
        phone.start(queue: .main)
        for _ in 0..<75 where !mac.isPairing { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(mac.isPairing, "The address in the displayed QR must still reach the Mac")
    }
    func testPairingWindowClosesWithoutLeavingAnAdvertisedListener() async throws {
        let mac = PairingDiscovery(pairingWindow: 0.1)
        defer { mac.stop() }
        mac.advertise(name: "Duo Short Window " + UUID().uuidString.prefix(6))
        for _ in 0..<250 {
            if mac.status.contains("Pairing window closed") { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(mac.isAdvertising)
        XCTAssertTrue(mac.status.contains("Pairing window closed"), mac.status)
    }

    private func waitFor(timeout: TimeInterval = 6, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition())
    }

    func testVisibilityPersistsAndCancelsPendingPairingWhenTurnedOff() async throws {
        let suite = "SideExtend.nearby-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let name = "Visibility QA " + String(UUID().uuidString.prefix(8))
        let macPeer = TestPeer(id: "visibility-hidden-mac", didSave: { _ in XCTFail("Mac never approved this pairing") })
        let phonePeer = TestPeer(id: "visibility-hidden-phone", didSave: { _ in XCTFail("Phone never received approval") })
        let mac = macPeer.discovery
        let relaunched = PairingDiscovery(watchesPath: false)
        let phone = phonePeer.discovery
        defer { phone.stop(); mac.stop(); relaunched.stop() }
        func result() -> NWBrowser.Result? {
            phone.macs.first { if case .service(let host, _, _, _) = $0.endpoint { return host == name }; return false }
        }
        phone.browse()
        mac.restoreNearbyVisibility(name: name, defaults: defaults)
        try await waitFor { mac.isAdvertising && mac.listenerPort != nil && result() != nil }
        let port = try XCTUnwrap(mac.listenerPort.flatMap(NWEndpoint.Port.init(rawValue:)))
        mac.recover(afterNetworkChange: true)
        XCTAssertFalse(mac.isAdvertising)
        XCTAssertEqual(mac.listenerPort, port.rawValue)
        try await waitFor { mac.isAdvertising && result() != nil }
        XCTAssertEqual(mac.listenerPort, port.rawValue)
        XCTAssertTrue(phone.pair(with: try XCTUnwrap(result()), name: "QA Phone") { _, _ in XCTFail("Cancelled pairing completed") })
        try await waitFor { macPeer.coordinator.prompt != nil && phonePeer.coordinator.prompt != nil }
        phonePeer.coordinator.approve()
        mac.setNearbyVisibility(false, name: name, defaults: defaults)
        XCTAssertEqual(mac.advertisement, .off)
        XCTAssertNil(mac.listenerPort)
        XCTAssertFalse(mac.isPairing)
        XCTAssertNil(macPeer.coordinator.prompt)
        mac.recover()
        relaunched.restoreNearbyVisibility(name: name, defaults: defaults)
        relaunched.recover()
        try await waitFor { result() == nil && phonePeer.coordinator.prompt == nil }
        XCTAssertEqual(relaunched.advertisement, .off)
        XCTAssertNil(relaunched.listenerPort)
        let staleInvite = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { staleInvite.cancel() }
        let refused = expectation(description: "previous QR cannot open a new pairing")
        staleInvite.stateUpdateHandler = { state in
            switch state {
            case .waiting(.posix(.ECONNREFUSED)), .failed(.posix(.ECONNREFUSED)):
                staleInvite.cancel()
                refused.fulfill()
            default: break
            }
        }
        staleInvite.start(queue: .main)
        await fulfillment(of: [refused], timeout: 4)
        relaunched.setNearbyVisibility(true, name: name, defaults: defaults)
        try await waitFor { relaunched.isAdvertising && result() != nil }
    }

    func testQRKeepsAcceptingWhenBonjourRegistrationDoesNotComplete() async throws {
        var attempts = 0
        var address = "192.0.2.12"
        let mac = PairingDiscovery(watchesPath: false, readinessTimeout: 0.3,
                                   publishService: { _, _ in attempts += 1 }, inviteHosts: { [address] })
        defer { mac.stop() }
        mac.advertise(name: "No Bonjour QA", persistent: true)
        try await waitFor { mac.advertisement == .qrOnly }
        let port = try XCTUnwrap(mac.listenerPort.flatMap(NWEndpoint.Port.init(rawValue:)))
        XCTAssertEqual(mac.nearbyInvite?.hosts, [address])
        address = "198.51.100.21"
        mac.recover(afterNetworkChange: true)
        XCTAssertEqual(mac.advertisement, .qrOnly)
        XCTAssertEqual(mac.nearbyInvite?.hosts, [address])
        try await waitFor { attempts > 1 }
        XCTAssertFalse(mac.isAdvertising)
        XCTAssertFalse(mac.registrationBlocked)
        XCTAssertEqual(mac.listenerPort, port.rawValue)
        let phone = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { phone.cancel() }
        phone.start(queue: .main)
        try await waitFor { mac.isPairing }
    }

    @MainActor private struct TestPeer {
        let coordinator: PairingApprovalCoordinator
        let discovery: PairingDiscovery

        init(id: String, exchangeTimeout: TimeInterval = 60, didSave: @escaping (Data) -> Void) {
            let coordinator = PairingApprovalCoordinator(ownID: id, alreadyTrusted: { _ in false },
                save: { key, _ in didSave(key.withUnsafeBytes { Data($0) }) })
            self.coordinator = coordinator
            discovery = PairingDiscovery(watchesPath: false, exchangeTimeout: exchangeTimeout,
                inviteHosts: { ["127.0.0.1"] }, pairingID: { id }, makeExchange: { connection, name, initiator in
                PairingExchange(connection: connection, coordinator: coordinator, ownID: id, name: name, initiator: initiator)
            })
        }
    }

    func testNewPhoneFindsMacAndTrustsItOnlyAfterBothCodesAreApproved() async throws {
        let name = "Nearby QA " + String(UUID().uuidString.prefix(8))
        var macKey: Data?, phoneKey: Data?
        let mac = TestPeer(id: "visibility-qa-mac", didSave: { macKey = $0 })
        let phone = TestPeer(id: "visibility-qa-phone", didSave: { phoneKey = $0 })
        defer { phone.discovery.stop(); mac.discovery.stop() }
        mac.discovery.advertise(name: name, persistent: true)
        phone.discovery.browse()
        func result() -> NWBrowser.Result? {
            phone.discovery.macs.first { if case .service(let host, _, _, _) = $0.endpoint { return host == name }; return false }
        }
        try await waitFor { result() != nil }
        var approvedPeer: String?
        XCTAssertTrue(phone.discovery.pair(with: try XCTUnwrap(result()), name: "QA Phone") { peer, _ in approvedPeer = peer })
        try await waitFor { mac.coordinator.prompt != nil && phone.coordinator.prompt != nil }
        XCTAssertEqual(mac.coordinator.prompt?.code, phone.coordinator.prompt?.code)
        phone.coordinator.approve()
        XCTAssertNil(macKey); XCTAssertNil(phoneKey); XCTAssertNil(approvedPeer)
        mac.coordinator.approve()
        try await waitFor { approvedPeer != nil }
        XCTAssertEqual(approvedPeer, "visibility-qa-mac")
        XCTAssertNotNil(macKey); XCTAssertEqual(macKey, phoneKey)
        XCTAssertTrue(mac.discovery.isAdvertising)
    }

    func testFreshPhoneCanPairFromMacQRCodeWithoutAnyBonjourResult() async throws {
        try await verifyFreshPairingWithoutBonjour { LocalPairingInvite($0.text) }
    }

    func testFreshPhoneCanTypeTheMacPairingCodeWithoutAnyBonjourResult() async throws {
        try await verifyFreshPairingWithoutBonjour { LocalPairingInvite(manualCode: $0.manualCode) }
    }

    func testScannedQRCanReachBonjourWhenItsNumericPortIsStale() async throws {
        let serviceName = "SideExtend QR Route QA " + String(UUID().uuidString.prefix(8))
        let macID = UUID().uuidString
        var macKey: Data?, phoneKey: Data?, pairedMac: String?
        let mac = TestPeer(id: macID, didSave: { macKey = $0 })
        let phone = TestPeer(id: UUID().uuidString, didSave: { phoneKey = $0 })
        let approval = PairingApprovalWindow(pairing: mac.coordinator)
        defer {
            withExtendedLifetime(approval) {}
            phone.discovery.stop(); mac.discovery.stop()
        }
        mac.discovery.advertise(name: serviceName, persistent: true)
        try await waitFor { mac.discovery.isAdvertising }
        XCTAssertEqual(mac.discovery.nearbyInvite?.nearbyService?.name, serviceName)
        XCTAssertEqual(mac.discovery.nearbyInvite?.nearbyService?.macID, macID)
        let oldPort = try closedLoopbackPort()
        let addressOnly = try XCTUnwrap(LocalPairingInvite(name: serviceName, port: oldPort, hosts: ["127.0.0.1"]))
        var scanned = try XCTUnwrap(URLComponents(string: addressOnly.text))
        scanned.queryItems?.append(contentsOf: [.init(name: "s", value: serviceName), .init(name: "id", value: macID)])
        let invite = try XCTUnwrap(scanned.string.flatMap { LocalPairingInvite($0) })
        XCTAssertTrue(phone.discovery.pair(invite: invite, name: "New QA Phone", localAddresses: ["127.0.0.1"]) { peer, _ in
            pairedMac = peer
        })
        try await waitFor { !phone.discovery.isPairing || phone.coordinator.prompt != nil }
        guard let code = phone.coordinator.prompt?.code else {
            return XCTFail("The scanned code never reached the Mac approval: \(phone.discovery.status)")
        }
        try await waitFor { mac.coordinator.prompt != nil }
        XCTAssertEqual(mac.coordinator.prompt?.code, code)
        XCTAssertTrue(NSApp.windows.contains { $0.identifier == PairingApprovalWindow.identifier && $0.isVisible })
        phone.coordinator.approve()
        XCTAssertNil(macKey)
        XCTAssertNil(phoneKey)
        mac.coordinator.approve()
        try await waitFor { pairedMac != nil }
        XCTAssertEqual(pairedMac, macID)
        XCTAssertNotNil(macKey)
        XCTAssertEqual(macKey, phoneKey)
    }

    func testQRRejectsABonjourServiceThatIdentifiesAsADifferentMac() async throws {
        let name = "SideExtend QR Identity QA " + UUID().uuidString.prefix(8)
        let mac = TestPeer(id: UUID().uuidString, didSave: { _ in XCTFail("The wrong Mac must never pair") })
        let phone = TestPeer(id: UUID().uuidString, didSave: { _ in XCTFail("The wrong Mac must never pair") })
        defer { phone.discovery.stop(); mac.discovery.stop() }
        mac.discovery.advertise(name: name, persistent: true)
        try await waitFor { mac.discovery.isAdvertising }
        let service = try XCTUnwrap(LocalPairingInvite.NearbyService(name: name, macID: UUID().uuidString))
        let invite = try XCTUnwrap(LocalPairingInvite(name: name, port: try XCTUnwrap(mac.discovery.listenerPort),
                                                      hosts: ["127.0.0.1"], nearbyService: service))
        XCTAssertTrue(phone.discovery.pair(invite: invite, name: "QA Phone", localAddresses: []))
        try await waitFor { phone.discovery.lastFailure != nil }
        XCTAssertNil(phone.coordinator.prompt)
        XCTAssertEqual(phone.discovery.lastFailure, PairingExchange.ExchangeError.invalidMessage.localizedDescription)
    }

    func testOpenMacQRSheetKeepsOneApprovalAndClosingItShowsThePanel() async throws {
        let app = NSApplication.shared
        let mac = TestPeer(id: UUID().uuidString, didSave: { _ in XCTFail("This check does not approve") })
        let phone = TestPeer(id: UUID().uuidString, didSave: { _ in XCTFail("This check does not approve") })
        let approval = PairingApprovalWindow(pairing: mac.coordinator)
        defer { withExtendedLifetime(approval) {}; phone.discovery.stop(); mac.discovery.stop() }
        mac.coordinator.showsApprovalInPairingSheet = true
        mac.discovery.advertise(name: "SideExtend Inline QA " + UUID().uuidString.prefix(8), persistent: true)
        try await waitFor { mac.discovery.isAdvertising }
        let invite = try XCTUnwrap(mac.discovery.nearbyInvite)
        XCTAssertTrue(phone.discovery.pair(invite: invite, name: "QA Phone", localAddresses: []))
        try await waitFor { mac.coordinator.prompt != nil && phone.coordinator.prompt != nil }
        let prompt = try XCTUnwrap(mac.coordinator.prompt)
        XCTAssertEqual(prompt.code, phone.coordinator.prompt?.code)
        func standaloneIsVisible() -> Bool {
            app.windows.contains { $0.identifier == PairingApprovalWindow.identifier && $0.isVisible }
        }
        XCTAssertFalse(standaloneIsVisible())
        mac.coordinator.showsApprovalInPairingSheet = false
        XCTAssertTrue(standaloneIsVisible())
        XCTAssertEqual(mac.coordinator.prompt?.id, prompt.id)
    }

    private func verifyFreshPairingWithoutBonjour(_ receive: (LocalPairingInvite) -> LocalPairingInvite?) async throws {
        let app = NSApplication.shared
        let macID = UUID().uuidString
        var macKey: Data?, phoneKey: Data?, pairedMac: String?, contactedAddress: String?
        let macApproval = PairingApprovalCoordinator(ownID: macID, alreadyTrusted: { _ in false },
            save: { key, _ in macKey = key.withUnsafeBytes { Data($0) } })
        let approvalWindow = PairingApprovalWindow(pairing: macApproval)
        func visibleApproval() -> NSWindow? {
            app.windows.first { $0.identifier == PairingApprovalWindow.identifier && $0.isVisible }
        }
        defer { withExtendedLifetime(approvalWindow) {} }
        let mac = PairingDiscovery(watchesPath: false, readinessTimeout: 0.2,
            publishService: { _, _ in }, inviteHosts: { ["127.0.0.1", "::1"] },
            makeExchange: { connection, name, initiator in
                PairingExchange(connection: connection, coordinator: macApproval, ownID: macID, name: name, initiator: initiator)
            })
        let phone = TestPeer(id: UUID().uuidString, didSave: { phoneKey = $0 })
        defer { phone.discovery.stop(); mac.stop() }
        mac.advertise(name: "Local QR QA", persistent: true)
        try await waitFor { mac.advertisement == .qrOnly }
        XCTAssertFalse(mac.isAdvertising)
        XCTAssertTrue(phone.discovery.macs.isEmpty)
        XCTAssertNil(phoneKey)
        let invite = try XCTUnwrap(mac.nearbyInvite)
        let parsed = try XCTUnwrap(receive(invite))
        XCTAssertFalse(app.isActive, "Test the same behavior when the host is in the background")
        XCTAssertNil(visibleApproval())
        XCTAssertTrue(phone.discovery.pair(invite: parsed, name: "New QA Phone", localAddresses: ["127.0.0.1"]) { peer, address in
            pairedMac = peer
            contactedAddress = address
        })
        try await waitFor { macApproval.prompt != nil && phone.coordinator.prompt != nil }
        XCTAssertNotNil(visibleApproval(), "A background host with no workspace must show an approval window")
        XCTAssertFalse(app.isActive, "The pairing window must appear without needing app activation")
        XCTAssertEqual(try XCTUnwrap(macApproval.prompt?.code), try XCTUnwrap(phone.coordinator.prompt?.code))
        phone.coordinator.approve()
        XCTAssertNil(macKey); XCTAssertNil(phoneKey)
        macApproval.approve()
        try await waitFor { pairedMac != nil }
        XCTAssertEqual(pairedMac, macID)
        XCTAssertTrue(parsed.hosts.contains(try XCTUnwrap(contactedAddress)))
        XCTAssertNotNil(macKey); XCTAssertEqual(macKey, phoneKey)
        XCTAssertNil(visibleApproval(), "Completing the pairing must dismiss the approval window")
        XCTAssertTrue(phone.discovery.macs.isEmpty)
    }

    func testExpiredApprovalClearsBothPromptsAndRetryPairsFromTheSameQR() async throws {
        var macKey: Data?, phoneKey: Data?, pairedPeer: String?
        let macID = UUID().uuidString
        let mac = TestPeer(id: macID) { macKey = $0 }
        let phone = TestPeer(id: UUID().uuidString, exchangeTimeout: 1) { phoneKey = $0 }
        defer { phone.discovery.stop(); mac.discovery.stop() }
        mac.discovery.advertise(name: "Retry QA", persistent: true)
        try await waitFor { mac.discovery.listenerPort != nil }
        let invite = try XCTUnwrap(LocalPairingInvite(name: "Retry QA", port: try XCTUnwrap(mac.discovery.listenerPort),
                                                      hosts: ["127.0.0.1", "::1"]))
        XCTAssertTrue(phone.discovery.pair(invite: invite, name: "QA Phone", localAddresses: ["127.0.0.1"]) { peer, _ in
            pairedPeer = peer
        })
        try await waitFor { phone.coordinator.prompt != nil && mac.coordinator.prompt != nil }
        let firstPrompt = try XCTUnwrap(phone.coordinator.prompt?.id)
        phone.coordinator.approve()
        try await waitFor { !phone.discovery.isPairing && !mac.discovery.isPairing }
        XCTAssertNil(phone.coordinator.prompt); XCTAssertNil(mac.coordinator.prompt)
        XCTAssertNil(macKey); XCTAssertNil(phoneKey); XCTAssertNil(pairedPeer)
        let failure = try XCTUnwrap(phone.discovery.lastFailure)
        XCTAssertEqual(failure, PairingExchange.ExchangeError.approvalExpired.localizedDescription)
        XCTAssertEqual(PhoneErrorCopy.summary(failure), failure)

        XCTAssertTrue(phone.discovery.retryPairing())
        try await waitFor { phone.coordinator.prompt != nil && mac.coordinator.prompt != nil }
        XCTAssertNotEqual(phone.coordinator.prompt?.id, firstPrompt)
        XCTAssertFalse(phone.coordinator.localApproved)
        XCTAssertEqual(phone.coordinator.prompt?.code, mac.coordinator.prompt?.code)
        mac.coordinator.approve()
        XCTAssertNil(macKey); XCTAssertNil(phoneKey)
        phone.coordinator.approve()
        try await waitFor { pairedPeer != nil }
        XCTAssertEqual(pairedPeer, macID)
        XCTAssertNotNil(macKey); XCTAssertEqual(macKey, phoneKey)
        XCTAssertNil(phone.discovery.lastFailure)
        XCTAssertFalse(phone.discovery.retryPairing())
    }

    func testUnreachableQRAddressFallsBackToTheNextOne() async throws {
        let mac = TestPeer(id: "visibility-qa-mac", didSave: { _ in })
        let phone = TestPeer(id: "visibility-qa-phone", didSave: { _ in })
        defer { mac.discovery.stop(); phone.discovery.stop() }
        mac.discovery.advertise(name: "Address QA", persistent: true)
        try await waitFor { mac.discovery.listenerPort != nil }
        let invite = try XCTUnwrap(LocalPairingInvite(name: "Address QA", port: try XCTUnwrap(mac.discovery.listenerPort),
                                                      hosts: ["192.0.2.1", "127.0.0.1"]))
        var host: String?
        XCTAssertTrue(phone.discovery.pair(invite: invite, name: "QA Phone", localAddresses: ["192.0.2.50"]) { _, address in host = address })
        try await waitFor(timeout: 15) { mac.coordinator.prompt != nil && phone.coordinator.prompt != nil }
        phone.coordinator.approve()
        XCTAssertNil(host)
        mac.coordinator.approve()
        try await waitFor { host != nil }
        XCTAssertEqual(host, "127.0.0.1")
    }

    /// A loopback port number released after binding, so a dial is refused like a stale QR port.
    /// (macOS silently drops a SYN to a port that is bound but not listening.)
    private func closedLoopbackPort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound, address.sin_port != 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        return UInt16(bigEndian: address.sin_port)
    }

    func testClosedPortOnAQRAddressIsReportedWhenTheOtherAddressesFailBeforeConnecting() async throws {
        let closedPort = try closedLoopbackPort()
        let phone = TestPeer(id: UUID().uuidString, exchangeTimeout: 1, didSave: { _ in XCTFail("Nothing was approved") })
        defer { phone.discovery.stop() }
        let stale = try XCTUnwrap(LocalPairingInvite(name: "Stale QA", port: closedPort, hosts: ["127.0.0.1", "192.0.2.1"]))
        XCTAssertTrue(phone.discovery.pair(invite: stale, name: "QA Phone", localAddresses: ["127.0.0.1"]) { _, _ in
            XCTFail("A closed port cannot pair")
        })
        try await waitFor(timeout: 8) { !phone.discovery.isPairing }
        XCTAssertNil(phone.coordinator.prompt)
        XCTAssertEqual(phone.discovery.lastFailure, PairingExchange.ExchangeError.pairingPortClosed.localizedDescription)

        // The refusal belongs to that QR attempt only.
        let unreachable = try XCTUnwrap(LocalPairingInvite(name: "Unreachable QA", port: closedPort, hosts: ["192.0.2.1"]))
        XCTAssertTrue(phone.discovery.pair(invite: unreachable, name: "QA Phone", localAddresses: ["127.0.0.1"]))
        try await waitFor(timeout: 8) { !phone.discovery.isPairing }
        let failure = try XCTUnwrap(phone.discovery.lastFailure)
        XCTAssertNotEqual(failure, PairingExchange.ExchangeError.pairingPortClosed.localizedDescription)
    }

    func testRefusedQRAddressStillFallsBackToAnotherInterfaceThatReachesTheMac() async throws {
        let macID = UUID().uuidString
        var macKey: Data?, phoneKey: Data?, host: String?, macExchange: PairingExchange?
        let macApproval = PairingApprovalCoordinator(ownID: macID, alreadyTrusted: { _ in false },
            save: { key, _ in macKey = key.withUnsafeBytes { Data($0) } })
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv6(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        defer { macExchange?.cancel(); listener.cancel() }
        listener.newConnectionHandler = { connection in
            Task { @MainActor in
                guard macExchange == nil else { return connection.cancel() }
                let exchange = PairingExchange(connection: connection, coordinator: macApproval, ownID: macID,
                                               name: "IPv6 QA Mac", initiator: false)
                macExchange = exchange
                exchange.start()
            }
        }
        listener.start(queue: .main)
        try await waitFor { listener.port != nil && listener.state == .ready }
        let port = try XCTUnwrap(listener.port)
        let refused = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { refused.cancel() }
        let refusedOnIPv4 = expectation(description: "the IPv4 loopback address refuses the Mac's IPv6-only port")
        refused.stateUpdateHandler = { state in
            switch state {
            case .waiting(.posix(.ECONNREFUSED)), .failed(.posix(.ECONNREFUSED)):
                refused.stateUpdateHandler = nil
                refusedOnIPv4.fulfill()
            default: break
            }
        }
        refused.start(queue: .main)
        await fulfillment(of: [refusedOnIPv4], timeout: 4)

        let phone = TestPeer(id: UUID().uuidString, didSave: { phoneKey = $0 })
        defer { phone.discovery.stop() }
        let invite = try XCTUnwrap(LocalPairingInvite(name: "IPv6 QA", port: port.rawValue, hosts: ["127.0.0.1", "::1"]))
        XCTAssertTrue(phone.discovery.pair(invite: invite, name: "QA Phone", localAddresses: ["127.0.0.1"]) { _, address in host = address })
        try await waitFor { macApproval.prompt != nil && phone.coordinator.prompt != nil }
        XCTAssertEqual(macApproval.prompt?.code, phone.coordinator.prompt?.code)
        phone.coordinator.approve()
        XCTAssertNil(macKey); XCTAssertNil(phoneKey)
        macApproval.approve()
        try await waitFor { host != nil }
        XCTAssertEqual(host, "::1")
        XCTAssertNotNil(macKey); XCTAssertEqual(macKey, phoneKey)
        XCTAssertNil(phone.discovery.lastFailure)
    }

    // MARK: Peer-to-peer Wi-Fi (AWDL), for access points that isolate clients

    private func requirePeerToPeerWiFi() throws {
        try XCTSkipIf(if_nametoindex("awdl0") == 0, "This Mac has no peer-to-peer Wi-Fi interface (Wi-Fi off?)")
    }

    private func onPeerToPeerWiFi(_ result: NWBrowser.Result) -> Bool {
        result.interfaces.contains { $0.name.hasPrefix("awdl") && $0.type == .wifi }
    }

    func testPairedWiFiServiceIsOfferedOverPeerToPeerWiFi() async throws {
        try requirePeerToPeerWiFi()
        let name = "SideExtend P2P QA " + UUID().uuidString.prefix(8)
        let listener = try NWListener(using: PairedTransport.parameters(key: SymmetricKey(size: .bits256), identity: "mac:phone"))
        listener.service = .init(name: name, type: PairedTransport.serviceType)
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .main)
        let browser = BonjourBrowser(type: PairedTransport.serviceType, txt: false, peerToPeer: true, watchesPath: false)
        var found: NWBrowser.Result?
        browser.onResults = { results in
            found = results.first { if case .service(let n, _, _, _) = $0.endpoint { return n == name }; return false }
        }
        browser.start()
        defer { browser.cancel(); listener.cancel() }
        try await waitFor(timeout: 8) { found.map(self.onPeerToPeerWiFi) == true }
    }

    func testNearbyPairingIsDiscoverableOverPeerToPeerWiFi() async throws {
        try requirePeerToPeerWiFi()
        let name = "SideExtend P2P Pair QA " + UUID().uuidString.prefix(8)
        let mac = PairingDiscovery(watchesPath: false)
        let phone = PairingDiscovery(watchesPath: false)
        defer { phone.stop(); mac.stop() }
        mac.advertise(name: name, persistent: true)
        phone.browse()
        func result() -> NWBrowser.Result? {
            phone.macs.first { if case .service(let n, _, _, _) = $0.endpoint { return n == name }; return false }
        }
        try await waitFor(timeout: 8) { result().map(self.onPeerToPeerWiFi) == true }
    }
}
