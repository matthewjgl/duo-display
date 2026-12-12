// Control Deck: the Mac screen on top, and below it a toolbar plus either a
// full Mac keyboard or a large trackpad.
//
// Shared SwiftUI (iOS 15 / macOS 12 floor) so the layout, toolbar registry
// and views render in macOS-hosted tests too. No UIKit here; the iOS app
// supplies the live video, the UIKit trackpad surface and dictation.

import Foundation
import CoreGraphics
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - State

enum ControlDeckAppearance: String, CaseIterable {
    case controlDeck, classicMac

    static let storageKey = "controlDeckAppearance"
    static let defaultAppearance: Self = .controlDeck

    var title: String {
        switch self {
        case .controlDeck: return "Control Deck"
        case .classicMac: return "Classic Mac"
        }
    }

    var summary: String {
        switch self {
        case .controlDeck: return "Switch between a full keyboard and trackpad with app shortcuts in the toolbar."
        case .classicMac: return "A compact Mac keyboard with a trackpad below it, both visible together."
        }
    }
}

enum ClassicMacFinish: String, CaseIterable {
    case graphite, midnight, sand, iceBlue

    static let storageKey = "classicMacFinish"
    static let defaultFinish: Self = .graphite

    var title: String {
        switch self {
        case .graphite: return "Graphite"
        case .midnight: return "Midnight"
        case .sand: return "Sand"
        case .iceBlue: return "Ice Blue"
        }
    }

    var panelColors: [Color] {
        switch self {
        case .graphite: return [Color(white: 0.34), Color(white: 0.24)]
        case .midnight: return [Color(red: 0.24, green: 0.30, blue: 0.40), Color(red: 0.13, green: 0.17, blue: 0.24)]
        case .sand: return [Color(red: 0.88, green: 0.83, blue: 0.73), Color(red: 0.75, green: 0.69, blue: 0.59)]
        case .iceBlue: return [Color(red: 0.81, green: 0.88, blue: 0.92), Color(red: 0.62, green: 0.73, blue: 0.81)]
        }
    }

    var trackpadColors: [Color] {
        switch self {
        case .graphite: return [Color(white: 0.30), Color(white: 0.28)]
        case .midnight: return [Color(red: 0.26, green: 0.33, blue: 0.43), Color(red: 0.21, green: 0.27, blue: 0.36)]
        case .sand: return [Color(red: 0.84, green: 0.79, blue: 0.69), Color(red: 0.81, green: 0.75, blue: 0.65)]
        case .iceBlue: return [Color(red: 0.74, green: 0.82, blue: 0.89), Color(red: 0.67, green: 0.77, blue: 0.85)]
        }
    }

    var toolbarColor: Color {
        switch self {
        case .graphite, .midnight: return .white
        case .sand, .iceBlue: return Color(white: 0.11)
        }
    }
}

/// What the deck shows below its toolbar. Last used wins.
enum ControlDeckPanel: String, CaseIterable {
    case keyboard, trackpad

    static let storageKey = "controlDeckPanel"

    var other: ControlDeckPanel { self == .keyboard ? .trackpad : .keyboard }

    /// The saved choice, unless this Mac cannot take that kind of input.
    static func shown(stored: ControlDeckPanel, keyboard: Bool, trackpad: Bool) -> ControlDeckPanel {
        switch stored {
        case .keyboard: return keyboard || !trackpad ? .keyboard : .trackpad
        case .trackpad: return trackpad || !keyboard ? .trackpad : .keyboard
        }
    }
}

enum ControlDeckContent: Equatable {
    case single(ControlDeckPanel)
    case keyboardAndTrackpad

    static func shown(appearance: ControlDeckAppearance, preferred: ControlDeckPanel,
                      keyboard: Bool, trackpad: Bool) -> Self {
        if appearance == .classicMac && keyboard && trackpad { return .keyboardAndTrackpad }
        return .single(.shown(stored: preferred, keyboard: keyboard, trackpad: trackpad))
    }

    var layoutPanel: ControlDeckPanel {
        switch self {
        case .single(let panel): return panel
        case .keyboardAndTrackpad: return .trackpad
        }
    }
}

/// When the deck is offered and shown.
enum ControlDeckPresence {
    /// Opt in from Settings, then open the deck from the session controls.
    static let enabledKey = "controlDeckEnabled"
    static let enabledByDefault = false

