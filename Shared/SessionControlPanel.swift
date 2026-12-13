import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Model

/// Every option the in-session panel can offer. Each control's words, symbol
/// and kind are defined here once; `SessionPanelSnapshot` says which show.
enum SessionControl: String, CaseIterable, Identifiable {
    case disconnect, keyboard, inputMode, deskMode, viewOnly
    case displays, followMouse, zoom, fitMode, privacyScreen, stats
    case clipboard, screenshot, copyText, volume
    case missionControl, lockMac
    case diagnostics, help, settings

    enum Group: String, CaseIterable {
        case session, view, tools, mac, more

        var title: String {
            switch self {
            case .session: return "Session"
            case .view: return "View"
            case .tools: return "Tools"
            case .mac: return "Mac"
            case .more: return "More"
            }
        }
    }

    enum Kind { case action, toggle, twoWay, slider, link }

    var id: Self { self }

    /// The group the control starts in. `SessionPanelArrangement` owns where
    /// it actually sits.
    var group: Group {
        switch self {
        case .disconnect, .keyboard, .inputMode, .deskMode, .viewOnly: return .session
        case .displays, .followMouse, .zoom, .fitMode, .privacyScreen, .stats: return .view
        case .clipboard, .screenshot, .copyText, .volume: return .tools
        case .missionControl, .lockMac: return .mac
        case .diagnostics, .help, .settings: return .more
        }
    }

    var kind: Kind {
        switch self {
        case .disconnect, .zoom, .screenshot, .copyText, .missionControl, .lockMac: return .action
        case .keyboard, .deskMode, .viewOnly, .followMouse, .fitMode, .privacyScreen, .stats, .clipboard: return .toggle
        case .inputMode: return .twoWay
        case .volume: return .slider
        case .displays, .diagnostics, .help, .settings: return .link
        }
    }

    /// Grid columns the control takes.
    var span: Int { kind == .twoWay || kind == .slider ? 2 : 1 }

    /// The words under the button.
    var caption: String {
        switch self {
        case .disconnect: return "Disconnect"
        case .keyboard: return "Keyboard"
        case .inputMode: return "Input"
        case .deskMode: return "Keyboard & Trackpad"
        case .viewOnly: return "View Only"
        case .displays: return "Displays"
        case .followMouse: return "Follow Mouse"
        case .zoom: return "Zoom"
        case .fitMode: return "Fit Desktop"
        case .privacyScreen: return "Privacy"
        case .stats: return "Stats"
        case .clipboard: return "Clipboard"
        case .screenshot: return "Screenshot"
        case .copyText: return "Copy Text"
        case .volume: return "Volume"
        case .missionControl: return "Mission Control"
        case .lockMac: return "Lock Mac"
        case .diagnostics: return "Diagnostics"
        case .help: return "Help"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .disconnect: return "rectangle.portrait.and.arrow.right"
        case .keyboard: return "keyboard"
        case .inputMode: return PhoneInputMode.trackpad.panelSymbol
        case .deskMode: return "laptopcomputer"
        case .viewOnly: return "hand.raised.slash"
        case .displays: return "display.2"
        case .followMouse: return "cursorarrow.motionlines"
        case .zoom: return "plus.magnifyingglass"
        case .fitMode: return "arrow.up.left.and.arrow.down.right"
        case .privacyScreen: return "eye.slash"
        case .stats: return "chart.bar.xaxis"
        case .clipboard: return "doc.on.clipboard"
        case .screenshot: return "camera"
        case .copyText: return "text.viewfinder"
        case .volume: return "speaker.wave.2.fill"
        case .missionControl: return "rectangle.3.group"
        case .lockMac: return "lock"
        case .diagnostics: return "stethoscope"
        case .help: return "questionmark.circle"
        case .settings: return "gearshape"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .inputMode: return "Input mode"
        case .viewOnly: return "View only"
        case .fitMode: return "Fit desktop to this device"
        case .privacyScreen: return "Privacy Screen"
        case .stats: return "On-screen stats"
        case .clipboard: return "Clipboard sync"
        case .copyText: return "Copy text from the screen"
        case .help: return "Connection help"
        default: return caption
        }
    }

