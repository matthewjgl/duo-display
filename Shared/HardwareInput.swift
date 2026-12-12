// A Bluetooth or USB keyboard and mouse on the phone driving the Mac
// (PROTOCOL.md 6.14). Compiled into the Mac, iOS, Mac receiver and test
// targets: Foundation only, so both ends share one wire and one key table.

import Foundation

enum HardwareMouseButton: String, CaseIterable, Comparable {
    case left, right, middle
    static func < (a: Self, b: Self) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }
}

/// One `hwKey` or `hwMouse` message. Parsing is the Mac's boundary: anything
/// outside the closed key table, button set or value ranges is nil.
enum HardwareInputEvent: Equatable {
    /// `usage` is a HID keyboard-page (0x07) usage. `isRepeat` marks a
    /// key-repeat the phone generated while the key stays held.
    case key(usage: Int, down: Bool, isRepeat: Bool)
    case button(HardwareMouseButton, down: Bool)

    static let keyType = "hwKey"
    static let mouseType = "hwMouse"
    /// `welcome.hardwareInput`: true when this Mac accepts both messages on this session.
    static let welcomeKey = "hardwareInput"

    init?(_ obj: [String: Any]) {
        switch obj["type"] as? String {
        case Self.keyType:
            guard let usage = obj["usage"] as? Int, HIDKeyMap.known(usage), let down = obj["down"] as? Bool else { return nil }
            let isRepeat = obj["repeat"]
            guard isRepeat == nil || isRepeat is Bool else { return nil }
            self = .key(usage: usage, down: down, isRepeat: down && isRepeat as? Bool == true)
        case Self.mouseType:
            guard let raw = obj["button"] as? String, let button = HardwareMouseButton(rawValue: raw),
                  let down = obj["down"] as? Bool else { return nil }
            self = .button(button, down: down)
        default:
            return nil
        }
    }

    var message: [String: Any] {
        switch self {
        case .key(let usage, let down, let isRepeat):
            var message: [String: Any] = ["type": Self.keyType, "usage": usage, "down": down]
            if isRepeat { message["repeat"] = true }
            return message
        case .button(let button, let down):
            return ["type": Self.mouseType, "button": button.rawValue, "down": down]
        }
    }

    var isPress: Bool {
        switch self {
        case .key(_, let down, _), .button(_, let down): return down
        }
    }

    /// The welcome fragment (leading comma included).
    static func welcomeField(authorized: Bool) -> String { ",\"\(welcomeKey)\":\(authorized)" }
}

/// The closed HID keyboard table. Usages not listed here are dropped on both ends.
enum HIDKeyMap {
    static let capsLock = 0x39

    /// HID usage -> macOS virtual key code (Carbon `kVK_*`).
    static let keyCodes: [Int: UInt16] = [
        // Letters a-z
        0x04: 0, 0x05: 11, 0x06: 8, 0x07: 2, 0x08: 14, 0x09: 3, 0x0A: 5, 0x0B: 4, 0x0C: 34, 0x0D: 38,
        0x0E: 40, 0x0F: 37, 0x10: 46, 0x11: 45, 0x12: 31, 0x13: 35, 0x14: 12, 0x15: 15, 0x16: 1,
        0x17: 17, 0x18: 32, 0x19: 9, 0x1A: 13, 0x1B: 7, 0x1C: 16, 0x1D: 6,
        // Digits 1-9, 0
        0x1E: 18, 0x1F: 19, 0x20: 20, 0x21: 21, 0x22: 23, 0x23: 22, 0x24: 26, 0x25: 28, 0x26: 25, 0x27: 29,
        // Return, Escape, Delete, Tab, Space, - = [ ] \ (and ISO #) ; ' ` , . /
        0x28: 36, 0x29: 53, 0x2A: 51, 0x2B: 48, 0x2C: 49, 0x2D: 27, 0x2E: 24, 0x2F: 33, 0x30: 30,
        0x31: 42, 0x32: 42, 0x33: 41, 0x34: 39, 0x35: 50, 0x36: 43, 0x37: 47, 0x38: 44,
        0x39: 57,
        // F1-F12
        0x3A: 122, 0x3B: 120, 0x3C: 99, 0x3D: 118, 0x3E: 96, 0x3F: 97, 0x40: 98, 0x41: 100,
        0x42: 101, 0x43: 109, 0x44: 103, 0x45: 111,
        // Print Screen, Scroll Lock, Pause (F13-F15 on a Mac), Insert (Help), Home, Page Up,
        // Forward Delete, End, Page Down, Right, Left, Down, Up
        0x46: 105, 0x47: 107, 0x48: 113, 0x49: 114, 0x4A: 115, 0x4B: 116, 0x4C: 117, 0x4D: 119,
        0x4E: 121, 0x4F: 124, 0x50: 123, 0x51: 125, 0x52: 126,
        // Keypad: Clear / * - + Enter 1-9 0 .
        0x53: 71, 0x54: 75, 0x55: 67, 0x56: 78, 0x57: 69, 0x58: 76, 0x59: 83, 0x5A: 84, 0x5B: 85,
        0x5C: 86, 0x5D: 87, 0x5E: 88, 0x5F: 89, 0x60: 91, 0x61: 92, 0x62: 82, 0x63: 65,
        // ISO section key, Application (context menu), Keypad =
        0x64: 10, 0x65: 110, 0x67: 81,
        // F13-F20
        0x68: 105, 0x69: 107, 0x6A: 113, 0x6B: 106, 0x6C: 64, 0x6D: 79, 0x6E: 80, 0x6F: 90,
        // Keypad comma, JIS underscore (Ro), JIS yen, Kana, Eisu
        0x85: 95, 0x87: 94, 0x89: 93, 0x90: 104, 0x91: 102,
        // Modifiers: left Control, Shift, Option, Command, then right
        0xE0: 59, 0xE1: 56, 0xE2: 58, 0xE3: 55, 0xE4: 62, 0xE5: 60, 0xE6: 61, 0xE7: 54,
    ]