    static func offered(enabled: Bool, controlDesktop: Bool, deskFold: Bool) -> Bool {
        enabled && (controlDesktop || deskFold)
    }

    static func shows(enabled: Bool, requested: Bool, controlDesktop: Bool, deskFold: Bool) -> Bool {
        requested && offered(enabled: enabled, controlDesktop: controlDesktop, deskFold: deskFold)
    }
}

// MARK: - Layout

/// Where the picture, grabber, toolbar and keyboard or trackpad go. Pure
/// geometry; tested. The video area does not depend on the picture, so the
/// Mac can match it without a feedback loop.
struct ControlDeckLayout: Equatable {
    enum Arrangement: Equatable { case stacked, sideBySide }

    var arrangement: Arrangement
    /// The space the deck gives the Mac screen; announced to the Mac as the panel.
    var videoArea: CGRect
    /// The Mac screen keeps its aspect ratio inside `videoArea`.
    var video: CGRect
    /// The dark rounded panel holding the toolbar and the body.
    var panel: CGRect
    /// The handle that collapses and expands the panel. Zero side by side.
    var grabber: CGRect
    var toolbar: CGRect
    /// The keyboard or trackpad. Zero while collapsed.
    var body: CGRect
    var keyHeight: CGFloat
    var functionKeyHeight: CGFloat
    var collapsed: Bool

    static let toolbarHeight: CGFloat = 46
    static let grabberHeight: CGFloat = 16
    /// Panel margin from the window's safe edges, and padding inside the panel.
    static let margin: CGFloat = 4
    static let padding: CGFloat = 6
    static let minimumKeyHeight: CGFloat = 30
    static let comfortableKeyHeight: CGFloat = 38
    static let maximumKeyHeight: CGFloat = 54
    /// The keyboard's tray around the keys.
    static let trayPadding: CGFloat = 3
    /// The widest letter key. A wider window centres the panel instead of
    /// stretching the keys.
    static let maximumKeyUnit: CGFloat = 52
    /// The panel at its widest: a keyboard of `maximumKeyUnit` keys.
    static let maximumPanelWidth: CGFloat = keyboardWidth(unit: maximumKeyUnit) + 2 * padding
    /// The expanded deck's target share of a stacked window. Short windows
    /// can give it more room to preserve the minimum key height.
    static let maximumDeckShare: CGFloat = 0.5

