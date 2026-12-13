import SwiftUI

/// The selected Mac's stored screen picture and the state of a refresh.
/// The picture is always the selected Mac's own; the caller never passes
/// another Mac's picture.
struct PhoneHomeScreenPreview {
    var picture: MacScreenPicture?
    var refreshing = false
    /// The last refresh's failure, cleared by the next success or Mac change.
    var failure: MacWidgetSnapshot.Failure?
    /// The person's "Show Mac screen previews" setting.
    var previewsOn = false
}

/// What Studio says about the selected Mac on its status line.
struct PhoneHomeStudioStatus: Equatable {
    enum Tone: Equatable { case online, connected, connecting, checking, offline }

    let text: String
    let tone: Tone

    /// An active session wins over reachability, and each names its route the
    /// way the shortcuts do.
    init(_ snapshot: PhoneHomeSnapshot) {
        func joined(_ title: String, _ route: DesktopConnectionRoute?) -> String {
            route.map { "\(title) · \($0.studioTitle)" } ?? title
        }
        switch (snapshot.session, snapshot.mac?.presence) {
        case (.connected(let route)?, _): (text, tone) = (joined("Connected", route), .connected)
        case (.connecting(let route)?, _): (text, tone) = (joined("Connecting", route), .connecting)
        case (nil, .online?): (text, tone) = (joined("Online", snapshot.bestAvailableRoute), .online)
        case (nil, .checking?): (text, tone) = ("Checking…", .checking)
        case (nil, .offline?), (nil, nil): (text, tone) = ("Offline", .offline)
        }
    }

    /// Latency is shown only once measured, and never for an offline Mac.
    static func latency(_ snapshot: PhoneHomeSnapshot) -> String? {
        guard let mac = snapshot.mac, mac.presence != .offline || snapshot.session != nil,
              let ms = mac.latencyMs else { return nil }
        return "\(Int(ms.rounded())) ms"
    }
}

extension DesktopConnectionRoute {
    /// The route as Studio's shortcuts name it.
    var studioTitle: String {
        switch self {
        case .usb: return PhoneHomeSnapshot.Action.wiredUSB.title
        case .wifi: return PhoneHomeSnapshot.Action.wifi.title
        case .awayFromHome: return PhoneHomeSnapshot.Action.remoteAccess.title
        }
    }
}

extension PhoneHomeScreenPreview {
    /// "Updated 3:49 PM" while the picture is current, "Last updated …" once
    /// a refresh failed or the Mac is offline. Older pictures add their date.
    static func caption(capturedAt: Date, stale: Bool, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = calendar.isDate(capturedAt, inSameDayAs: now)
            ? capturedAt.formatted(date: .omitted, time: .shortened)
            : capturedAt.formatted(date: .abbreviated, time: .shortened)
        return "\(stale ? "Last updated" : "Updated") \(time)"
    }

    static func optInMessage(macName: String) -> String {
        "SideExtend saves a still of the selected Mac (\(macName)) on this device for display on Home and in your widgets. "
            + "Refresh or leave a desktop session to update it. To delete it, turn off Show Mac screen previews in Settings or forget the Mac."
    }
}

extension MacWidgetSnapshot.Failure {
    /// The Mac declined because Allow widget snapshots, or Remote Control, is
    /// off there. Its reply carries only this message.
    var isOffOnMac: Bool { kind == .declined && message.contains("Allow widget snapshots") }

    var studioHeadline: String { isOffOnMac ? "Off on Mac" : kind.headline }

    var studioMessage: String {
        guard isOffOnMac else { return message }
        return "On your Mac, open SideExtend and choose Remote Control. Turn on Allow Remote Control, then Allow widget "
            + "snapshots. Keep your Mac awake and unlocked, then tap refresh."
    }
}

