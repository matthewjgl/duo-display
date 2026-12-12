import SwiftUI

// The home screen’s palette and drawn artwork, shared with the widget
// extension so the widgets match the app without image assets.

// MARK: - Style

enum PhoneHomeStyle {
    static let background = Color(red: 0.024, green: 0.035, blue: 0.055)
    static let card = Color(red: 0.055, green: 0.082, blue: 0.122)
    static let chip = Color(red: 0.067, green: 0.094, blue: 0.137)
    static let border = Color(red: 0.157, green: 0.176, blue: 0.224)
    static let buttonBorder = Color(red: 0.212, green: 0.259, blue: 0.314)
    static let accent = Color(red: 0.180, green: 0.533, blue: 0.929)
    static let primaryTop = Color(red: 0.067, green: 0.149, blue: 0.290)
    static let primaryBottom = Color(red: 0.047, green: 0.106, blue: 0.208)
    static let primaryBorder = Color(red: 0.200, green: 0.529, blue: 0.875)
    static let green = Color(red: 0.208, green: 0.882, blue: 0.620)
    static let icon = Color(red: 0.780, green: 0.812, blue: 0.851)
    static let idleIcon = Color(red: 0.560, green: 0.600, blue: 0.650)
    static let secondary = Color(red: 0.522, green: 0.569, blue: 0.624)
    static let tertiary = Color(red: 0.400, green: 0.440, blue: 0.490)
    static let corner: CGFloat = 16
}

enum StudioPalette {
    static let background = Color(red: 0.022, green: 0.025, blue: 0.055)
    static let tile = Color(red: 0.055, green: 0.063, blue: 0.094)
    static let secondary = Color(red: 0.64, green: 0.67, blue: 0.74)
    static let edgeBlue = Color(red: 0.22, green: 0.46, blue: 1)
    static let edgeViolet = Color(red: 0.62, green: 0.34, blue: 1)
    static let cobaltTop = Color(red: 0.10, green: 0.42, blue: 1)
    static let cobaltBottom = Color(red: 0.05, green: 0.30, blue: 0.93)
    static let link = Color(red: 0.45, green: 0.65, blue: 1)
    static let green = Color(red: 0.20, green: 0.84, blue: 0.48)
    static let amber = Color(red: 1, green: 0.72, blue: 0.25)
}

enum PhoneDashboardColor {
    static let blue = Color(red: 0.15, green: 0.50, blue: 1)
    static let brandBlue = Color(red: 0.10, green: 0.63, blue: 1)
    static let violet = Color(red: 0.67, green: 0.29, blue: 1)
    static let cyan = Color(red: 0.11, green: 0.71, blue: 1)
    static let wiredOrange = Color(red: 1, green: 0.61, blue: 0.24)
}

struct PhoneDashboardBackdrop: View {
    var body: some View {
        GeometryReader { geometry in
            let bandHeight = min(260, max(110, geometry.size.width * 0.25))
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(red: 0.035, green: 0.060, blue: 0.11),
                                        Color(red: 0.018, green: 0.028, blue: 0.055),
                                        Color(red: 0.024, green: 0.037, blue: 0.076)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                DashboardAurora()
                    .fill(LinearGradient(stops: [.init(color: .clear, location: 0.42),
                                                .init(color: PhoneDashboardColor.violet.opacity(0.29), location: 0.52),
                                                .init(color: PhoneDashboardColor.blue.opacity(0.12), location: 0.71),
                                                .init(color: .clear, location: 0.94)],
                                         startPoint: .leading, endPoint: .trailing))
                    .overlay {
                        DashboardAurora(edgeOnly: true)
                            .stroke(LinearGradient(colors: [.clear, PhoneDashboardColor.violet.opacity(0.74),
                                                           PhoneDashboardColor.blue.opacity(0.48), .clear],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 16)
                            .blur(radius: 15)
                    }
                    .overlay {
                        DashboardAurora(edgeOnly: true)
                            .stroke(LinearGradient(stops: [.init(color: .clear, location: 0.36),
                                                           .init(color: PhoneDashboardColor.violet, location: 0.46),
                                                           .init(color: PhoneDashboardColor.blue.opacity(0.60), location: 0.67),
                                                           .init(color: .clear, location: 0.88)],
                                                   startPoint: .leading, endPoint: .trailing), lineWidth: 1.15)
                    }
                    .frame(height: bandHeight)
            }
        }
    }
}

private struct DashboardAurora: Shape {
    var edgeOnly = false

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var curve = Path()
        curve.move(to: CGPoint(x: w * 0.43, y: -h * 0.12))
        curve.addCurve(to: CGPoint(x: w, y: h * 0.96),
                       control1: CGPoint(x: w * 0.65, y: h * 0.02),
                       control2: CGPoint(x: w * 0.59, y: h * 1.12))
        if !edgeOnly {
            curve.addLine(to: CGPoint(x: w, y: -h * 0.12))
            curve.closeSubpath()
        }
        return curve
    }
}