    /// `size` is the whole window; `insets` its safe area; `video` the Mac
    /// screen's size (zero before the first frame).
    static func make(size: CGSize, insets: EdgeInsets, video: CGSize,
                     panel: ControlDeckPanel, collapsed: Bool, fold: CGRect? = nil) -> ControlDeckLayout {
        let aspect = video.width > 0 && video.height > 0 && video.width.isFinite && video.height.isFinite
            ? video.width / video.height : 16.0 / 10.0
        let area = CGRect(x: insets.leading, y: insets.top,
                          width: max(0, size.width - insets.leading - insets.trailing),
                          height: max(0, size.height - insets.top - insets.bottom))
        if let fold, fold.minY > area.minY, fold.maxY + toolbarHeight + 4 * padding < area.maxY {
            return acrossFold(area: area, fold: fold, aspect: aspect, panel: panel)
        }
        if size.width > size.height && area.height < 520 {
            return sideBySide(area: area, aspect: aspect, panel: panel)
        }
        let width = min(max(0, area.width - 2 * margin), maximumPanelWidth)
        let left = area.midX - width / 2
        let unit = keyUnit(width: width - 2 * padding - 2 * trayPadding)
        let chrome = padding / 2 + toolbarHeight
        let deckChrome = grabberHeight + chrome + 4 + padding + margin
        let roomy = min(maximumKeyHeight, max(comfortableKeyHeight, unit * 0.85))
        var key = min(roomy, max(minimumKeyHeight, largestKey(fitting: area.height * maximumDeckShare - deckChrome)))
        let expandedPanel = chrome + 4 + keyboardBlock(key) + padding
        let reserved = grabberHeight + (collapsed ? chrome + padding / 2 : expandedPanel) + margin
        let videoArea = CGRect(x: area.minX, y: area.minY, width: area.width, height: max(0, area.height - reserved))
        let videoRect = fit(aspect: aspect, in: videoArea)
        let bottom = area.maxY - margin

        if collapsed {
            let panelRect = CGRect(x: left, y: bottom - chrome - padding / 2, width: width, height: chrome + padding / 2)
            return ControlDeckLayout(
                arrangement: .stacked, videoArea: videoArea, video: videoRect, panel: panelRect,
                grabber: CGRect(x: area.minX, y: panelRect.minY - grabberHeight, width: area.width, height: grabberHeight),
                toolbar: CGRect(x: left + padding, y: panelRect.minY + padding / 2, width: max(0, width - 2 * padding), height: toolbarHeight),
                body: .zero, keyHeight: key, functionKeyHeight: functionKeyHeight(key), collapsed: true)
        }
        // A picture shorter than its area leaves room: keys up to about
        // square for the keyboard, all of it for the trackpad.
        let spare = max(0, videoArea.maxY - videoRect.maxY)
        let grownLimit = min(maximumKeyHeight, max(key, unit * 1.15))
        let grown = min(grownLimit, key + spare / (5 + functionRatio))
        if keyboardBlock(grown) - keyboardBlock(key) <= spare { key = grown }
        let kb = keyboardBlock(key)
        let panelTop: CGFloat
        switch panel {
        case .keyboard: panelTop = bottom - (chrome + 4 + kb + padding)
        case .trackpad: panelTop = videoRect.maxY + grabberHeight
        }
        let panelRect = CGRect(x: left, y: panelTop, width: width, height: max(0, bottom - panelTop))
        let toolbar = CGRect(x: left + padding, y: panelTop + padding / 2, width: max(0, width - 2 * padding), height: toolbarHeight)
        let bodyTop = panel == .keyboard ? bottom - padding - kb : toolbar.maxY + 4
        let body = CGRect(x: toolbar.minX, y: bodyTop, width: toolbar.width, height: max(0, bottom - padding - bodyTop))
        return ControlDeckLayout(
            arrangement: .stacked, videoArea: videoArea, video: videoRect, panel: panelRect,
            grabber: CGRect(x: area.minX, y: panelTop - grabberHeight, width: area.width, height: grabberHeight),
            toolbar: toolbar, body: body, keyHeight: key, functionKeyHeight: functionKeyHeight(key), collapsed: false)
    }

    private static func acrossFold(area: CGRect, fold: CGRect, aspect: CGFloat,
                                   panel: ControlDeckPanel) -> ControlDeckLayout {
        let videoArea = CGRect(x: area.minX, y: area.minY, width: area.width, height: fold.minY - area.minY)
        let picture = fit(aspect: aspect, in: videoArea)
        let video = picture.offsetBy(dx: 0, dy: videoArea.midY - picture.midY)
        let width = min(max(0, area.width - 2 * margin), maximumPanelWidth)
        let panelTop = fold.maxY + margin
        let panelRect = CGRect(x: area.midX - width / 2, y: panelTop,
                               width: width, height: area.maxY - margin - panelTop)
        let toolbar = CGRect(x: panelRect.minX + padding, y: panelTop + padding / 2,
                             width: max(0, panelRect.width - 2 * padding), height: toolbarHeight)
        let bodyTop = toolbar.maxY + 4
        let body = CGRect(x: toolbar.minX, y: bodyTop, width: toolbar.width,
                          height: max(0, panelRect.maxY - padding - bodyTop))
        let unit = keyUnit(width: body.width - 2 * trayPadding)
        let key = min(largestKey(fitting: body.height), max(minimumKeyHeight, min(maximumKeyHeight, unit * 1.15)))
        let kb = min(keyboardBlock(key), body.height)
        let keyboardBody = CGRect(x: body.minX, y: body.midY - kb / 2, width: body.width, height: kb)
        return ControlDeckLayout(
            arrangement: .stacked, videoArea: videoArea, video: video, panel: panelRect,
            grabber: .zero, toolbar: toolbar, body: panel == .keyboard ? keyboardBody : body,
            keyHeight: key, functionKeyHeight: functionKeyHeight(key), collapsed: false)
    }