    var hint: String {
        switch self {
        case .disconnect: return "Asks before ending this session."
        case .keyboard: return "Shows or hides the keyboard for the selected Mac field."
        case .inputMode: return "Switches between Trackpad and Touch."
        case .deskMode: return "Shows a Mac keyboard or trackpad below the screen."
        case .viewOnly: return "Stops touches from reaching your Mac until you turn it off."
        case .displays: return "Chooses which Mac display to show."
        case .followMouse: return "Shows whichever display has the pointer."
        case .zoom: return "Zooms in around the pointer, 1.5, 2 and 3 times, then back to fit."
        case .fitMode: return "Resizes the desktop and turns on Privacy Screen on compatible Macs."
        case .privacyScreen: return "Blacks out the Mac’s screens while you keep seeing them here."
        case .stats: return "Shows latency and frame rate on the screen."
        case .clipboard: return "Shares copied text and images with your Mac."
        case .screenshot: return "Captures the Mac screen and opens the share sheet."
        case .copyText: return "Finds text on the Mac screen, on this device, so you can copy it."
        case .volume: return "Sets the Mac’s sound level on this device."
        case .missionControl: return "Opens Mission Control on your Mac."
        case .lockMac: return "Asks before locking your Mac."
        case .diagnostics: return "Opens connection details."
        case .help: return "Opens connection help."
        case .settings: return "Opens all settings."
        }
    }
}

extension PhoneInputMode {
    var panelSymbol: String { self == .trackpad ? "cursorarrow" : "hand.point.up.left" }
}

/// How the panel shows one control. `hidden` means this session cannot offer
/// it, so the panel never shows a dead button.
enum SessionControlState: Equatable {
    case hidden
    case disabled(reason: String)
    case off
    case on
    case value(String, active: Bool)
    case mode(PhoneInputMode)
    case level(Double)

    var isActive: Bool {
        switch self {
        case .on: return true
        case .value(_, let active): return active
        default: return false
        }
    }
}

/// What the person did to a control.
enum SessionControlInput: Equatable {
    case tap
    case mode(PhoneInputMode)
    case level(Double)
}

/// The connection's quality, from measured latency only.
enum ConnectionQuality: CaseIterable, Equatable {
    case excellent, good, fair, poor

    init?(latencyMs: Double?) {
        guard let ms = latencyMs, ms.isFinite, ms > 0 else { return nil }
        switch ms {
        case ..<30: self = .excellent
        case ..<60: self = .good
        case ..<120: self = .fair
        default: self = .poor
        }
    }

    var title: String {
        switch self {
        case .excellent: return "Excellent"
        case .good: return "Good"
        case .fair: return "Fair"
        case .poor: return "Poor"
        }
    }

    /// Filled bars out of four.
    var bars: Int {
        switch self {
        case .excellent: return 4
        case .good: return 3
        case .fair: return 2
        case .poor: return 1
        }
    }
}

/// The zoom button's fixed levels, applied to the desktop viewport.
enum SessionZoom {
    static let steps: [CGFloat] = [1, 1.5, 2, 3]

    /// The next level up; past the last (or a deeper pinch) it returns to 1x.
    static func next(after zoom: CGFloat) -> CGFloat {
        steps.first { $0 > zoom + 0.01 } ?? 1
    }

    static func label(_ zoom: CGFloat) -> String {
        let tenths = (zoom * 10).rounded()
        let text = tenths.truncatingRemainder(dividingBy: 10) == 0
            ? String(Int(tenths / 10)) : String(format: "%.1f", Double(tenths / 10))
        return text + "×"
    }
}

/// The session's route in a few words: "Wi-Fi", "USB", "Away from Home · Relay".
struct SessionRouteLabel: Equatable {
    var title: String
    var symbol: String

    init(title: String, symbol: String) {
        self.title = title
        self.symbol = symbol
    }

    init(phase: ConnectionPhase, desktopRoute: DesktopConnectionRoute?, path: RemoteHostCoordinator.Path?) {
        if phase.transport == .remote {
            let route = desktopRoute ?? (path == .usb ? .usb : .awayFromHome)
            let detail: String?
            switch path {
            case .direct?: detail = "Direct"
            case .relay?: detail = "Relay"
            default: detail = nil
            }
            title = [route.title, detail].compactMap { $0 }.joined(separator: " · ")
            symbol = route.symbol
        } else if let transport = phase.transport {
            title = transport == .wired ? transport.fullLabel : transport.shortLabel
            symbol = phase.settingsSymbol
        } else {
            title = phase.fullLabel
            symbol = phase.settingsSymbol
        }
    }
}

/// What the live session offers right now, as plain values. The iOS adapter
/// fills it from the receiver; tests and previews fill it directly.
struct SessionPanelFacts: Equatable {
    struct Keyboard: Equatable {
        var visible: Bool
        var canShow: Bool
    }

    struct Displays: Equatable {
        var follow: Bool
    }

