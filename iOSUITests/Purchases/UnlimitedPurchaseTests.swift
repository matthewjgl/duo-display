#if targetEnvironment(simulator)
import StoreKit
import StoreKitTest
import UIKit
import XCTest
@testable import DuoDisplayIOS

/// Local Apple transactions only. No device, account credentials or production products.
@MainActor
final class UnlimitedPurchaseTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try await eventually {
            UIApplication.shared.connectedScenes.contains {
                $0.activationState == .foregroundActive && ($0 as? UIWindowScene)?.keyWindow != nil
            }
        }
    }

    private func localStore() throws -> SKTestSession {
        let bundle = Bundle(for: Self.self)
        let file = try XCTUnwrap(bundle.url(forResource: "SideExtend", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: file)
        session.resetToDefaultState()
        session.disableDialogs = true
        // Some simulator runtimes log a configuration error without throwing.
        // Never attempt purchase or sync unless the local store accepted the override.
        _ = try XCTUnwrap(session.disableDialogs ? session : nil,
                          "The simulator did not activate StoreKit Testing. Check SKTestSession logs and the runtime.")
        session.clearTransactions()
        addTeardownBlock { session.clearTransactions(); session.resetToDefaultState() }
        return session
    }

    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("StoreKit did not deliver the expected access change", file: file, line: line)
    }

    func testMonthlyUnlocksUntilExpiryAndCannotBuyTwice() async throws {
        let session = try localStore()
        session.timeRate = .oneRenewalEveryTwoSeconds
        let store = UnlimitedStore()
        let access = SessionAccess(store: store, defaults: nil)
        access.start()
        try await eventually { access.status.plan == .free }
        await store.loadPrices()
        XCTAssertEqual(store.prices[.monthly], "$2.99")
        XCTAssertEqual(store.prices[.lifetime], "$29.99")
        await store.purchase(.monthly)
        try await eventually { store.owned == [.monthly] && access.status.plan == .unlimited }
        await store.purchase(.lifetime)
        XCTAssertEqual(session.allTransactions().count, 1)
        XCTAssertEqual(store.owned, [.monthly])
        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.disableAutoRenewForTransaction(identifier: transaction.identifier)
        XCTAssertEqual(access.status.plan, .unlimited, "Canceling keeps access through the paid period")
        try await eventually { access.status.plan == .free }
    }

    func testSuccessfulRenewalKeepsUnlimitedActive() async throws {
        let session = try localStore()
        let store = UnlimitedStore()
        store.start()
        await store.refresh()
        await store.purchase(.monthly)
        XCTAssertEqual(store.owned, [.monthly])
        try session.forceRenewalOfSubscription(productIdentifier: UnlimitedPlan.monthly.rawValue)
        try await eventually { session.allTransactions().count >= 2 }
        await store.refresh()
        XCTAssertEqual(store.owned, [.monthly])
        XCTAssertNil(store.message)
    }

    func testRestoreOnAnEmptyAccountKeepsFreeAccess() async throws {
        _ = try localStore()
        let store = UnlimitedStore()
        await store.restore()
        XCTAssertEqual(store.owned, [])
        XCTAssertNotNil(store.message)
        XCTAssertFalse(store.busy)
    }

    func testOnlyActiveFreeSessionsUseTimeAcrossBackgroundAndRelaunch() async throws {
        _ = try localStore()
        let suite = "SideExtendTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var seconds: TimeInterval = 100
        let access = SessionAccess(store: UnlimitedStore(), defaults: defaults) { seconds }
        access.start()
        try await eventually { access.status.plan == .free }
        access.foreground(true)
        seconds += 180
        XCTAssertNil(access.status.resetDate)
        access.session(true)
        XCTAssertEqual(access.status.seconds, 600)
        let firstReset = try XCTUnwrap(access.status.resetDate)
        seconds += 40
        access.foreground(false)
        XCTAssertEqual(access.status.seconds, 560)
        XCTAssertEqual(access.status.resetDate, firstReset)
        seconds += 900
        access.foreground(true)
        seconds += 10
        access.session(false)
        XCTAssertEqual(access.status.seconds, 550)
        XCTAssertEqual(access.status.resetDate, firstReset)
        seconds += 60
        access.session(true)
        XCTAssertEqual(access.status.resetDate, firstReset)
        seconds += 5
        await access.store.purchase(.lifetime)
        XCTAssertEqual(access.status.plan, .unlimited)
        seconds += 500
        access.session(false)
        XCTAssertEqual(access.status.seconds, 545)
        let relaunched = SessionAccess(store: UnlimitedStore(), defaults: defaults)
        XCTAssertEqual(relaunched.status.seconds, 545)
        XCTAssertEqual(relaunched.status.resetDate, firstReset)
    }

    func testLifetimeRestoresAfterRelaunchAndRefundRemovesAccess() async throws {
        let session = try localStore()
        let store = UnlimitedStore()
        store.start()
        await store.refresh()
        await store.loadPrices()
        await store.purchase(.lifetime)
        try await eventually { store.owned == [.lifetime] }
        let relaunched = UnlimitedStore()
        await relaunched.refresh()
        XCTAssertEqual(relaunched.owned, [.lifetime])
        await relaunched.restore()
        XCTAssertEqual(relaunched.owned, [.lifetime])
        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.refundTransaction(identifier: transaction.identifier)
        try await eventually { store.owned == [] }
    }

    func testPendingApprovalDoesNotUnlockUntilVerifiedUpdate() async throws {
        let session = try localStore()
        session.askToBuyEnabled = true
        let store = UnlimitedStore()
        store.start()
        await store.refresh()
        await store.loadPrices()
        await store.purchase(.lifetime)
        XCTAssertEqual(store.owned, [])
        XCTAssertNotNil(store.message)
        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.approveAskToBuyTransaction(identifier: transaction.identifier)
        try await eventually { store.owned == [.lifetime] }
        XCTAssertNil(store.message)
    }

    func testUsedAllowanceSurvivesUnlockAndRevocation() async throws {
        let session = try localStore()
        let suite = "SideExtendTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var meter = DailyUsage(now: Date())
        meter.update(now: Date(), uptime: 0, counting: true)
        meter.update(now: Date(), uptime: DailyUsage.allowance, counting: false)
        defaults.set(try JSONEncoder().encode(meter.record), forKey: SessionAccess.usageKey)

        let access = SessionAccess(store: UnlimitedStore(), defaults: defaults)
        access.start()
        try await eventually { access.status.plan == .free }
        XCTAssertFalse(access.requestSession())
        await access.store.loadPrices()
        await access.store.purchase(.lifetime)
        try await eventually { access.status.plan == .unlimited }
        XCTAssertTrue(access.requestSession())
        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.refundTransaction(identifier: transaction.identifier)
        try await eventually { access.status.plan == .free }
        XCTAssertFalse(access.requestSession())
        XCTAssertEqual(access.status.seconds, 0)
        let resetDate = try XCTUnwrap(access.status.resetDate)
        access.update(now: resetDate)
        XCTAssertEqual(access.status.seconds, 600)
        XCTAssertNil(access.status.resetDate)
        XCTAssertTrue(access.requestSession())
    }
}
#endif
