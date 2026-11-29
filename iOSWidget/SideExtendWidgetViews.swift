import SwiftUI
import WidgetKit

// Widget views render once per timeline entry and never read the clock: every
// time they show is absolute ("Ready · 12:38 AM") and comes from stored data or
// the entry's date, so no wording goes stale between entries.

/// The size a widget view lays out for. The extension maps `WidgetFamily`
/// onto it; the preview tests pick one directly.
enum MacWidgetLayout {
    case small, medium, large
}

enum MacLockScreenLayout {
    case circular, rectangular, inline
}

/// Everything a Lock Screen widget shows. It has no image field, so a
/// picture of the Mac's screen cannot reach the Lock Screen.
struct MacLockScreenSummary: Equatable {
    let name: String?
    let status: String
    let shortStatus: String
    let checked: Date?
    let tone: MacWidgetActionTile.Tone

    init(state: MacHomeWidgetState?, now: Date) {
        guard let state else {
            (name, status, shortStatus, checked, tone) = (nil, "Pair a Mac", "Pair", nil, .unavailable)
            return
        }
        name = state.name
        let status = state.status(at: now)
        (self.status, tone) = MacWidgetActionTile.describe(status)
        switch status {
        case .ready(let date): (shortStatus, checked) = ("Ready", date)
        case .offline(let date): (shortStatus, checked) = ("Offline", date)
        case .stale, .notChecked: (shortStatus, checked) = ("Check", nil)
        }
    }
}

enum MacWidgetText {
    /// When a screen picture was taken, relative to the entry being drawn:
    /// the time of day on the same day, the date before that.
    static func screenTime(_ captured: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        if calendar.isDate(captured, inSameDayAs: now) {
            formatter.timeStyle = .short
        } else {
            formatter.setLocalizedDateFormatFromTemplate("MMM d")
        }
        return formatter.string(from: captured)
    }

    /// "Ready · 12:38 AM" for a fresh reading; the plain status otherwise.
    static func reading(_ reading: MacHomeWidgetState.Reading) -> Text {
        switch reading {
        case .ready(let date): return Text("Ready · ") + Text(date, style: .time)
        case .notReady(let date): return Text("Not ready · ") + Text(date, style: .time)
        default: return Text(MacWidgetActionTile.describe(reading).0)
        }
    }

    static func status(_ status: MacHomeWidgetState.Status, showsTime: Bool = true) -> Text {
        let text = MacWidgetActionTile.describe(status).0
        switch status {
        case .ready(let date) where showsTime, .offline(let date) where showsTime:
            return Text("\(text) · ") + Text(date, style: .time)
        default:
            return Text(text)
        }
    }
}

enum MacWidgetPalette {
    static let attention = Color(red: 0.45, green: 0.68, blue: 1.0)
    static let tileBorder = Color.white.opacity(0.14)
    static let text = Color(red: 0.86, green: 0.88, blue: 0.91)

    static var background: some View { PhoneDashboardBackdrop() }

    static func color(_ tone: MacWidgetActionTile.Tone) -> Color {
        switch tone {
        case .ready: return PhoneHomeStyle.green
        case .attention: return attention
        case .idle: return PhoneHomeStyle.secondary
        case .unavailable: return PhoneHomeStyle.tertiary
        }
    }

    static func accent(for route: DesktopConnectionRoute) -> Color {
        switch route {
        case .usb: return PhoneDashboardColor.wiredOrange
        case .wifi: return PhoneDashboardColor.cyan
        case .awayFromHome: return PhoneHomeStyle.green
        }
    }

    static func accent(for action: MacQuickAction) -> Color {
        switch action {
        case .controlDesktop: return accent(for: .wifi)
        case .secondDisplay: return PhoneDashboardColor.violet
        case .trackpad: return PhoneHomeStyle.icon
        case .awayFromHome: return accent(for: DesktopConnectionRoute.awayFromHome)
        }
    }
}

