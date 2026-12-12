// The Control Deck's hardware-style Mac keyboard: key table, modifier/fn
// state, output and the key views. The deck's layout and toolbar live in
// ControlDeck.swift.
//
// Shared SwiftUI (iOS 15 / macOS 12 floor) so the exact keyboard renders in
// macOS-hosted tests too. No UIKit here.

import Foundation
import CoreGraphics
import SwiftUI

// MARK: - Keys

enum DeskModifier: String, CaseIterable {
    case shift, control, option, command
}

struct DeskKey: Identifiable, Equatable {
    enum Role: Equatable {
        /// Letters, digits, punctuation: `base`/`shifted` text, `name` is the
        /// KeyboardPhysicalKey character name used for shortcuts.
        case character(base: String, shifted: String)
        /// Esc, Tab, arrows: KeyboardPhysicalKey named keys.
        case named(String)
        /// Function row key 1...12: a Mac media key, or F1...F12 with fn.
        case function(Int)
        case delete, returnKey, space, capsLock, fn
        case modifier(DeskModifier)
    }
    let id: String
    let role: Role
    /// Width in key units (a letter key is 1).
    let units: CGFloat
    let label: String
    let symbol: String?
    let accessibility: String

    var repeats: Bool {
        switch role {
        case .delete: return true
        case .named(let n): return ["left","right","up","down"].contains(n)
        default: return false
        }
    }
    var isModifierLike: Bool {
        switch role { case .modifier, .capsLock, .fn: return true; default: return false }
    }
}

enum DeskKeyboardLayout {
    private static func ch(_ base: String, _ shifted: String, _ spoken: String? = nil) -> DeskKey {
        DeskKey(id: "c" + base, role: .character(base: base, shifted: shifted), units: 1,
                label: base.uppercased(), symbol: nil, accessibility: spoken ?? base.uppercased())
    }
    private static func named(_ name: String, _ label: String, _ units: CGFloat, symbol: String? = nil, _ spoken: String) -> DeskKey {
        DeskKey(id: "n" + name, role: .named(name), units: units, label: label, symbol: symbol, accessibility: spoken)
    }
    private static func mod(_ m: DeskModifier, _ side: String, _ units: CGFloat, _ label: String, _ symbol: String) -> DeskKey {
        DeskKey(id: "m\(m.rawValue)\(side)", role: .modifier(m), units: units, label: label, symbol: symbol,
                accessibility: m.rawValue.capitalized)
    }

    static let functionRow: [DeskKey] = [named("escape", "esc", 1.5, "Escape")]
        + (1...12).map { DeskKey(id: "fk\($0)", role: .function($0), units: 13 / 12, label: "F\($0)",
                                 symbol: DeskFunctionKey.media[$0]?.symbol, accessibility: "F\($0)") }

    static let mainRows: [[DeskKey]] = [
        [ch("`", "~", "Grave accent"), ch("1", "!"), ch("2", "@"), ch("3", "#"), ch("4", "$"), ch("5", "%"),
         ch("6", "^"), ch("7", "&"), ch("8", "*"), ch("9", "("), ch("0", ")"), ch("-", "_", "Minus"), ch("=", "+", "Equals"),
         DeskKey(id: "delete", role: .delete, units: 1.5, label: "delete", symbol: nil, accessibility: "Delete")],
        [DeskKey(id: "ntab", role: .named("tab"), units: 1.5, label: "tab", symbol: nil, accessibility: "Tab")]
            + "qwertyuiop".map { ch(String($0), String($0).uppercased()) }
            + [ch("[", "{", "Left bracket"), ch("]", "}", "Right bracket"), ch("\\", "|", "Backslash")],
        [DeskKey(id: "caps", role: .capsLock, units: 1.75, label: "caps lock", symbol: nil, accessibility: "Caps Lock")]
            + "asdfghjkl".map { ch(String($0), String($0).uppercased()) }
            + [ch(";", ":", "Semicolon"), ch("'", "\"", "Apostrophe"),
               DeskKey(id: "return", role: .returnKey, units: 1.75, label: "return", symbol: nil, accessibility: "Return")],
        [mod(.shift, "L", 2.25, "shift", "shift")]
            + "zxcvbnm".map { ch(String($0), String($0).uppercased()) }
            + [ch(",", "<", "Comma"), ch(".", ">", "Period"), ch("/", "?", "Slash"), mod(.shift, "R", 2.25, "shift", "shift")],
    ]
    /// Bottom row: modifiers, space, then the inverted-T arrows (3 units).
    static let bottomRow: [DeskKey] = [
        DeskKey(id: "fn", role: .fn, units: 1, label: "fn", symbol: "globe", accessibility: "Function"),
        mod(.control, "L", 1, "control", "control"), mod(.option, "L", 1, "option", "option"),
        mod(.command, "L", 1.25, "command", "command"),
        DeskKey(id: "space", role: .space, units: 5, label: "", symbol: nil, accessibility: "Space"),
        mod(.command, "R", 1.25, "command", "command"), mod(.option, "R", 1, "option", "option"),
    ]
    static let arrows: (left: DeskKey, up: DeskKey, down: DeskKey, right: DeskKey) = (
        named("left", "", 1, symbol: "arrowtriangle.left.fill", "Left arrow"),
        named("up", "", 1, symbol: "arrowtriangle.up.fill", "Up arrow"),
        named("down", "", 1, symbol: "arrowtriangle.down.fill", "Down arrow"),
        named("right", "", 1, symbol: "arrowtriangle.right.fill", "Right arrow"))
    static let rowUnits: CGFloat = 14.5
    static let keySpacing: CGFloat = 5
}