    /// CGEventFlags raw values a held modifier sets: the device-independent
    /// bit plus the left/right `NX_DEVICE*KEYMASK` bit a real keyboard sets.
    static let modifierMasks: [Int: UInt64] = [
        0xE0: 0x40000 | 0x1, 0xE1: 0x20000 | 0x2, 0xE2: 0x80000 | 0x20, 0xE3: 0x100000 | 0x8,
        0xE4: 0x40000 | 0x2000, 0xE5: 0x20000 | 0x4, 0xE6: 0x80000 | 0x40, 0xE7: 0x100000 | 0x10,
    ]
    static let alphaShiftMask: UInt64 = 0x10000

    /// Keyboard-page volume keys, posted on the Mac as system keys (6.12).
    static let systemKeys: [Int: MacSystemKey] = [0x7F: .mute, 0x80: .volumeUp, 0x81: .volumeDown]

    static func known(_ usage: Int) -> Bool { keyCodes[usage] != nil || systemKeys[usage] != nil }
    static func isModifier(_ usage: Int) -> Bool { modifierMasks[usage] != nil }
    /// Keys a Mac keyboard repeats while held: not modifiers, Caps Lock or volume keys.
    static func repeats(_ usage: Int) -> Bool { keyCodes[usage] != nil && !isModifier(usage) && usage != capsLock }

    /// Flags a real keyboard sets on this key's own events: arrows carry
    /// numeric pad and function, navigation and F-keys carry function,
    /// keypad keys carry numeric pad.
    static func keyFlags(_ usage: Int) -> UInt64 {
        switch usage {
        case 0x4F...0x52: return 0x200000 | 0x800000
        case 0x3A...0x4E, 0x68...0x6F: return 0x800000
        case 0x53...0x63, 0x67, 0x85: return 0x200000
        default: return 0
        }
    }

    // MARK: Fallback for Macs without `hardwareInput` (the phone keyboard wire)

    /// Usages with a name on the phone keyboard wire (`KeyboardPhysicalKey.named`).
    static let fallbackNames: [Int: String] = [
        0x28: "return", 0x29: "escape", 0x2A: "delete", 0x2B: "tab", 0x2C: "space", 0x58: "return",
        0x4A: "home", 0x4B: "pageUp", 0x4C: "forwardDelete", 0x4D: "end", 0x4E: "pageDown",
        0x4F: "right", 0x50: "left", 0x51: "down", 0x52: "up",
        0x3A: "f1", 0x3B: "f2", 0x3C: "f3", 0x3D: "f4", 0x3E: "f5", 0x3F: "f6",
        0x40: "f7", 0x41: "f8", 0x42: "f9", 0x43: "f10", 0x44: "f11", 0x45: "f12",
    ]

    /// US-layout characters (plain, shifted). Only the fallback types text from
    /// the phone; on the hardware wire the Mac's own layout decides.
    static let fallbackCharacters: [Int: (plain: String, shifted: String)] = {
        var table: [Int: (String, String)] = [:]
        for (offset, letter) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
            table[0x04 + offset] = (String(letter), String(letter).uppercased())
        }
        for (offset, pair) in zip("1234567890", "!@#$%^&*()").enumerated() {
            table[0x1E + offset] = (String(pair.0), String(pair.1))
        }
        let punctuation: [(Int, String, String)] = [
            (0x2D, "-", "_"), (0x2E, "=", "+"), (0x2F, "[", "{"), (0x30, "]", "}"), (0x31, "\\", "|"),
            (0x33, ";", ":"), (0x34, "'", "\""), (0x35, "`", "~"), (0x36, ",", "<"), (0x37, ".", ">"), (0x38, "/", "?"),
            (0x54, "/", "/"), (0x55, "*", "*"), (0x56, "-", "-"), (0x57, "+", "+"), (0x63, ".", "."), (0x67, "=", "="),
        ]
        for (usage, plain, shifted) in punctuation { table[usage] = (plain, shifted) }
        for (offset, digit) in "1234567890".enumerated() { table[0x59 + offset] = (String(digit), String(digit)) }
        return table
    }()
}