    var macName = "Your Mac"
    var latencyMs: Double?
    var fps: Int?
    var mbps: Double?
    var route = SessionRouteLabel(phase: .disconnected, desktopRoute: nil, path: nil)
    var notice: String?
    /// nil: the Mac has no keyboard support.
    var keyboard: Keyboard?
    var trackpadSupported = false
    var inputMode = PhoneInputMode.touch
    /// The Control Deck ("Keyboard & Trackpad"). nil: not offered in this
    /// session and window shape.
    var deskMode: Bool?
    var viewOnly = false
    /// nil: there is no display to choose.
    var displays: Displays?
    var zoom: CGFloat = 1
    /// nil: not a Remote Control desktop session.
    var matchMacResolution: Bool?
    /// nil: the Mac does not offer a Privacy Screen here.
    var privacyScreen: Bool?
    var stats = false
    var clipboardSync = false
    /// nil: this session carries no Mac audio. 0 is muted.
    var audioLevel: Double?
    var frameCapture = false
    var macActions: Set<MacAction> = []
    var disconnecting = false

    /// Fills header latency, frame rate, and throughput. Prefers the ~4 Hz
    /// `live` readout while the corner Stats HUD is active; otherwise reads the
    /// always-on 1 Hz `perf` snapshot so latency, FPS, and signal quality still
    /// show when the HUD is off.
    mutating func applyMetrics(perf: PerfStats, liveLatencyMs: Double, liveFps: Int, liveActive: Bool) {
        let perfLatency = perf.photonP50 > 0 ? perf.photonP50 : perf.e2eP50
        let chosenLatency = liveActive && liveLatencyMs.isFinite && liveLatencyMs > 0 ? liveLatencyMs : perfLatency
        let chosenFps = liveActive && liveFps > 0 ? liveFps : perf.fps
        latencyMs = chosenLatency.isFinite && chosenLatency > 0 ? chosenLatency : nil
        fps = chosenFps > 0 ? chosenFps : nil
        mbps = perf.mbps.isFinite && perf.mbps > 0 ? perf.mbps : nil
    }
}

/// Everything the panel renders: the header values and one state per control.
struct SessionPanelSnapshot: Equatable {
    var macName: String
    var latencyMs: Double?
    var fps: Int?
    var mbps: Double?
    var route: SessionRouteLabel
    var notice: String?
    var states: [SessionControl: SessionControlState]

    init(_ facts: SessionPanelFacts) {
        macName = facts.macName
        latencyMs = facts.latencyMs
        fps = facts.fps
        mbps = facts.mbps
        route = facts.route
        notice = facts.notice
        states = Dictionary(uniqueKeysWithValues: SessionControl.allCases.map { ($0, Self.state(of: $0, facts)) })
    }

    func state(_ control: SessionControl) -> SessionControlState { states[control] ?? .hidden }

    var quality: ConnectionQuality? { ConnectionQuality(latencyMs: latencyMs) }