/// Studio: the selected Mac's still screen preview leads, with Quick Connect,
/// four route shortcuts and the other Home actions below. A pure function of
/// the shared snapshot and preview; every tap calls a shared Home action.
///
/// Everything fits on one screen without scrolling or empty bands. The
/// preview always has the Mac screen's own shape; spare height goes to the
/// controls and is then shared out as spacing. Wide screens put the
/// preview beside the controls. Only accessibility text sizes, or a status
/// card on a very small screen, fall back to scrolling.
struct PhoneHomeStudio<Footer: View>: View {
    let snapshot: PhoneHomeSnapshot
    let preview: PhoneHomeScreenPreview
    let logo: Image
    let canConnect: Bool
    var actions = PhoneHomeActions()
    @ViewBuilder var footer: Footer

    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .body) private var dotSize: CGFloat = 10
    @State private var showsFailure = false
    /// Natural heights of the header and the controls, measured each layout.
    @State private var measured: [StudioPart: CGFloat] = [:]

    private static var tileSpacing: CGFloat { 8 }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            if StudioLayout(size: size, textSize: textSize) == .sideBySide {
                sideBySide(size)
            } else {
                stacked(size)
            }
        }
        .foregroundColor(.white)
        .background { PhoneDashboardBackdrop().ignoresSafeArea().accessibilityHidden(true) }
        .environment(\.colorScheme, .dark)
        .onPreferenceChange(StudioHeights.self) { measured = $0 }
        .alert(preview.failure?.studioHeadline ?? "", isPresented: $showsFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(preview.failure?.studioMessage ?? "")
        }
    }

    // MARK: Layouts

    private func margin(_ width: CGFloat) -> CGFloat { min(28, max(14, (width * 0.04).rounded())) }

    /// Phones in portrait, the Duo cover screen, narrow windows. `StudioFill`
    /// hands spare height to the preview first, then to the controls, so the
    /// screen is filled from the header to the last row of tiles.
    private func stacked(_ size: CGSize) -> some View {
        let margin = margin(size.width)
        // A tall iPad widens the column, so the preview and taller tiles take
        // the height instead of empty bands. Phones and the Duo are unchanged.
        let maxWidth = min(size.width, max(760, (size.height * 0.75).rounded()))
        let width = maxWidth - 2 * margin
        return ScrollView {
            StudioFill(height: size.height - 16) {
                header.studioFit(.fixed, gap: 0)
                heroView.studioFit(.hero(aspect: heroAspect))
                identity
                controls(width: width, columns: 4, rowGrowth: width >= 640 ? 96 : 40, anchorLow: true)
            }
            .padding(.horizontal, margin)
            .padding(.top, 4)
            .padding(.bottom, 12)
            .frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
        }
        .studioBounceOnlyWhenScrolling()
    }

    /// Landscape phones, the Duo inner screen and iPad: the preview and the
    /// Mac's name on the left, the controls on the right, both the same height
    /// and centred below the header.
    private func sideBySide(_ size: CGSize) -> some View {
        let margin = margin(size.width)
        let content = min(size.width - 2 * margin, 1320)
        let available = size.height - 4 - (measured[.header] ?? 44) - 10 - 12
        let identityHeight = measured[.identity] ?? 48
        // The preview gets the width its height can use at the Mac screen's
        // shape; the controls column takes the rest: at least 280 points or
        // 28% of the width, at most 420 points or half the width.
        let aspect = heroAspect
        let wanted = StudioFit.heroWidth(height: available - 10 - identityHeight, aspect: aspect)
        let column = min(420, max(280, (content * 0.28).rounded(), min(content - 24 - wanted, ((content - 24) / 2).rounded(.down))))
        let heroHeight = max(StudioFit.heroMinimum, min(StudioFit.heroHeight(width: content - column - 24, aspect: aspect),
                                                        available - 10 - identityHeight))
        let heroWidth = StudioFit.heroWidth(height: heroHeight, aspect: aspect)
        let left = heroHeight + 10 + identityHeight
        let right = min(available, max(left, measured[.controls] ?? left))
        return VStack(spacing: 10) {
            header.measure(.header)
            HStack(alignment: .center, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    heroView.frame(width: heroWidth, height: heroHeight)
                    identity.measure(.identity)
                }
                .frame(width: heroWidth)
                ScrollView {
                    StudioFill(height: left) {
                        let tall = available >= 420
                        controls(width: column, columns: tall ? 2 : 4, rowGrowth: tall ? 120 : 40, anchorLow: false)
                    }
                    .measure(.controls)
                }
                .studioBounceOnlyWhenScrolling()
                .frame(width: column, height: right)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, margin)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .frame(maxWidth: content + 2 * margin)
        .frame(maxWidth: .infinity)
    }

    private var heroAspect: CGFloat {
        StudioFit.heroAspect(width: preview.picture?.image.width, height: preview.picture?.image.height)
    }

    private var heroView: some View {
        PhoneStudioHero(macName: snapshot.mac?.name, preview: preview,
                        stale: preview.failure != nil || (snapshot.mac?.presence == .offline && snapshot.session == nil),
                        refresh: actions.refreshPreview, turnOn: actions.turnOnPreviews,
                        explainFailure: { showsFailure = true })
    }

    /// The Mac's name and status, or the unpaired introduction.
    @ViewBuilder private var identity: some View {
        if let mac = snapshot.mac { macRow(mac) } else { unpairedIntro }
    }

    /// The primary action, any status card, then the tiles, as direct children
    /// of `StudioFill`. With `anchorLow`, leftover height sits above the
    /// primary action so the controls stay in thumb reach.
    @ViewBuilder private func controls(width: CGFloat, columns: Int, rowGrowth: CGFloat, anchorLow: Bool) -> some View {
        if snapshot.mac != nil {
            primaryButton(title: "Quick Connect", symbol: "display", identifier: "home-quick-connect",
                          hint: "Connects to the desktop and automatically chooses USB, Wi-Fi / LAN, or Remote Access",
                          action: actions.quickConnect)
                .studioFit(.grow(12), gap: 14, slackBefore: anchorLow)
        } else {
            primaryButton(title: "Pair New Mac", symbol: "qrcode.viewfinder", identifier: "home-pair-new-mac",
                          hint: "Scan the pairing QR code shown on your Mac", action: actions.addMac)
                .studioFit(.grow(12), gap: 14, slackBefore: anchorLow)
            Button(action: actions.enterPairingCode) {
                Text("Enter pairing code").font(.phone(.subheadline, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressStyle())
            .foregroundColor(StudioColor.link)
            .disabled(!canConnect)
            .accessibilityIdentifier("home-enter-pairing-code")
            .studioFit(.fixed, gap: 2)
        }
        footer
        if let tile = StudioTileWidth(contentWidth: width, spacing: Self.tileSpacing, textSize: textSize, columns: columns) {
            let routes = PhoneHomeSnapshot.Action.allCases
            ForEach(Array(stride(from: 0, to: routes.count, by: columns)), id: \.self) { start in
                routeRow(Array(routes[start..<min(start + columns, routes.count)]), tile)
                    .studioFit(.grow(rowGrowth), gap: start == 0 ? 10 : Self.tileSpacing)
            }
            if columns == 4 {
                HStack(spacing: Self.tileSpacing) {
                    trackpadTile(compact: true).frame(width: tile.double)
                    accountTiles(tile)
                }
                .studioAlignedCells()
                .studioFit(.grow(rowGrowth), gap: Self.tileSpacing)
            } else {
                trackpadTile(compact: true).frame(width: tile.double)
                    .studioFit(.grow(rowGrowth), gap: Self.tileSpacing)
                HStack(spacing: Self.tileSpacing) { accountTiles(tile) }
                    .studioAlignedCells()
                    .studioFit(.grow(rowGrowth), gap: Self.tileSpacing)
            }
        } else {
            listControls
        }
    }

    // MARK: Header

    private var header: some View {
        Group {
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) { wordmark; headerButtons }
            } else {
                HStack(spacing: 4) { wordmark; Spacer(minLength: 0); headerButtons }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var wordmark: some View {
        HStack(spacing: 9) {
            logo.resizable().scaledToFit().frame(width: 36, height: 24)
                .blendMode(.lighten).accessibilityHidden(true)
            Text("SideExtend")
                .font(.phone(.title2, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
        }
        #if os(iOS)
        .modifier(HomePlanLabel())
        #endif
    }

    private var headerButtons: some View {
        HStack(spacing: 2) {
            StudioIconButton(symbol: "bell", label: "Alerts", identifier: "home-alerts",
                             badge: !snapshot.alerts.isEmpty, action: actions.openAlerts)
                .accessibilityValue(snapshot.alerts.isEmpty ? "None" : "\(snapshot.alerts.count)")
            StudioIconButton(symbol: "gearshape", label: "Settings & help", identifier: "home-settings",
                             action: actions.openSettings)
        }
    }

    // MARK: Mac

    private func macRow(_ mac: PhoneHomeSnapshot.Mac) -> some View {
        let status = PhoneHomeStudioStatus(snapshot)
        let latency = PhoneHomeStudioStatus.latency(snapshot)
        return Button(action: actions.openDetails) {
            Group {
                if textSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 6) {
                        macIdentity(mac, status: status)
                        HStack {
                            if let latency { Text(latency).monospacedDigit() }
                            Spacer(minLength: 0)
                            chevron
                        }
                        .font(.phone(.body))
                        .foregroundColor(StudioColor.secondary)
                    }
                } else {
                    HStack(spacing: 10) {
                        macIdentity(mac, status: status)
                        Spacer(minLength: 0)
                        if let latency {
                            Text(latency).font(.phone(.body)).monospacedDigit()
                                .foregroundColor(StudioColor.secondary)
                                .fixedSize()
                        }
                        chevron
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(mac.name)
        .accessibilityValue([status.text, latency.map { "Latency \($0.replacingOccurrences(of: " ms", with: " milliseconds"))" }]
            .compactMap { $0 }.joined(separator: ". "))
        .accessibilityHint("Shows connection details")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("home-mac-card")
    }

    private func macIdentity(_ mac: PhoneHomeSnapshot.Mac, status: PhoneHomeStudioStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(mac.name)
                .font(.phone(.headline, weight: .semibold))
                .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle().fill(StudioColor.tone(status.tone)).frame(width: dotSize, height: dotSize)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + dotSize * 0.4 }
                Text(status.text)
                    .font(.phone(.subheadline))
                    .foregroundColor(StudioColor.secondary)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .layoutPriority(1)
    }

    private var chevron: some View {
        Image(systemName: "chevron.forward")
            .font(.phone(.body, weight: .semibold))
            .foregroundColor(StudioColor.secondary)
            .accessibilityHidden(true)
    }

    private var unpairedIntro: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No Mac paired").font(.phone(.headline, weight: .semibold))
            Text("Open SideExtend on your Mac, choose Devices → Pairing code, and scan it with this iPhone.")
                .font(.phone(.footnote))
                .foregroundColor(StudioColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: Actions

    private func primaryButton(title: String, symbol: String, identifier: String, hint: String,
                               action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.phone(.headline, weight: .medium)).accessibilityHidden(true)
                Text(title).font(.phone(.headline, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 50, maxHeight: .infinity)
            .background(shape.fill(LinearGradient(colors: [StudioColor.cobaltTop, StudioColor.cobaltBottom],
                                                   startPoint: .top, endPoint: .bottom)))
            .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            .shadow(color: StudioColor.cobaltBottom.opacity(0.45), radius: 12, y: 4)
            .contentShape(shape)
        }
        .buttonStyle(StudioPressStyle())
        .disabled(!canConnect)
        .accessibilityLabel(title)
        .accessibilityHint(hint)
        .accessibilityIdentifier(identifier)
    }

    private func reason(for action: PhoneHomeSnapshot.Action) -> String? {
        snapshot.mac == nil ? "Pair a Mac first" : snapshot.ready.contains(action) ? nil : snapshot.unavailable[action]
    }

    private var trackpadDetail: String? { snapshot.mac == nil ? nil : snapshot.trackpadUnavailable }

    /// Route shortcuts, one grid column each.
    private func routeRow(_ routes: [PhoneHomeSnapshot.Action], _ tile: StudioTileWidth) -> some View {
        HStack(spacing: Self.tileSpacing) {
            ForEach(routes, id: \.self) { action in
                PhoneStudioShortcut(action: action, reason: reason(for: action),
                                    ready: snapshot.ready.contains(action), compact: true) {
                    actions.perform(action)
                }
                .disabled(!canConnect || snapshot.mac == nil)
                .frame(width: tile.single)
            }
        }
        .studioAlignedCells()
    }

    /// Pair New Mac and Support, or Support alone across two columns.
    @ViewBuilder private func accountTiles(_ tile: StudioTileWidth) -> some View {
        if snapshot.mac != nil {
            pairTile(compact: true).frame(width: tile.single)
            supportTile(compact: true).frame(width: tile.single)
        } else {
            supportTile(compact: false, tight: true).frame(width: tile.double)
        }
    }

    /// Accessibility text sizes: one full-width row per action.
    @ViewBuilder private var listControls: some View {
        ForEach(PhoneHomeSnapshot.Action.allCases, id: \.self) { action in
            PhoneStudioShortcut(action: action, reason: reason(for: action),
                                ready: snapshot.ready.contains(action), compact: false) {
                actions.perform(action)
            }
            .disabled(!canConnect || snapshot.mac == nil)
        }
        trackpadTile(compact: false)
        if snapshot.mac != nil { pairTile(compact: false) }
        supportTile(compact: false)
    }

    private func trackpadTile(compact: Bool) -> some View {
        PhoneStudioRow(title: "Trackpad", detail: trackpadDetail, identifier: "home-trackpad",
                       compact: false, tight: compact, chevron: !compact, action: actions.openTrackpad) {
            StudioTrackpadGlyph()
        }
        .disabled(!canConnect || snapshot.mac == nil)
        .accessibilityHint("Use this device as a wireless trackpad without sharing the Mac screen")
    }

    private func pairTile(compact: Bool) -> some View {
        PhoneStudioRow(title: "Pair New Mac", identifier: "home-pair-new-mac", compact: compact, action: actions.addMac) {
            Image(systemName: "laptopcomputer")
                .overlay(Image(systemName: "plus").font(.system(size: 9, weight: .heavy)).offset(y: -2))
        }
        .disabled(!canConnect)
    }

    private func supportTile(compact: Bool, tight: Bool = false) -> some View {
        PhoneStudioRow(title: compact || tight ? "Support" : "Support & Diagnostics", identifier: "home-support",
                       compact: compact, tight: tight, chevron: !compact && !tight, action: actions.openSupport) {
            Image(systemName: "questionmark.circle")
        }
        .accessibilityLabel("Support & Diagnostics")
    }
}

/// How Studio arranges itself for a size and text size.
enum StudioLayout: Equatable {
    case stacked, sideBySide

    init(size: CGSize, textSize: DynamicTypeSize) {
        let wide = size.width >= 560 && size.width > size.height * 1.2
        self = wide && !textSize.isAccessibilitySize ? .sideBySide : .stacked
    }
}

/// Column widths of Studio's tile grid (four columns, or two in a side
/// column), or nil when the tiles would be too narrow for the text size and
/// Studio uses full-width rows.
struct StudioTileWidth: Equatable {
    let single: CGFloat
    let double: CGFloat

    init?(contentWidth: CGFloat, spacing: CGFloat, textSize: DynamicTypeSize, columns: Int = 4) {
        let count = CGFloat(columns)
        let single = ((contentWidth - (count - 1) * spacing) / count).rounded(.down)
        let needed: CGFloat
        switch textSize {
        case ...DynamicTypeSize.large: needed = 64
        case .xLarge: needed = 76
        case .xxLarge: needed = 82
        case .xxxLarge: needed = 90
        default: return nil
        }
        guard single >= needed else { return nil }
        self.single = single
        double = 2 * single + spacing
    }
}

private enum StudioPart: Hashable, CaseIterable { case header, identity, controls }

/// How a child of `StudioFill` takes the height the others leave.
enum StudioFit: Equatable {
    /// Its natural height.
    case fixed
    /// Its natural height plus up to `limit` points of spare height.
    case grow(CGFloat)
    /// The screen preview, whose screen area keeps `aspect` (width / height)
    /// at every size: full width when the height allows, otherwise shorter
    /// and narrower, down to `heroMinimum`.
    case hero(aspect: CGFloat)

    static let heroMinimum: CGFloat = 112
    /// The preview frame's border around the screen picture.
    static let heroInset: CGFloat = 9
    /// Frame shapes the preview uses. A Mac screen inside this range is shown
    /// at exactly its own shape; a portrait or very wide display is shown whole
    /// inside the nearest of these.
    static let heroAspects: ClosedRange<CGFloat> = 1.25...2.4

    /// The preview's screen shape for a picture of this size, or 16:10 before
    /// there is a picture.
    static func heroAspect(width: Int?, height: Int?) -> CGFloat {
        guard let width, let height, width > 0, height > 0 else { return 1.6 }
        return min(max(CGFloat(width) / CGFloat(height), heroAspects.lowerBound), heroAspects.upperBound)
    }

    /// Outer preview height for a width, and width for a height.
    static func heroHeight(width: CGFloat, aspect: CGFloat) -> CGFloat {
        ((width - 2 * heroInset) / aspect + 2 * heroInset).rounded()
    }

    static func heroWidth(height: CGFloat, aspect: CGFloat) -> CGFloat {
        ((height - 2 * heroInset) * aspect + 2 * heroInset).rounded()
    }

    var heroAspect: CGFloat? {
        if case .hero(let aspect) = self { return aspect }
        return nil
    }
}

private struct StudioFitSpec: Equatable {
    var fit = StudioFit.fixed
    /// Space above this child.
    var gap: CGFloat = 10
    /// Leftover height goes above this child instead of centring the stack.
    var slackBefore = false
}

private extension View {
    func studioFit(_ fit: StudioFit, gap: CGFloat = 10, slackBefore: Bool = false) -> some View {
        modifier(StudioFitModifier(spec: StudioFitSpec(fit: fit, gap: gap, slackBefore: slackBefore)))
    }
}

private struct StudioFitModifier: ViewModifier {
    let spec: StudioFitSpec

    func body(content: Content) -> some View {
        if #available(iOS 16, macOS 13, *) {
            content.layoutValue(key: StudioFitKey.self, value: spec)
        } else {
            // The iOS 15 stack: natural heights, a 16:10 preview, equal-height tiles.
            switch spec.fit {
            case .hero(let aspect): content.aspectRatio(aspect, contentMode: .fit)
            case .grow: content.fixedSize(horizontal: false, vertical: true)
            case .fixed: content
            }
        }
    }
}

@available(iOS 16, macOS 13, *)
private struct StudioFitKey: LayoutValueKey {
    static let defaultValue = StudioFitSpec()
}

/// The tallest icon-and-title block in a row of tiles. Each tile top-aligns
/// its block inside this height and centres the result, so icons and titles
/// line up across the row however tall the row grows.
private struct StudioCellHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct StudioCellHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private extension EnvironmentValues {
    var studioCellHeight: CGFloat {
        get { self[StudioCellHeightKey.self] }
        set { self[StudioCellHeightKey.self] = newValue }
    }
}

private struct StudioAlignedCells: ViewModifier {
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.studioCellHeight, height)
            .onPreferenceChange(StudioCellHeight.self) { height = $0 }
    }
}

private extension View {
    func studioAlignedCells() -> some View { modifier(StudioAlignedCells()) }

    /// Reports this block's natural height to the row, then top-aligns it in
    /// the row's tallest block.
    func studioCellBlock(_ rowHeight: CGFloat) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: StudioCellHeight.self, value: proxy.size.height.rounded(.up))
        })
        .frame(minHeight: rowHeight, alignment: .top)
    }
}

