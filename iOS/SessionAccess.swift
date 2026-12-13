import Combine
import Foundation

/// One budget across all Macs and transports. Only completed intervals are saved.
/// StoreKit owns the paid state. A saved preference can never unlock Unlimited.
@MainActor
final class SessionAccess: ObservableObject {
    static let shared: SessionAccess = {
        #if DEBUG
        let settings = UserDefaults.standard
        if settings.string(forKey: "DuoUIPreviewHome") != nil || settings.bool(forKey: "DuoUIPreviewConnected")
            || settings.string(forKey: "DuoUIPreviewScene") != nil {
            let access = SessionAccess(store: UnlimitedStore(), defaults: nil)
            let seconds = settings.string(forKey: "SideExtendPreviewSecondsLeft").flatMap(Int.init)
            access.preview(seconds: seconds ?? Int(DailyUsage.allowance))
            return access
        }
        #endif
        return SessionAccess(store: UnlimitedStore())
    }()
    static let usageKey = "sideextend.dailyUsage.v1"

    struct Status: Equatable {
        enum Plan { case checking, free, unlimited }
        let plan: Plan
        let seconds: Int
        let resetDate: Date?
        var allowsSession: Bool { plan == .unlimited || seconds > 0 }
        var timeLeft: String { String(format: "%d:%02d", seconds / 60, seconds % 60) }
    }

    let store: UnlimitedStore
    let showPlans = PassthroughSubject<Void, Never>()
    @Published private(set) var status: Status
    private let defaults: UserDefaults?
    private let uptime: () -> TimeInterval
    private var meter: DailyUsage
    private var plan: Status.Plan = .checking
    private var inForeground = false
    private var inSession = false
    private var wake: Task<Void, Never>?
    private var observer: AnyCancellable?

    var usesStoreKit: Bool { observer != nil }

    init(store: UnlimitedStore, defaults: UserDefaults? = .standard,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.store = store
        self.defaults = defaults
        self.uptime = uptime
        let record = defaults?.data(forKey: Self.usageKey).flatMap {
            try? JSONDecoder().decode(DailyUsage.Record.self, from: $0)
        }
        let current = DailyUsage(record: record, now: Date())
        meter = current
        status = Status(plan: .checking, seconds: Int(ceil(current.remaining)), resetDate: current.resetDate)
    }

    deinit { wake?.cancel() }

    func start() {
        guard observer == nil else { return }
        observer = store.$owned.removeDuplicates().sink { [weak self] owned in
            guard let self, let owned else { return }
            self.plan = owned.isEmpty ? .free : .unlimited
            self.update()
        }
        store.start()
    }

    func foreground(_ foreground: Bool) {
        inForeground = foreground
        update()
        if foreground && observer != nil { Task { await store.refresh() } }
    }

    func session(_ active: Bool) {
        guard active != inSession else { return }
        inSession = active
        update()
    }

    func requestSession() -> Bool {
        update()
        guard status.allowsSession else {
            showPlans.send()
            return false
        }
        return true
    }

    /// Reconcile at every transition and timer wake. Timer delays don't change the charge.
    func update(now: Date = Date()) {
        wake?.cancel()
        let elapsed = uptime()
        let previous = meter.record
        let counting = plan == .free && inForeground && inSession
        meter.update(now: now, uptime: elapsed, counting: counting)
        if counting && meter.remaining == 0 {
            meter.update(now: now, uptime: elapsed, counting: false)
        }
        if previous != meter.record, let data = try? JSONEncoder().encode(meter.record) {
            defaults?.set(data, forKey: Self.usageKey)
        }
        let next = Status(plan: plan, seconds: Int(ceil(meter.remaining)), resetDate: meter.resetDate)
        if next != status { status = next }

        // No polling when disconnected. Wake only for the active 24-hour reset or countdown.
        guard inForeground, plan == .free else { return }
        let resetDelay = meter.resetDate.map { min(DailyUsage.windowDuration, max(0.01, $0.timeIntervalSince(now))) }
        let delay: TimeInterval?
        if counting && meter.remaining > 0 {
            delay = min(resetDelay ?? 1, 1, meter.remaining)
        } else {
            delay = resetDelay
        }
        guard let delay else { return }
        wake = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
            self?.update()
        }
    }

    #if DEBUG
    /// Offline UI fixtures isolate both the timer and StoreKit from real accounts and usage.
    func preview(seconds: Int) {
        let now = Date()
        meter = DailyUsage(now: now)
        let used = DailyUsage.allowance - Double(seconds)
        if used > 0 {
            meter.update(now: now, uptime: 0, counting: true)
            meter.update(now: now, uptime: used, counting: false)
        }
        plan = .free
        update(now: now)
    }
    #endif
}
