// Desk Mode: a laptop-style surface — the Mac desktop above, a persistent
// hardware-style keyboard in the middle, a dedicated trackpad below.
//
// Shared SwiftUI (iOS 15 / macOS 12 floor) so the exact keyboard, toolbar,
// trackpad chrome and layout plan render in macOS-hosted tests too. No UIKit
// here; the iOS app supplies the live video and the UIKit trackpad surface.
// iOS exposes no hinge angle: Desk Mode is always an explicit choice.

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
        /// Esc, Tab, arrows, F-keys: KeyboardPhysicalKey named keys.
        case named(String)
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
        + (1...12).map { named("f\($0)", "F\($0)", 13 / 12, "F\($0)") }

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
}

// MARK: - Output

/// What one key press asks the Mac to do, through the authenticated keyboard path.
enum DeskKeyOutput: Equatable {
    case text(String)
    case backspace
    case enter
    /// KeyboardPhysicalKey name + canonical modifier names.
    case key(String, [String])

    var needsPhysicalKeys: Bool { if case .key = self { return true }; return false }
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
    /// one-shot latches. nil for modifier-like keys.
    mutating func output(for key: DeskKey) -> DeskKeyOutput? {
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
    /// Typing is possible right now (focus allows it). Losing it stops any repeat.
    @Published var typingAvailable = true { didSet { if !typingAvailable { stopRepeat() } } }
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
        guard let output = next.output(for: key) else { return }
        guard emit(output) else { return }
        state = next
        feedback?()
        if key.repeats { startRepeat(key, output) }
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

    /// Foreground loss, disconnect, layout change, leaving Desk Mode.
    func reset() { stopRepeat(); state.reset() }

    func blocked(_ output: DeskKeyOutput) -> Bool { output.needsPhysicalKeys && !physicalKeysSupported }

    /// The single admission point for the phone side: typing must be available,
    /// the Mac must support the key, and the transport must accept it.
    @discardableResult
    private func emit(_ output: DeskKeyOutput) -> Bool {
        guard typingAvailable, !blocked(output), send(output) else {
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

// MARK: - Layout

/// Where the desktop, keyboard and trackpad go. Pure geometry; tested.
struct DeskLayoutPlan: Equatable {
    enum Arrangement: Equatable { case stacked, sideBySide }
    var arrangement: Arrangement
    var video: CGRect
    var toolbar: CGRect
    var keyboard: CGRect
    var trackpad: CGRect
    var functionRow: Bool
    var keyHeight: CGFloat

    static let toolbarHeight: CGFloat = 40
    static let keySpacing: CGFloat = 5
    static let minimumKeyHeight: CGFloat = 30
    static let minimumTrackpadHeight: CGFloat = 96

    /// `size` is the whole window; `insets` the safe area (top, leading, bottom, trailing).
    static func make(size: CGSize, insets: (top: CGFloat, leading: CGFloat, bottom: CGFloat, trailing: CGFloat),
                     video: CGSize) -> DeskLayoutPlan {
        let aspect = video.width > 0 && video.height > 0 && video.width.isFinite && video.height.isFinite
            ? video.width / video.height : 16.0 / 10.0
        let area = CGRect(x: insets.leading, y: insets.top,
                          width: max(0, size.width - insets.leading - insets.trailing),
                          height: max(0, size.height - insets.top - insets.bottom))
        let pad: CGFloat = 6
        let width = max(0, area.width - pad * 2)
        func keyboardHeight(rows: Int, key: CGFloat, functionRow: Bool) -> CGFloat {
            let main = CGFloat(rows) * key + CGFloat(rows - 1) * keySpacing
            return functionRow ? main + key * 0.72 + keySpacing : main
        }
        // Phone landscape (compact height): desktop and trackpad side by side
        // above a full-width keyboard; the desktop keeps its aspect.
        if size.width > size.height && area.height < 520 {
            let key = min(40, max(minimumKeyHeight, (area.height * 0.46 - 4 * keySpacing) / 5))
            let kb = keyboardHeight(rows: 5, key: key, functionRow: false)
            let topHeight = max(0, area.height - kb - toolbarHeight - pad * 2)
            let videoWidth = min(topHeight * aspect, area.width * 0.62)
            let videoRect = CGRect(x: area.minX, y: area.minY, width: videoWidth, height: topHeight)
            let pad2 = CGRect(x: videoRect.maxX + pad, y: area.minY + pad,
                              width: max(0, area.maxX - videoRect.maxX - pad * 2), height: max(0, topHeight - pad))
            let toolbar = CGRect(x: area.minX + pad, y: videoRect.maxY, width: width, height: toolbarHeight)
            let keyboard = CGRect(x: area.minX + pad, y: toolbar.maxY, width: width, height: kb)
            return DeskLayoutPlan(arrangement: .sideBySide, video: videoRect, toolbar: toolbar, keyboard: keyboard,
                                  trackpad: pad2, functionRow: false, keyHeight: key)
        }
        // Stacked (portrait phone, iPad, foldables): like a laptop.
        let functionRow = width >= 600
        let unit = (width - (DeskKeyboardLayout.rowUnits - 1) * keySpacing) / DeskKeyboardLayout.rowUnits
        var key = min(54, max(38, unit * 1.05))
        var kb = keyboardHeight(rows: 5, key: key, functionRow: functionRow)
        // Never let the keyboard eat the desktop on a short window.
        let maxKeyboard = area.height * 0.42
        if kb > maxKeyboard {
            key = max(minimumKeyHeight, key * maxKeyboard / kb)
            kb = keyboardHeight(rows: 5, key: key, functionRow: functionRow)
        }
        let remaining = max(0, area.height - kb - toolbarHeight - pad * 2)
        let fitted = area.width / aspect
        let trackpadHeight = max(minimumTrackpadHeight, min(remaining * 0.45, max(remaining - fitted, minimumTrackpadHeight)))
        let videoHeight = max(0, remaining - trackpadHeight)
        let videoRect = CGRect(x: area.minX, y: area.minY, width: area.width, height: videoHeight)
        let toolbar = CGRect(x: area.minX + pad, y: videoRect.maxY, width: width, height: toolbarHeight)
        let keyboard = CGRect(x: area.minX + pad, y: toolbar.maxY, width: width, height: kb)
        // Laptop proportions: a centred pad on wide windows, full width on phones.
        let padWidth = width >= 600 ? max(320, width * 0.5) : width
        let trackpad = CGRect(x: area.midX - padWidth / 2, y: keyboard.maxY + pad * 2,
                              width: padWidth, height: max(0, area.maxY - keyboard.maxY - pad * 3))
        return DeskLayoutPlan(arrangement: .stacked, video: videoRect, toolbar: toolbar, keyboard: keyboard,
                              trackpad: trackpad, functionRow: functionRow, keyHeight: key)
    }
}

// MARK: - Views

/// The hardware-style keyboard. Keys emit on touch-down like a physical
/// keyboard; several keys can be pressed at once (hold ⌘, tap C).
struct DeskKeyboardView: View {
    @ObservedObject var controller: DeskKeyboardController
    let functionRow: Bool
    let keyHeight: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let spacing = DeskLayoutPlan.keySpacing
            let unit = (geometry.size.width - (DeskKeyboardLayout.rowUnits - 1) * spacing) / DeskKeyboardLayout.rowUnits
            VStack(spacing: spacing) {
                if functionRow {
                    row(DeskKeyboardLayout.functionRow, unit: unit, height: keyHeight * 0.72, spacing: spacing)
                }
                ForEach(0..<DeskKeyboardLayout.mainRows.count, id: \.self) { index in
                    row(DeskKeyboardLayout.mainRows[index], unit: unit, height: keyHeight, spacing: spacing)
                }
                HStack(spacing: spacing) {
                    ForEach(DeskKeyboardLayout.bottomRow) { key in cap(key, unit: unit, height: keyHeight, spacing: spacing) }
                    arrowCluster(unit: unit, spacing: spacing)
                }
            }
        }
        .frame(height: DeskKeyboardView.height(functionRow: functionRow, keyHeight: keyHeight))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mac keyboard")
    }

    static func height(functionRow: Bool, keyHeight: CGFloat) -> CGFloat {
        let s = DeskLayoutPlan.keySpacing
        return 5 * keyHeight + 4 * s + (functionRow ? keyHeight * 0.72 + s : 0)
    }

    private func row(_ keys: [DeskKey], unit: CGFloat, height: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(keys) { key in cap(key, unit: unit, height: height, spacing: spacing) }
        }
    }

    private func cap(_ key: DeskKey, unit: CGFloat, height: CGFloat, spacing: CGFloat) -> some View {
        DeskKeyCap(key: key, controller: controller,
                   width: max(0, key.units * unit + (key.units - 1) * spacing), height: height)
    }

    /// Inverted T: full-height left/right, half-height up/down stacked.
    private func arrowCluster(unit: CGFloat, spacing: CGFloat) -> some View {
        let a = DeskKeyboardLayout.arrows
        let half = (keyHeight - 2) / 2
        return HStack(spacing: spacing) {
            DeskKeyCap(key: a.left, controller: controller, width: unit, height: half).frame(height: keyHeight, alignment: .bottom)
            VStack(spacing: 2) {
                DeskKeyCap(key: a.up, controller: controller, width: unit, height: half)
                DeskKeyCap(key: a.down, controller: controller, width: unit, height: half)
            }
            DeskKeyCap(key: a.right, controller: controller, width: unit, height: half).frame(height: keyHeight, alignment: .bottom)
        }
    }
}

struct DeskKeyCap: View {
    let key: DeskKey
    @ObservedObject var controller: DeskKeyboardController
    let width: CGFloat
    let height: CGFloat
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
    /// Physical keys a Mac without `keyboardKeys` cannot receive.
    private var unavailable: Bool {
        guard !controller.physicalKeysSupported else { return false }
        switch key.role {
        case .named, .modifier, .fn: return true
        default: return false
        }
    }