    /// Short landscape windows put the Mac screen on the left and the panel
    /// on the right. The panel stays expanded until the user closes it.
    private static func sideBySide(area: CGRect, aspect: CGFloat, panel: ControlDeckPanel) -> ControlDeckLayout {
        let panelWidth = min((area.width * 0.55).rounded(), maximumPanelWidth + 2 * margin)
        let videoArea = CGRect(x: area.minX, y: area.minY, width: max(0, area.width - panelWidth), height: area.height)
        let panelRect = CGRect(x: videoArea.maxX + margin, y: area.minY + margin,
                               width: max(0, panelWidth - 2 * margin), height: max(0, area.height - 2 * margin))
        let toolbar = CGRect(x: panelRect.minX + padding, y: panelRect.minY + padding / 2,
                             width: max(0, panelRect.width - 2 * padding), height: toolbarHeight)
        let body = CGRect(x: toolbar.minX, y: toolbar.maxY + 4, width: toolbar.width,
                          height: max(0, panelRect.maxY - padding - toolbar.maxY - 4))
        let unit = keyUnit(width: body.width - 2 * trayPadding)
        // A frame too short for the usual keys gets shorter keys, never keys under the toolbar.
        let key = min(largestKey(fitting: body.height), max(minimumKeyHeight, min(maximumKeyHeight, unit * 1.15)))
        let kb = keyboardBlock(key)
        let keyboardBody = CGRect(x: body.minX, y: body.midY - kb / 2, width: body.width, height: kb)
        let picture = fit(aspect: aspect, in: videoArea)
        let video = picture.offsetBy(dx: 0, dy: videoArea.midY - picture.midY)
        return ControlDeckLayout(
            arrangement: .sideBySide, videoArea: videoArea, video: video, panel: panelRect,
            grabber: .zero, toolbar: toolbar, body: panel == .keyboard ? keyboardBody : body,
            keyHeight: key, functionKeyHeight: functionKeyHeight(key), collapsed: false)
    }

    static let functionRatio: CGFloat = 0.62

    /// A letter key's width: the row is 14.5 key units plus the gaps.
    static func keyUnit(width: CGFloat) -> CGFloat {
        (width - (DeskKeyboardLayout.rowUnits - 1) * DeskKeyboardLayout.keySpacing) / DeskKeyboardLayout.rowUnits
    }

    /// The keys and their tray, across.
    static func keyboardWidth(unit: CGFloat) -> CGFloat {
        DeskKeyboardLayout.rowUnits * unit + (DeskKeyboardLayout.rowUnits - 1) * DeskKeyboardLayout.keySpacing + 2 * trayPadding
    }

    static let minimumFunctionKeyHeight: CGFloat = 22

    static func functionKeyHeight(_ key: CGFloat) -> CGFloat { max(minimumFunctionKeyHeight, (key * functionRatio).rounded()) }

    /// The keys and their tray.
    static func keyboardBlock(_ key: CGFloat) -> CGFloat {
        DeskKeyboardView.height(keyHeight: key, functionKeyHeight: functionKeyHeight(key)) + 2 * trayPadding
    }

    /// The tallest key whose keyboard block fits `height`.
    static func largestKey(fitting height: CGFloat) -> CGFloat {
        let rest = 2 * trayPadding + 5 * DeskKeyboardLayout.keySpacing
        var key = (height - rest) / (5 + functionRatio)
        if key * functionRatio < minimumFunctionKeyHeight { key = (height - rest - minimumFunctionKeyHeight) / 5 }
        // The function row rounds to whole points.
        while key > 0 && keyboardBlock(key) > height { key -= 0.5 }
        return max(0, key)
    }

    /// Aspect kept, full width when it fits, top-aligned and centred.
    static func fit(aspect: CGFloat, in area: CGRect) -> CGRect {
        guard area.width > 0, area.height > 0, aspect > 0 else { return CGRect(x: area.minX, y: area.minY, width: area.width, height: 0) }
        let width = min(area.width, area.height * aspect)
        let height = width / aspect
        return CGRect(x: area.minX + (area.width - width) / 2, y: area.minY, width: width, height: height)
    }
}

/// The Classic Mac input area keeps the keys above the trackpad in one panel.
struct ClassicMacInputLayout {
    let keyboard: CGRect
    let trackpad: CGRect
    let keyHeight: CGFloat
    let functionKeyHeight: CGFloat