    /// "18 ms · 60 fps · 22.4 Mbps", leaving out what is not measured.
    var statsLine: String? {
        var parts: [String] = []
        if let latencyMs, latencyMs.isFinite, latencyMs > 0 { parts.append("\(Int(latencyMs.rounded())) ms") }
        if let fps, fps > 0 { parts.append("\(fps) fps") }
        if let mbps, mbps.isFinite, mbps > 0 { parts.append(String(format: "%.1f Mbps", mbps)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The controls the panel shows in `group`, in arranged order.
    func visible(_ group: SessionControl.Group, in arrangement: SessionPanelArrangement) -> [SessionControl] {
        arrangement.controls(in: group).filter { state($0) != .hidden }
    }

    /// What VoiceOver reads as the control's value.
    func accessibilityValue(_ control: SessionControl) -> String {
        switch state(control) {
        case .hidden: return ""
        case .disabled: return "Unavailable"
        case .off: return control.kind == .toggle ? "Off" : ""
        case .on: return "On"
        case .value(let text, let active):
            return control == .zoom && !active ? "Fit to screen" : text.replacingOccurrences(of: "×", with: " times")
        case .mode(let mode): return mode.title
        case .level(let level): return "\(Int((level * 100).rounded())) percent"
        }
    }

    private static func state(of control: SessionControl, _ facts: SessionPanelFacts) -> SessionControlState {
        func toggle(_ on: Bool?) -> SessionControlState { on.map { $0 ? .on : .off } ?? .hidden }
        func offered(_ available: Bool) -> SessionControlState { available ? .off : .hidden }
        switch control {
        case .disconnect:
            return facts.disconnecting ? .disabled(reason: "Disconnecting.") : .off
        case .keyboard:
            guard let keyboard = facts.keyboard else { return .hidden }
            if facts.viewOnly { return .disabled(reason: "Turn off View Only to type.") }
            if keyboard.visible { return .on }
            return keyboard.canShow ? .off : .disabled(reason: "Select a text field on your Mac first.")
        case .inputMode:
            return facts.trackpadSupported && facts.deskMode != true ? .mode(facts.inputMode) : .hidden
        case .deskMode: return toggle(facts.deskMode)
        case .viewOnly: return toggle(facts.viewOnly)
        case .displays: return offered(facts.displays != nil)
        case .followMouse: return toggle(facts.displays?.follow)
        case .zoom: return .value(SessionZoom.label(facts.zoom), active: facts.zoom > 1.01)
        case .fitMode:
            return toggle(facts.matchMacResolution)
        case .privacyScreen: return toggle(facts.privacyScreen)
        case .stats: return toggle(facts.stats)
        case .clipboard: return toggle(facts.clipboardSync)
        case .screenshot, .copyText: return offered(facts.frameCapture)
        case .volume: return facts.audioLevel.map { .level(min(1, max(0, $0))) } ?? .hidden
        case .missionControl: return offered(facts.macActions.contains(.missionControl))
        case .lockMac: return offered(facts.macActions.contains(.lock))
        case .diagnostics, .help, .settings: return .off
        }
    }
}

/// One group's visible controls packed into rows of the panel grid.
struct SessionPanelBlock: Equatable {
    let group: SessionControl.Group
    let rows: [[SessionControl]]

    /// Columns its widest row takes.
    var width: Int { rows.map { $0.map(\.span).reduce(0, +) }.max() ?? 0 }
}

enum SessionPanelLayout {
    static let button: CGFloat = 64
    /// The wide controls' shape: a 64-point-high capsule.
    static let pill = RoundedRectangle(cornerRadius: button / 2, style: .circular)
    static let gap: CGFloat = 10
    static let margin: CGFloat = 18
    /// Space kept between the content and the session bubble.
    static let bubbleGap: CGFloat = 6
    /// iPad: the controls sit in a centred card instead of spanning the screen.
    static let cardMargin: CGFloat = 28
    static let cardPadding: CGFloat = 28
    static let cardCell: CGFloat = 92
    /// Seven columns leave a free slot beside the six Session and View
    /// controls, so moving one there never adds a row under the finger.
    static let cardColumns = 7
    static let cardShape = RoundedRectangle(cornerRadius: 32, style: .continuous)

    @MainActor static func usesCard(width: CGFloat) -> Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad && width >= 600
        #else
        return false
        #endif
    }

    /// As many columns as fit. Accessibility sizes get wide cells, so captions
    /// wrap between words and the grid drops columns instead of clipping.
    static func columns(width: CGFloat, accessibility: Bool) -> Int {
        let cell: CGFloat = accessibility ? 150 : 70
        return max(2, Int((width + gap) / (cell + gap)))
    }

    static func cellWidth(_ width: CGFloat, columns: Int) -> CGFloat {
        max(button, (width - gap * CGFloat(columns - 1)) / CGFloat(columns))
    }

    /// Groups in order, each packed into rows, flowed into lines on one grid:
    /// a short group sits beside the next when both fit.
    static func lines(_ snapshot: SessionPanelSnapshot, arrangement: SessionPanelArrangement,
                      columns: Int) -> [[SessionPanelBlock]] {
        var lines: [[SessionPanelBlock]] = []
        var used = 0
        for group in SessionControl.Group.allCases {
            let controls = snapshot.visible(group, in: arrangement)
            guard !controls.isEmpty else { continue }
            var rows: [[SessionControl]] = [[]]
            var filled = 0
            for control in controls {
                let span = min(control.span, columns)
                if filled + span > columns {
                    rows.append([])
                    filled = 0
                }
                rows[rows.count - 1].append(control)
                filled += span
            }
            let block = SessionPanelBlock(group: group, rows: rows)
            if lines.isEmpty || used + block.width > columns {
                lines.append([block])
                used = block.width
            } else {
                lines[lines.count - 1].append(block)
                used += block.width
            }
        }
        return lines
    }

    /// Content insets that keep `margin` from every edge and keep clear of
    /// the session bubble, which stays tappable above the panel.
    static func insets(content: CGRect, avoiding bubble: CGRect?,
                       margin: CGFloat = SessionPanelLayout.margin) -> EdgeInsets {
        var insets = EdgeInsets(top: margin, leading: margin, bottom: margin, trailing: margin)
        guard let bubble, !bubble.isNull, bubble.intersects(content.insetBy(dx: margin, dy: margin)) else { return insets }
        let depths: [(Edge, CGFloat)] = [
            (.leading, bubble.maxX - content.minX), (.trailing, content.maxX - bubble.minX),
            (.top, bubble.maxY - content.minY), (.bottom, content.maxY - bubble.minY),
        ]
        guard let (edge, depth) = depths.min(by: { $0.1 < $1.1 }) else { return insets }
        let clearance = max(margin, depth + bubbleGap)
        switch edge {
        case .leading: insets.leading = clearance
        case .trailing: insets.trailing = clearance
        case .top: insets.top = clearance
        case .bottom: insets.bottom = clearance
        }
        return insets
    }
}

/// Where the header and grid sit: across the screen on phones, in a centred
/// card on iPad. `insets` surround the content, or the card.
struct SessionPanelMetrics: Equatable {
    var card: Bool
    var insets: EdgeInsets
    var sideHeader: Bool
    var headerWidth: CGFloat
    var gridWidth: CGFloat
    var columns: Int
    var cell: CGFloat

    var contentWidth: CGFloat { sideHeader ? headerWidth + 28 + gridWidth : gridWidth }

    init(size: CGSize, frame: CGRect, avoiding bubble: CGRect?, accessible: Bool, card: Bool) {
        self.card = card
        let landscape = size.width > size.height
        guard card else {
            insets = SessionPanelLayout.insets(content: frame, avoiding: bubble)
            let width = max(0, size.width - insets.leading - insets.trailing)
            sideHeader = !accessible && landscape && width >= 640
            headerWidth = sideHeader ? min(280, width * 0.32) : width
            gridWidth = sideHeader ? width - headerWidth - 28 : width
            columns = SessionPanelLayout.columns(width: gridWidth, accessibility: accessible)
            cell = SessionPanelLayout.cellWidth(gridWidth, columns: columns)
            return
        }
        insets = SessionPanelLayout.insets(content: frame, avoiding: bubble, margin: SessionPanelLayout.cardMargin)
        let side = max(insets.leading, insets.trailing)
        insets.leading = side
        insets.trailing = side
        let room = max(0, size.width - 2 * side - 2 * SessionPanelLayout.cardPadding)
        sideHeader = !accessible && landscape && room >= 640
        let header = sideHeader ? min(260, room * 0.32) : 0
        let gridRoom = sideHeader ? room - header - 28 : room
        if accessible {
            columns = SessionPanelLayout.columns(width: gridRoom, accessibility: true)
            cell = SessionPanelLayout.cellWidth(gridRoom, columns: columns)
            gridWidth = gridRoom
        } else {
            columns = min(SessionPanelLayout.cardColumns, SessionPanelLayout.columns(width: gridRoom, accessibility: false))
            cell = min(SessionPanelLayout.cardCell, SessionPanelLayout.cellWidth(gridRoom, columns: columns))
            gridWidth = SessionPanelLayout.width(span: columns, cell: cell)
        }
        headerWidth = sideHeader ? header : gridWidth
    }
}

// MARK: - View

/// The in-session panel: one screen of round controls over the blurred
/// stream. Presentational: it shows `snapshot`, reports what is used, and
/// writes rearrangements through `arrangement`.
struct SessionControlPanel: View {
    let snapshot: SessionPanelSnapshot
    @Binding var arrangement: SessionPanelArrangement
    /// The session bubble's tap area in global coordinates. It stays above
    /// the panel, so content keeps clear of it.
    var avoiding: CGRect?
    let perform: (SessionControl, SessionControlInput) -> Void
    let close: () -> Void

    @State private var edit: SessionPanelEdit
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// `edit` is for previews; the live panel always opens idle.
    init(snapshot: SessionPanelSnapshot, arrangement: Binding<SessionPanelArrangement>, avoiding: CGRect? = nil,
         edit: SessionPanelEdit = .idle,
         perform: @escaping (SessionControl, SessionControlInput) -> Void, close: @escaping () -> Void) {
        self.snapshot = snapshot
        _arrangement = arrangement
        self.avoiding = avoiding
        _edit = State(initialValue: edit)
        self.perform = perform
        self.close = close
    }

    var body: some View {
        GeometryReader { geometry in
            let metrics = SessionPanelMetrics(size: geometry.size, frame: geometry.frame(in: .global), avoiding: avoiding,
                                              accessible: textSize.isAccessibilitySize,
                                              card: SessionPanelLayout.usesCard(width: geometry.size.width))
            ScrollView {
                content(metrics)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .center)
                    // Empty space between and around the controls ends
                    // arranging, or closes the panel.
                    .background(Color.clear.contentShape(Rectangle()).onTapGesture(perform: tapOutside))
            }
            .modifier(SessionPanelScrollLock(locked: edit.drag != nil))
        }
        .background(backdrop)
        .foregroundColor(.white)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, tapOutside)
        .accessibilityIdentifier("session-panel")
    }