struct PhoneDashboardCardFill: View {
    let featured: Bool

    var body: some View {
        LinearGradient(colors: [Color(red: 0.08, green: 0.12, blue: 0.20),
                                Color(red: 0.07, green: 0.10, blue: 0.16),
                                Color(red: 0.09, green: 0.10, blue: 0.19)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                if featured {
                    GeometryReader { proxy in
                        let radius = proxy.size.width * 0.55
                        ZStack {
                            RadialGradient(colors: [PhoneDashboardColor.blue.opacity(0.34), .clear],
                                           center: .topLeading, startRadius: 0, endRadius: radius)
                            RadialGradient(colors: [PhoneDashboardColor.violet.opacity(0.33), .clear],
                                           center: .bottomTrailing, startRadius: 0, endRadius: radius)
                        }
                    }
                }
            }
    }
}

struct PhoneDashboardTileFill: View {
    let tint: Color
    let primary: Bool
    let mirrored: Bool

    var body: some View {
        ZStack {
            LinearGradient(colors: [tint.opacity(primary ? 0.38 : 0.23), .clear, tint.opacity(0.14)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(Color(red: 0.035, green: 0.055, blue: 0.112))
            DashboardTileWave()
                .fill(LinearGradient(colors: [tint.opacity(primary ? 0.64 : 0.42), tint.opacity(0.03), tint.opacity(0.24)],
                                     startPoint: .bottomLeading, endPoint: .trailing))
                .overlay {
                    DashboardTileWave(edgeOnly: true)
                        .stroke(LinearGradient(colors: [tint.opacity(0.72), .clear, tint.opacity(0.44)],
                                               startPoint: .leading, endPoint: .trailing), lineWidth: 1)
                }
                .scaleEffect(x: mirrored ? -1 : 1, y: 1)
        }
        .accessibilityHidden(true)
    }
}

private struct DashboardTileWave: Shape {
    var edgeOnly = false

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var wave = Path()
        wave.move(to: CGPoint(x: 0, y: h * 0.68))
        wave.addCurve(to: CGPoint(x: w * 0.47, y: h * 0.93),
                      control1: CGPoint(x: w * 0.19, y: h * 0.67),
                      control2: CGPoint(x: w * 0.27, y: h * 1.07))
        wave.addCurve(to: CGPoint(x: w, y: h * 0.46),
                      control1: CGPoint(x: w * 0.68, y: h * 0.82),
                      control2: CGPoint(x: w * 0.83, y: h * 0.53))
        if !edgeOnly {
            wave.addLine(to: CGPoint(x: w, y: h))
            wave.addLine(to: CGPoint(x: 0, y: h))
            wave.closeSubpath()
        }
        return wave
    }
}

extension Font {
    /// An iOS text style. iOS scales it with Dynamic Type; the macOS preview
    /// renders use the iPhone's point sizes so they show its proportions.
    static func phone(_ style: Font.TextStyle, weight: Font.Weight? = nil) -> Font {
        #if os(iOS)
        return weight.map { Font.system(style).weight($0) } ?? .system(style)
        #else
        let size: CGFloat
        switch style {
        case .largeTitle: size = 34
        case .title: size = 28
        case .title2: size = 22
        case .title3: size = 20
        case .headline, .body: size = 17
        case .callout: size = 16
        case .subheadline: size = 15
        case .footnote: size = 13
        case .caption: size = 12
        case .caption2: size = 11
        @unknown default: size = 17
        }
        return .system(size: size, weight: weight ?? (style == .headline ? .semibold : .regular))
        #endif
    }
}

// MARK: - Artwork

/// The USB trident, which SF Symbols does not provide.
struct PhoneUSBGlyph: View {
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            let w = geometry.size.width, h = geometry.size.height
            let line = max(1.4, w * 0.13)
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: w * 0.5, y: h * 0.16))
                    p.addLine(to: CGPoint(x: w * 0.5, y: h * 0.80))
                    p.move(to: CGPoint(x: w * 0.5, y: h * 0.66))
                    p.addLine(to: CGPoint(x: w * 0.14, y: h * 0.50))
                    p.addLine(to: CGPoint(x: w * 0.14, y: h * 0.38))
                    p.move(to: CGPoint(x: w * 0.5, y: h * 0.58))
                    p.addLine(to: CGPoint(x: w * 0.86, y: h * 0.44))
                    p.addLine(to: CGPoint(x: w * 0.86, y: h * 0.33))
                }
                .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: w * 0.5, y: 0))
                    p.addLine(to: CGPoint(x: w * 0.74, y: h * 0.18))
                    p.addLine(to: CGPoint(x: w * 0.26, y: h * 0.18))
                    p.closeSubpath()
                }
                .fill(color)
                Circle().fill(color)
                    .frame(width: w * 0.36, height: w * 0.36)
                    .position(x: w * 0.14, y: h * 0.34)
                Rectangle().fill(color)
                    .frame(width: w * 0.32, height: w * 0.32)
                    .position(x: w * 0.86, y: h * 0.30)
                Circle().fill(color)
                    .frame(width: w * 0.5, height: w * 0.5)
                    .position(x: w * 0.5, y: h - w * 0.25)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A laptop with a blue wave wallpaper, drawn so it scales without an asset.
