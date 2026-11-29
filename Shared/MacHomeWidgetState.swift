import Foundation
import CryptoKit

/// The selected Mac as every SideExtend widget shows it. The app writes it to
/// the App Group; the widget extension only reads it and never opens a
/// connection. Pairing keys stay in the app. Fields added after the first
/// release are optional, so a value an older build stored still decodes.
struct MacHomeWidgetState: Codable, Equatable {
    /// A route the app checks while it is open. USB is never stored: cable
    /// proof goes stale within seconds.
    enum Route: String, Codable { case wifi, relay }

    /// The latest check of one route, ready or not.
    struct Check: Codable, Equatable {
        var ready: Bool
        var at: Date
    }

    /// A picture of the Mac's screen from the last Control Desktop session.
    /// Its file is named after the peer, so a widget can only ever load the
    /// picture of the Mac this state names.
    struct Preview: Codable, Equatable {
        var capturedAt: Date
    }

    static let group = "group.com.matthewjgl.duodisplay"
    static let urlScheme = "sideextend-widget"
    static let previewWidgetKind = "SideExtendPreview"
    static let actionsWidgetKind = "SideExtendActions"
    static let freshness: TimeInterval = 5 * 60
    /// The app's "Show Mac screen in widgets" setting, off by default.
    static let showScreenKey = "sideextend.widget.showMacScreen"
    private static let key = "sideextend.widget.mac.v1"
    /// A check this much newer than the stored one, with the same result, is
    /// worth a rewrite. Changes in readiness are written at once.
    static let rewriteInterval: TimeInterval = 120

    let peerID: String
    var name: String
    let token: UUID
    /// The first release's only record: its last sighting and its route.
    /// Read only when no per-route check exists yet.
    var lastSeen: Date?
    var route: Route?
    var wifi: Check? = nil
    var relay: Check? = nil
    /// Whether Away from Home is set up for this Mac. Nil in older values.
    var relaySetUp: Bool? = nil
    /// Whether the person turned on the screen preview. Nil in older values.
    var screenPreviews: Bool? = nil
    var preview: Preview? = nil

    static var store: UserDefaults? { UserDefaults(suiteName: group) }

    static func load(from defaults: UserDefaults?) -> Self? {
        guard let bytes = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: bytes)
    }

    static func save(_ state: Self?, to defaults: UserDefaults?) {
        if let state, let bytes = try? JSONEncoder().encode(state) { defaults?.set(bytes, forKey: key) }
        else { defaults?.removeObject(forKey: key) }
    }
}

// MARK: - Writing

extension MacHomeWidgetState {
    /// What the app writes for the selected Mac. A different Mac starts from a
    /// new token with no checks and no preview, in the same write that changes
    /// the name, so a widget never shows one Mac's picture under another's.
    static func next(after cached: Self?, macID: String?, name: String, checks: [Route: Check],
                     relaySetUp: Bool, screenPreviews: Bool, newToken: () -> UUID = UUID.init) -> Self? {
        guard let macID else { return nil }
        let previous = cached?.peerID == macID ? cached : nil
        var state = previous ?? Self(peerID: macID, name: name, token: newToken(), lastSeen: nil, route: nil)
        state.name = name
        state.relaySetUp = relaySetUp
        state.screenPreviews = screenPreviews
        if !screenPreviews { state.preview = nil }
        state.wifi = merged(state.wifi, checks[.wifi])
        state.relay = merged(state.relay, checks[.relay])
        return state
    }

    private static func merged(_ stored: Check?, _ observed: Check?) -> Check? {
        guard let observed else { return stored }
        guard let stored, stored.ready == observed.ready else { return observed }
        return observed.at.timeIntervalSince(stored.at) >= rewriteInterval ? observed : stored
    }
}

// MARK: - Reading

extension MacHomeWidgetState {
    /// What a widget can say about one route at a given moment.
    enum Reading: Equatable {
        case ready(checked: Date)
        case notReady(checked: Date)
        /// The last check is older than `freshness`: "Check in app".
        case stale
        case notChecked
        /// Away from Home has no relay for this Mac.
        case notSetUp
        /// USB is proven only after a tap, with the app open.
        case checksOnTap
    }

    /// Where a Mac stands across the routes a widget can know about.
    enum Status: Equatable {
        case ready(checked: Date)
        case offline(checked: Date)
        case stale
        case notChecked
    }

