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
        let hosts = LocalPairingInvite.hosts(fromCandidates: ["[2001:db8::5]:0", "192.168.1.20:0", "100.70.1.2:0"])
        XCTAssertEqual(hosts, ["192.168.1.20", "100.70.1.2", "2001:db8::5"])
    }
}