struct PhoneLaptopArt: View {
    var violetWallpaper = false

    var body: some View {
        GeometryReader { geometry in
            let w = geometry.size.width, h = geometry.size.height
            let lid = CGSize(width: w * 0.8, height: h * 0.88)
            VStack(spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: w * 0.035, style: .continuous)
                        .fill(Color(red: 0.11, green: 0.12, blue: 0.14))
                        .overlay(RoundedRectangle(cornerRadius: w * 0.035, style: .continuous)
                            .strokeBorder(Color(red: 0.36, green: 0.38, blue: 0.42), lineWidth: 0.75))
                    wallpaper
                        .clipShape(RoundedRectangle(cornerRadius: w * 0.012, style: .continuous))
                        .padding(EdgeInsets(top: h * 0.05, leading: w * 0.03, bottom: h * 0.05, trailing: w * 0.03))
                }
                .frame(width: lid.width, height: lid.height)
                base.frame(width: w, height: h - lid.height)
            }
        }
        .accessibilityHidden(true)
    }

    private var wallpaper: some View {
        GeometryReader { geometry in
            let w = geometry.size.width, h = geometry.size.height
            ZStack {
                LinearGradient(colors: violetWallpaper
                               ? [Color(red: 0.06, green: 0.10, blue: 0.36), Color(red: 0.20, green: 0.05, blue: 0.43), .black]
                               : [Color(red: 0.02, green: 0.07, blue: 0.24), Color(red: 0.05, green: 0.17, blue: 0.48),
                                  Color(red: 0.02, green: 0.06, blue: 0.22)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h * 0.78))
                    p.addCurve(to: CGPoint(x: w, y: h * 0.12),
                               control1: CGPoint(x: w * 0.42, y: h * 0.95), control2: CGPoint(x: w * 0.55, y: h * 0.08))
                    p.addLine(to: CGPoint(x: w, y: h * 0.52))
                    p.addCurve(to: CGPoint(x: 0, y: h),
                               control1: CGPoint(x: w * 0.62, y: h * 0.45), control2: CGPoint(x: w * 0.45, y: h * 1.08))
                    p.closeSubpath()
                }
                .fill(LinearGradient(colors: violetWallpaper
                                     ? [Color(red: 0.02, green: 0.41, blue: 1), Color(red: 0.54, green: 0.08, blue: 0.91),
                                        Color(red: 0.87, green: 0.29, blue: 1)]
                                     : [Color(red: 0.16, green: 0.42, blue: 0.95), Color(red: 0.45, green: 0.68, blue: 1.0)],
                                     startPoint: .bottomLeading, endPoint: .topTrailing))
                .opacity(0.9)
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h * 0.62))
                    p.addCurve(to: CGPoint(x: w, y: h * 0.04),
                               control1: CGPoint(x: w * 0.38, y: h * 0.82), control2: CGPoint(x: w * 0.58, y: h * 0.0))
                }
                .stroke(Color(red: 0.62, green: 0.80, blue: 1.0).opacity(violetWallpaper ? 0.18 : 0.7),
                        lineWidth: max(0.6, h * 0.02))
            }
        }
    }

    private var base: some View {
        GeometryReader { geometry in
            let w = geometry.size.width, h = geometry.size.height
            ZStack(alignment: .top) {
                Path { p in
                    p.move(to: CGPoint(x: w * 0.06, y: 0))
                    p.addLine(to: CGPoint(x: w * 0.94, y: 0))
                    p.addLine(to: CGPoint(x: w, y: h * 0.6))
                    p.addQuadCurve(to: CGPoint(x: w * 0.97, y: h), control: CGPoint(x: w, y: h))
                    p.addLine(to: CGPoint(x: w * 0.03, y: h))
                    p.addQuadCurve(to: CGPoint(x: 0, y: h * 0.6), control: CGPoint(x: 0, y: h))
                    p.closeSubpath()
                }
                .fill(LinearGradient(colors: [Color(red: 0.86, green: 0.87, blue: 0.89), Color(red: 0.56, green: 0.58, blue: 0.62)],
                                     startPoint: .top, endPoint: .bottom))
                RoundedRectangle(cornerRadius: h * 0.3)
                    .fill(Color(red: 0.52, green: 0.54, blue: 0.58))
                    .frame(width: w * 0.16, height: h * 0.32)
            }
        }
    }
}