    init(body: CGRect) {
        let gap: CGFloat = 6
        let padHeight = min(144, (body.height * 0.35).rounded(.down))
        let keyboardBudget = max(0, body.height - padHeight - gap)
        let keyUnit = ControlDeckLayout.keyUnit(width: body.width - 2 * ControlDeckLayout.trayPadding)
        let preferredKeyHeight = min(ControlDeckLayout.maximumKeyHeight, max(26, keyUnit * 0.85))
        let keyHeight = min(preferredKeyHeight, ControlDeckLayout.largestKey(fitting: keyboardBudget))
        let keyboardHeight = min(keyboardBudget, ControlDeckLayout.keyboardBlock(keyHeight))
        let trackpadWidth = (body.width * 0.65).rounded(.down)
        let controlsHeight = keyboardHeight + gap + padHeight

        self.keyHeight = keyHeight
        functionKeyHeight = ControlDeckLayout.functionKeyHeight(keyHeight)
        keyboard = CGRect(x: body.minX, y: max(body.minY, body.midY - controlsHeight / 2),
                          width: body.width, height: keyboardHeight)
        trackpad = CGRect(x: body.midX - trackpadWidth / 2, y: min(body.maxY, keyboard.maxY + gap),
                          width: trackpadWidth, height: padHeight)
    }
}

// MARK: - Toolbar registry

/// Everything a toolbar item can do.
enum ControlDeckAction: Hashable {
    case nativeKeyboard, sessionControls, displays
    case app(String)
    case macAudio, privacyScreen
    case escape, tab, returnKey, interrupt
    case dictation, switchPanel

    /// Reaches the Mac as input, so it waits while input is off (View Only,
    /// a link switch). Session controls, displays, sound and Privacy Screen
    /// stay available.
    var sendsInput: Bool {
        switch self {
        case .nativeKeyboard, .app, .escape, .tab, .returnKey, .interrupt, .dictation: return true
        case .sessionControls, .displays, .macAudio, .privacyScreen, .switchPanel: return false
        }
    }
}

/// What this session offers the toolbar. nil = not offered (hidden).
struct ControlDeckFacts: Equatable {
    /// The Mac takes typing (text, Return, the system keyboard).
    var keyboard = false
    /// The Mac takes Esc, Tab and shortcuts.
    var physicalKeys = false
    var trackpad = false
    var displays = false
    var apps: [MacAppShortcut] = []
    /// Playing Mac sound on this device.
    var macAudio: Bool?
    var privacyScreen: Bool?
    /// Listening.
    var dictation: Bool?
}

struct ControlDeckToolbarItem: Equatable, Identifiable {
    enum Glyph: Equatable {
        case symbol(String)
        case text(String)
        case app(name: String, icon: Data?)
    }

    let action: ControlDeckAction
    let glyph: Glyph
    let label: String
    var active = false

    var id: String {
        switch action {
        case .app(let bundle): return "app:" + bundle
        default: return String(describing: action)
        }
    }
}

enum ControlDeckToolbarEntry: Equatable, Identifiable {
    case item(ControlDeckToolbarItem)
    case divider(Int)

    var id: String {
        switch self {
        case .item(let item): return item.id
        case .divider(let index): return "divider-\(index)"
        }
    }
}

/// The toolbar, in the reference order, per panel. Items the Mac does not
/// support are left out. The app shortcuts sit between two dividers, which
/// go with them when the Mac offers none.
enum ControlDeckToolbar {
    enum Slot: Equatable { case action(ControlDeckAction), apps }

    private static func slots(_ panel: ControlDeckPanel, appearance: ControlDeckAppearance) -> [Slot] {
        if appearance == .classicMac {
            return [.action(.nativeKeyboard), .action(.sessionControls), .action(.displays)]
        }
        switch panel {
        case .keyboard:
            return [.action(.nativeKeyboard), .action(.sessionControls), .action(.displays), .apps,
                    .action(.macAudio), .action(.privacyScreen), .action(.escape), .action(.dictation), .action(.switchPanel)]
        case .trackpad:
            return [.action(.sessionControls), .action(.displays), .apps,
                    .action(.macAudio), .action(.privacyScreen), .action(.escape), .action(.tab), .action(.returnKey),
                    .action(.interrupt), .action(.dictation), .action(.switchPanel)]
        }
    }

