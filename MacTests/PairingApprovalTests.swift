import XCTest
import CryptoKit
import Security

@MainActor
final class PairingApprovalTests: XCTestCase {
    func testTwoApprovalsPersistBothPeersOnlyAfterConfirmation() throws {
        let key = SymmetricKey(size: .bits256)
        let material = SecurePairing.Material(key: key, verificationCode: "123456")
        var savedA: [String] = [], savedB: [String] = []
        let a = PairingApprovalCoordinator(ownID: "a", save: { _, id in savedA.append(id) })
        let b = PairingApprovalCoordinator(ownID: "b", save: { _, id in savedB.append(id) })
        a.sendConfirmation = { b.receiveConfirmation($0) }
        b.sendConfirmation = { a.receiveConfirmation($0) }
        try a.begin(peerID: "b", name: "Phone", material: material)
        try b.begin(peerID: "a", name: "Mac", material: material)
        a.approve()
        XCTAssertTrue(savedA.isEmpty); XCTAssertTrue(savedB.isEmpty)
        b.approve()
        XCTAssertEqual(savedA, ["b"]); XCTAssertEqual(savedB, ["a"])
        XCTAssertNil(a.prompt); XCTAssertNil(b.prompt)
        a.approve(); b.approve()
        XCTAssertEqual(savedA.count, 1); XCTAssertEqual(savedB.count, 1)
    }

    func testCancelInvalidProofExpiryAndDuplicateAttemptNeverPersist() throws {
        var saved = 0
        let c = PairingApprovalCoordinator(ownID: "a", save: { _, _ in saved += 1 })
        let m = SecurePairing.Material(key: SymmetricKey(size: .bits256), verificationCode: "123456")
        try c.begin(peerID: "b", name: "Phone", material: m)
        XCTAssertThrowsError(try c.begin(peerID: "c", name: "Other", material: m))
        c.approve(); c.receiveConfirmation(Data(repeating: 0, count: 32))
        XCTAssertNil(c.prompt); XCTAssertEqual(saved, 0)
        try c.begin(peerID: "b", name: "Phone", material: m)
        c.cancel(); c.approve()
        XCTAssertEqual(saved, 0)
        let now = Date()
        try c.begin(peerID: "b", name: "Phone", material: m, now: now, lifetime: 1)
        c.approve(now: now.addingTimeInterval(2))
        XCTAssertNil(c.prompt); XCTAssertEqual(saved, 0)
    }
}

extension PairingApprovalTests {
    func testReinstallReplacesOnlyTheOrphanedMacKeyAfterBothApprovals() throws {
        let suite = "SideExtend-reinstall-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let macID = "reinstall-qa-mac", phoneID = "reinstall-qa-phone"
        let old = SymmetricKey(size: .bits256), new = SymmetricKey(size: .bits256)
        let other = SymmetricKey(size: .bits256)
        var keys = [macID: old, "other": other]
        let material = SecurePairing.Material(key: new, verificationCode: "123456")
        defaults.set(["other"], forKey: "duo.securePeers.v1")
        let phone = PairingApprovalCoordinator(ownID: phoneID, alreadyTrusted: { peer in
            try SecurePairingKeyStore.hasCurrentPairing(peer, defaults: defaults, lookup: { keys[$0] })
        }, save: { key, peer in
            keys[peer] = key
            defaults.set(["other", peer], forKey: "duo.securePeers.v1")
        })
        let mac = PairingApprovalCoordinator(ownID: macID, alreadyTrusted: { _ in false }, save: { _, _ in })
        phone.sendConfirmation = { mac.receiveConfirmation($0) }
        mac.sendConfirmation = { phone.receiveConfirmation($0) }
        try phone.begin(peerID: macID, name: "Mac", material: material)
        phone.cancel()
        XCTAssertEqual(keys[macID], old)
        try phone.begin(peerID: macID, name: "Mac", material: material)
        try mac.begin(peerID: phoneID, name: "New phone install", material: material)
        phone.approve()
        XCTAssertEqual(keys[macID], old)
        mac.approve()
        XCTAssertEqual(keys[macID], new)
        XCTAssertEqual(keys["other"], other)
        XCTAssertThrowsError(try phone.begin(peerID: macID, name: "Mac", material: material))
        XCTAssertThrowsError(try phone.begin(peerID: "other", name: "Other", material: material))
    }

    func testKnownPeerWithLockedKeychainStillFailsClosed() throws {
        let suite = "SideExtend-locked-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["mac"], forKey: "duo.securePeers.v1")
        XCTAssertThrowsError(try SecurePairingKeyStore.hasCurrentPairing("mac", defaults: defaults) { _ in
            throw SecurePairingKeyStore.StoreError.keychain(errSecInteractionNotAllowed)
        })
        XCTAssertFalse(try SecurePairingKeyStore.hasCurrentPairing("mac", defaults: defaults) { _ in nil })
        XCTAssertFalse(try SecurePairingKeyStore.hasCurrentPairing("mac", defaults: defaults) { _ in
            throw SecurePairingKeyStore.StoreError.invalidKey
        })
    }

    func testExistingTrustedIdentityCannotSilentlyReplaceItsKey() throws {
        var saves = 0
        let coordinator = PairingApprovalCoordinator(ownID: "self", alreadyTrusted: { $0 == "trusted" }, save: { _, _ in saves += 1 })
        XCTAssertThrowsError(try coordinator.begin(peerID: "trusted", name: "Spoofed phone",
            material: .init(key: SymmetricKey(size: .bits256), verificationCode: "123456")))
        XCTAssertNil(coordinator.prompt); XCTAssertEqual(saves, 0)
    }
}