    func reading(_ route: DesktopConnectionRoute, at now: Date) -> Reading {
        let check: Check?
        switch route {
        case .usb:
            return .checksOnTap
        case .wifi:
            check = wifi ?? legacySighting(.wifi)
        case .awayFromHome:
            if relaySetUp == false { return .notSetUp }
            check = relay ?? legacySighting(.relay)
        }
        guard let check else { return .notChecked }
        guard (0..<Self.freshness).contains(now.timeIntervalSince(check.at)) else { return .stale }
        return check.ready ? .ready(checked: check.at) : .notReady(checked: check.at)
    }

    func status(at now: Date) -> Status {
        let readings = [reading(.wifi, at: now), reading(.awayFromHome, at: now)]
        var ready: [Date] = [], notReady: [Date] = []
        for reading in readings {
            switch reading {
            case .ready(let date): ready.append(date)
            case .notReady(let date): notReady.append(date)
            default: break
            }
        }
        if let date = ready.max() { return .ready(checked: date) }
        if let date = notReady.max() { return .offline(checked: date) }
        return readings.contains(.stale) ? .stale : .notChecked
    }

    /// The moments a widget's wording changes: now, each fresh check going
    /// stale, and the next midnight while a screen time is shown, after which
    /// it reads as a date. Widgets show absolute times, so nothing else moves.
    static func timelineDates(for state: Self?, from now: Date, calendar: Calendar = .current) -> [Date] {
        guard let state else { return [now] }
        var dates = [state.wifi ?? state.legacySighting(.wifi), state.relay ?? state.legacySighting(.relay)]
            .compactMap { $0.map { $0.at.addingTimeInterval(freshness) } }
        if state.preview != nil, let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) {
            dates.append(midnight)
        }
        return [now] + Set(dates.filter { $0 > now }).sorted()
    }

    /// A value stored before per-route checks only knew its last sighting.
    private func legacySighting(_ kind: Route) -> Check? {
        guard wifi == nil, relay == nil, route == kind, let lastSeen else { return nil }
        return Check(ready: true, at: lastSeen)
    }
}

// MARK: - Actions

/// Everything a widget tap can ask the app to do. Each case has exactly one
/// URL, and the app acts only on a URL it can map back to a case.
enum MacWidgetAction: Hashable {
    /// Opens the app with no Mac action: there is no Mac to act on.
    case open
    /// Cable, then Wi-Fi, then Away from Home; one route is tried.
    case connectBest
    /// Exactly this route, ready or not.
    case connect(DesktopConnectionRoute)
    case secondDisplay
    case trackpad
    case refreshSnapshot

    static let all: [Self] = [.open, .connectBest] + DesktopConnectionRoute.allCases.map(Self.connect) + [.secondDisplay, .trackpad, .refreshSnapshot]
}

extension MacHomeWidgetState {
    static let openURL = URL(string: "\(urlScheme)://open")!

    func url(_ action: MacWidgetAction) -> URL {
        let token = token.uuidString
        switch action {
        case .open: return Self.openURL
        case .connectBest: return URL(string: "\(Self.urlScheme)://connect/\(token)")!
        case .connect(let route): return URL(string: "\(Self.urlScheme)://connect/\(token)/\(route.rawValue)")!
        case .secondDisplay: return URL(string: "\(Self.urlScheme)://second-display/\(token)")!
        case .trackpad: return URL(string: "\(Self.urlScheme)://trackpad/\(token)")!
        case .refreshSnapshot: return URL(string: "\(Self.urlScheme)://snapshot/\(token)")!
        }
    }

    /// The action a widget URL names, only for this state's token and only
    /// while its Mac is still the one selected in the app.
    func action(for url: URL, selectedPeer: String) -> MacWidgetAction? {
        guard selectedPeer == peerID else { return nil }
        return MacWidgetAction.all.first { self.url($0).absoluteString == url.absoluteString }
    }
}

// MARK: - Connect

extension MacHomeWidgetState {
    /// Whether the app has verified the Mac on the local network right now.
    enum LANProof { case unknown, positive, negative }
    /// What the phone's own network path says, once it has said anything.
    enum PhonePath { case unknown, local, cellularOnly }
    enum ConnectDecision: Equatable {
        case wait
        case route(DesktopConnectionRoute)
    }

    /// How long Connect waits for cable proof when the phone may be plugged in.
    static let cableProofWait: TimeInterval = 1.2
    /// How long Connect waits for a LAN answer before it leaves Wi-Fi. The
    /// cable wait runs inside it, not after it.
    static let lanProofWait: TimeInterval = 1.5