/// The function row of a Mac laptop. Without fn, keys 1...12 are media,
/// brightness and system keys; with fn, or on a Mac that cannot post media
/// keys, they are F1...F12.
enum DeskFunctionKey {
    enum Media: Equatable {
        case system(MacSystemKey), missionControl, spotlight, dictation, focus

        var symbol: String {
            switch self {
            case .system(.brightnessDown): return "sun.min"
            case .system(.brightnessUp): return "sun.max"
            case .system(.previous): return "backward.fill"
            case .system(.playPause): return "playpause.fill"
            case .system(.next): return "forward.fill"
            case .system(.mute): return "speaker.slash.fill"
            case .system(.volumeDown): return "speaker.wave.1.fill"
            case .system(.volumeUp): return "speaker.wave.3.fill"
            case .missionControl: return "rectangle.3.group"
            case .spotlight: return "magnifyingglass"
            case .dictation: return "mic"
            case .focus: return "moon"
            }
        }

        var spoken: String {
            switch self {
            case .system(.brightnessDown): return "Brightness down"
            case .system(.brightnessUp): return "Brightness up"
            case .system(.previous): return "Previous track"
            case .system(.playPause): return "Play or pause"
            case .system(.next): return "Next track"
            case .system(.mute): return "Mute"
            case .system(.volumeDown): return "Volume down"
            case .system(.volumeUp): return "Volume up"
            case .missionControl: return "Mission Control"
            case .spotlight: return "Spotlight"
            case .dictation: return "Dictation"
            case .focus: return "Focus"
            }
        }
    }

    static let media: [Int: Media] = [
        1: .system(.brightnessDown), 2: .system(.brightnessUp), 3: .missionControl, 4: .spotlight,
        5: .dictation, 6: .focus, 7: .system(.previous), 8: .system(.playPause), 9: .system(.next),
        10: .system(.mute), 11: .system(.volumeDown), 12: .system(.volumeUp)]

    /// The row shows F-labels and sends F-keys.
    static func showsFunctionKeys(fn: Bool, systemKeys: Bool) -> Bool { fn || !systemKeys }

    static func output(_ number: Int, fn: Bool, systemKeys: Bool, modifiers: [String]) -> DeskKeyOutput {
        guard !showsFunctionKeys(fn: fn, systemKeys: systemKeys), let media = media[number] else {
            return .key("f\(number)", modifiers)
        }
        switch media {
        case .system(let key): return .system(key)
        case .missionControl: return .missionControl
        case .spotlight: return .key("space", ["command"])
        case .dictation: return .dictation
        case .focus: return .key("f6", [])
        }
    }

    static func label(_ number: Int, fn: Bool, systemKeys: Bool) -> String {
        showsFunctionKeys(fn: fn, systemKeys: systemKeys) ? "F\(number)" : media[number]?.spoken ?? "F\(number)"
    }
}

// MARK: - Output

/// What one key press asks for. Typing outputs travel the authenticated
/// keyboard path; the rest are Mac system requests or local actions.
enum DeskKeyOutput: Equatable {
    case text(String)
    case backspace
    case enter
    /// KeyboardPhysicalKey name + canonical modifier names.
    case key(String, [String])
    /// A Mac media or brightness key (`systemKey`).
    case system(MacSystemKey)
    case missionControl
    /// Start or stop dictation on the phone.
    case dictation