/// The Mac's gate for `hwKey` and `hwMouse`: authorized keyboard input only,
/// no key presses while macOS Secure Event Input is on, and a token bucket
/// on presses. Releases always pass, so a flood can never leave anything held.
struct HardwareInputAdmission {
    static let burst = 60.0
    static let perSecond = 120.0
    private var tokens = burst
    private var last: Double?

    mutating func admit(_ obj: [String: Any], authorized: Bool, secureInput: Bool, now: Double) -> HardwareInputEvent? {
        guard authorized, now.isFinite, let event = HardwareInputEvent(obj) else { return nil }
        guard event.isPress else { return event }
        if case .key = event, secureInput { return nil }
        if let last { tokens = min(Self.burst, tokens + max(0, now - last) * Self.perSecond) }
        last = now
        guard tokens >= 1 else { return nil }
        tokens -= 1
        return event
    }
}

// MARK: - Phone side

/// What the phone sends for its hardware keyboard and mouse.
enum HardwareInputSend: Equatable {
    /// `hwKey` / `hwMouse`, to a Mac that offers them.
    case event(HardwareInputEvent)
    /// Pointer motion and the wheel on every Mac; the whole mouse on the fallback.
    case trackpad(TrackpadCommand)
    /// Fallback keyboard: a named key or shortcut (`keyboardInput` action `key`).
    case deskKey(String, modifiers: [String])
    /// Fallback keyboard: printable text (`keyboardInput` action `text`).
    case deskText(String)
    /// Fallback volume keys.
    case systemKey(MacSystemKey)
}

/// The phone's held keys and buttons for one capture, and what each hardware
/// event turns into on the wire the Mac offers. Generates key repeats (the
/// Mac's synthetic events never auto-repeat) and, on the hardware wire, a
/// heartbeat for held modifiers and buttons so the Mac's watchdog keeps them.
struct HardwareInputRelay {
    enum Wire: Equatable { case hardware, fallback }

    static let repeatDelay = 0.4
    static let repeatInterval = 1.0 / 30
    static let heartbeat = 1.0
    static let doubleClick = 0.35

    let wire: Wire
    /// Held non-modifier keys -> next repeat time (`.infinity`: never repeats).
    private var keys: [Int: Double] = [:]
    private(set) var modifiers: Set<Int> = []
    private(set) var buttons: Set<HardwareMouseButton> = []
    private var heartbeatAt: Double?
    private var dragging = false
    private var lastClick: Double?

    init(wire: Wire) { self.wire = wire }

    var isHolding: Bool { !keys.isEmpty || !modifiers.isEmpty || !buttons.isEmpty }

    /// When `advance` next has something to send.
    var nextDeadline: Double? {
        let repeats = keys.values.filter(\.isFinite)
        return (repeats + [heartbeatAt].compactMap { $0 }).min()
    }

    mutating func key(_ usage: Int, down: Bool, now: Double) -> [HardwareInputSend] {
        guard HIDKeyMap.known(usage) else { return [] }
        if HIDKeyMap.isModifier(usage) {
            if down { guard modifiers.insert(usage).inserted else { return [] }; armHeartbeat(now) }
            else { guard modifiers.remove(usage) != nil else { return [] } }
            return wire == .hardware ? [.event(.key(usage: usage, down: down, isRepeat: false))] : []
        }
        if down {
            guard keys[usage] == nil else { return [] }
            keys[usage] = HIDKeyMap.repeats(usage) ? now + Self.repeatDelay : .infinity
            return wire == .hardware ? [.event(.key(usage: usage, down: true, isRepeat: false))] : fallbackKey(usage)
        }
        guard keys.removeValue(forKey: usage) != nil else { return [] }
        return wire == .hardware ? [.event(.key(usage: usage, down: false, isRepeat: false))] : []
    }

    mutating func button(_ button: HardwareMouseButton, down: Bool, now: Double) -> [HardwareInputSend] {
        if down { guard buttons.insert(button).inserted else { return [] } }
        else { guard buttons.remove(button) != nil else { return [] } }
        if wire == .hardware {
            if down { armHeartbeat(now) }
            return [.event(.button(button, down: down))]
        }
        switch (button, down) {
        case (.left, true):
            dragging = false
            return []
        case (.left, false):
            if dragging { dragging = false; lastClick = nil; return [.trackpad(.dragEnded)] }
            let double = lastClick.map { now - $0 <= Self.doubleClick } ?? false
            lastClick = double ? nil : now
            return [.trackpad(.click(double ? 2 : 1))]
        case (.right, true): return [.trackpad(.secondaryClick)]
        default: return []
        }
    }

