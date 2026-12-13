import SwiftUI
import Network

// MARK: - Model

/// A Mac's battery as the Mac reports it. Desktops report none.
struct MacBattery: Equatable {
    var percent: Int
    var charging: Bool

    var symbol: String {
        if charging { return "battery.100.bolt" }
        switch percent {
        case 88...: return "battery.100"
        case 63..<88: return "battery.75"
        case 38..<63: return "battery.50"
        case 13..<38: return "battery.25"
        default: return "battery.0"
        }
    }
}

/// The network link a device uses. A Wi-Fi generation is known only when the
/// Mac reports it; the phone's own path never claims one.
enum NetworkLink: Equatable {
    case wifi(generation: String?)
    case ethernet
    case cellular

    static let wifiGenerations: Set<String> = ["4", "5", "6", "6E", "7"]

    init?(path: NWPath) {
        guard path.status == .satisfied else { return nil }
        if path.usesInterfaceType(.wifi) { self = .wifi(generation: nil) }
        else if path.usesInterfaceType(.wiredEthernet) { self = .ethernet }
        else if path.usesInterfaceType(.cellular) { self = .cellular }
        else { return nil }
    }

    var label: String {
        switch self {
        case .wifi(let generation?): return "Wi-Fi \(generation)"
        case .wifi: return "Wi-Fi"
        case .ethernet: return "Ethernet"
        case .cellular: return "Cellular"
        }
    }

    var symbol: String {
        switch self {
        case .wifi: return "wifi"
        case .ethernet: return "network"
        case .cellular: return "antenna.radiowaves.left.and.right"
        }
    }
}

/// What a paired Mac reports about itself on its authenticated status reply.
/// Older Macs report nothing, and the home screen then shows no chip.
struct MacStatusReport: Equatable {
    var battery: MacBattery?
    var link: NetworkLink?
}

/// Everything the home screen shows. Each value is measured or reported;
/// nil means unknown, and the screen leaves that item out.
struct PhoneHomeSnapshot: Equatable {
    enum Presence: Equatable {
        case online, checking, offline

        var title: String {
            switch self {
            case .online: return "Online"
            case .checking: return "Checking…"
            case .offline: return "Offline"
            }
        }
    }

    struct Mac: Equatable {
        var name: String
        var presence: Presence
        /// One authenticated status round trip to the Mac.
        var latencyMs: Double?
        var battery: MacBattery?
        var link: NetworkLink?

        var latencyQuality: String? {
            guard let latencyMs else { return nil }
            switch latencyMs {
            case ..<20: return "Ultra-low latency"
            case ..<50: return "Low latency"
            case ..<120: return "Moderate latency"
            default: return "High latency"
            }
        }
    }

    enum Action: CaseIterable, Hashable {
        case wifi, secondDisplay, remoteAccess, wiredUSB

        /// The single route a desktop tile tries. Second Display keeps its
        /// automatic nearby-then-relay routing.
        var desktopRoute: DesktopConnectionRoute? {
            switch self {
            case .wifi: return .wifi
            case .remoteAccess: return .awayFromHome
            case .wiredUSB: return .usb
            case .secondDisplay: return nil
            }
        }

        var title: String {
            switch self {
            case .wifi: return DesktopConnectionRoute.wifi.title
            case .secondDisplay: return "Second Display"
            case .remoteAccess: return "Remote Access"
            case .wiredUSB: return "Wired / USB"
            }
        }

        var tileTitle: String {
            switch self {
            case .secondDisplay: return "Second\nDisplay"
            case .remoteAccess: return "Remote\nAccess"
            case .wifi, .wiredUSB: return title
            }
        }

        var hint: String {
            switch self {
            case .wifi: return "Control your Mac’s desktop when both devices are on the same local network"
            case .secondDisplay: return "Extend your Mac’s desktop onto this device"
            case .remoteAccess: return "Control your Mac’s desktop through Away from Home"
            case .wiredUSB: return "Control your Mac’s desktop over a USB cable"
            }
        }

        var identifier: String {
            desktopRoute.map { "desktop-availability-\($0.rawValue)" } ?? "home-second-display"
        }
    }

    /// A session with the selected Mac. Reachability (`Presence`) is separate:
    /// a Mac can be online with no session.
    enum Session: Equatable {
        case connecting(DesktopConnectionRoute?)
        case connected(DesktopConnectionRoute?)
    }