    static func entries(panel: ControlDeckPanel, facts: ControlDeckFacts,
                        appearance: ControlDeckAppearance = .defaultAppearance) -> [ControlDeckToolbarEntry] {
        var entries: [ControlDeckToolbarEntry] = []
        func divider() {
            guard let last = entries.last, case .item = last else { return }
            entries.append(.divider(entries.count))
        }
        for slot in slots(panel, appearance: appearance) {
            switch slot {
            case .apps:
                guard !facts.apps.isEmpty else { continue }
                divider()
                for app in facts.apps {
                    entries.append(.item(ControlDeckToolbarItem(action: .app(app.id), glyph: .app(name: app.name, icon: app.icon),
                                                                label: "Open \(app.name)")))
                }
                divider()
            case .action(let action):
                if let item = item(action, panel: panel, facts: facts) { entries.append(.item(item)) }
            }
        }
        if let last = entries.last, case .divider = last { entries.removeLast() }
        return entries
    }

    static func item(_ action: ControlDeckAction, panel: ControlDeckPanel, facts: ControlDeckFacts) -> ControlDeckToolbarItem? {
        switch action {
        case .nativeKeyboard:
            return facts.keyboard ? .init(action: action, glyph: .symbol("globe"), label: "Other languages and emoji") : nil
        case .sessionControls:
            return .init(action: action, glyph: .symbol("gearshape"), label: "Session controls")
        case .displays:
            return facts.displays ? .init(action: action, glyph: .symbol("display"), label: "Displays") : nil
        case .app:
            return nil
        case .macAudio:
            return facts.macAudio.map { .init(action: action, glyph: .symbol("speaker.wave.2.fill"), label: "Play Mac sound here", active: $0) }
        case .privacyScreen:
            return facts.privacyScreen.map { .init(action: action, glyph: .symbol("moon.zzz"), label: "Privacy Screen", active: $0) }
        case .escape:
            return facts.physicalKeys ? .init(action: action, glyph: .text("esc"), label: "Escape") : nil
        case .tab:
            return facts.physicalKeys ? .init(action: action, glyph: .symbol("arrow.right.to.line"), label: "Tab") : nil
        case .returnKey:
            return facts.keyboard ? .init(action: action, glyph: .symbol("return"), label: "Return") : nil
        case .interrupt:
            return facts.physicalKeys ? .init(action: action, glyph: .text("^C"), label: "Control-C") : nil
        case .dictation:
            return facts.dictation.map {
                .init(action: action, glyph: .symbol($0 ? "mic.fill" : "mic"), label: $0 ? "Stop dictation" : "Dictation", active: $0)
            }
        case .switchPanel:
            switch panel {
            case .keyboard:
                return facts.trackpad ? .init(action: action, glyph: .symbol("rectangle.and.hand.point.up.left"), label: "Show trackpad") : nil
            case .trackpad:
                return facts.keyboard ? .init(action: action, glyph: .symbol("keyboard"), label: "Show keyboard") : nil
            }
        }
    }
}

// MARK: - Views

enum ControlDeckStyle {
    static let panel = Color(red: 0.15, green: 0.15, blue: 0.17)
    static let panelEdge = Color.white.opacity(0.12)
    static let tray = Color(red: 0.115, green: 0.115, blue: 0.13)
    static let background = Color.black
}

/// How the toolbar fits its width: evenly spaced when everything fits; on
/// a narrow window the controls stay put and only the app shortcuts scroll;
/// at the largest text sizes the whole row scrolls.
enum ControlDeckToolbarFit: Equatable {
    case even
    case scrollingApps(itemWidth: CGFloat, appsWidth: CGFloat)
    case scrollingAll

    static let dividerWidth: CGFloat = 9

    static func make(width: CGFloat, itemWidth: CGFloat, controls: Int, apps: Int, dividers: Int) -> ControlDeckToolbarFit {
        let room = width - CGFloat(dividers) * dividerWidth
        if CGFloat(controls + apps) * itemWidth <= room { return .even }
        let narrowest = itemWidth * 0.8
        let shown = apps > 0 ? itemWidth : 0
        let controlWidth = min(itemWidth, (room - shown) / CGFloat(max(1, controls)))
        guard controlWidth >= narrowest else { return .scrollingAll }
        return .scrollingApps(itemWidth: controlWidth, appsWidth: max(0, room - controlWidth * CGFloat(controls)))
    }
}