/// A vertical stack that fills `height`. The preview keeps its shape. Spare
/// height goes evenly to `.grow` children up to their limits, and what is
/// left is shared between the space above the preview and above the
/// `slackBefore` child (or centres the stack). When the content is taller than
/// `height`, the preview shrinks (keeping its shape) to its minimum and the
/// stack keeps its natural height so a scroll view can scroll it.
private struct StudioFill<Content: View>: View {
    let height: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 16, macOS 13, *) {
            StudioFillLayout(height: height) { content }
        } else {
            VStack(spacing: 10) { content }
        }
    }
}

@available(iOS 16, macOS 13, *)
private struct StudioFillLayout: Layout {
    let height: CGFloat

    private struct Plan {
        var tops: [CGFloat]
        var heights: [CGFloat]
        var total: CGFloat
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return CGSize(width: width, height: plan(width: width, subviews: subviews).total)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let plan = plan(width: bounds.width, subviews: subviews)
        for index in subviews.indices {
            let height = plan.heights[index]
            var width = bounds.width
            if let aspect = subviews[index][StudioFitKey.self].fit.heroAspect {
                width = min(width, StudioFit.heroWidth(height: height, aspect: aspect))
            }
            subviews[index].place(at: CGPoint(x: bounds.midX - width / 2, y: bounds.minY + plan.tops[index]),
                                  anchor: .topLeading, proposal: ProposedViewSize(width: width, height: height))
        }
    }

