import XCTest

final class LocalPairingInviteTests: XCTestCase {
    func testCodeRoundTripsAndKeepsOnlyIPAddresses() throws {
        let invite = try XCTUnwrap(LocalPairingInvite(name: "Studio Mac", port: 52011,
                                                      hosts: ["192.168.1.20", "not-a-host", "fd00::2"]))
        XCTAssertEqual(invite.hosts, ["192.168.1.20", "fd00::2"])
        XCTAssertEqual(LocalPairingInvite(invite.text), invite)
        XCTAssertTrue(invite.text.hasPrefix("sideextend://pair-local?"))
    }

    func testRejectsOtherCodesAndMissingParts() {
        XCTAssertNil(LocalPairingInvite("sideextend://pair-local?v=1&p=0&h=192.168.1.2"))
        XCTAssertNil(LocalPairingInvite("sideextend://pair-local?v=1&p=5000"))
        XCTAssertNil(LocalPairingInvite("sideextend://pair-local?v=2&p=5000&h=192.168.1.2"))
        XCTAssertNil(LocalPairingInvite("https://example.com/?p=5000&h=192.168.1.2"))
        XCTAssertNil(LocalPairingInvite(name: "Mac", port: 5000, hosts: ["mac.local"]))
    }

    func testManualCodeKeepsTheAddressAndCurrentPortOnBothIPFamilies() throws {
        for host in ["192.168.1.20", "fd12:3456:789a::2"] {
            let invite = try XCTUnwrap(LocalPairingInvite(name: "Studio Mac", port: .max, hosts: [host, "10.0.0.1"]))
            let code = invite.manualCode
            let typed = code.lowercased().replacingOccurrences(of: "-", with: " ")
            let received = try XCTUnwrap(LocalPairingInvite(manualCode: typed))
            XCTAssertEqual(received.hosts, [host])
            XCTAssertEqual(received.port, .max)
            XCTAssertEqual(received.manualCode, code)
            XCTAssertNil(LocalPairingInvite(manualCode: invite.text))
        }
    }

    func testManualCodeRejectsAChangedCharacterAndTheSixDigitApprovalCode() throws {
        let invite = try XCTUnwrap(LocalPairingInvite(name: "Studio Mac", port: 52011, hosts: ["192.168.1.20"]))
        var code = Array(invite.manualCode)
        code[0] = code[0] == "0" ? "1" : "0"
        XCTAssertNil(LocalPairingInvite(manualCode: String(code)))
        XCTAssertNil(LocalPairingInvite(manualCode: "654321"))
        XCTAssertNil(LocalPairingInvite(manualCode: invite.manualCode + "Z"))
    }

    func testPrefersTheAddressOnThePhonesSubnet() throws {
        let invite = try XCTUnwrap(LocalPairingInvite(name: "Mac", port: 5000, hosts: ["10.0.0.5", "192.168.4.12"]))
        XCTAssertEqual(invite.preferredHost(localAddresses: ["192.168.4.30"]), "192.168.4.12")
        XCTAssertEqual(invite.preferredHost(localAddresses: ["172.16.0.9"]), "10.0.0.5")
    }

    func testDirectPortIsTheSameOnBothDevicesAndInRange() {
        let port = PairedTransport.directPort("mac-id", "phone-id")
        XCTAssertEqual(port, PairedTransport.directPort("phone-id", "mac-id"))
        XCTAssertTrue((50_000..<60_000).contains(port))
        XCTAssertNotEqual(port, PairedTransport.directPort("mac-id", "other-phone"))
    }

    func testCandidatesBecomeBareHostsWithIPv4First() {
        let hosts = LocalPairingInvite.hosts(fromCandidates: ["169.254.1.2:0", "[2001:db8::5]:0", "192.168.1.20:0", "[fd12::2]:0", "100.70.1.2:0"])
        XCTAssertEqual(hosts, ["192.168.1.20", "100.70.1.2", "fd12::2", "2001:db8::5", "169.254.1.2"])
    }

    func testNearbyQRCodeCanOfferAUniqueLocalIPv6Address() throws {
        let candidates = ["fe80::1%en7", "fd12:3456:789a::2", "::", "ff02::1", "127.0.0.1"]
        let usable = candidates.filter { LocalPairingInvite.addressRank($0) != nil }
        let invite = try XCTUnwrap(LocalPairingInvite(name: "Studio", port: 52123, hosts: usable))
        XCTAssertEqual(LocalPairingInvite(invite.text)?.hosts, ["fd12:3456:789a::2"])
        XCTAssertNil(RemoteAccessClient.directCandidateRank(address: usable[0], interface: "en7", tailscaleOnly: false))
    }