private struct WidgetFullColorKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var sideExtendWidgetFullColor: Bool {
        get { self[WidgetFullColorKey.self] }
        set { self[WidgetFullColorKey.self] = newValue }
    }
}

private extension View {
    @ViewBuilder func sideExtendWidgetAccent() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) { widgetAccentable() }
        else { self }
    }

    func mutedWidgetArtwork(when muted: Bool) -> some View {
        saturation(muted ? 0.45 : 1).opacity(muted ? 0.62 : 1)
    }
}

private struct WidgetLaptopArt: View {
    @Environment(\.sideExtendWidgetFullColor) private var fullColor

    var body: some View {
        if fullColor {
            PhoneLaptopArt(violetWallpaper: true)
        } else {
            Image(systemName: "laptopcomputer").resizable().scaledToFit()
                .padding(12).accessibilityHidden(true)
        }
    }
}

// MARK: - Quick Connect

struct QuickConnectWidgetView: View {
    let state: MacHomeWidgetState?
    let now: Date
    let layout: MacWidgetLayout

    var body: some View {
        if layout == .small {
            details
        } else {
            HStack(spacing: 16) {
                WidgetLaptopArt().frame(width: 112, height: 72)
                details
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            WidgetBrand()
            Spacer(minLength: 6)
            MacName(name: state?.name ?? "Pair a Mac", lines: 2)
            StatusLine(state: state, now: now).padding(.top, 3)
            Spacer(minLength: 6)
            WidgetConnectPill(state: state, now: now, layout: layout)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

// MARK: - Connection Routes

struct RoutesWidgetView: View {
    let state: MacHomeWidgetState?
    let now: Date
    let layout: MacWidgetLayout

    var body: some View {
        if let state {
            if layout == .large { large(state) } else { compact(state) }
        } else {
            NoMacView(layout: layout)
        }
    }

    private func compact(_ state: MacHomeWidgetState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                WidgetBrandMark()
                MacName(name: state.name, lines: 1, font: .phone(.footnote, weight: .semibold))
            }
            HStack(spacing: 6) {
                ForEach(DesktopConnectionRoute.allCases) { route in
                    WidgetLink(url: state.url(.connect(route))) {
                        RouteTile(route: route, reading: state.reading(route, at: now))
                    }
                }
            }
        }
    }

    private func large(_ state: MacHomeWidgetState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            MacHeader(state: state, now: now)
            ForEach(DesktopConnectionRoute.allCases) { route in
                WidgetLink(url: state.url(.connect(route))) {
                    RouteRow(route: route, reading: state.reading(route, at: now))
                }
            }
            Spacer(minLength: 0)
            Text("Each button tries only its own route.")
                .font(.phone(.caption2))
                .foregroundColor(PhoneHomeStyle.secondary)
        }
    }
}

private struct RouteTile: View {
    let route: DesktopConnectionRoute
    let reading: MacHomeWidgetState.Reading