    var mac: Mac?
    var ready: Set<Action> = []
    /// Why each action that is not ready can't run right now, in a few words.
    var unavailable: [Action: String] = [:]
    /// Why Trackpad can't run right now, or nil while it can.
    var trackpadUnavailable: String?
    var session: Session?
    /// The latest measured session throughput, kept across launches.
    var throughputMbps: Double?
    var usbVerified = false
    var alerts: [String] = []

    var bestAvailableRoute: DesktopConnectionRoute? {
        let availableRoutes = ready.compactMap(\.desktopRoute)
        return DesktopConnectionRoute.allCases.first(where: availableRoutes.contains)
    }

    static let throughputKey = "duo.home.lastThroughputMbps"

    #if DEBUG
    /// The owner's mockup values, for simulator fixtures and render tests only.
    static let mockup = PhoneHomeSnapshot(
        mac: .init(name: "JGL’s MacBook Pro", presence: .online, latencyMs: 12,
                   battery: .init(percent: 92, charging: false), link: .wifi(generation: "6E")),
        ready: [.wifi], throughputMbps: 84, usbVerified: false)
    #endif
}

private extension View {
    func homeCard(featured: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: featured ? 20 : PhoneHomeStyle.corner, style: .continuous)
        return background {
            PhoneDashboardCardFill(featured: featured).clipShape(shape)
        }
        .overlay {
            shape.strokeBorder(
                LinearGradient(colors: featured ? [PhoneDashboardColor.blue.opacity(0.62),
                                                   PhoneHomeStyle.border, PhoneDashboardColor.violet.opacity(0.74)]
                                                 : [Color.white.opacity(0.13), Color.white.opacity(0.06)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: featured ? 1.2 : 1)
        }
    }
}

/// The home screen's card surface, for status content the iOS screen adds.
struct PhoneHomeCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .homeCard()
    }
}

private struct PhoneHomePressStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
    }
}

// MARK: - Screen

struct PhoneHomeActions {
    var openAlerts: () -> Void = {}
    var addMac: () -> Void = {}
    var enterPairingCode: () -> Void = {}
    var openSettings: () -> Void = {}
    var selectMac: () -> Void = {}
    var quickConnect: () -> Void = {}
    var openTrackpad: () -> Void = {}
    var perform: (PhoneHomeSnapshot.Action) -> Void = { _ in }
    var openRoutes: () -> Void = {}
    var openSupport: () -> Void = {}
    /// Studio only: one new still picture of the selected Mac.
    var refreshPreview: () -> Void = {}
    /// Studio only: the person confirmed turning on screen previews.
    var turnOnPreviews: () -> Void = {}
    /// Studio only: transport, latency, throughput, USB and battery.
    var openDetails: () -> Void = {}
}