    @ViewBuilder private func content(_ metrics: SessionPanelMetrics) -> some View {
        let layout = Group {
            if metrics.sideHeader {
                HStack(alignment: .top, spacing: 28) {
                    header.frame(width: metrics.headerWidth, alignment: .leading)
                    grid(columns: metrics.columns, cell: metrics.cell)
                    Spacer(minLength: 0)
                }
            } else {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    grid(columns: metrics.columns, cell: metrics.cell)
                }
            }
        }
        if metrics.card {
            layout
                .frame(width: metrics.contentWidth, alignment: .leading)
                .padding(SessionPanelLayout.cardPadding)
                .background(card)
                .padding(metrics.insets)
        } else {
            layout.padding(metrics.insets)
        }
    }

    /// Taps on the card's own empty space only end arranging.
    private var card: some View {
        SessionPanelLayout.cardShape
            .fill(Color.black.opacity(0.38))
            .overlay(SessionPanelLayout.cardShape.strokeBorder(Color.white.opacity(0.09), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 30, y: 12)
            .contentShape(SessionPanelLayout.cardShape)
            .onTapGesture { if !edit.isIdle { tapOutside() } }
            .accessibilityHidden(true)
    }

    private func tapOutside() {
        if edit.isIdle {
            close()
        } else {
            withAnimation(.easeOut(duration: 0.2)) { edit = .idle }
        }
    }

    private var backdrop: some View {
        ZStack {
            if reduceTransparency {
                PhoneHomeStyle.background
            } else {
                Rectangle().fill(.ultraThinMaterial)
                PhoneHomeStyle.background.opacity(0.66)
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture(perform: tapOutside)
        .accessibilityHidden(true)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                // The dot is part of the text so it stays on the name's first line.
                (Text(Image(systemName: "circle.fill")).font(.system(size: 9)).foregroundColor(PhoneHomeStyle.green)
                    .baselineOffset(textSize.isAccessibilitySize ? 9 : 4)
                    + Text("  ") + Text(snapshot.macName))
                    .font(.panel(.title2, weight: .bold, size: textSize))
                    .fixedSize(horizontal: false, vertical: true)
                if let stats = snapshot.statsLine {
                    Text(stats)
                        .font(.panel(.subheadline, weight: .medium, size: textSize).monospacedDigit())
                        .foregroundColor(PhoneHomeStyle.icon)
                        .fixedSize(horizontal: false, vertical: true)
                }
                details
                if let notice = snapshot.notice {
                    Text(notice)
                        .font(.panel(.footnote, weight: .regular, size: textSize))
                        .foregroundColor(PhoneHomeStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(action: edit.isIdle ? close : tapOutside) {
                Image(systemName: edit.isIdle ? "xmark" : "checkmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(edit.isIdle ? PhoneHomeStyle.icon : .white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(edit.isIdle ? PhoneHomeStyle.card : PhoneHomeStyle.accent))
                    .overlay(Circle().strokeBorder(PhoneHomeStyle.buttonBorder, lineWidth: edit.isIdle ? 1 : 0))
                    .contentShape(Circle())
            }
            .buttonStyle(SessionPanelPressStyle())
            .accessibilityLabel(edit.isIdle ? "Close session controls" : "Done")
            .accessibilityHint(edit.isIdle ? "" : "Keeps this arrangement.")
            .accessibilityIdentifier(edit.isIdle ? "session-panel-close" : "session-panel-done")
            // Under Done and outside the layout, so it never moves the grid
            // while a control is being dragged.
            .overlay(alignment: .topTrailing) {
                if !edit.isIdle && !arrangement.isStandard { reset.offset(y: 44 + 8).transition(.opacity) }
            }
        }
    }

    private var reset: some View {
        Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { arrangement = .standard }
        } label: {
            // A fixed size keeps it within Done's column at every text size.
            Text("Reset")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(PhoneHomeStyle.icon)
                .frame(width: 56, height: 30)
                .background(Capsule().fill(PhoneHomeStyle.card))
                .overlay(Capsule().strokeBorder(PhoneHomeStyle.buttonBorder, lineWidth: 1))
                .padding(.vertical, 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(SessionPanelPressStyle())
        .accessibilityHint("Puts every control back in its original place.")
        .accessibilityIdentifier("session-panel-reset")
    }

    @ViewBuilder private var details: some View {
        let quality = snapshot.quality.map { quality in
            HStack(spacing: 6) {
                SessionQualityBars(quality: quality)
                Text(quality.title)
            }
        }
        let route = HStack(spacing: 6) {
            Image(systemName: snapshot.route.symbol).font(.system(size: 12, weight: .semibold))
            Text(snapshot.route.title).fixedSize(horizontal: false, vertical: true)
        }
        Group {
            if textSize.isAccessibilitySize {
                if #available(iOS 16.0, macOS 13.0, *) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) { quality; route }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 6) { quality; route }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) { quality; route }
                }
            } else {
                HStack(spacing: 14) { quality; route }
            }
        }
        .font(.panel(.footnote, weight: .medium, size: textSize))
        .foregroundColor(PhoneHomeStyle.secondary)
    }

    private func grid(columns: Int, cell: CGFloat) -> some View {
        SessionPanelGrid(snapshot: snapshot, arrangement: $arrangement, edit: $edit,
                         columns: columns, cell: cell, perform: perform)
    }
}

/// Keeps the page still while a control is lifted, where the OS allows it.
private struct SessionPanelScrollLock: ViewModifier {
    let locked: Bool

    func body(content: Content) -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            content.scrollDisabled(locked)
        } else {
            content
        }
    }
}

struct SessionControlButton: View {
    let control: SessionControl
    let state: SessionControlState
    let width: CGFloat
    let value: String
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var textSize
    private static let destructive = Color(red: 0.91, green: 0.29, blue: 0.36)

    private var reason: String? {
        if case .disabled(let reason) = state { return reason }
        return nil
    }

    private var caption: String {
        if case .value(let text, _) = state { return "\(control.caption) \(text)" }
        return control.caption
    }

    private var symbol: String {
        control == .keyboard && state == .on ? "keyboard.chevron.compact.down" : control.symbol
    }

    private var filled: Bool { control == .disconnect || state.isActive }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                ZStack {
                    Circle().fill(control == .disconnect ? Self.destructive : state.isActive ? PhoneHomeStyle.accent : PhoneHomeStyle.card)
                    if !filled { Circle().strokeBorder(PhoneHomeStyle.buttonBorder, lineWidth: 1) }
                    Image(systemName: symbol)
                        .font(.system(size: 22, weight: .medium))
                        .foregroundColor(filled ? .white : PhoneHomeStyle.icon)
                }
                .frame(width: SessionPanelLayout.button, height: SessionPanelLayout.button)
                Text(caption)
                    .font(.panel(.caption, weight: .medium, size: textSize))
                    .foregroundColor(PhoneHomeStyle.icon)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: width)
            .contentShape(Rectangle())
        }
        .buttonStyle(SessionPanelPressStyle())
        .disabled(reason != nil)
        .accessibilityLabel(control.accessibilityLabel)
        .accessibilityValue(value)
        .accessibilityHint(reason ?? control.hint)
        .accessibilityIdentifier("session-control-\(control.rawValue)")
    }
}

