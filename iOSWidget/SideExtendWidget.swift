import SwiftUI
import WidgetKit
import AppIntents

/// The kinds are the widgets' identities on people's Home Screens. Quick
/// Connect keeps the kind the first widget shipped with.
enum SideExtendWidgetKind {
    static let quickConnect = "SideExtendMac"
    static let routes = "SideExtendRoutes"
    static let preview = MacHomeWidgetState.previewWidgetKind
    static let actions = MacHomeWidgetState.actionsWidgetKind
    static let lockScreen = "SideExtendLockScreen"
    static let quickAction = "SideExtendQuickAction"
}

@main
struct SideExtendWidgets: WidgetBundle {
    var body: some Widget {
        QuickConnectWidget()
        ConnectionRoutesWidget()
        MacPreviewWidget()
        ActionsWidget()
        // WidgetBundleBuilder runs an `if #available` safely only from iOS 16.1.
        if #available(iOS 16.1, *) { LockScreenWidget() }
        if #available(iOS 17.0, *) { QuickActionWidget() }
    }
}

// MARK: - Timelines

/// The stored state, without the screen picture.
struct MacStateEntry: TimelineEntry {
    let date: Date
    let state: MacHomeWidgetState?
}

/// The stored state and the picture of that same Mac's screen.
struct MacScreenEntry: TimelineEntry {
    let date: Date
    let state: MacHomeWidgetState?
    let picture: MacScreenPicture?
}

private enum MacTimeline {
    static var stored: MacHomeWidgetState? { MacHomeWidgetState.load(from: MacHomeWidgetState.store) }

    static func gallery(now: Date) -> MacHomeWidgetState {
        MacHomeWidgetState(peerID: "gallery", name: "MacBook Pro", token: UUID(), lastSeen: now, route: .wifi,
                           wifi: .init(ready: true, at: now), relay: .init(ready: true, at: now), relaySetUp: true)
    }

    /// Entries only where wording changes. After the last one nothing
    /// changes until the app writes a new state and reloads the widgets.
    static func dates(for state: MacHomeWidgetState?, from now: Date) -> [Date] {
        MacHomeWidgetState.timelineDates(for: state, from: now)
    }
}

private struct MacStateProvider: TimelineProvider {
    func placeholder(in context: Context) -> MacStateEntry {
        MacStateEntry(date: .now, state: MacTimeline.gallery(now: .now))
    }

    func getSnapshot(in context: Context, completion: @escaping (MacStateEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : MacStateEntry(date: .now, state: MacTimeline.stored))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MacStateEntry>) -> Void) {
        let state = MacTimeline.stored
        let entries = MacTimeline.dates(for: state, from: .now).map { MacStateEntry(date: $0, state: state) }
        completion(Timeline(entries: entries, policy: .never))
    }
}

private struct MacScreenProvider: TimelineProvider {
    func placeholder(in context: Context) -> MacScreenEntry {
        MacScreenEntry(date: .now, state: MacTimeline.gallery(now: .now), picture: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (MacScreenEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : entry(at: .now, state: MacTimeline.stored))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MacScreenEntry>) -> Void) {
        let state = MacTimeline.stored
        let picture = MacScreenPreview.picture(for: state, in: MacScreenPreview.sharedDirectory)
        let entries = MacTimeline.dates(for: state, from: .now).map { MacScreenEntry(date: $0, state: state, picture: picture) }
        completion(Timeline(entries: entries, policy: .never))
    }

    private func entry(at date: Date, state: MacHomeWidgetState?) -> MacScreenEntry {
        MacScreenEntry(date: date, state: state, picture: MacScreenPreview.picture(for: state, in: MacScreenPreview.sharedDirectory))
    }
}

// MARK: - Home Screen widgets

private extension MacWidgetLayout {
    init(_ family: WidgetFamily) {
        switch family {
        case .systemSmall: self = .small
        case .systemMedium: self = .medium
        default: self = .large
        }
    }
}

private extension View {
    /// The dashboard surface: a container background from iOS 17, a padded
    /// background before it.
    func sideExtendSurface() -> some View {
        sideExtendBackground().widgetURL(MacHomeWidgetState.openURL)
    }

    @ViewBuilder private func sideExtendBackground() -> some View {
        if #available(iOS 17.0, *) {
            modifier(SideExtendWidgetSurface())
        } else {
            padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MacWidgetPalette.background)
        }
    }
}

@available(iOS 17.0, *)
private struct SideExtendWidgetSurface: ViewModifier {
    @Environment(\.widgetRenderingMode) private var mode

    func body(content: Content) -> some View {
        content
            .environment(\.sideExtendWidgetFullColor, mode == .fullColor)
            .containerBackground(for: .widget) {
                if mode == .fullColor { MacWidgetPalette.background }
            }
    }
}

struct QuickConnectWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SideExtendWidgetKind.quickConnect, provider: MacStateProvider()) { entry in
            QuickConnectEntryView(entry: entry)
        }
        .configurationDisplayName("Quick Connect")
        .description("Check your Mac’s status and use Connect to start a session.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct QuickConnectEntryView: View {
    let entry: MacStateEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        QuickConnectWidgetView(state: entry.state, now: entry.date, layout: MacWidgetLayout(family))
            .sideExtendSurface()
    }
}

