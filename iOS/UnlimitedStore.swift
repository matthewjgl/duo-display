import Combine
import Foundation
import StoreKit
#if os(iOS)
import UIKit
#endif

enum UnlimitedPlan: String, CaseIterable, Hashable {
    case monthly = "com.matthewjgl.duodisplay.ios.unlimited.monthly"
    case lifetime = "com.matthewjgl.duodisplay.ios.unlimited.lifetime"

    /// The plan a product or transaction grants. Both its ID and its type
    /// must match, so a misconfigured product never unlocks or sells.
    init?(productID: String, type: Product.ProductType) {
        guard let plan = UnlimitedPlan(rawValue: productID),
              type == (plan == .monthly ? .autoRenewable : .nonConsumable) else { return nil }
        self = plan
    }
}

/// Unlimited access from StoreKit 2. Ownership comes only from verified,
/// unrevoked `Transaction.currentEntitlements`, which already keep an
/// auto-renewable subscription through its billing grace period.
@MainActor
final class UnlimitedStore: ObservableObject {
    /// nil while the first read runs; empty means free.
    @Published private(set) var owned: Set<UnlimitedPlan>?
    @Published private(set) var prices: [UnlimitedPlan: String] = [:]
    @Published private(set) var busy = false
    @Published private(set) var message: String?

    private var products: [UnlimitedPlan: Product] = [:]
    private var updates: Task<Void, Never>?
    private var subscriptionChanges: Task<Void, Never>?
    private var recheck: Task<Void, Never>?
    private var readsStarted = 0
    private var newestReadShown = 0

    deinit {
        updates?.cancel()
        subscriptionChanges?.cancel()
        recheck?.cancel()
    }

    func start() {
        guard updates == nil else { return }
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                await self.refresh()
                if case .verified(let transaction) = result,
                   UnlimitedPlan(productID: transaction.productID, type: transaction.productType) != nil {
                    await transaction.finish()
                }
            }
        }
        // Billing retry and grace period transitions can change access without a new sale.
        subscriptionChanges = Task { [weak self] in
            for await _ in Product.SubscriptionInfo.Status.updates {
                guard let self else { return }
                await self.refresh()
            }
        }
        Task { await refresh() }
    }

    /// Reads run concurrently; a read never replaces the result of one that
    /// started after it, so `owned` cannot move back to older state.
    func refresh() async {
        readsStarted += 1
        let read = readsStarted
        var plans = Set<UnlimitedPlan>()
        var accessEnds: Date?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result, transaction.revocationDate == nil,
                  let plan = UnlimitedPlan(productID: transaction.productID, type: transaction.productType)
            else { continue }
            plans.insert(plan)
            if plan == .monthly { accessEnds = await Self.accessEnd(of: transaction) }
        }
        guard read > newestReadShown else { return }
        newestReadShown = read
        if !plans.isEmpty && owned != plans { message = nil }
        owned = plans
        scheduleRecheck(at: accessEnds)
    }

    func loadPrices() async {
        guard let found = try? await Product.products(for: UnlimitedPlan.allCases.map(\.rawValue)) else { return }
        var catalog: [UnlimitedPlan: Product] = [:]
        for product in found {
            guard let plan = UnlimitedPlan(productID: product.id, type: product.type) else { continue }
            let period = product.subscription?.subscriptionPeriod
            guard plan == .lifetime || (period?.unit == .month && period?.value == 1) else { continue }
            catalog[plan] = product
        }
        products = catalog
        prices = catalog.mapValues(\.displayPrice)
    }

    func purchase(_ plan: UnlimitedPlan) async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }

        await refresh()
        guard owned?.isEmpty == true else {
            message = "Unlimited is already active on this Apple Account."
            return
        }
        if products[plan] == nil { await loadPrices() }
        guard let product = products[plan] else {
            message = "This plan isn't available right now. Try again later."
            return
        }
        do {
            switch try await confirmPurchase(of: product) {
            case .success(.verified(let transaction)):
                guard UnlimitedPlan(productID: transaction.productID, type: transaction.productType) == plan
                else {
                    message = "The App Store returned a different purchase. Try Restore Purchases."
                    return
                }
                await refresh()
                guard owned?.contains(plan) == true else {
                    message = "Your purchase hasn’t appeared yet. Try Restore Purchases."
                    return
                }
                await transaction.finish()
            case .success(.unverified):
                message = "The App Store couldn't verify this purchase."
            case .pending:
                message = "Your purchase is waiting for approval. Unlimited unlocks once it's approved."
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch StoreKitError.userCancelled {
            return
        } catch {
            message = "Purchase failed. \(error.localizedDescription)"
        }
    }

    private func confirmPurchase(of product: Product) async throws -> Product.PurchaseResult {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            // A catalog request can finish after the app has lost focus. Avoid
            // leaving StoreKit waiting for a confirmation window on iPad.
            guard let windowScene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive && $0.keyWindow != nil })
            else { throw StoreKitError.userCancelled }
            return try await product.purchase(confirmIn: windowScene)
        }
        #endif
        return try await product.purchase()
    }

    func restore() async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }

        do {
            try await StoreKit.AppStore.sync()
        } catch StoreKitError.userCancelled {
            return
        } catch {
            message = "Restore failed. \(error.localizedDescription)"
            return
        }
        await refresh()
        if owned?.isEmpty == true {
            message = "No Unlimited purchase was found for this Apple Account."
        }
    }

    /// When a monthly entitlement can next lapse: its expiration, or the end
    /// of the billing grace period once that expiration has passed.
    private static func accessEnd(of transaction: Transaction) async -> Date? {
        guard let expiration = transaction.expirationDate else { return nil }
        if expiration > .now { return expiration }
        guard case .verified(let renewal)? = await transaction.subscriptionStatus?.renewalInfo else { return nil }
        return renewal.gracePeriodExpirationDate
    }

    private func scheduleRecheck(at date: Date?) {
        recheck?.cancel()
        recheck = nil
        guard let date, date > .now else { return }
        recheck = Task { [weak self] in
            // One second past the date, so StoreKit has already dropped the lapsed period.
            let delay = max(0, date.timeIntervalSinceNow + 1)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }
}