/// Trackpad and Touch as one two-segment pill. One VoiceOver element that
/// switches on activate or adjust.
struct SessionInputModePill: View {
    let mode: PhoneInputMode
    let width: CGFloat
    let choose: (PhoneInputMode) -> Void

    @Environment(\.dynamicTypeSize) private var textSize
    private let order: [PhoneInputMode] = [.trackpad, .touch]
    private var other: PhoneInputMode { mode == .trackpad ? .touch : .trackpad }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 0) {
                ForEach(order, id: \.self) { option in
                    Button { choose(option) } label: {
                        ZStack {
                            if option == mode {
                                Circle().fill(PhoneHomeStyle.accent).frame(width: 56, height: 56)
                            }
                            Image(systemName: option.panelSymbol)
                                .font(.system(size: 22, weight: .medium))
                                .foregroundColor(option == mode ? .white : PhoneHomeStyle.icon)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SessionPanelPressStyle())
                }
            }
            .padding(.horizontal, 4)
            .frame(width: width, height: SessionPanelLayout.button)
            .background(SessionPanelLayout.pill.fill(PhoneHomeStyle.card))
            .overlay(SessionPanelLayout.pill.strokeBorder(PhoneHomeStyle.buttonBorder, lineWidth: 1))
            HStack(spacing: 0) {
                ForEach(order, id: \.self) { option in
                    Text(option.title).frame(maxWidth: .infinity)
                }
            }
            .font(.panel(.caption, weight: .medium, size: textSize))
            .foregroundColor(PhoneHomeStyle.icon)
            .multilineTextAlignment(.center)
        }
        .frame(width: width)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SessionControl.inputMode.accessibilityLabel)
        .accessibilityValue(mode.title)
        .accessibilityHint("Switches to \(other.title).")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { choose(other) }
        .accessibilityAdjustableAction { _ in choose(other) }
        .accessibilityIdentifier("session-control-\(SessionControl.inputMode.rawValue)")
    }
}