    private typealias Address = RemoteAccessClient.InterfaceAddress

    func testNearbyPairingDropsVirtualMachineBridgesBeforeTheQRCap() throws {
        // Enumeration order puts the VM bridges first, as getifaddrs can.
        let addresses: [Address] = [
            .init(interface: "bridge100", address: "192.168.64.1", lan: true),
            .init(interface: "bridge100", address: "fd9b:1::1", lan: true),
            .init(interface: "bridge101", address: "192.168.65.1", lan: true),
            .init(interface: "bridge101", address: "fd9b:2::1", lan: true),
            .init(interface: "bridge102", address: "192.168.66.1", lan: true),
            .init(interface: "vmenet0", address: "192.168.67.1", lan: true),
            .init(interface: "vmnet8", address: "172.16.8.1", lan: true),
            .init(interface: "utun4", address: "100.70.1.2", lan: false),
            .init(interface: "en0", address: "fe80::1%en0", lan: true),
            .init(interface: "en0", address: "2001:db8::20", lan: true),
            .init(interface: "en0", address: "192.168.1.20", lan: true),
            .init(interface: "bridge0", address: "192.168.2.1", lan: true),
        ]
        let candidates = RemoteAccessClient.candidates(from: addresses, port: 0, scope: .nearbyPairing)
        XCTAssertEqual(candidates, ["192.168.1.20:0", "192.168.2.1:0", "[2001:db8::20]:0"])
        let invite = try XCTUnwrap(LocalPairingInvite(name: "Studio", port: 52123,
                                                      hosts: LocalPairingInvite.hosts(fromCandidates: candidates)))
        XCTAssertEqual(LocalPairingInvite(invite.text)?.hosts, ["192.168.1.20", "192.168.2.1", "2001:db8::20"])
        XCTAssertEqual(LocalPairingInvite(manualCode: invite.manualCode)?.hosts, ["192.168.1.20"])
    }

    func testNearbyPairingKeepsAVirtualBridgeWhenItIsTheOnlyLANPath() {
        let addresses: [Address] = [
            .init(interface: "bridge100", address: "fe80::1%bridge100", lan: true),
            .init(interface: "bridge100", address: "192.168.64.1", lan: true),
            .init(interface: "utun4", address: "100.70.1.2", lan: false),
            .init(interface: "en0", address: "fe80::2%en0", lan: true),
        ]
        XCTAssertEqual(RemoteAccessClient.candidates(from: addresses, port: 0, scope: .nearbyPairing), ["192.168.64.1:0"])
    }

    func testVirtualizationFilterAppliesOnlyToNearbyPairing() {
        let addresses: [Address] = [
            .init(interface: "bridge100", address: "192.168.64.1", lan: true),
            .init(interface: "en0", address: "192.168.1.20", lan: true),
            .init(interface: "utun4", address: "100.70.1.2", lan: false),
        ]
        XCTAssertEqual(RemoteAccessClient.candidates(from: addresses, port: 9, scope: .remote),
                       ["192.168.64.1:9", "192.168.1.20:9", "100.70.1.2:9"])
        XCTAssertEqual(RemoteAccessClient.candidates(from: addresses, port: 9, scope: .tailscale), ["100.70.1.2:9"])
        for name in ["vmenet0", "vmnet8", "bridge100", "bridge101", "bridge255"] {
            XCTAssertTrue(RemoteAccessClient.isVirtualizationInterface(name), name)
        }
        for name in ["bridge0", "bridge1", "bridge99", "bridge", "bridgeX", "en0", "utun4"] {
            XCTAssertFalse(RemoteAccessClient.isVirtualizationInterface(name), name)
        }
    }

    /// Checks the real interface list of the test Mac. Logs interface names only.
    func testThisMacsNearbyCandidatesSkipVirtualizationInterfacesWhenALANRemains() {
        var owners: [String: String] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return XCTFail("getifaddrs failed") }
        defer { freeifaddrs(list) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = item.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            owners[String(cString: host)] = String(cString: item.pointee.ifa_name)
        }
        let hosts = LocalPairingInvite.hosts(fromCandidates: RemoteAccessClient.localCandidates(port: 0, scope: .nearbyPairing))
        let interfaces = hosts.compactMap { owners[$0] }
        XCTAssertEqual(interfaces.count, hosts.count)
        print("Nearby pairing QR interfaces on this Mac:", interfaces.prefix(LocalPairingInvite.maxHosts).joined(separator: ","))
        if interfaces.contains(where: { !RemoteAccessClient.isVirtualizationInterface($0) }) {
            XCTAssertFalse(interfaces.contains(where: RemoteAccessClient.isVirtualizationInterface), interfaces.joined(separator: ","))
        }
    }
}