    private func plan(width: CGFloat, subviews: Subviews) -> Plan {
        let specs = subviews.map { $0[StudioFitKey.self] }
        var heights = subviews.indices.map { index -> CGFloat in
            if let aspect = specs[index].fit.heroAspect { return StudioFit.heroHeight(width: width, aspect: aspect) }
            return subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        var gaps = specs.indices.map { $0 == 0 ? 0 : specs[$0].gap }
        var spare = height - heights.reduce(0, +) - gaps.reduce(0, +)

        // The preview never changes shape; it only gets shorter (and
        // narrower) when the content does not fit.
        if spare < 0, let hero = specs.firstIndex(where: { $0.fit.heroAspect != nil }) {
            let natural = heights[hero]
            let change = max(spare, min(natural, StudioFit.heroMinimum) - natural)
            heights[hero] += change
            spare -= change
        }
        var room = specs.map { spec -> CGFloat in if case .grow(let limit) = spec.fit { return limit } else { return 0 } }
        while spare >= 1, let smallest = room.filter({ $0 >= 1 }).min() {
            let open = room.indices.filter { room[$0] >= 1 }
            let share = min((spare / CGFloat(open.count)).rounded(.down), smallest)
            guard share >= 1 else { break }
            for index in open { heights[index] += share; room[index] -= share }
            spare -= share * CGFloat(open.count)
        }
        if spare > 0 {
            // Split what is left between the space above the preview and the
            // space above the `slackBefore` child, so it reads as rhythm
            // rather than one empty band. Without those, centre the stack.
            let slots = [specs.firstIndex { $0.fit.heroAspect != nil }, specs.firstIndex(where: \.slackBefore)]
                .compactMap { $0 }.filter { $0 > 0 }
            if slots.isEmpty {
                if !gaps.isEmpty { gaps[0] += (spare / 2).rounded(.down) }
            } else {
                for slot in slots { gaps[slot] += (spare / CGFloat(slots.count)).rounded(.down) }
            }
        }

        var tops: [CGFloat] = []
        var y: CGFloat = 0
        for index in subviews.indices {
            y += gaps[index]
            tops.append(y)
            y += heights[index]
        }
        return Plan(tops: tops, heights: heights, total: max(y, spare > 0 ? height : y))
    }
}

private struct StudioHeights: PreferenceKey {
    static var defaultValue: [StudioPart: CGFloat] = [:]
    static func reduce(value: inout [StudioPart: CGFloat], nextValue: () -> [StudioPart: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

private extension View {
    func measure(_ part: StudioPart) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: StudioHeights.self, value: [part: proxy.size.height.rounded(.up)])
        })
    }