/// The stream's sound level on this device as a wide pill that fills from
/// the left. Drag or tap to set it; VoiceOver adjusts it in tenths.
struct SessionVolumePill: View {
    let level: Double
    let width: CGFloat
    let set: (Double) -> Void

    @Environment(\.dynamicTypeSize) private var textSize
    private var percent: Int { Int((level * 100).rounded()) }
    private var symbol: String {
        level <= 0 ? "speaker.slash.fill" : level < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"
    }

    var body: some View {
        VStack(spacing: 7) {
            ZStack(alignment: .leading) {
                SessionPanelLayout.pill.fill(PhoneHomeStyle.card)
                Rectangle().fill(PhoneHomeStyle.accent).frame(width: width * level)
                HStack(spacing: 8) {
                    Image(systemName: symbol).font(.system(size: 20, weight: .medium))
                    Spacer(minLength: 0)
                    Text("\(percent)%").font(.panel(.subheadline, weight: .semibold, size: textSize).monospacedDigit())
                }
                .foregroundColor(.white)
                .padding(.horizontal, 20)
            }
            .frame(width: width, height: SessionPanelLayout.button)
            .clipShape(SessionPanelLayout.pill)
            .overlay(SessionPanelLayout.pill.strokeBorder(PhoneHomeStyle.buttonBorder, lineWidth: 1))
            .contentShape(SessionPanelLayout.pill)
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                set(min(1, max(0, Double(drag.location.x / max(1, width)))))
            })
            Text(SessionControl.volume.caption)
                .font(.panel(.caption, weight: .medium, size: textSize))
                .foregroundColor(PhoneHomeStyle.icon)
        }
        .frame(width: width)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SessionControl.volume.accessibilityLabel)
        .accessibilityValue("\(percent) percent")
        .accessibilityHint(SessionControl.volume.hint)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: set(min(1, (level * 10).rounded() / 10 + 0.1))
            case .decrement: set(max(0, (level * 10).rounded() / 10 - 0.1))
            @unknown default: break
            }
        }
        .accessibilityIdentifier("session-control-\(SessionControl.volume.rawValue)")
    }
}