    var needsPhysicalKeys: Bool { if case .key = self { return true }; return false }
    var needsSystemKeys: Bool { if case .system = self { return true }; return false }
    /// Needs a Mac field that accepts typing. Dictation types its result.
    var needsTyping: Bool {
        switch self {
        case .text, .backspace, .enter, .key, .dictation: return true
        case .system, .missionControl: return false
        }
    }
    var repeats: Bool { if case .system(let key) = self { return key.repeats }; return false }
}

/// Modifier/caps/fn state for the Desk keyboard. A modifier held while another
/// key is pressed applies to that key and clears on release; a modifier tapped
/// alone latches for exactly the next key (tap again to cancel). Nothing here
/// is ever "held" on the Mac: every key travels as one complete down/up pair.
struct DeskKeyboardState: Equatable {
    private(set) var held: Set<DeskModifier> = []
    private(set) var latched: Set<DeskModifier> = []
    private(set) var capsLock = false
    private(set) var fnHeld = false
    private(set) var fnLatched = false
    private var usedWhileHeld: Set<DeskModifier> = []
    private var fnUsed = false

    var active: Set<DeskModifier> { held.union(latched) }
    var fnActive: Bool { fnHeld || fnLatched }
    func isOn(_ m: DeskModifier) -> Bool { active.contains(m) }

    mutating func pressModifier(_ m: DeskModifier) { held.insert(m); usedWhileHeld.remove(m) }
    mutating func releaseModifier(_ m: DeskModifier) {
        guard held.remove(m) != nil else { return }
        if !usedWhileHeld.contains(m) { if latched.contains(m) { latched.remove(m) } else { latched.insert(m) } }
        usedWhileHeld.remove(m)
    }
    /// A cancelled touch (system gesture, interruption) is not a tap: drop the
    /// hold without latching; an earlier latch stays as it was.
    mutating func cancelModifier(_ m: DeskModifier) { held.remove(m); usedWhileHeld.remove(m) }
    mutating func cancelFn() { fnHeld = false; fnUsed = false }
    mutating func pressFn() { fnHeld = true; fnUsed = false }
    mutating func releaseFn() {
        guard fnHeld else { return }
        fnHeld = false
        if !fnUsed { fnLatched.toggle() }
    }
    mutating func toggleCaps() { capsLock.toggle() }

    /// The output for a non-modifier key with the current state, consuming
    /// one-shot latches. nil for modifier-like keys. `systemKeys`: the Mac
    /// posts media keys, so the function row sends them without fn.
    mutating func output(for key: DeskKey, systemKeys: Bool = false) -> DeskKeyOutput? {
        let mods = active, fn = fnActive
        let names = { (extra: Set<DeskModifier>) -> [String] in
            DeskModifier.allCases.filter { mods.union(extra).contains($0) }.map(\.rawValue)
        }
        let shortcut = mods.contains(.command) || mods.contains(.control) || mods.contains(.option)
        let result: DeskKeyOutput?
        switch key.role {
        case .modifier, .capsLock, .fn:
            return nil
        case .character(let base, let shifted):
            if fn, let f = Self.fnNumberRow[base] {
                result = .key(f, names([]))
            } else if shortcut {
                result = .key(base, names([]))
            } else {
                let letter = base.count == 1 && base.first!.isLetter
                let upper = mods.contains(.shift) != (letter && capsLock)
                result = .text(upper ? shifted : base)
            }
        case .named(let name):
            result = .key(fn ? (Self.fnNavigation[name] ?? name) : name, names([]))
        case .function(let number):
            result = DeskFunctionKey.output(number, fn: fn, systemKeys: systemKeys, modifiers: names([]))
        case .delete:
            if fn { result = .key("forwardDelete", names([])) }
            else { result = mods.isEmpty ? .backspace : .key("delete", names([])) }
        case .returnKey:
            result = mods.isEmpty ? .enter : .key("return", names([]))
        case .space:
            result = shortcut ? .key("space", names([])) : .text(" ")
        }
        usedWhileHeld.formUnion(held); latched.removeAll()
        if fnHeld { fnUsed = true }
        fnLatched = false
        return result
    }

    mutating func reset() { self = Self() }