/// One row of controls, with thin dividers between groups.
struct ControlDeckToolbarView: View {
    let entries: [ControlDeckToolbarEntry]
    let perform: (ControlDeckAction) -> Void
    var foreground: Color = .white
    @ScaledMetric(relativeTo: .body) private var itemWidth: CGFloat = 40
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 21
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func isApp(_ entry: ControlDeckToolbarEntry) -> Bool {
        if case .item(let item) = entry, case .app = item.action { return true }
        return false
    }

    var body: some View {
        GeometryReader { geometry in
            let pinned = pinnedSwitch
            let pinnedWidth = pinned == nil ? 0 : min(geometry.size.width, max(44, itemWidth))
            let available = geometry.size.width - pinnedWidth
            HStack(spacing: 0) {
                row(pinned == nil ? entries : Array(entries.dropLast()), available: available)
                    .frame(width: available)
                if let pinned {
                    cell(pinned, width: pinnedWidth)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mac controls")
    }

    private var pinnedSwitch: ControlDeckToolbarEntry? {
        guard let last = entries.last, case .item(let item) = last,
              item.action == .switchPanel else { return nil }
        return last
    }

    @ViewBuilder private func row(_ entries: [ControlDeckToolbarEntry], available: CGFloat) -> some View {
        let apps = entries.filter(isApp)
        let items = entries.filter { if case .item = $0 { return true }; return false }.count
        let fit = ControlDeckToolbarFit.make(width: available, itemWidth: itemWidth, controls: items - apps.count,
                                             apps: apps.count, dividers: entries.count - items)
        switch fit {
        case .even:
            HStack(spacing: 0) { ForEach(entries) { cell($0, width: nil) } }
        case .scrollingApps(let width, let appsWidth):
            let first = entries.firstIndex(where: isApp) ?? entries.count
            let last = entries.lastIndex(where: isApp).map { $0 + 1 } ?? entries.count
            HStack(spacing: 0) {
                ForEach(entries[..<first]) { cell($0, width: width) }
                if !apps.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) { ForEach(apps) { cell($0, width: itemWidth) } }
                    }
                    .frame(width: appsWidth)
                }
                ForEach(entries[last...]) { cell($0, width: width) }
            }
        case .scrollingAll:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) { ForEach(entries) { cell($0, width: itemWidth) } }
            }
        }
    }

    /// `width` nil: share the row evenly.
    @ViewBuilder private func cell(_ entry: ControlDeckToolbarEntry, width: CGFloat?) -> some View {
        switch entry {
        case .divider:
            Rectangle().fill(Color.white.opacity(0.22)).frame(width: 1, height: 22)
                .padding(.horizontal, 4).accessibilityHidden(true)
        case .item(let item):
            Button { perform(item.action) } label: {
                glyph(item)
                    .frame(minWidth: width ?? itemWidth, maxWidth: width ?? .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.label)
            .accessibilityAddTraits(item.active ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("deck-" + item.id)
        }
    }

    @ViewBuilder private func glyph(_ item: ControlDeckToolbarItem) -> some View {
        switch item.glyph {
        case .symbol(let name) where item.action == .dictation && item.active:
            DictationGlyph(symbol: name, size: iconSize, animate: !reduceMotion)
        case .symbol(let name):
            if item.active {
                Image(systemName: name).font(.system(size: iconSize * 0.72, weight: .semibold)).foregroundColor(.black)
                    .frame(width: iconSize * 1.45, height: iconSize * 1.45).background(Circle().fill(Color.white))
            } else {
                Image(systemName: name).font(.system(size: iconSize, weight: .regular)).foregroundColor(foreground)
            }
        case .text(let text):
            Text(text).font(.system(size: iconSize * 0.86, weight: .semibold)).foregroundColor(foreground)
                .lineLimit(1).minimumScaleFactor(0.6)
        case .app(let name, let icon):
            AppShortcutIcon(name: name, png: icon, size: iconSize * 1.32)
        }
    }
}

private struct DictationGlyph: View {
    let symbol: String
    let size: CGFloat
    let animate: Bool
    @State private var pulse = false

    var body: some View {
        Image(systemName: symbol).font(.system(size: size, weight: .semibold)).foregroundColor(.red)
            .background(Circle().fill(Color.red.opacity(0.28)).frame(width: size * 1.8, height: size * 1.8)
                .scaleEffect(pulse ? 1.15 : 0.8).opacity(pulse ? 0.2 : 0.8))
            .onAppear {
                guard animate else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
            }
    }
}

/// A Mac app's Dock icon, or its initial until the icon arrives.
struct AppShortcutIcon: View {
    let name: String
    let png: Data?
    let size: CGFloat

    var body: some View {
        if let image = png.flatMap(Self.image) {
            image.resizable().interpolation(.high).frame(width: size, height: size)
        } else {
            RoundedRectangle(cornerRadius: size * 0.23, style: .continuous).fill(Color.white.opacity(0.18))
                .overlay(Text(String(name.prefix(1))).font(.system(size: size * 0.5, weight: .semibold)).foregroundColor(.white))
                .frame(width: size, height: size)
        }
    }

    private static func image(_ data: Data) -> Image? {
        #if canImport(UIKit)
        return UIImage(data: data).map { Image(uiImage: $0) }
        #elseif canImport(AppKit)
        return NSImage(data: data).map { Image(nsImage: $0) }
        #else
        return nil
        #endif
    }
}

/// The handle above the panel. Tap, or drag down/up, to collapse or expand.
struct ControlDeckGrabber: View {
    let collapsed: Bool
    let setCollapsed: (Bool) -> Void

    var body: some View {
        Capsule().fill(Color.white.opacity(0.38)).frame(width: 38, height: 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                let dy = value.translation.height
                if dy > 12 { setCollapsed(true) }
                else if dy < -12 { setCollapsed(false) }
                else if abs(value.translation.width) < 10 && abs(dy) < 10 { setCollapsed(!collapsed) }
            })
            .accessibilityElement()
            .accessibilityLabel(collapsed ? "Show keyboard and trackpad" : "Hide keyboard and trackpad")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { setCollapsed(!collapsed) }
            .accessibilityIdentifier("deck-grabber")
    }
}