private struct SessionQualityBars: View {
    let quality: ConnectionQuality

    private var color: Color {
        switch quality {
        case .excellent, .good: return PhoneHomeStyle.green
        case .fair: return Color(red: 1, green: 0.78, blue: 0.27)
        case .poor: return Color(red: 1, green: 0.42, blue: 0.33)
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1)
                    .fill(index < quality.bars ? color : Color.white.opacity(0.22))
                    .frame(width: 3.5, height: 5 + CGFloat(index) * 3)
            }
        }
        .accessibilityHidden(true)
    }
}

struct SessionPanelPressStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sessionPanelArranging) private var arranging

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !arranging
        return configuration.label
            .opacity(enabled ? (pressed ? 0.7 : 1) : 0.38)
            .scaleEffect(pressed && !reduceMotion ? 0.95 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressed)
    }
}

extension Font {
    /// An iOS text style, scaled by Dynamic Type on iOS. The macOS preview
    /// renders scale the iPhone's point sizes by the same steps.
    static func panel(_ style: Font.TextStyle, weight: Font.Weight, size: DynamicTypeSize) -> Font {
        #if os(iOS)
        return .system(style).weight(weight)
        #else
        let base: CGFloat
        switch style {
        case .title2: base = 22
        case .title3: base = 20
        case .subheadline: base = 15
        case .footnote: base = 13
        case .caption: base = 12
        case .caption2: base = 11
        default: base = 17
        }
        let scale: CGFloat
        switch size {
        case .xSmall: scale = 0.82
        case .small: scale = 0.88
        case .medium: scale = 0.94
        case .large: scale = 1
        case .xLarge: scale = 1.12
        case .xxLarge: scale = 1.24
        case .xxxLarge: scale = 1.35
        case .accessibility1: scale = 1.65
        case .accessibility2: scale = 1.95
        case .accessibility3: scale = 2.35
        case .accessibility4: scale = 2.75
        default: scale = 3.12
        }
        return .system(size: base * scale, weight: weight)
        #endif
    }
}