    /// Mac laptop fn layer: number row -> F1...F12, arrows -> Home/End/Page.
    static let fnNumberRow: [String: String] = ["1": "f1", "2": "f2", "3": "f3", "4": "f4", "5": "f5", "6": "f6",
                                               "7": "f7", "8": "f8", "9": "f9", "0": "f10", "-": "f11", "=": "f12"]
    static let fnNavigation: [String: String] = ["left": "home", "right": "end", "up": "pageUp", "down": "pageDown"]
}

/// Drives the shared keyboard view. `send` returns false when the key could not
/// be delivered (no editable focus, unsupported on this Mac, etc.).
final class DeskKeyboardController: ObservableObject {
    @Published private(set) var state = DeskKeyboardState()
    /// The Mac admits physical keys (Esc/Tab/arrows/F-keys/shortcuts).
    @Published var physicalKeysSupported = true { didSet { if !physicalKeysSupported { stopRepeat() } } }
    /// The Mac posts media and brightness keys (`welcome.systemKeys`).
    @Published var systemKeysSupported = false { didSet { if !systemKeysSupported { stopRepeat() } } }
    /// Typing is possible right now (focus allows it). Losing it stops any repeat.
    @Published var typingAvailable = true { didSet { if !typingAvailable, repeatOutput?.needsTyping != false { stopRepeat() } } }
    var send: (DeskKeyOutput) -> Bool = { _ in false }
    /// Only for a key the transport accepted, or a local modifier/caps/fn change.
    var feedback: (() -> Void)?
    var onRejected: ((DeskKeyOutput) -> Void)?
    private var repeatTimer: Timer?
    private var repeatKey: String?
    static let repeatDelay = 0.45
    static let repeatInterval = 0.08

    func press(_ key: DeskKey) {
        switch key.role {
        case .modifier(let m): state.pressModifier(m); feedback?(); return
        case .fn: state.pressFn(); feedback?(); return
        case .capsLock: state.toggleCaps(); feedback?(); return
        default: break
        }
        // Work on a copy: a rejected key must not consume one-shot modifiers.
        var next = state
        guard let output = next.output(for: key, systemKeys: systemKeysSupported) else { return }
        guard emit(output) else { return }
        state = next
        feedback?()
        if key.repeats || output.repeats { startRepeat(key, output) }
    }
    var isRepeating: Bool { repeatTimer != nil }

    func release(_ key: DeskKey) {
        switch key.role {
        case .modifier(let m): state.releaseModifier(m)
        case .fn: state.releaseFn()
        default: if repeatKey == key.id { stopRepeat() }
        }
    }

    /// The touch was cancelled rather than lifted: never latch, never repeat.
    func cancel(_ key: DeskKey) {
        switch key.role {
        case .modifier(let m): state.cancelModifier(m)
        case .fn: state.cancelFn()
        default: if repeatKey == key.id { stopRepeat() }
        }
    }

    /// The Mac's keyboard focus moved to another field or app: nothing typed
    /// for the old field (a held Delete, a latched ⌘) may continue into it.
    func focusChanged(to token: String?) {
        guard token != focusToken else { return }
        focusToken = token
        reset()
    }
    private var focusToken: String?

    /// VoiceOver / accessibility activation: a complete tap.
    func tap(_ key: DeskKey) { press(key); release(key) }

    /// A one-off output from outside the keys (the deck's toolbar), through
    /// the same admission. Leaves modifiers and latches alone.
    @discardableResult
    func deliver(_ output: DeskKeyOutput) -> Bool {
        guard emit(output) else { return false }
        feedback?()
        return true
    }

    /// Foreground loss, disconnect, layout change, leaving the deck.
    func reset() { stopRepeat(); state.reset() }

    func blocked(_ output: DeskKeyOutput) -> Bool {
        (output.needsPhysicalKeys && !physicalKeysSupported) || (output.needsSystemKeys && !systemKeysSupported)
    }

    /// The single admission point for the phone side: typing must be available
    /// for typing outputs, the Mac must support the key, and the transport
    /// must accept it.
    @discardableResult
    private func emit(_ output: DeskKeyOutput) -> Bool {
        guard typingAvailable || !output.needsTyping, !blocked(output), send(output) else {
            stopRepeat(); onRejected?(output); return false
        }
        return true
    }
    /// Repeat step (also called by tests instead of waiting on the timer).
    func repeatTick() {
        guard let output = repeatOutput else { stopRepeat(); return }
        emit(output)
    }
    private var repeatOutput: DeskKeyOutput?
    private func startRepeat(_ key: DeskKey, _ output: DeskKeyOutput) {
        stopRepeat(); repeatKey = key.id; repeatOutput = output
        let start = Date().addingTimeInterval(Self.repeatDelay)
        let timer = Timer(fire: start, interval: Self.repeatInterval, repeats: true) { [weak self] _ in self?.repeatTick() }
        RunLoop.main.add(timer, forMode: .common)
        repeatTimer = timer
    }
    private func stopRepeat() { repeatTimer?.invalidate(); repeatTimer = nil; repeatKey = nil; repeatOutput = nil }
    deinit { repeatTimer?.invalidate() }
}