    /// Pointer motion in Mac points, already scaled by the mouse speed.
    mutating func move(dx: Double, dy: Double) -> [HardwareInputSend] {
        guard dx != 0 || dy != 0 else { return [] }
        if wire == .fallback, buttons.contains(.left), !dragging {
            dragging = true
            lastClick = nil
            return [.trackpad(.dragBegan), .trackpad(.move(dx, dy))]
        }
        return [.trackpad(.move(dx, dy))]
    }

    func scroll(dx: Double, dy: Double) -> [HardwareInputSend] {
        dx != 0 || dy != 0 ? [.trackpad(.scroll(dx, dy))] : []
    }

    /// Key repeats that are due and, on the hardware wire, the heartbeat.
    mutating func advance(now: Double) -> [HardwareInputSend] {
        var sends: [HardwareInputSend] = []
        for usage in keys.keys.sorted() where keys[usage]! <= now {
            keys[usage] = now + Self.repeatInterval
            sends += wire == .hardware ? [.event(.key(usage: usage, down: true, isRepeat: true))] : fallbackKey(usage)
        }
        if let due = heartbeatAt, due <= now {
            if wire == .hardware, !modifiers.isEmpty || !buttons.isEmpty {
                heartbeatAt = now + Self.heartbeat
                sends += modifiers.sorted().map { .event(.key(usage: $0, down: true, isRepeat: false)) }
                sends += buttons.sorted().map { .event(.button($0, down: true)) }
            } else { heartbeatAt = nil }
        }
        return sends
    }

    /// Stop: release everything still held, keys before modifiers.
    mutating func releaseAll() -> [HardwareInputSend] {
        var sends: [HardwareInputSend] = []
        if wire == .hardware {
            sends += buttons.sorted().map { .event(.button($0, down: false)) }
            sends += keys.keys.sorted().map { .event(.key(usage: $0, down: false, isRepeat: false)) }
            sends += modifiers.sorted().map { .event(.key(usage: $0, down: false, isRepeat: false)) }
        } else if dragging {
            sends.append(.trackpad(.dragEnded))
        }
        keys.removeAll(); modifiers.removeAll(); buttons.removeAll()
        heartbeatAt = nil; dragging = false; lastClick = nil
        return sends
    }

    private mutating func armHeartbeat(_ now: Double) {
        if wire == .hardware, heartbeatAt == nil { heartbeatAt = now + Self.heartbeat }
    }

    /// The phone keyboard wire: shortcuts and named keys as `key`, printable
    /// characters as `text` (US layout). Anything else has no old-wire form.
    private func fallbackKey(_ usage: Int) -> [HardwareInputSend] {
        if let key = HIDKeyMap.systemKeys[usage] { return [.systemKey(key)] }
        let names = KeyboardPhysicalKey.modifierNames.filter { name in
            modifiers.contains { HIDKeyMap.modifierMasks[$0]! & Self.nameMasks[name]! != 0 }
        }
        let chord = names.contains { $0 != "shift" }
        if let name = HIDKeyMap.fallbackNames[usage] {
            return KeyboardPhysicalKey.valid(key: name, modifiers: names) ? [.deskKey(name, modifiers: names)] : []
        }
        guard let characters = HIDKeyMap.fallbackCharacters[usage] else { return [] }
        if chord {
            return KeyboardPhysicalKey.valid(key: characters.plain, modifiers: names) ? [.deskKey(characters.plain, modifiers: names)] : []
        }
        return [.deskText(names.contains("shift") ? characters.shifted : characters.plain)]
    }
    private static let nameMasks: [String: UInt64] = ["shift": 0x20000, "control": 0x40000, "option": 0x80000, "command": 0x100000]
}

/// Mouse speed: its own seven levels, separate from the trackpad's, with a
/// gain on the mouse's own counts.
enum HardwareMouseSpeed {
    static let defaultsKey = "duo.hardwareMouseSpeed.v1"
    static let gains: [Double] = [0.4, 0.6, 0.8, 1, 1.4, 2, 3]
    static func gain(level: Int) -> Double { gains[TrackpadSpeed.normalized(level) - 1] }
}

enum HardwareInputStatus {
    static func text(keyboard: Bool, mouse: Bool) -> String {
        switch (keyboard, mouse) {
        case (true, true): return "Keyboard and mouse connected"
        case (true, false): return "Keyboard connected"
        case (false, true): return "Mouse connected"
        case (false, false): return "Nothing connected"
        }
    }
}