    @ViewBuilder func studioBounceOnlyWhenScrolling() -> some View {
        if #available(iOS 16.4, macOS 13.3, *) { scrollBounceBehavior(.basedOnSize) } else { self }
    }
}

// MARK: - Hero

private struct PhoneStudioHero: View {
    let macName: String?
    let preview: PhoneHomeScreenPreview
    let stale: Bool
    let refresh: () -> Void
    let turnOn: () -> Void
    let explainFailure: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingTurnOn = false

    private let outer = RoundedRectangle(cornerRadius: 24, style: .continuous)
    private let inner = RoundedRectangle(cornerRadius: 16, style: .continuous)

    var body: some View {
        ZStack {
            screen
                .clipShape(inner)
                .overlay(inner.strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
                .padding(StudioFit.heroInset)
        }
        .background(outer.fill(StudioColor.heroFrame))
        .overlay(outer.strokeBorder(LinearGradient(colors: [StudioColor.edgeBlue, StudioColor.edgeBlue.opacity(0.55),
                                                            StudioColor.edgeViolet],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.4))
        .shadow(color: StudioColor.edgeBlue.opacity(0.28), radius: 18, x: -4, y: -2)
        .shadow(color: StudioColor.edgeViolet.opacity(0.30), radius: 18, x: 4, y: 6)
        .alert("Show Mac screen previews?", isPresented: $confirmingTurnOn) {
            Button("Turn On", action: turnOn)
            Button("Not Now", role: .cancel) {}
        } message: {
            Text(PhoneHomeScreenPreview.optInMessage(macName: macName ?? "your Mac"))
        }
    }

    /// Previews need the person's setting; off, the card offers it instead of
    /// a refresh that can only fail.
    private var offersTurnOn: Bool { macName != nil && !preview.previewsOn }

    @ViewBuilder private var screen: some View {
        ZStack {
            if let picture = preview.picture {
                // The layout gives the frame the picture's own shape, so it
                // fills without cropping. A portrait or very wide display,
                // outside `StudioFit.heroAspects`, is shown whole over a
                // blurred copy of itself.
                let image = Image(decorative: picture.image, scale: 1).resizable()
                let aspect = CGFloat(picture.image.width) / CGFloat(max(1, picture.image.height))
                Color.black
                    .overlay {
                        if StudioFit.heroAspects.contains(aspect) {
                            image.scaledToFill()
                        } else {
                            image.scaledToFill().blur(radius: 24).opacity(0.55)
                                .overlay(image.scaledToFit())
                        }
                    }
                    .overlay(LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom))
                    .accessibilityHidden(true)
            } else {
                placeholder
            }
        }
        .overlay(alignment: .topTrailing) { if macName != nil && preview.previewsOn { refreshButton.padding(8) } }
        .overlay(alignment: .topLeading) { failureBadge.padding(10).dynamicTypeSize(...DynamicTypeSize.xxLarge) }
        .overlay(alignment: .bottomLeading) {
            if let picture = preview.picture {
                Text(PhoneHomeScreenPreview.caption(capturedAt: picture.capturedAt, stale: stale))
                    .font(.phone(.subheadline, weight: .medium))
                    .shadow(color: .black.opacity(0.7), radius: 3)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .accessibilityIdentifier("home-preview-updated")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("home-screen-preview")
    }

    private var accessibilityLabel: String {
        guard let name = macName else { return "No Mac paired" }
        guard preview.previewsOn else { return "Screen previews are off for \(name)" }
        guard let picture = preview.picture else { return "No screen preview of \(name)" }
        return "Screen preview of \(name). \(PhoneHomeScreenPreview.caption(capturedAt: picture.capturedAt, stale: stale))"
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.06, green: 0.07, blue: 0.12), Color(red: 0.03, green: 0.035, blue: 0.07)],
                           startPoint: .top, endPoint: .bottom)
            VStack(spacing: 8) {
                if !offersTurnOn {
                    Image(systemName: "display")
                        .font(.system(size: 40, weight: .ultraLight))
                        .foregroundColor(StudioColor.secondary)
                        .accessibilityHidden(true)
                }
                Text(placeholderText)
                    .font(.phone(.footnote))
                    .foregroundColor(StudioColor.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, offersTurnOn ? 24 : 56)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .accessibilityHidden(true)
                if offersTurnOn { turnOnButton }
            }
        }
    }

    private var placeholderText: String {
        if macName == nil { return "Pair a Mac to see its screen here" }
        if !preview.previewsOn { return "See a still picture of your Mac’s screen here" }
        return "No preview yet. Tap refresh for a still picture of your Mac."
    }

    private var turnOnButton: some View {
        Button { confirmingTurnOn = true } label: {
            Text("Turn On Previews")
                .font(.phone(.subheadline, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(Capsule().fill(LinearGradient(colors: [StudioColor.cobaltTop, StudioColor.cobaltBottom],
                                                          startPoint: .top, endPoint: .bottom)))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle())
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityHint("Asks before saving a still of \(macName ?? "your Mac") on this device")
        .accessibilityIdentifier("home-preview-turn-on")
    }

    @ViewBuilder private var failureBadge: some View {
        if let failure = preview.failure, preview.previewsOn, !preview.refreshing {
            Button(action: explainFailure) {
                Label(failure.studioHeadline, systemImage: "exclamationmark.triangle.fill")
                    .font(.phone(.caption, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.black.opacity(0.62)))
                    .overlay(Capsule().strokeBorder(StudioColor.amber.opacity(0.7), lineWidth: 1))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressStyle())
            .accessibilityLabel("Preview not refreshed: \(failure.studioHeadline)")
            .accessibilityHint("Shows why")
            .accessibilityIdentifier("home-preview-status")
        }
    }

    private var refreshButton: some View {
        Button(action: refresh) {
            ZStack {
                Circle().fill(Color.black.opacity(0.5))
                Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                if preview.refreshing && reduceMotion {
                    ProgressView().tint(.white)
                } else if preview.refreshing {
                    TimelineView(.animation) { context in
                        refreshGlyph.rotationEffect(.degrees(context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: 0.9) / 0.9 * 360))
                    }
                } else {
                    refreshGlyph
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(StudioPressStyle())
        .disabled(preview.refreshing)
        .accessibilityLabel("Refresh screen preview")
        .accessibilityValue(preview.refreshing ? "Refreshing" : "")
        .accessibilityHint("Asks \(macName ?? "your Mac") for one new still picture")
        .accessibilityIdentifier("home-preview-refresh")
    }

    private var refreshGlyph: some View {
        Image(systemName: "arrow.clockwise").font(.system(size: 18, weight: .semibold)).foregroundColor(.white)
    }
}

// MARK: - Components

enum StudioColor {
    static let secondary = StudioPalette.secondary
    static let tileFill = StudioPalette.tile
    static let tileBorder = Color.white.opacity(0.13)
    static let heroFrame = Color(red: 0.05, green: 0.055, blue: 0.10)
    static let edgeBlue = StudioPalette.edgeBlue
    static let edgeViolet = StudioPalette.edgeViolet
    static let cobaltTop = StudioPalette.cobaltTop
    static let cobaltBottom = StudioPalette.cobaltBottom
    static let link = StudioPalette.link
    static let wifi = Color(red: 0.25, green: 0.58, blue: 1)
    static let violet = Color(red: 0.66, green: 0.52, blue: 1)
    static let green = StudioPalette.green
    static let amber = StudioPalette.amber

    static func tone(_ tone: PhoneHomeStudioStatus.Tone) -> Color {
        switch tone {
        case .online: return green
        case .connected: return cobaltTop
        case .connecting: return amber
        case .checking, .offline: return secondary.opacity(0.7)
        }
    }
}

private struct StudioPressStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
    }
}

private struct StudioIconButton: View {
    let symbol: String
    let label: String
    let identifier: String
    var badge = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .regular))
                .frame(width: 44, height: 44)
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle().fill(StudioColor.cobaltTop).frame(width: 9, height: 9).offset(x: -8, y: 8)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle())
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