// MARK: - Views

/// The hardware-style keyboard with its function row. Keys emit on
/// touch-down like a physical keyboard; several keys can be pressed at once
/// (hold ⌘, tap C).
struct DeskKeyboardView: View {
    @ObservedObject var controller: DeskKeyboardController
    let keyHeight: CGFloat
    let functionKeyHeight: CGFloat
    let appearance: ControlDeckAppearance

    var body: some View {
        GeometryReader { geometry in
            let spacing = DeskKeyboardLayout.keySpacing
            let unit = (geometry.size.width - (DeskKeyboardLayout.rowUnits - 1) * spacing) / DeskKeyboardLayout.rowUnits
            VStack(spacing: spacing) {
                row(DeskKeyboardLayout.functionRow, unit: unit, height: functionKeyHeight, spacing: spacing)
                ForEach(0..<DeskKeyboardLayout.mainRows.count, id: \.self) { index in
                    row(DeskKeyboardLayout.mainRows[index], unit: unit, height: keyHeight, spacing: spacing)
                }
                HStack(spacing: spacing) {
                    ForEach(DeskKeyboardLayout.bottomRow) { key in cap(key, unit: unit, height: keyHeight, spacing: spacing) }
                    arrowCluster(unit: unit, spacing: spacing)
                }
            }
        }
        .frame(height: DeskKeyboardView.height(keyHeight: keyHeight, functionKeyHeight: functionKeyHeight))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mac keyboard")
    }

    static func height(keyHeight: CGFloat, functionKeyHeight: CGFloat) -> CGFloat {
        5 * keyHeight + functionKeyHeight + 5 * DeskKeyboardLayout.keySpacing
    }

    private func row(_ keys: [DeskKey], unit: CGFloat, height: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(keys) { key in cap(key, unit: unit, height: height, spacing: spacing) }
        }
    }

    private func cap(_ key: DeskKey, unit: CGFloat, height: CGFloat, spacing: CGFloat) -> some View {
        DeskKeyCap(key: key, controller: controller,
                   width: max(0, key.units * unit + (key.units - 1) * spacing), height: height,
                   appearance: appearance)
    }

    /// Inverted T: half-height left/right at the bottom, up/down stacked.
    private func arrowCluster(unit: CGFloat, spacing: CGFloat) -> some View {
        let a = DeskKeyboardLayout.arrows
        let half = max(0, (keyHeight - 2) / 2)
        return HStack(spacing: spacing) {
            cap(a.left, unit: unit, height: half, spacing: spacing).frame(height: keyHeight, alignment: .bottom)
            VStack(spacing: 2) {
                cap(a.up, unit: unit, height: half, spacing: spacing)
                cap(a.down, unit: unit, height: half, spacing: spacing)
            }
            cap(a.right, unit: unit, height: half, spacing: spacing).frame(height: keyHeight, alignment: .bottom)
        }
    }
}

struct DeskKeyCap: View {
    let key: DeskKey
    @ObservedObject var controller: DeskKeyboardController
    let width: CGFloat
    let height: CGFloat
    let appearance: ControlDeckAppearance
    @GestureState private var touching = false
    @State private var down = false
    @Environment(\.colorScheme) private var scheme

    private var engaged: Bool {
        switch key.role {
        case .modifier(let m): return controller.state.isOn(m)
        case .capsLock: return controller.state.capsLock
        case .fn: return controller.state.fnActive
        default: return false
        }
    }
    /// Keys a Mac without `keyboardKeys` (or, for media keys, `systemKeys`) cannot receive.
    private var unavailable: Bool {
        guard !controller.physicalKeysSupported else { return false }
        switch key.role {
        case .named, .modifier, .fn, .function: return true
        default: return false
        }
    }
    private var functionKeys: Bool {
        DeskFunctionKey.showsFunctionKeys(fn: controller.state.fnActive, systemKeys: controller.systemKeysSupported)
    }