/// The SideExtend home screen: a pure function of the snapshot. `footer`
/// carries live status cards and sits below the action grid.
struct PhoneHomeDashboard<Footer: View>: View {
    let snapshot: PhoneHomeSnapshot
    let logo: Image
    let canConnect: Bool
    var actions = PhoneHomeActions()
    @ViewBuilder var footer: Footer

    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        GeometryReader { geometry in
            let layout = PhoneDashboardLayout(size: geometry.size, textSize: textSize)
            ScrollView {
                VStack(spacing: layout.spacing) {
                    header(layout: layout)
                    content(layout: layout)
                }
                .padding(.horizontal, layout.margin)
                .padding(.top, 8)
                .padding(.bottom, 20)
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundColor(.white)
        .background { PhoneDashboardBackdrop().ignoresSafeArea().accessibilityHidden(true) }
        .environment(\.colorScheme, .dark)
    }

    private func header(layout: PhoneDashboardLayout) -> some View {
        Group {
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    brand(layout: layout)
                    headerButtons
                }
            } else {
                HStack(spacing: 8) {
                    brand(layout: layout)
                    Spacer(minLength: 0)
                    headerButtons
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func brand(layout: PhoneDashboardLayout) -> some View {
        HStack(spacing: 7) {
            logo.resizable().scaledToFit().frame(width: layout.logoWidth, height: layout.logoWidth * 0.66)
                .blendMode(.lighten).accessibilityHidden(true)
            (Text("Side").foregroundColor(.white) + Text("Extend").foregroundColor(PhoneDashboardColor.brandBlue))
                .font(.phone(layout.roomy ? .largeTitle : .title2, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityLabel("SideExtend")
                .accessibilityAddTraits(.isHeader)
                .layoutPriority(1)
        }
        #if os(iOS)
        .modifier(HomePlanLabel())
        #endif
    }

    private var headerButtons: some View {
        HStack(spacing: 9) {
            PhoneHomeHeaderButton(symbol: "bell", label: "Alerts", identifier: "home-alerts",
                                  badge: !snapshot.alerts.isEmpty, action: actions.openAlerts)
                .accessibilityValue(snapshot.alerts.isEmpty ? "None" : "\(snapshot.alerts.count)")
            PhoneHomeHeaderButton(symbol: "gearshape", label: "Settings & help", identifier: "home-settings",
                                  action: actions.openSettings)
        }
    }

    @ViewBuilder private func content(layout: PhoneDashboardLayout) -> some View {
        if let mac = snapshot.mac {
            VStack(spacing: layout.spacing) {
                macCard(mac, artWidth: layout.laptopWidth)
                grid(tileHeight: layout.tileHeight, spacing: layout.spacing - 2).fixedSize(horizontal: false, vertical: true)
                quickConnectButton
                trackpadRow(height: layout.rowHeight)
                footer
                strip(mac, roomy: layout.roomy)
                rows(height: layout.rowHeight)
            }
        } else {
            VStack(spacing: layout.spacing) {
                footer
                pairingQRCard
                rows(height: layout.rowHeight)
            }
        }
    }

    private func macCard(_ mac: PhoneHomeSnapshot.Mac, artWidth: CGFloat) -> some View {
        let route = snapshot.bestAvailableRoute
        return Button(action: actions.selectMac) {
            PhoneHomeMacCard(mac: mac, route: route, artWidth: artWidth)
        }
        .buttonStyle(PhoneHomePressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(mac.name)
        .accessibilityValue(PhoneHomeMacCard.accessibilityValue(mac, route: route))
        .accessibilityHint("Choose a paired Mac")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("home-mac-card")
    }

    private func grid(tileHeight: CGFloat, spacing: CGFloat) -> some View {
        Group {
            if textSize.isAccessibilitySize {
                VStack(spacing: spacing) {
                    ForEach(PhoneHomeSnapshot.Action.allCases, id: \.self) { tile($0, height: tileHeight) }
                }
            } else {
                VStack(spacing: spacing) {
                    let topHeight = tileHeight > 100 ? tileHeight + 8 : tileHeight
                    HStack(spacing: spacing) { tile(.wifi, height: topHeight); tile(.secondDisplay, height: topHeight) }
                    HStack(spacing: spacing) { tile(.remoteAccess, height: tileHeight); tile(.wiredUSB, height: tileHeight) }
                }
            }
        }
    }

    private var quickConnectButton: some View {
        Button(action: actions.quickConnect) {
            HStack(spacing: 10) {
                Image(systemName: "bolt.fill")
                    .font(.phone(.headline))
                    .foregroundColor(PhoneDashboardColor.cyan)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Quick Connect")
                        .font(.phone(.subheadline, weight: .bold))
                    Text("Uses the best available connection")
                        .font(.phone(.caption))
                        .foregroundColor(PhoneHomeStyle.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background {
                Capsule().fill(LinearGradient(colors: [PhoneDashboardColor.blue.opacity(0.36),
                                                        PhoneDashboardColor.blue.opacity(0.18)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay(Capsule().strokeBorder(PhoneDashboardColor.cyan.opacity(0.58), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(PhoneHomePressStyle())
        .disabled(!canConnect)
        .accessibilityLabel("Quick Connect")
        .accessibilityHint("Connects to the desktop and automatically chooses USB, Wi-Fi / LAN, or Away from Home")
        .accessibilityIdentifier("home-quick-connect")
    }

    private func trackpadRow(height: CGFloat) -> some View {
        PhoneHomeRow(title: "Trackpad", identifier: "home-trackpad", height: height, action: actions.openTrackpad) {
            Image(systemName: "rectangle.and.hand.point.up.left")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(PhoneHomeStyle.icon)
                .frame(width: 28, height: 28)
                .background(Color.white.opacity(0.08), in: Circle())
        }
        .disabled(!canConnect)
        .accessibilityHint("Use this device as a wireless trackpad without sharing the Mac screen")
    }

    private func tile(_ action: PhoneHomeSnapshot.Action, height: CGFloat) -> some View {
        PhoneHomeTile(action: action, ready: snapshot.ready.contains(action), minHeight: height) { actions.perform(action) }
            .disabled(!canConnect)
    }

    private func strip(_ mac: PhoneHomeSnapshot.Mac, roomy: Bool) -> some View {
        Button(action: actions.openRoutes) {
            PhoneHomeConnectionStrip(mac: mac, throughputMbps: snapshot.throughputMbps,
                                     usbVerified: snapshot.usbVerified, roomy: roomy)
        }
        .buttonStyle(PhoneHomePressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Connection")
        .accessibilityValue(PhoneHomeConnectionStrip.accessibilityValue(mac: mac, throughputMbps: snapshot.throughputMbps,
                                                                          usbVerified: snapshot.usbVerified))
        .accessibilityHint("Choose how to connect to \(mac.name)")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("desktop-route-chooser")
    }

    private func rows(height: CGFloat) -> some View {
        VStack(spacing: 8) {
            if snapshot.mac != nil {
                PhoneHomeRow(title: "Pair New Mac", identifier: "home-pair-new-mac", height: height, action: actions.addMac) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(LinearGradient(colors: [Color(red: 0.13, green: 0.42, blue: 0.86),
                                                                           Color(red: 0.07, green: 0.25, blue: 0.58)],
                                                                  startPoint: .top, endPoint: .bottom)))
                }
                .disabled(!canConnect)
            }
            PhoneHomeRow(title: "Support & Diagnostics", identifier: "home-support", height: height, action: actions.openSupport) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(PhoneHomeStyle.icon)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color(red: 0.10, green: 0.13, blue: 0.18)))
            }
        }
    }

    private var pairingQRCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pair with your Mac").font(.phone(.headline, weight: .bold)).accessibilityAddTraits(.isHeader)
            Text("On the same Wi-Fi, open SideExtend → Devices → Pairing code on your Mac.")
                .font(.phone(.subheadline))
                .foregroundColor(PhoneHomeStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: actions.addMac) {
                Label("Scan pairing QR code", systemImage: "qrcode.viewfinder")
                    .font(.phone(.subheadline, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(PhoneHomeStyle.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundColor(.white)
            }
            .buttonStyle(PhoneHomePressStyle())
            .disabled(!canConnect)
            .accessibilityIdentifier("home-scan-qr")
            Button(action: actions.enterPairingCode) {
                Label("Enter pairing code", systemImage: "keyboard")
                    .font(.phone(.subheadline, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(!canConnect)
            .accessibilityIdentifier("home-enter-pairing-code")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .homeCard()
    }
}

// MARK: - Components

private struct PhoneHomeHeaderButton: View {
    let symbol: String
    let label: String
    let identifier: String
    var badge = false
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .regular))
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .background(shape.fill(Color(red: 0.035, green: 0.065, blue: 0.13)))
                .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle().fill(PhoneDashboardColor.brandBlue)
                            .frame(width: 10, height: 10)
                            .overlay(Circle().strokeBorder(PhoneHomeStyle.background, lineWidth: 2))
                            .offset(x: -6, y: 6)
                    }
                }
                .contentShape(shape)
        }
        .buttonStyle(PhoneHomePressStyle())
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

private extension DesktopConnectionRoute {
    var homeBadgeTitle: String {
        switch self {
        case .usb: return "Wired"
        case .wifi: return title
        case .awayFromHome: return "Remote"
        }
    }
}

private struct PhoneHomeMacCard: View {
    let mac: PhoneHomeSnapshot.Mac
    let route: DesktopConnectionRoute?
    let artWidth: CGFloat
    @Environment(\.dynamicTypeSize) private var textSize

    static func statusLine(_ mac: PhoneHomeSnapshot.Mac) -> String {
        guard mac.presence == .online, let latency = mac.latencyMs, let quality = mac.latencyQuality else {
            return mac.presence.title
        }
        return "\(mac.presence.title) • \(quality) (\(Int(latency.rounded())) ms)"
    }

    static func accessibilityValue(_ mac: PhoneHomeSnapshot.Mac, route: DesktopConnectionRoute?) -> String {
        var parts = [statusLine(mac)]
        if let route { parts.append("Best available connection is \(route.homeBadgeTitle)") }
        if let battery = mac.battery { parts.append("Battery \(battery.percent) percent\(battery.charging ? ", charging" : "")") }
        return parts.joined(separator: ". ")
    }

    var body: some View {
        Group {
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    laptop
                    details
                    chevronRow
                }
            } else {
                HStack(spacing: 14) {
                    laptop
                    details
                    Spacer(minLength: 0)
                    chevron
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, artWidth > 100 ? 22 : 13)
        .padding(.vertical, artWidth > 100 ? 16 : 12)
        .homeCard(featured: true)
        .contentShape(Rectangle())
    }

    private var laptop: some View {
        PhoneLaptopArt(violetWallpaper: true).frame(width: artWidth, height: artWidth * 0.56)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(mac.presence == .online ? PhoneHomeStyle.green : PhoneHomeStyle.tertiary)
                    .frame(width: 9, height: 9)
                Text(mac.name)
                    .font(.phone(artWidth > 100 ? .title3 : .callout, weight: .semibold))
                    .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(Self.statusLine(mac))
                .font(.phone(.caption))
                .foregroundColor(PhoneHomeStyle.icon.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
            if mac.battery != nil || route != nil {
                PhoneHomeChips(battery: mac.battery, route: route)
                    .padding(.top, 4)
            }
        }
        .layoutPriority(1)
    }

    private var chevron: some View {
        Image(systemName: "chevron.forward")
            .font(.phone(.footnote, weight: .semibold))
            .foregroundColor(PhoneHomeStyle.secondary)
    }

    private var chevronRow: some View {
        HStack {
            Text("Choose a Mac").font(.phone(.footnote)).foregroundColor(PhoneHomeStyle.secondary)
            Spacer(minLength: 0)
            chevron
        }
    }
}

private struct PhoneHomeChips: View {
    let battery: MacBattery?
    let route: DesktopConnectionRoute?
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Group {
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) { items }
            } else {
                HStack(spacing: 8) { items }
            }
        }
        .font(.phone(.caption))
        .foregroundColor(PhoneHomeStyle.icon)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(PhoneHomeStyle.chip, in: shape)
        .overlay(shape.strokeBorder(PhoneHomeStyle.border, lineWidth: 1))
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: textSize.isAccessibilitySize ? 12 : 100, style: .continuous)
    }

    @ViewBuilder private var items: some View {
        if let battery {
            HStack(spacing: 5) {
                Image(systemName: battery.symbol)
                Text("\(battery.percent)%").monospacedDigit()
            }
        }
        if battery != nil, route != nil, !textSize.isAccessibilitySize {
            Rectangle().fill(PhoneHomeStyle.border).frame(width: 1, height: 14)
        }
        if let route {
            HStack(spacing: 5) {
                Image(systemName: route.symbol)
                Text(route.homeBadgeTitle)
            }
        }
    }
}

private struct PhoneHomeTile: View {
    let action: PhoneHomeSnapshot.Action
    let ready: Bool
    let minHeight: CGFloat
    let perform: () -> Void
    @ScaledMetric(relativeTo: .title2) private var baseIconSize: CGFloat = 28

    private var primary: Bool { action == .wifi && ready }
    private var iconSize: CGFloat { baseIconSize + (minHeight > 100 ? 9 : 0) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 19, style: .continuous) }
    private var accent: Color {
        switch action {
        case .wifi: return PhoneDashboardColor.cyan
        case .secondDisplay: return PhoneDashboardColor.violet
        case .remoteAccess: return PhoneHomeStyle.green
        case .wiredUSB: return PhoneDashboardColor.wiredOrange
        }
    }
    private var tint: Color { accent.opacity(ready ? 1 : 0.62) }

    var body: some View {
        Button(action: perform) {
            VStack(spacing: 9) {
                icon.frame(height: iconSize + 2)
                Text(action.tileTitle)
                    .font(.phone(minHeight > 100 ? .callout : .footnote, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundColor(.white.opacity(ready ? 1 : 0.80))
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .background {
                PhoneDashboardTileFill(tint: tint, primary: primary, mirrored: action == .secondDisplay)
                    .clipShape(shape)
            }
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [tint.opacity(primary ? 1 : 0.55),
                                                           tint.opacity(primary ? 0.76 : 0.22)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing),
                                   lineWidth: primary ? 1.7 : 1)
            }
            .saturation(ready ? 1 : 0.45)
            .shadow(color: primary ? accent.opacity(0.32) : .clear, radius: 8)
            .contentShape(shape)
        }
        .buttonStyle(PhoneHomePressStyle())
        .accessibilityLabel(action.title)
        .accessibilityValue(ready ? "Ready" : "Not ready")
        .accessibilityHint(action.hint)
        .accessibilityIdentifier(action.identifier)
    }

    @ViewBuilder private var icon: some View {
        switch action {
        case .wiredUSB:
            PhoneUSBGlyph(color: tint).frame(width: iconSize * 0.62, height: iconSize + 2)
                .shadow(color: ready ? tint.opacity(0.38) : .clear, radius: 6)
        default:
            Image(systemName: action.desktopRoute?.symbol ?? "rectangle.on.rectangle")
                .font(.system(size: iconSize, weight: .light))
                .foregroundColor(tint)
                .shadow(color: ready ? tint.opacity(0.50) : .clear, radius: 6)
        }
    }
}

private struct PhoneHomeConnectionStrip: View {
    let mac: PhoneHomeSnapshot.Mac
    let throughputMbps: Double?
    let usbVerified: Bool
    let roomy: Bool
    @Environment(\.dynamicTypeSize) private var textSize

    static func throughput(_ mbps: Double?) -> String {
        guard let mbps else { return "— Mbps" }
        return mbps < 10 ? String(format: "%.1f Mbps", mbps) : "\(Int(mbps.rounded())) Mbps"
    }

    static func accessibilityValue(mac: PhoneHomeSnapshot.Mac, throughputMbps: Double?, usbVerified: Bool) -> String {
        let latency = mac.latencyMs.map { "\(Int($0.rounded())) milliseconds" } ?? mac.presence.title
        let link = mac.link.map { ", \($0.label)" } ?? ""
        let throughput = throughputMbps == nil ? "Throughput unknown" : "Throughput \(throughput(throughputMbps))"
        return "\(latency)\(link). \(throughput). USB \(usbVerified ? "verified" : "unverified")"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle().fill(mac.presence == .online ? PhoneHomeStyle.green : PhoneHomeStyle.tertiary)
                    .frame(width: 9, height: 9)
                Text("Connection")
                    .font(.phone(roomy ? .headline : .subheadline, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !textSize.isAccessibilitySize { networkBadge }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: roomy ? 48 : 44)
            Rectangle().fill(PhoneHomeStyle.border).frame(height: 1).padding(.horizontal, 12)
            Group {
                if textSize >= .xxLarge {
                    VStack(alignment: .leading, spacing: 10) {
                        if textSize.isAccessibilitySize { networkBadge }
                        latencyCell
                        throughputCell
                        usbCell
                    }
                    .padding(.horizontal, 14)
                } else {
                    HStack(spacing: 0) {
                        latencyCell
                        metricDivider
                        throughputCell
                        metricDivider
                        usbCell
                    }
                    .padding(.horizontal, 6)
                }
            }
            .padding(.vertical, roomy ? 19 : 13)
        }
        .homeCard(featured: true)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var networkBadge: some View {
        if let link = mac.link {
            Label(link.label, systemImage: link.symbol)
                .font(.phone(.caption))
                .foregroundColor(PhoneHomeStyle.icon)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.06), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.13), lineWidth: 1))
        }
    }

    private var metricDivider: some View {
        Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: 24)
    }

    private var latencyCell: some View {
        cell(value: mac.latencyMs.map { "\(Int($0.rounded())) ms" } ?? "— ms", caption: "Latency") {
            Image(systemName: "speedometer").font(.system(size: 18, weight: .medium))
                .foregroundColor(PhoneHomeStyle.icon)
        }
    }

    private var throughputCell: some View {
        cell(value: Self.throughput(throughputMbps), caption: "Throughput") {
            Image(systemName: "wifi").font(.system(size: 18, weight: .semibold))
                .foregroundColor(throughputMbps == nil ? PhoneHomeStyle.idleIcon : PhoneHomeStyle.green)
        }
    }

    private var usbCell: some View {
        cell(value: usbVerified ? "Verified" : "Unverified", caption: "USB") {
            PhoneUSBGlyph(color: usbVerified ? PhoneHomeStyle.green : PhoneHomeStyle.idleIcon)
                .frame(width: 13, height: 22)
        }
    }

    private func cell<Icon: View>(value: String, caption: String, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 6) {
            icon().frame(width: 19)
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(.phone(roomy ? .subheadline : .caption, weight: .medium)).monospacedDigit()
                Text(caption).font(.phone(roomy ? .caption : .caption2)).foregroundColor(PhoneHomeStyle.icon.opacity(0.76))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, alignment: textSize >= .xxLarge ? .leading : .center)
    }
}

private struct PhoneHomeRow<Icon: View>: View {
    let title: String
    let identifier: String
    let height: CGFloat
    let action: () -> Void
    @ViewBuilder var icon: Icon

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                icon.accessibilityHidden(true)
                Text(title).font(.phone(height > 44 ? .subheadline : .footnote, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.phone(.footnote, weight: .semibold))
                    .foregroundColor(PhoneHomeStyle.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: height)
            .homeCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(PhoneHomePressStyle())
        .accessibilityIdentifier(identifier)
    }
}
