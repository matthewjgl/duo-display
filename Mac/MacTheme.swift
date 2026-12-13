import SwiftUI

/// The SideExtend look on the Mac: the phone home screen's palette and the
/// few named styles the Mac views apply. Always dark, whatever the system
/// appearance. Also compiled into the receiver app, so it stays macOS 12 API.
enum MacTheme {
    static let background = StudioPalette.background
    static let card = StudioPalette.tile
    static let chip = PhoneHomeStyle.chip
    static let border = PhoneHomeStyle.border
    static let buttonBorder = PhoneHomeStyle.buttonBorder
    static let accent = StudioPalette.link
    static let green = StudioPalette.green
    static let icon = PhoneHomeStyle.icon
    static let idleIcon = PhoneHomeStyle.idleIcon
    static let secondary = StudioPalette.secondary
    static let corner = PhoneHomeStyle.corner
    /// The round well behind a row's leading icon (the phone's Support row).
    static let iconWell = Color(red: 0.10, green: 0.13, blue: 0.18)
    static let destructive = Color(red: 1, green: 0.42, blue: 0.40)
}

enum MacAppVersion {
    static var current: String { label(info: Bundle.main.infoDictionary) }

    static func label(info: [String: Any]?) -> String {
        let short = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let build = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (short.isEmpty, build.isEmpty) {
        case (false, false): return "\(short) (\(build))"
        case (false, true): return short
        case (true, false): return "Build \(build)"
        case (true, true): return "Unknown"
        }
    }
}

extension View {
    /// A window or popover surface: navy, dark, palette text and buttons.
    func macSurface() -> some View {
        foregroundStyle(Color.white, MacTheme.secondary)
            .tint(MacTheme.accent)
            .buttonStyle(.macSecondary)
            .background {
                MacTheme.background.overlay {
                    RadialGradient(colors: [StudioPalette.edgeViolet.opacity(0.19), .clear],
                                   center: .topTrailing, startRadius: 8, endRadius: 460)
                }
            }
            .environment(\.colorScheme, .dark)
    }

    /// A card. It carries its own dark scheme, so it reads the same inside a
    /// light window (the receiver panel) as on the navy surface.
    func macCard(prominent: Bool = false, corner: CGFloat = MacTheme.corner) -> some View {
        modifier(MacCardModifier(prominent: prominent, corner: corner))
    }

    /// A pill for a small fact or status.
    func macChip() -> some View {
        font(.caption)
            .foregroundStyle(MacTheme.icon)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(MacTheme.chip, in: Capsule())
            .overlay(Capsule().strokeBorder(MacTheme.border, lineWidth: 1))
    }

    /// The small gray title over a card or a list.
    func macSectionTitle() -> some View {
        font(.system(size: 12, weight: .semibold)).foregroundStyle(MacTheme.secondary)
    }
}

struct MacCardModifier: ViewModifier {
    let prominent: Bool
    let corner: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        content
            .background(prominent
                        ? AnyShapeStyle(LinearGradient(colors: [StudioPalette.edgeBlue.opacity(0.23), MacTheme.card,
                                                               StudioPalette.edgeViolet.opacity(0.19)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing))
                        : AnyShapeStyle(MacTheme.card), in: shape)
            .overlay(shape.strokeBorder(prominent
                                        ? AnyShapeStyle(LinearGradient(colors: [StudioPalette.edgeBlue, StudioPalette.edgeViolet],
                                                                       startPoint: .topLeading, endPoint: .bottomTrailing))
                                        : AnyShapeStyle(MacTheme.border), lineWidth: 1))
            .shadow(color: prominent ? MacTheme.accent.opacity(0.28) : .clear, radius: 8)
            .environment(\.colorScheme, .dark)
    }
}

/// Blue filled for the primary action, card-colored with a border otherwise.
/// Follows the control size, and a destructive role turns the label red.
struct MacButtonStyle: ButtonStyle {
    let primary: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let (font, horizontal, vertical, corner): (CGFloat, CGFloat, CGFloat, CGFloat)
        switch controlSize {
        case .mini, .small: (font, horizontal, vertical, corner) = (11, 9, 4, 7)
        case .large: (font, horizontal, vertical, corner) = (13, 16, 8, 10)
        default: (font, horizontal, vertical, corner) = (13, 12, 6, 9)
        }
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        return configuration.label
            .font(.system(size: font, weight: primary ? .semibold : .medium))
            .foregroundColor(configuration.role == .destructive ? MacTheme.destructive : .white)
            .padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .background(primary
                        ? AnyShapeStyle(LinearGradient(colors: [StudioPalette.cobaltTop, StudioPalette.cobaltBottom],
                                                       startPoint: .top, endPoint: .bottom))
                        : AnyShapeStyle(MacTheme.chip), in: shape)
            .overlay(shape.strokeBorder(primary ? Color.clear : MacTheme.buttonBorder, lineWidth: 1))
            .contentShape(shape)
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
    }
}

