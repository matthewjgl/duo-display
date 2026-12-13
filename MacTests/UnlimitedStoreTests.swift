import StoreKit
import XCTest

/// StoreKit-free behavior of the Unlimited store. Purchases, restores and
/// entitlement reads run against a StoreKit configuration in StoreKitTest.
@MainActor
final class UnlimitedStoreTests: XCTestCase {
    func testPlansUseTheAppStoreProductIDs() {
        XCTAssertEqual(UnlimitedPlan.allCases.map(\.rawValue), [
            "com.matthewjgl.duodisplay.ios.unlimited.monthly",
            "com.matthewjgl.duodisplay.ios.unlimited.lifetime",
        ])
    }

    func testMonthlyIsGrantedOnlyByAnAutoRenewableSubscription() {
        let id = "com.matthewjgl.duodisplay.ios.unlimited.monthly"
        XCTAssertEqual(UnlimitedPlan(productID: id, type: .autoRenewable), .monthly)
        for type: Product.ProductType in [.nonRenewable, .nonConsumable, .consumable] {
            XCTAssertNil(UnlimitedPlan(productID: id, type: type), "\(type)")
        }
    }

    func testLifetimeIsGrantedOnlyByANonConsumable() {
        let id = "com.matthewjgl.duodisplay.ios.unlimited.lifetime"
        XCTAssertEqual(UnlimitedPlan(productID: id, type: .nonConsumable), .lifetime)
        for type: Product.ProductType in [.consumable, .autoRenewable, .nonRenewable] {
            XCTAssertNil(UnlimitedPlan(productID: id, type: type), "\(type)")
        }
    }

    func testOtherProductsGrantNothing() {
        XCTAssertNil(UnlimitedPlan(productID: "com.matthewjgl.duodisplay.ios.unlimited", type: .nonConsumable))
        XCTAssertNil(UnlimitedPlan(productID: "com.matthewjgl.duodisplay.ios.unlimited.MONTHLY", type: .autoRenewable))
        XCTAssertNil(UnlimitedPlan(productID: "", type: .autoRenewable))
    }

    func testANewStoreIsCheckingWithNothingLoaded() {
        let store = UnlimitedStore()
        XCTAssertNil(store.owned)
        XCTAssertEqual(store.prices, [:])
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.message)
    }
}