/// A short line above the panel: the live dictation transcript or why a
/// key did nothing.
struct ControlDeckStatusLine: View {
    let text: String
    var listening = false

    var body: some View {
        HStack(spacing: 6) {
            if listening {
                Circle().fill(Color.red).frame(width: 7, height: 7).accessibilityHidden(true)
            }
            Text(text).font(.footnote).foregroundColor(.white).lineLimit(2).truncationMode(.head)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.78)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

struct ControlDeckPanelBackground: View {
    let classicFinish: ClassicMacFinish?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let fill = classicFinish.map {
            AnyShapeStyle(LinearGradient(colors: $0.panelColors, startPoint: .top, endPoint: .bottom))
        } ?? AnyShapeStyle(ControlDeckStyle.panel)
        shape.fill(fill)
            .overlay(shape.strokeBorder(ControlDeckStyle.panelEdge, lineWidth: 1))
    }
}

/// The keyboard's recessed tray inside the panel.
struct ControlDeckKeyboardTray: View {
    let appearance: ControlDeckAppearance

    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(appearance == .classicMac ? Color(white: 0.095) : ControlDeckStyle.tray)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }
}

struct TrackpadFinish: View {
    let cornerRadius: CGFloat
    var classicFinish: ClassicMacFinish?
    var feedback: Color = .clear

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let classic = classicFinish != nil
        let surface = classicFinish?.trackpadColors ?? [
            Color(red: 0.235, green: 0.248, blue: 0.271),
            Color(red: 0.151, green: 0.164, blue: 0.188),
            Color(red: 0.103, green: 0.113, blue: 0.137)
        ]
        return shape
            .fill(LinearGradient(colors: surface, startPoint: .top, endPoint: .bottom))
            .shadow(color: .black.opacity(classic ? 0.25 : 0.72), radius: classic ? 3 : 13, x: 0, y: classic ? 1 : 7)
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(0.30),
                                                          Color.white.opacity(0.065),
                                                          Color.black.opacity(0.55)],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
            .overlay {
                shape.inset(by: 1).strokeBorder(Color.black.opacity(0.34), lineWidth: 1)
            }
            .overlay {
                shape.strokeBorder(feedback, lineWidth: 1.5)
                    .shadow(color: feedback.opacity(0.72), radius: 5)
            }
    }
}