extension ButtonStyle where Self == MacButtonStyle {
    static var macPrimary: MacButtonStyle { MacButtonStyle(primary: true) }
    static var macSecondary: MacButtonStyle { MacButtonStyle(primary: false) }
}

/// A sidebar page: a small card when selected, gray text otherwise.
struct MacSidebarItemStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        configuration.label
            .font(.system(size: 13, weight: selected ? .semibold : .regular))
            .foregroundColor(selected ? .white : MacTheme.secondary)
            .padding(.horizontal, 10).padding(.vertical, 9)
            .background(selected ? StudioPalette.cobaltTop.opacity(0.17) : .clear, in: shape)
            .overlay(shape.strokeBorder(selected ? StudioPalette.edgeBlue.opacity(0.42) : .clear, lineWidth: 1))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// A leading SF Symbol in a round well.
struct MacIconWell: View {
    let symbol: String
    var tint: Color = MacTheme.icon

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(tint)
            .frame(width: 34, height: 34)
            .background(Circle().fill(MacTheme.iconWell))
    }
}

/// A row: leading icon, content, trailing controls, and a chevron when the
/// whole row navigates somewhere.
struct MacRow<Leading: View, Content: View, Trailing: View>: View {
    var alignment: VerticalAlignment = .center
    var chevron = false
    @ViewBuilder var leading: Leading
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: alignment, spacing: 12) {
            leading
            content.frame(maxWidth: .infinity, alignment: .leading)
            trailing
            if chevron {
                Image(systemName: "chevron.forward")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(MacTheme.secondary)
                    .accessibilityHidden(true)
            }
        }
    }
}

extension MacRow where Trailing == EmptyView {
    init(alignment: VerticalAlignment = .center, chevron: Bool = false,
         @ViewBuilder leading: () -> Leading, @ViewBuilder content: () -> Content) {
        self.init(alignment: alignment, chevron: chevron, leading: leading, content: content, trailing: { EmptyView() })
    }
}

/// The logo mark with the two-tone SideExtend wordmark.
struct MacWordmark: View {
    var logo = Image("AppLogo")

    var body: some View {
        HStack(spacing: 8) {
            logo.resizable().scaledToFit()
                .frame(width: 36, height: 24)
                .blendMode(.lighten)
                .accessibilityHidden(true)
            (Text("Side").foregroundColor(.white) + Text("Extend").foregroundColor(MacTheme.accent))
                .font(.system(size: 18, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityLabel("SideExtend")
        }
    }
}

// MARK: - Shared Mac components (sender and receiver)

struct DuoMacCard<Content: View>: View {
    let title: String
    let symbol: String
    let content: Content
    init(_ title: String, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(title, systemImage: symbol).macSectionTitle()
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .macCard()
    }
}

struct DuoMacStatusPill: View {
    let title: String
    let color: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title).font(.caption.weight(.medium))
        }
        .macChip()
        .accessibilityElement(children: .combine)
    }
}

struct DuoWorkspaceOverview: View {
    let connected: Bool
    let extended: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Label("Display overview", systemImage: "rectangle.3.group").macSectionTitle()
                Spacer()
                Text(connected ? (extended ? "Extended desktop" : "Mirrored desktop") : "Waiting for a device")
                    .font(.caption).foregroundColor(MacTheme.secondary)
            }
            HStack(alignment: .center, spacing: 24) {
                Spacer(minLength: 0)
                VStack(spacing: 10) {
                    Image(systemName: "laptopcomputer").font(.system(size: 56, weight: .ultraLight))
                        .foregroundColor(MacTheme.icon)
                    Text("This Mac").font(.caption.weight(.medium))
                }
                Image(systemName: connected ? "link" : "plus")
                    .font(.system(size: 19, weight: .light)).foregroundColor(MacTheme.secondary)
                VStack(spacing: 10) {
                    Image(systemName: "ipad.landscape").font(.system(size: 45, weight: .ultraLight))
                        .foregroundColor(connected ? MacTheme.green : MacTheme.idleIcon)
                    Text(connected ? "Your second screen" : "Your next screen").font(.caption.weight(.medium))
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
        }
        .padding(20).frame(maxWidth: .infinity)
        .macCard(prominent: true)
        .accessibilityElement(children: .combine)
    }
}