    private var fill: Color {
        if engaged { return Color.accentColor.opacity(0.85) }
        if appearance == .classicMac { return Color(white: down ? 0.34 : 0.19) }
        return down ? Color.primary.opacity(scheme == .dark ? 0.42 : 0.22)
            : Color.primary.opacity(scheme == .dark ? 0.25 : 0.08)
    }

    var body: some View {
        content.foregroundColor(engaged ? .white : .primary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 2).padding(.vertical, min(2, height * 0.10))
            .frame(width: width, height: height)
            .clipped()
            .background {
                RoundedRectangle(cornerRadius: min(7, height * 0.2), style: .continuous).fill(fill)
                    .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.12), radius: 0, x: 0, y: 1)
            }
            .opacity(unavailable ? 0.35 : 1)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($touching) { _, state, _ in state = true }
                .onChanged { _ in if !down { down = true; controller.press(key) } }
                .onEnded { _ in if down { down = false; controller.release(key) } })
            // A cancelled touch (system gesture, interruption) never leaves a key down.
            // onEnded (a lift) already cleared `down`; only a cancellation gets here.
            .onChange(of: touching) { now in if !now && down { down = false; controller.cancel(key) } }
            .accessibilityElement()
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(engaged ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { controller.tap(key) }
    }

    private var accessibilityLabel: String {
        if case .function(let number) = key.role {
            return DeskFunctionKey.label(number, fn: controller.state.fnActive, systemKeys: controller.systemKeysSupported)
        }
        return key.accessibility
    }

    @ViewBuilder private var content: some View {
        let word = Font.system(size: max(9, min(14, height * 0.3)), weight: .regular)
        let glyph = Font.system(size: Self.glyphSize(width: width, height: height), weight: .regular)
        switch key.role {
        case .character(let base, let shifted):
            let shift = controller.state.isOn(.shift)
            if base.first?.isLetter == true {
                Text(shift != controller.state.capsLock ? shifted : base).font(glyph)
            } else {
                Text(shift ? shifted : base).font(glyph)
            }
        case .named(let n) where key.symbol != nil:
            Image(systemName: key.symbol!).font(.system(size: Self.arrowSize(width: width, height: height)))
                .accessibilityHidden(true).id(n)
        case .function(let number):
            if functionKeys || key.symbol == nil {
                Text("F\(number)").font(word).lineLimit(1).minimumScaleFactor(0.6)
            } else {
                Image(systemName: key.symbol!).font(.system(size: max(9, min(15, height * 0.48)), weight: .medium))
                    .accessibilityHidden(true)
            }
        case .fn:
            Image(systemName: "globe").font(glyph).accessibilityHidden(true)
        case .modifier(let m):
            Text(Self.glyph[m] ?? "").font(glyph)
        case .delete where width < 46:
            Text("⌫").font(glyph)
        case .capsLock where width < 60:
            Text("⇪").font(glyph)
        case .space:
            Color.clear
        default:
            Text(key.label).font(word).lineLimit(1).minimumScaleFactor(0.6)
        }
    }
    private static let glyph: [DeskModifier: String] = [.shift: "⇧", .control: "⌃", .option: "⌥", .command: "⌘"]

    /// Letters, digits and modifier glyphs: grow with the key, never wider than a one-unit cap.
    static func glyphSize(width: CGFloat, height: CGFloat) -> CGFloat { max(10, min(21, height * 0.42, width - 4)) }

    /// The arrow triangles in their half-height caps.
    static func arrowSize(width: CGFloat, height: CGFloat) -> CGFloat {
        min(height * 0.8, max(8, min(13, height * 0.55, (width - 4) * 0.6)))
    }
}

/// User-facing Desk keyboard status for the current Mac focus. nil = ready.
enum DeskKeyboardStatus {
    static func text(macSupportsKeyboard: Bool, physicalKeys: Bool, focus: KeyboardFocusReport?) -> String? {
        guard macSupportsKeyboard else { return "Typing isn’t available from this Mac. Update SideExtend on the Mac." }
        guard let focus else { return "Click a text field on your Mac to type." }
        switch focus.kind {
        case .secure, .permissionRequired, .unavailable: return focus.guidance
        default: break
        }
        return physicalKeys ? nil : "Esc, Tab, arrows and shortcuts need the latest SideExtend on the Mac."
    }
    static func typingAvailable(macSupportsKeyboard: Bool, focus: KeyboardFocusReport?) -> Bool {
        macSupportsKeyboard && focus?.allowsTyping == true
    }
}