struct ConnectionRoutesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SideExtendWidgetKind.routes, provider: MacStateProvider()) { entry in
            RoutesEntryView(entry: entry)
        }
        .configurationDisplayName("Connection Routes")
        .description("Check USB, Wi-Fi / LAN on the same local network, and Away from Home. Each button tries its own route.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

private struct RoutesEntryView: View {
    let entry: MacStateEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        RoutesWidgetView(state: entry.state, now: entry.date, layout: MacWidgetLayout(family))
            .sideExtendSurface()
    }
}

struct MacPreviewWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SideExtendWidgetKind.preview, provider: MacScreenProvider()) { entry in
            MacPreviewEntryView(entry: entry)
        }
        .configurationDisplayName("Mac Preview")
        .description("See your Mac’s last screen preview when enabled. Use Connect to start a session.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

private struct MacPreviewEntryView: View {
    let entry: MacScreenEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        MacPreviewWidgetView(state: entry.state, now: entry.date, picture: entry.picture, layout: MacWidgetLayout(family))
            .sideExtendSurface()
    }
}

struct ActionsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SideExtendWidgetKind.actions, provider: MacScreenProvider()) { entry in
            ActionsWidgetView(state: entry.state, now: entry.date, picture: entry.picture)
                .sideExtendSurface()
        }
        .configurationDisplayName("Actions")
        .description("Control Desktop, Second Display, Trackpad and Away from Home for your Mac.")
        .supportedFamilies([.systemLarge])
    }
}

// MARK: - Lock Screen

@available(iOS 16.1, *)
struct LockScreenWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SideExtendWidgetKind.lockScreen, provider: MacStateProvider()) { entry in
            LockScreenEntryView(entry: entry)
        }
        .configurationDisplayName("Lock Screen")
        .description("Your Mac’s last known status on the Lock Screen. Tap to open SideExtend.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

@available(iOS 16.1, *)
private struct LockScreenEntryView: View {
    let entry: MacStateEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let summary = MacLockScreenSummary(state: entry.state, now: entry.date)
        Group {
            switch family {
            case .accessoryCircular:
                surface(LockScreenWidgetView(summary: summary, layout: .circular), circular: true)
            case .accessoryInline:
                LockScreenWidgetView(summary: summary, layout: .inline)
            default:
                surface(LockScreenWidgetView(summary: summary, layout: .rectangular), circular: false)
            }
        }
        .widgetURL(MacHomeWidgetState.openURL)
    }

    @ViewBuilder private func surface<Content: View>(_ content: Content, circular: Bool) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(for: .widget) { if circular { AccessoryWidgetBackground() } }
        } else if circular {
            ZStack { AccessoryWidgetBackground(); content }
        } else {
            content
        }
    }
}

// MARK: - Quick Action

@available(iOS 17.0, *)
extension MacQuickAction: AppEnum {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Action"
    static let caseDisplayRepresentations: [MacQuickAction: DisplayRepresentation] = [
        .controlDesktop: DisplayRepresentation(title: "Control Desktop", image: .init(systemName: "display")),
        .secondDisplay: DisplayRepresentation(title: "Second Display", image: .init(systemName: "rectangle.on.rectangle")),
        .trackpad: DisplayRepresentation(title: "Trackpad", image: .init(systemName: "rectangle.and.hand.point.up.left")),
        .awayFromHome: DisplayRepresentation(title: "Away from Home", image: .init(systemName: "globe")),
    ]
}

@available(iOS 17.0, *)
struct QuickActionIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Quick Action"
    static let description = IntentDescription("Choose what this widget does for your Mac.")

    @Parameter(title: "Action", default: .controlDesktop)
    var action: MacQuickAction
}

@available(iOS 17.0, *)
struct QuickActionEntry: TimelineEntry {
    let date: Date
    let state: MacHomeWidgetState?
    let quick: MacQuickAction
}

@available(iOS 17.0, *)
private struct QuickActionProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> QuickActionEntry {
        QuickActionEntry(date: .now, state: MacTimeline.gallery(now: .now), quick: .controlDesktop)
    }

    func snapshot(for configuration: QuickActionIntent, in context: Context) async -> QuickActionEntry {
        QuickActionEntry(date: .now, state: context.isPreview ? MacTimeline.gallery(now: .now) : MacTimeline.stored,
                         quick: configuration.action)
    }

    func timeline(for configuration: QuickActionIntent, in context: Context) async -> Timeline<QuickActionEntry> {
        let state = MacTimeline.stored
        let entries = MacTimeline.dates(for: state, from: .now).map {
            QuickActionEntry(date: $0, state: state, quick: configuration.action)
        }
        return Timeline(entries: entries, policy: .never)
    }
}

@available(iOS 17.0, *)
struct QuickActionWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: SideExtendWidgetKind.quickAction, intent: QuickActionIntent.self,
                               provider: QuickActionProvider()) { entry in
            QuickActionWidgetView(quick: entry.quick, state: entry.state, now: entry.date)
                .sideExtendSurface()
        }
        .configurationDisplayName("Quick Action")
        .description("One action you choose for your Mac: Control Desktop, Second Display, Trackpad or Away from Home.")
        .supportedFamilies([.systemSmall])
    }
}