private struct PhoneStudioShortcut: View {
    let action: PhoneHomeSnapshot.Action
    let reason: String?
    let ready: Bool
    /// A grid cell: icon above a centered title. Otherwise a full-width row.
    var compact = false
    let perform: () -> Void
    @ScaledMetric(relativeTo: .title2) private var iconSize: CGFloat = 26
    @ScaledMetric(relativeTo: .title3) private var compactIconSize: CGFloat = 22
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.isEnabled) private var enabled
    @Environment(\.studioCellHeight) private var rowHeight

    private let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        Button(action: perform) {
            Group {
                if compact { cell } else { row }
            }
            .background(shape.fill(StudioColor.tileFill))
            .overlay(shape.strokeBorder(StudioColor.tileBorder, lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(StudioPressStyle())
        .accessibilityLabel(action.title)
        .accessibilityValue(ready ? "Ready" : reason ?? "Not ready")
        .accessibilityHint(action.hint)
        .accessibilityIdentifier(action.identifier)
    }

    private var cell: some View {
        VStack(spacing: 5) {
            icon(size: compactIconSize).frame(height: compactIconSize + 4).accessibilityHidden(true)
            Text(action.title)
                .font(.phone(.footnote, weight: .semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
            if let reason {
                Text(reason)
                    .font(.phone(.caption2))
                    .foregroundColor(StudioColor.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .studioCellBlock(rowHeight)
        .padding(.horizontal, 4)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 78, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if ready && enabled {
                Circle().fill(StudioColor.green).frame(width: 6, height: 6).padding(8).accessibilityHidden(true)
            }
        }
    }

    private var row: some View {
        HStack(spacing: 10) {
            icon(size: iconSize).frame(width: iconSize * 1.1, height: iconSize).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(action.title).font(.phone(.callout, weight: .medium))
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(0.8)
                if let reason {
                    Text(reason).font(.phone(.caption)).foregroundColor(StudioColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
    }

    @ViewBuilder private func icon(size: CGFloat) -> some View {
        switch action {
        case .wifi:
            Image(systemName: "wifi").font(.system(size: size, weight: .semibold)).foregroundColor(StudioColor.wifi)
        case .secondDisplay:
            Image(systemName: "rectangle.on.rectangle").font(.system(size: size, weight: .regular))
                .foregroundColor(StudioColor.violet)
        case .remoteAccess:
            Image(systemName: "laptopcomputer").font(.system(size: size, weight: .regular))
                .foregroundColor(StudioColor.violet)
        case .wiredUSB:
            PhoneUSBGlyph(color: StudioColor.wifi).frame(width: size * 0.62, height: size + 4)
        }
    }
}

/// A trackpad outline with its two click dots, as the mockup draws it.
private struct StudioTrackpadGlyph: View {
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 28

    var body: some View {
        RoundedRectangle(cornerRadius: width * 0.2, style: .continuous)
            .strokeBorder(lineWidth: 2)
            .frame(width: width, height: width * 0.78)
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: width * 0.09) { Circle().frame(width: width * 0.13); Circle().frame(width: width * 0.13) }
                    .frame(height: width * 0.13)
                    .padding(.trailing, width * 0.2)
                    .padding(.bottom, width * 0.18)
            }
    }
}

private struct PhoneStudioRow<Icon: View>: View {
    let title: String
    var detail: String? = nil
    let identifier: String
    /// A grid cell: icon above a centered title. Otherwise icon beside the title.
    var compact = false
    /// A two-column grid cell: icon beside the title, with less padding.
    var tight = false
    var chevron = true
    let action: () -> Void
    @ViewBuilder var icon: Icon
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 24
    @ScaledMetric(relativeTo: .title3) private var compactIconSize: CGFloat = 21
    @Environment(\.studioCellHeight) private var rowHeight

    private let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        Button(action: action) {
            Group {
                if compact {
                    VStack(spacing: 5) {
                        icon.font(.system(size: compactIconSize, weight: .regular))
                            .frame(height: compactIconSize + 4)
                            .accessibilityHidden(true)
                        Text(title)
                            .font(.phone(.footnote, weight: .semibold))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .studioCellBlock(rowHeight)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 64, maxHeight: .infinity)
                } else {
                    HStack(spacing: tight ? 10 : 14) {
                        icon.font(.system(size: iconSize, weight: .regular))
                            .frame(width: iconSize * (tight ? 1.25 : 1.4))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title).font(.phone(tight ? .callout : .body, weight: tight ? .semibold : .medium))
                                .lineLimit(tight ? 1 : 2)
                                .minimumScaleFactor(0.8)
                            if let detail {
                                Text(detail).font(.phone(.caption)).foregroundColor(StudioColor.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if chevron {
                            Image(systemName: "chevron.forward")
                                .font(.phone(.body, weight: .semibold))
                                .foregroundColor(StudioColor.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, tight ? 12 : 14)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 52, maxHeight: .infinity)
                }
            }
            .background(shape.fill(StudioColor.tileFill))
            .overlay(shape.strokeBorder(StudioColor.tileBorder, lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(StudioPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}