    var body: some View {
        let fill = engaged ? Color.accentColor.opacity(0.85)
            : down ? Color.primary.opacity(scheme == .dark ? 0.32 : 0.22)
            : Color.primary.opacity(scheme == .dark ? 0.14 : 0.08)
        ZStack(alignment: alignment) {
            RoundedRectangle(cornerRadius: min(7, height * 0.18), style: .continuous).fill(fill)
            content.foregroundColor(engaged ? .white : .primary)
                .padding(.horizontal, key.units > 1.2 ? 7 : 2).padding(.vertical, 4)
        }
        .frame(width: width, height: height)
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
        .accessibilityLabel(key.accessibility)
        .accessibilityAddTraits(engaged ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { controller.tap(key) }
    }

    private var alignment: Alignment {
        switch key.role {
        case .delete: return width < 46 ? .center : .bottomTrailing
        case .returnKey: return .bottomTrailing
        case .capsLock: return width < 60 ? .center : .bottomLeading
        case .named("tab"): return .bottomLeading
        case .modifier: return width < 52 ? .center : key.id.hasSuffix("R") ? .bottomTrailing : .bottomLeading
        case .fn: return .bottomLeading
        default: return .center
        }
    }

    @ViewBuilder private var content: some View {
        let small = Font.system(size: max(9, min(13, height * 0.27)), weight: .regular)
        switch key.role {
        case .character(let base, let shifted):
            if base.first?.isLetter == true {
                Text(key.label).font(.system(size: max(12, min(22, height * 0.44)), weight: .regular))
            } else {
                VStack(spacing: 0) {
                    Text(shifted).font(small).opacity(0.7)
                    Text(base).font(.system(size: max(11, min(18, height * 0.36)), weight: .regular))
                }
            }
        case .named(let n) where key.symbol != nil:
            Image(systemName: key.symbol!).font(.system(size: max(7, min(12, height * 0.45))))
                .accessibilityHidden(true).id(n)
        case .fn:
            VStack(alignment: .leading, spacing: 0) {
                Image(systemName: "globe").font(small)
                Text("fn").font(small)
            }
        case .modifier(let m) where width < 52:
            // Narrow phone keys: the Mac keycap glyph alone, never "opti…".
            Text(Self.glyph[m] ?? "").font(.system(size: max(13, min(18, height * 0.4))))
        case .modifier(let m):
            VStack(alignment: key.id.hasSuffix("R") ? .trailing : .leading, spacing: 0) {
                if height >= 36 { Text(Self.glyph[m] ?? "").font(small).opacity(0.75) }
                Text(key.label).font(small).lineLimit(1).minimumScaleFactor(0.6)
            }
        case .delete where width < 46:
            Text("⌫").font(.system(size: max(13, min(18, height * 0.4))))
        case .capsLock where width < 60:
            Text("⇪").font(.system(size: max(13, min(18, height * 0.4))))
        case .space:
            EmptyView()
        default:
            Text(key.label).font(small).lineLimit(1).minimumScaleFactor(0.6)
        }
    }
    private static let glyph: [DeskModifier: String] = [.shift: "⇧", .control: "⌃", .option: "⌥", .command: "⌘"]
}

/// One slim row above the keys: focus status plus the few Desk actions.
struct DeskToolbar: View {
    let status: String?
    let nativeKeyboardEnabled: Bool
    let privacyAvailable: Bool
    let privacyOn: Bool
    let openNativeKeyboard: () -> Void
    let togglePrivacy: () -> Void
    let exit: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(status ?? "")
                .font(.caption).foregroundColor(.secondary).lineLimit(2).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(status == nil)
            Button(action: openNativeKeyboard) {
                Image(systemName: "globe").frame(width: 44, height: 40).contentShape(Rectangle())
            }
            .disabled(!nativeKeyboardEnabled)
            .accessibilityLabel("Other languages and emoji")
            .accessibilityHint("Opens the system keyboard for dictation, emoji and other input sources")
            if privacyAvailable {
                Button(action: togglePrivacy) {
                    Image(systemName: privacyOn ? "eye.slash.fill" : "eye.slash")
                        .foregroundColor(privacyOn ? .orange : .accentColor)
                        .frame(width: 44, height: 40).contentShape(Rectangle())
                }
                .accessibilityLabel(privacyOn ? "Privacy Screen on" : "Privacy Screen")
                .accessibilityHint("Black out the Mac’s screens while you keep seeing them here")
            }
            Button(action: exit) {
                Image(systemName: "rectangle.portrait.and.arrow.forward").frame(width: 44, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("Exit Desk Mode")
        }
        .font(.body.weight(.semibold))
        .buttonStyle(.plain)
        .foregroundColor(.accentColor)
    }
}

/// The trackpad's look: a quiet, laptop-like glass rectangle with no text.
struct DeskTrackpadChrome: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color.primary.opacity(scheme == .dark ? 0.07 : 0.05))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(scheme == .dark ? 0.16 : 0.12), lineWidth: 1))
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