    var body: some View {
        let (status, tone) = MacWidgetActionTile.describe(reading)
        VStack(spacing: 3) {
            RouteIcon(route: route, tone: tone, size: 19)
            Text(route.title)
                .font(.phone(.footnote, weight: .semibold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Text(status)
                .font(.phone(.caption2, weight: .semibold))
                .foregroundColor(tone == .ready ? PhoneHomeStyle.green : MacWidgetPalette.text)
                .lineLimit(1)
            switch reading {
            case .ready(let date), .notReady(let date):
                Text(date, style: .time)
                    .font(.phone(.caption2))
                    .foregroundColor(PhoneHomeStyle.secondary)
                    .lineLimit(1)
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TileBackground(accent: MacWidgetPalette.accent(for: route), tone: tone))
    }
}

private struct RouteRow: View {
    let route: DesktopConnectionRoute
    let reading: MacHomeWidgetState.Reading

    var body: some View {
        let tone = MacWidgetActionTile.describe(reading).1
        HStack(spacing: 12) {
            RouteIcon(route: route, tone: tone, size: 20)
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color.white.opacity(0.08)))
            VStack(alignment: .leading, spacing: 2) {
                Text(route.title).font(.phone(.subheadline, weight: .semibold)).foregroundColor(.white)
                MacWidgetText.reading(reading)
                    .font(.phone(.caption))
                    .foregroundColor(tone == .ready ? PhoneHomeStyle.green : MacWidgetPalette.text)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(PhoneHomeStyle.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(TileBackground(accent: MacWidgetPalette.accent(for: route), tone: tone))
    }
}

private struct RouteIcon: View {
    let route: DesktopConnectionRoute
    let tone: MacWidgetActionTile.Tone
    let size: CGFloat

    var body: some View {
        let color = MacWidgetPalette.accent(for: route)
        Group {
            if route == .usb {
                PhoneUSBGlyph(color: color).frame(width: size * 0.62, height: size + 2)
            } else {
                Image(systemName: route.symbol)
                    .font(.system(size: size, weight: .regular))
                    .foregroundColor(color)
                    .frame(height: size + 2)
            }
        }
        .mutedWidgetArtwork(when: tone != .ready)
        .sideExtendWidgetAccent()
    }
}

// MARK: - Mac Preview

struct MacPreviewWidgetView: View {
    let state: MacHomeWidgetState?
    let now: Date
    let picture: MacScreenPicture?
    let layout: MacWidgetLayout

    var body: some View {
        switch layout {
        case .small:
            VStack(alignment: .leading, spacing: 4) {
                ScreenThumbnail(picture: picture, now: now, compact: true, hint: nil, refreshURL: smallRefreshURL)
                MacName(name: state?.name ?? "Pair a Mac", lines: 1, font: .phone(.footnote, weight: .semibold))
                StatusLine(state: state, now: now, showsTime: false)
                WidgetConnectPill(state: state, now: now, layout: layout)
            }
        case .medium:
            HStack(spacing: 12) {
                ScreenThumbnail(picture: picture, now: now, compact: true, hint: previewNote(short: true),
                                refreshURL: refreshURL).frame(width: 156)
                VStack(alignment: .leading, spacing: 3) {
                    MacName(name: state?.name ?? "Pair a Mac", lines: 2, font: .phone(.subheadline, weight: .semibold))
                    StatusLine(state: state, now: now)
                    Spacer(minLength: 4)
                    WidgetConnectPill(state: state, now: now, layout: layout)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .large:
            VStack(alignment: .leading, spacing: 10) {
                ScreenThumbnail(picture: picture, now: now, compact: false, hint: previewNote(short: false),
                                refreshURL: refreshURL)
                HStack(alignment: .bottom, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        MacName(name: state?.name ?? "Pair a Mac", lines: 2, font: .phone(.headline))
                        StatusLine(state: state, now: now)
                    }
                    Spacer(minLength: 0)
                    WidgetConnectPill(state: state, now: now, layout: layout)
                }
            }
        }
    }

    private var refreshURL: URL? {
        guard state?.screenPreviews == true else { return nil }
        return state?.url(.refreshSnapshot)
    }

    private var smallRefreshURL: URL? {
        if #available(iOS 17.0, *) { return refreshURL }
        return nil
    }

    private func previewNote(short: Bool) -> String? {
        guard let state else { return short ? nil : "Pair a Mac in SideExtend." }
        if state.screenPreviews == true {
            return short ? "No preview yet" : "Refresh to see the Mac’s screen, or open a Control Desktop session."
        }
        return short ? "Preview is off" : "Turn on Show Mac screen in widgets in SideExtend Settings."
    }
}

/// The Mac's screen from the last session with the time it was taken, or a
/// drawn laptop when there is no picture. The picture never shows without
/// its time.
private struct ScreenThumbnail: View {
    let picture: MacScreenPicture?
    let now: Date
    let compact: Bool
    let hint: String?
    let refreshURL: URL?
    @Environment(\.sideExtendWidgetFullColor) private var fullColor

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            if fullColor, let picture {
                // The frame sizes the thumbnail; the picture fills it.
                Color.clear
                    .overlay(Image(decorative: picture.image, scale: 1).resizable().aspectRatio(contentMode: .fill))
                    .clipped()
                    .privacySensitive()
                Text(compact ? MacWidgetText.screenTime(picture.capturedAt, now: now)
                             : "Screen as of \(MacWidgetText.screenTime(picture.capturedAt, now: now))")
                    .font(.phone(.caption2, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.62)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                    .padding(6)
            } else {
                if fullColor { PhoneDashboardCardFill(featured: true) }
                else { Color.white.opacity(0.08) }
                VStack(spacing: 6) {
                    WidgetLaptopArt().aspectRatio(1.55, contentMode: .fit).frame(maxWidth: 96, maxHeight: 62)
                    if let note = fullColor || picture == nil ? hint : (compact ? nil : "Open SideExtend to view your Mac") {
                        Text(note)
                            .font(.phone(.caption2))
                            .foregroundColor(PhoneHomeStyle.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.horizontal, 8)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(shape)
        .overlay(shape.strokeBorder(MacWidgetPalette.tileBorder, lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            if fullColor, let refreshURL {
                WidgetLink(url: refreshURL) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.black.opacity(0.72), in: Circle())
                        .contentShape(Circle())
                        .accessibilityLabel("Refresh Mac preview")
                        .accessibilityHint("Opens SideExtend")
                }
                .padding(4)
            }
        }
    }
}

// MARK: - Actions

struct ActionsWidgetView: View {
    let state: MacHomeWidgetState?
    let now: Date
    let picture: MacScreenPicture?

    var body: some View {
        if let state {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    MacHeaderText(state: state, now: now)
                    Spacer(minLength: 0)
                    if picture != nil || state.screenPreviews == true {
                        ScreenThumbnail(picture: picture, now: now, compact: true, hint: nil,
                                        refreshURL: state.screenPreviews == true ? state.url(.refreshSnapshot) : nil)
                            .frame(width: 116, height: 72)
                    } else {
                        WidgetLaptopArt().frame(width: 84, height: 54)
                    }
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(MacQuickAction.allCases, id: \.self) { quick in
                        let tile = MacWidgetActionTile(quick, state: state, now: now)
                        WidgetLink(url: tile.url) { ActionTile(tile: tile, quick: quick) }
                    }
                }
            }
        } else {
            NoMacView(layout: .large)
        }
    }
}

private struct ActionTile: View {
    let tile: MacWidgetActionTile
    let quick: MacQuickAction

    var body: some View {
        let accent = MacWidgetPalette.accent(for: quick)
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: tile.symbol)
                .font(.system(size: 20, weight: .regular))
                .foregroundColor(accent)
                .frame(height: 24)
                .mutedWidgetArtwork(when: tile.tone != .ready)
                .sideExtendWidgetAccent()
            Spacer(minLength: 2)
            Text(tile.title)
                .font(.phone(.footnote, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            ToneLabel(text: Text(tile.detail), tone: tile.tone)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
        .background(TileBackground(accent: accent, tone: tile.tone, emphasized: quick == .controlDesktop,
                                   mirrored: quick == .secondDisplay))
    }
}

// MARK: - Quick Action

struct QuickActionWidgetView: View {
    let quick: MacQuickAction
    let state: MacHomeWidgetState?
    let now: Date

    var body: some View {
        let tile = MacWidgetActionTile(quick, state: state, now: now)
        let accent = MacWidgetPalette.accent(for: quick)
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: tile.symbol)
                .font(.system(size: 21, weight: .regular))
                .foregroundColor(accent)
                .mutedWidgetArtwork(when: tile.tone != .ready)
                .sideExtendWidgetAccent()
                .frame(width: 34, height: 32)
                .background(TileBackground(accent: accent, tone: tile.tone, corner: 12))
            Spacer(minLength: 3)
            Text(tile.title)
                .font(.phone(.subheadline, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            MacName(name: state?.name ?? "SideExtend", lines: 1, font: .phone(.caption), color: PhoneHomeStyle.secondary)
                .padding(.top, 1)
            ToneLabel(text: Text(tile.detail), tone: tile.tone).padding(.top, 4)
            WidgetPill(title: state == nil ? "Open" : "Connect", url: state == nil ? nil : tile.url,
                       muted: state != nil && tile.tone != .ready)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

// MARK: - Lock Screen

struct LockScreenWidgetView: View {
    let summary: MacLockScreenSummary
    let layout: MacLockScreenLayout

    var body: some View {
        switch layout {
        case .circular:
            VStack(spacing: 1) {
                Image(systemName: "laptopcomputer").font(.system(size: 20, weight: .semibold))
                Text(summary.shortStatus).font(.system(size: 11, weight: .semibold)).lineLimit(1)
            }
        case .rectangular:
            VStack(alignment: .leading, spacing: 1) {
                Label("SideExtend", systemImage: "laptopcomputer")
                    .font(.system(size: 12, weight: .semibold))
                Text(summary.name ?? "No Mac paired")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .privacySensitive(summary.name != nil)
                statusText.font(.system(size: 13)).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .inline:
            Label { statusText } icon: { Image(systemName: "laptopcomputer") }
        }
    }

    private var statusText: Text {
        guard let checked = summary.checked else { return Text(summary.status) }
        return Text("\(summary.status) · ") + Text(checked, style: .time)
    }
}

// MARK: - Pieces

/// A tap target inside a widget. The macOS preview renders
/// draw the label alone, since ImageRenderer cannot draw a `Link`.
private struct WidgetLink<Label: View>: View {
    let url: URL
    @ViewBuilder let label: Label

    var body: some View {
        #if os(iOS)
        Link(destination: url) { label }
        #else
        label
        #endif
    }
}

private struct NoMacView: View {
    let layout: MacWidgetLayout

    var body: some View {
        HStack(spacing: 14) {
            WidgetLaptopArt().frame(width: layout == .large ? 112 : 84, height: layout == .large ? 72 : 54)
            VStack(alignment: .leading, spacing: 4) {
                WidgetBrand()
                Text("Pair a Mac").font(.phone(.headline)).foregroundColor(.white)
                Text("Open SideExtend to pair your Mac.")
                    .font(.phone(.caption))
                    .foregroundColor(PhoneHomeStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                WidgetPill(title: "Open").padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MacHeader: View {
    let state: MacHomeWidgetState
    let now: Date

    var body: some View {
        HStack(spacing: 12) {
            WidgetLaptopArt().frame(width: 72, height: 46)
            MacHeaderText(state: state, now: now)
            Spacer(minLength: 0)
        }
    }
}

private struct MacHeaderText: View {
    let state: MacHomeWidgetState
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            MacName(name: state.name, lines: 2, font: .phone(.headline))
            StatusLine(state: state, now: now)
        }
    }
}

private struct WidgetBrand: View {
    var body: some View {
        HStack(spacing: 5) {
            WidgetBrandMark()
            Text("Side\(Text("Extend").foregroundColor(PhoneDashboardColor.brandBlue))")
                .foregroundColor(.white)
                .font(.phone(.caption, weight: .bold))
        }
        .lineLimit(1)
    }
}

private final class WidgetArtworkBundle {}

private struct WidgetBrandMark: View {
    @Environment(\.sideExtendWidgetFullColor) private var fullColor

    var body: some View {
        Image("AppLogo", bundle: Bundle(for: WidgetArtworkBundle.self))
            .renderingMode(fullColor ? .original : .template)
            .resizable().scaledToFit().frame(width: 23, height: 16)
            .foregroundColor(.white)
            .brightness(fullColor ? 0.32 : 0)
            .sideExtendWidgetAccent()
            .accessibilityHidden(true)
    }
}

private struct MacName: View {
    let name: String
    let lines: Int
    var font: Font = .phone(.headline)
    var color: Color = .white

    var body: some View {
        Text(name)
            .font(font)
            .foregroundColor(color)
            .lineLimit(lines)
            .minimumScaleFactor(0.9)
            .privacySensitive()
    }
}

private struct StatusLine: View {
    let state: MacHomeWidgetState?
    let now: Date
    var showsTime = true

    var body: some View {
        if let state {
            let status = state.status(at: now)
            ToneLabel(text: MacWidgetText.status(status, showsTime: showsTime),
                      tone: MacWidgetActionTile.describe(status).1)
        } else {
            ToneLabel(text: Text("Not paired"), tone: .unavailable)
        }
    }
}

private struct ToneLabel: View {
    let text: Text
    let tone: MacWidgetActionTile.Tone

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(MacWidgetPalette.color(tone)).frame(width: 7, height: 7)
                .sideExtendWidgetAccent()
            text
                .font(.phone(.caption2, weight: .medium))
                .foregroundColor(MacWidgetPalette.text)
                .lineLimit(1)
        }
    }
}

private struct WidgetConnectPill: View {
    let state: MacHomeWidgetState?
    let now: Date
    let layout: MacWidgetLayout

    var body: some View {
        let url = connectionURL
        let ready = state.map { MacWidgetActionTile.describe($0.status(at: now)).1 == .ready } ?? false
        WidgetPill(title: url == nil ? "Open" : "Connect", url: url, muted: url != nil && !ready)
    }

    private var connectionURL: URL? {
        if #available(iOS 17.0, *) {
            return state?.url(.connectBest)
        }
        return layout == .small ? nil : state?.url(.connectBest)
    }
}

private struct WidgetPill: View {
    let title: String
    var url: URL? = nil
    var muted = false
    @Environment(\.sideExtendWidgetFullColor) private var fullColor

    var body: some View {
        if let url {
            WidgetLink(url: url) { pill }
        } else {
            pill
        }
    }

    private var pill: some View {
        HStack(spacing: 5) {
            Text(title).font(.phone(.footnote, weight: .semibold))
            Image(systemName: "arrow.right").font(.system(size: 11, weight: .bold))
        }
        .foregroundColor(.white)
        .sideExtendWidgetAccent()
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            Group {
                if fullColor {
                    Capsule().fill(LinearGradient(colors: [Color(red: 0.05, green: 0.36, blue: 0.75),
                                                           Color(red: 0.20, green: 0.24, blue: 0.64)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing))
                } else {
                    Capsule().fill(Color.white.opacity(0.15))
                }
            }
            .mutedWidgetArtwork(when: muted)
        }
        .overlay(Capsule().strokeBorder(fullColor ? PhoneDashboardColor.cyan.opacity(0.7) : .white.opacity(0.24),
                                       lineWidth: 1)
            .mutedWidgetArtwork(when: muted).allowsHitTesting(false))
        .contentShape(Capsule())
        .lineLimit(1)
    }
}

private struct TileBackground: View {
    let accent: Color
    let tone: MacWidgetActionTile.Tone
    var emphasized = true
    var mirrored = false
    var corner: CGFloat = 14
    @Environment(\.sideExtendWidgetFullColor) private var fullColor

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        let highlighted = emphasized && tone == .ready
        Group {
            if fullColor {
                PhoneDashboardTileFill(tint: accent, primary: highlighted, mirrored: mirrored).clipShape(shape)
            } else {
                shape.fill(Color.white.opacity(0.10))
            }
        }
        .overlay(shape.strokeBorder(fullColor ? accent.opacity(highlighted ? 0.72 : 0.40) : MacWidgetPalette.tileBorder,
                                   lineWidth: 1))
        .mutedWidgetArtwork(when: tone != .ready)
        .allowsHitTesting(false)
    }
}