    /// Connect's single route, or `.wait` while proof may still arrive.
    /// `elapsed` counts from the tap. In order: proven cable; while the phone
    /// charges, a short wait for that proof; Wi-Fi when the Mac has no relay;
    /// a current LAN answer; Away from Home at once when the phone is on
    /// cellular only or the last Wi-Fi check failed; otherwise a short wait
    /// for a LAN answer, then Away from Home. Nothing falls back afterwards.
    static func connectBest(elapsed: TimeInterval, cableVerified: Bool, mayHaveCable: Bool, lanProof: LANProof,
                            wifi: Reading, relayConfigured: Bool, phone: PhonePath) -> ConnectDecision {
        if cableVerified { return .route(.usb) }
        if mayHaveCable && elapsed < cableProofWait { return .wait }
        if !relayConfigured { return .route(.wifi) }
        switch lanProof {
        case .positive: return .route(.wifi)
        case .negative: return .route(.awayFromHome)
        case .unknown: break
        }
        if phone == .cellularOnly { return .route(.awayFromHome) }
        if case .notReady = wifi { return .route(.awayFromHome) }
        return elapsed < lanProofWait ? .wait : .route(.awayFromHome)
    }
}

// MARK: - Quick Action

/// The single action a Quick Action widget performs, chosen when editing it.
enum MacQuickAction: String, CaseIterable, Sendable {
    case controlDesktop, secondDisplay, trackpad, awayFromHome

    var action: MacWidgetAction {
        switch self {
        case .controlDesktop: return .connectBest
        case .secondDisplay: return .secondDisplay
        case .trackpad: return .trackpad
        case .awayFromHome: return .connect(.awayFromHome)
        }
    }

    var title: String {
        switch self {
        case .controlDesktop: return "Control Desktop"
        case .secondDisplay: return "Second Display"
        case .trackpad: return "Trackpad"
        case .awayFromHome: return "Away from Home"
        }
    }

    var symbol: String {
        switch self {
        case .controlDesktop: return "display"
        case .secondDisplay: return "rectangle.on.rectangle"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .awayFromHome: return "globe"
        }
    }
}

/// How a widget presents one action for the stored Mac, and where a tap goes.
struct MacWidgetActionTile: Equatable {
    enum Tone: Equatable { case ready, attention, idle, unavailable }

    let title: String
    let symbol: String
    let detail: String
    let tone: Tone
    let url: URL

    /// Each mode keeps the app's own rules: Control Desktop picks the best
    /// route, Away from Home needs a relay, Trackpad is Wi-Fi only and its Mac
    /// support is learned only on tap, Second Display uses Wi-Fi or the relay.
    /// A mode that cannot run says so and still opens the app, where the
    /// existing message explains it.
    init(_ quick: MacQuickAction, state: MacHomeWidgetState?, now: Date) {
        title = quick.title
        symbol = quick.symbol
        guard let state else {
            detail = "Pair a Mac"
            tone = .unavailable
            url = MacHomeWidgetState.openURL
            return
        }
        url = state.url(quick.action)
        switch quick {
        case .controlDesktop, .secondDisplay:
            (detail, tone) = Self.describe(state.status(at: now))
        case .trackpad:
            switch state.reading(.wifi, at: now) {
            case .ready: (detail, tone) = ("Ready on Wi-Fi", .ready)
            case .notReady: (detail, tone) = ("Needs Wi-Fi", .unavailable)
            case .stale: (detail, tone) = ("Check in app", .attention)
            default: (detail, tone) = ("Wi-Fi only", .idle)
            }
        case .awayFromHome:
            (detail, tone) = Self.describe(state.reading(.awayFromHome, at: now))
        }
    }

    static func describe(_ status: MacHomeWidgetState.Status) -> (String, Tone) {
        switch status {
        case .ready: return ("Ready", .ready)
        case .offline: return ("Offline", .unavailable)
        case .stale: return ("Check in app", .attention)
        case .notChecked: return ("Not checked", .idle)
        }
    }

    static func describe(_ reading: MacHomeWidgetState.Reading) -> (String, Tone) {
        switch reading {
        case .ready: return ("Ready", .ready)
        case .notReady: return ("Not ready", .unavailable)
        case .stale: return ("Check in app", .attention)
        case .notChecked: return ("Not checked", .idle)
        case .notSetUp: return ("Not set up", .unavailable)
        case .checksOnTap: return ("Checks on tap", .idle)
        }
    }
}

// MARK: - Screen preview files

extension MacHomeWidgetState {
    static let previewFolder = "MacScreens"

    /// One file per Mac, named from a digest of its peer ID so the name
    /// reveals nothing and a widget can derive it from the state alone.
    static func previewFileName(for peerID: String) -> String {
        let digest = SHA256.hash(data: Data(peerID.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "mac-\(digest).jpg"
    }

    /// The preview file a widget may show: this Mac's, and only while the
    /// state says a preview exists.
    var previewFileName: String? {
        preview == nil ? nil : Self.previewFileName(for: peerID)
    }
}
