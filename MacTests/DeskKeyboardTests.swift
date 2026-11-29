import XCTest
import SwiftUI
import AVFoundation

/// Desk Mode keyboard: key semantics, modifier/fn state, repeat/cancel rules,
/// strict admission of allowlisted physical keys, injector output, capability
/// gating, layout plan, and macOS-hosted renders of the SAME shared views used
/// on iOS (ImageRenderer; not an iOS simulator or device capture).
@MainActor final class DeskKeyboardTests: XCTestCase {
    private func key(_ id: String) -> DeskKey {
        let all = DeskKeyboardLayout.functionRow + DeskKeyboardLayout.mainRows.flatMap { $0 } + DeskKeyboardLayout.bottomRow
            + [DeskKeyboardLayout.arrows.left, DeskKeyboardLayout.arrows.up, DeskKeyboardLayout.arrows.down, DeskKeyboardLayout.arrows.right]
        return all.first { $0.id == id }!
    }
    private var allKeys: [DeskKey] {
        DeskKeyboardLayout.functionRow + DeskKeyboardLayout.mainRows.flatMap { $0 } + DeskKeyboardLayout.bottomRow
            + [DeskKeyboardLayout.arrows.left, DeskKeyboardLayout.arrows.up, DeskKeyboardLayout.arrows.down, DeskKeyboardLayout.arrows.right]
    }

    // MARK: Layout table

    func testEveryRowSpansTheSameWidthAndIdsAreUnique() {
        let rows = [DeskKeyboardLayout.functionRow] + DeskKeyboardLayout.mainRows
        for row in rows { XCTAssertEqual(row.map(\.units).reduce(0, +), DeskKeyboardLayout.rowUnits, accuracy: 1e-9) }
        XCTAssertEqual(DeskKeyboardLayout.bottomRow.map(\.units).reduce(0, +) + 3, DeskKeyboardLayout.rowUnits, accuracy: 1e-9)
        XCTAssertEqual(Set(allKeys.map(\.id)).count, allKeys.count)
        XCTAssertEqual(DeskKeyboardLayout.mainRows[1].filter { if case .character(let b, _) = $0.role { return b.first!.isLetter }; return false }.count, 10)
    }

    // MARK: State

    func testTextShiftCapsAndSymbols() {
        var s = DeskKeyboardState()
        XCTAssertEqual(s.output(for: key("ca")), .text("a"))
        s.pressModifier(.shift); XCTAssertEqual(s.output(for: key("ca")), .text("A"))
        XCTAssertEqual(s.output(for: key("c1")), .text("!"), "still held: applies again")
        s.releaseModifier(.shift)
        XCTAssertEqual(s.output(for: key("c1")), .text("1"), "a used hold does not latch")
        s.toggleCaps()
        XCTAssertEqual(s.output(for: key("ca")), .text("A"))
        XCTAssertEqual(s.output(for: key("c1")), .text("1"), "caps lock affects letters only")
        s.pressModifier(.shift); XCTAssertEqual(s.output(for: key("ca")), .text("a")); s.releaseModifier(.shift)
        XCTAssertEqual(s.output(for: key("space")), .text(" "))
        XCTAssertEqual(s.output(for: key("delete")), .backspace)
        XCTAssertEqual(s.output(for: key("return")), .enter)
    }

    func testShortcutsLatchesAndHeldModifiers() {
        var s = DeskKeyboardState()
        s.pressModifier(.command); s.releaseModifier(.command)            // tap = one-shot latch
        XCTAssertTrue(s.isOn(.command))
        XCTAssertEqual(s.output(for: key("cc")), .key("c", ["command"]))
        XCTAssertFalse(s.isOn(.command), "latch is consumed by one key")
        XCTAssertEqual(s.output(for: key("cc")), .text("c"))
        s.pressModifier(.command); s.releaseModifier(.command); s.pressModifier(.command); s.releaseModifier(.command)
        XCTAssertFalse(s.isOn(.command), "tapping again cancels the latch")
        s.pressModifier(.command); s.pressModifier(.shift)
        XCTAssertEqual(s.output(for: key("cz")), .key("z", ["shift", "command"]))
        XCTAssertEqual(s.output(for: key("nleft")), .key("left", ["shift", "command"]))
        s.releaseModifier(.shift); s.releaseModifier(.command)
        XCTAssertTrue(s.active.isEmpty)
        s.pressModifier(.option); XCTAssertEqual(s.output(for: key("delete")), .key("delete", ["option"])); s.releaseModifier(.option)
        s.pressModifier(.shift); XCTAssertEqual(s.output(for: key("return")), .key("return", ["shift"])); s.releaseModifier(.shift)
        s.pressModifier(.control); XCTAssertEqual(s.output(for: key("space")), .key("space", ["control"])); s.releaseModifier(.control)
        XCTAssertEqual(s.output(for: key("nescape")), .key("escape", []))
        XCTAssertEqual(s.output(for: key("ntab")), .key("tab", []))
        XCTAssertNil(s.output(for: key("mshiftL")))
    }

    func testFnLayerMatchesAMacLaptop() {
        var s = DeskKeyboardState()
        s.pressFn()
        XCTAssertEqual(s.output(for: key("c1")), .key("f1", []))
        XCTAssertEqual(s.output(for: key("c=")), .key("f12", []))
        XCTAssertEqual(s.output(for: key("nleft")), .key("home", []))
        XCTAssertEqual(s.output(for: key("ndown")), .key("pageDown", []))
        XCTAssertEqual(s.output(for: key("delete")), .key("forwardDelete", []))
        s.releaseFn(); XCTAssertFalse(s.fnActive, "used fn does not latch")
        s.pressFn(); s.releaseFn(); XCTAssertTrue(s.fnActive)
        XCTAssertEqual(s.output(for: key("c5")), .key("f5", [])); XCTAssertFalse(s.fnActive)
    }

    func testEveryKeyUnderEveryModifierComboIsAdmissible() {
        var gate = KeyboardAdmission(), seq = 0
        let focus = KeyboardFocusReport(token: "f", kind: .editable, interaction: 1)
        let combos: [[DeskModifier]] = [[], [.shift], [.command], [.control], [.option], [.shift, .command], [.control, .option, .command]]
        for fn in [false, true] { for combo in combos { for k in allKeys {
            var s = DeskKeyboardState()
            if fn { s.pressFn() }
            combo.forEach { s.pressModifier($0) }
            guard let out = s.output(for: k) else { continue }
            seq += 1
            let command: KeyboardCommand
            switch out {
            case .text(let t): command = .init(sequence: seq, focus: "f", action: .text, text: t, manual: true)
            case .backspace: command = .init(sequence: seq, focus: "f", action: .backspace, text: nil, manual: true)
            case .enter: command = .init(sequence: seq, focus: "f", action: .enter, text: nil, manual: true)
            case .key(let n, let m): command = .init(sequence: seq, focus: "f", action: .key, text: nil, manual: true, key: n, modifiers: m)
            }
            XCTAssertTrue(gate.accept(command, focus: focus, authenticated: true), "\(k.id) \(combo) fn=\(fn) -> \(out)")
        } } }
    }

    // MARK: Controller

    private final class Sink {
        var sent: [DeskKeyOutput] = []
        var accept = true
        var feedback = 0
    }
    private func controller(_ sink: Sink) -> DeskKeyboardController {
        let c = DeskKeyboardController()
        c.send = { sink.sent.append($0); return sink.accept }
        c.feedback = { sink.feedback += 1 }
        return c
    }

    func testCommandIsNeutralUntilPressedOrArmedForExactlyOneKey() {
        let sink = Sink(); let c = controller(sink)
        XCTAssertTrue(c.state.active.isEmpty, "fresh keyboard: no modifier highlighted")
        XCTAssertFalse(c.state.fnActive); XCTAssertFalse(c.state.capsLock)
        // Tap ⌘ → armed for the following key only.
        c.press(key("mcommandL")); XCTAssertTrue(c.state.isOn(.command), "active while pressed")
        c.release(key("mcommandL")); XCTAssertTrue(c.state.isOn(.command), "armed until the next key")
        c.press(key("cc")); c.release(key("cc"))
        XCTAssertEqual(sink.sent.last, .key("c", ["command"]))
        XCTAssertTrue(c.state.active.isEmpty, "cleared after one accepted key")
        c.press(key("cv")); c.release(key("cv"))
        XCTAssertEqual(sink.sent.last, .text("v"), "following key is plain")
        // Physically held ⌘ across a chord, neutral after release (no latch).
        c.press(key("mcommandR"))
        c.press(key("cz")); c.release(key("cz")); c.press(key("cx")); c.release(key("cx"))
        XCTAssertEqual(Array(sink.sent.suffix(2)), [.key("z", ["command"]), .key("x", ["command"])])
        XCTAssertTrue(c.state.isOn(.command))
        c.release(key("mcommandR")); XCTAssertTrue(c.state.active.isEmpty)
        c.press(key("ca")); XCTAssertEqual(sink.sent.last, .text("a"))
        // Cancel, reset and focus change all clear an armed ⌘.
        c.press(key("mcommandL")); c.cancel(key("mcommandL")); XCTAssertTrue(c.state.active.isEmpty)
        c.press(key("mcommandL")); c.release(key("mcommandL")); c.reset(); XCTAssertTrue(c.state.active.isEmpty)
        c.focusChanged(to: "a")
        c.press(key("mcommandL")); c.release(key("mcommandL")); c.focusChanged(to: "b"); XCTAssertTrue(c.state.active.isEmpty)
        // Nothing persists: a new controller (new Desk session) starts neutral.
        XCTAssertTrue(DeskKeyboardController().state.active.isEmpty)
        for m in DeskModifier.allCases { XCTAssertFalse(DeskKeyboardState().isOn(m)) }
    }

    func testRejectedFirstKeyNeverRepeatsOrBuzzesAndKeepsLatches() {
        let sink = Sink(); let c = controller(sink)
        sink.accept = false
        c.press(key("delete"))
        XCTAssertFalse(c.isRepeating, "a rejected first Delete must not start auto-repeat")
        XCTAssertEqual(sink.feedback, 0, "no haptic for a rejected key")
        c.release(key("delete"))
        c.press(key("mcommandL")); c.release(key("mcommandL"))
        XCTAssertEqual(sink.feedback, 1, "local modifier change is feedback")
        c.press(key("cc"))
        XCTAssertTrue(c.state.isOn(.command), "a rejected key does not consume the latch")
        sink.accept = true
        c.press(key("cc")); c.release(key("cc"))
        XCTAssertEqual(sink.sent.last, .key("c", ["command"])); XCTAssertFalse(c.state.isOn(.command))
        XCTAssertEqual(sink.feedback, 2)
    }

    func testUnavailableTypingOrMissingCapabilityIsCheckedCentrally() {
        let sink = Sink(); let c = controller(sink)
        c.typingAvailable = false
        c.press(key("ca")); XCTAssertTrue(sink.sent.isEmpty, "never reaches transport")
        c.typingAvailable = true; c.physicalKeysSupported = false
        c.press(key("nescape")); XCTAssertTrue(sink.sent.isEmpty, "old Mac: no physical key frame at all")
        c.press(key("ca")); XCTAssertEqual(sink.sent, [.text("a")], "text still works on an older Mac")
    }

    func testRepeatStopsOnRejectFocusLossFocusChangeAndRelease() {
        let sink = Sink(); let c = controller(sink)
        c.focusChanged(to: "field-1")
        c.press(key("delete")); XCTAssertTrue(c.isRepeating)
        c.repeatTick(); XCTAssertEqual(sink.sent, [.backspace, .backspace])
        c.release(key("delete")); XCTAssertFalse(c.isRepeating)

        c.press(key("delete")); c.typingAvailable = false
        XCTAssertFalse(c.isRepeating, "active focus loss stops a held Delete"); c.release(key("delete"))
        c.typingAvailable = true

        sink.sent.removeAll()
        c.press(key("delete")); XCTAssertTrue(c.isRepeating)
        c.focusChanged(to: "field-2")                    // another editable field/app, still typable
        XCTAssertFalse(c.isRepeating, "no repeat into a new field")
        c.repeatTick(); XCTAssertEqual(sink.sent, [.backspace])

        c.press(key("mcommandL")); c.release(key("mcommandL"))
        c.focusChanged(to: "field-3"); XCTAssertTrue(c.state.active.isEmpty, "latched ⌘ does not carry into a new field")
        c.focusChanged(to: "field-3"); c.press(key("nright")); XCTAssertTrue(c.isRepeating)
        sink.accept = false; c.repeatTick(); XCTAssertFalse(c.isRepeating, "transport reject stops repeat")
    }

    func testCancelledTouchesNeverLatchOrRepeat() {
        let sink = Sink(); let c = controller(sink)
        c.press(key("mshiftL")); c.cancel(key("mshiftL"))
        XCTAssertFalse(c.state.isOn(.shift), "cancelled Shift is not a tap")
        c.press(key("fn")); c.cancel(key("fn"))
        XCTAssertFalse(c.state.fnActive, "cancelled fn is not a tap")
        // An earlier deliberate latch survives a later cancelled hold of the same key.
        c.press(key("mshiftL")); c.release(key("mshiftL")); XCTAssertTrue(c.state.isOn(.shift))
        c.press(key("mshiftR")); c.cancel(key("mshiftR")); XCTAssertTrue(c.state.isOn(.shift))
        c.press(key("nup")); XCTAssertTrue(c.isRepeating); c.cancel(key("nup")); XCTAssertFalse(c.isRepeating)
        c.reset(); XCTAssertEqual(c.state, DeskKeyboardState())
    }

    // MARK: Admission + wire

    private func focus(_ token: String = "f", _ kind: KeyboardFocusReport.Kind = .editable) -> KeyboardFocusReport {
        .init(token: token, kind: kind, interaction: 1)
    }

    func testPhysicalKeyAdmissionIsStrict() {
        var gate = KeyboardAdmission()
        func k(_ seq: Int, _ name: String?, _ mods: [String]? = [], text: String? = nil, focus token: String = "f", manual: Bool = true) -> KeyboardCommand {
            .init(sequence: seq, focus: token, action: .key, text: text, manual: manual, key: name, modifiers: mods)
        }
        XCTAssertFalse(gate.accept(k(1, "escape"), focus: focus(), authenticated: false), "unauthenticated")
        XCTAssertFalse(gate.accept(k(1, "escape"), focus: focus("f", .secure), authenticated: true), "secure field")
        XCTAssertFalse(gate.accept(k(1, "escape"), focus: focus("f", .permissionRequired), authenticated: true))
        XCTAssertFalse(gate.accept(k(1, "escape"), focus: focus("f", .unavailable), authenticated: true))
        XCTAssertFalse(gate.accept(k(1, "escape", focus: "stale"), focus: focus(), authenticated: true), "stale focus token")
        XCTAssertFalse(gate.accept(k(1, "escape", manual: false), focus: focus("f", .notEditable), authenticated: true),
                       "non-editable focus needs explicit manual intent")
        for bad in [k(1, nil), k(1, "f13"), k(1, "capsLock"), k(1, "a"), k(1, "a", ["shift"]), k(1, "escape", ["fn"]),
                    k(1, "escape", ["command", "command"]), k(1, "escape", text: "x"), k(1, "53")] {
            XCTAssertFalse(gate.accept(bad, focus: focus(), authenticated: true), "\(String(describing: bad.key)) \(String(describing: bad.modifiers))")
        }
        XCTAssertTrue(gate.accept(k(1, "escape", nil), focus: focus(), authenticated: true), "omitted modifiers = none")
        XCTAssertTrue(gate.accept(k(2, "c", ["command"]), focus: focus(), authenticated: true))
        XCTAssertFalse(gate.accept(k(2, "v", ["command"]), focus: focus(), authenticated: true), "replayed sequence")
        XCTAssertTrue(gate.accept(k(3, "left", ["shift", "option"]), focus: focus("f", .notEditable), authenticated: true))
        // Key fields never ride on text/backspace/enter.
        XCTAssertFalse(gate.accept(.init(sequence: 4, focus: "f", action: .text, text: "x", manual: true, key: "escape"), focus: focus(), authenticated: true))
        XCTAssertFalse(gate.accept(.init(sequence: 4, focus: "f", action: .enter, text: nil, manual: true, modifiers: ["shift"]), focus: focus(), authenticated: true))
    }

    func testTextFramesAreByteCompatibleForOlderMacs() throws {
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(KeyboardCommand(sequence: 1, focus: "f", action: .text, text: "hi"))) as! [String: Any]
        XCTAssertEqual(Set(json.keys), ["sequence", "focus", "action", "text", "manual"], "no new fields on existing commands")
        let old = #"{"sequence":2,"focus":"f","action":"backspace","manual":false}"#
        let decoded = try JSONDecoder().decode(KeyboardCommand.self, from: Data(old.utf8))
        XCTAssertNil(decoded.key); XCTAssertNil(decoded.modifiers)
    }

    func testInjectorPostsAllowlistedKeyWithFlagsOnlyToFocusedAppAndNeverUnderSecureInput() {
        let injector = InputInjector(displayID: 1, post: { _ in XCTFail("no global posting") }, warp: { _ in XCTFail("no warp"); return false })
        var events: [CGEvent] = []
        XCTAssertTrue(injector.handleKeyboard(.init(sequence: 1, focus: "f", action: .key, text: nil, manual: true, key: "c", modifiers: ["command"]),
                                              to: 1, post: { events.append($0) }, secureInput: { false }))
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [8, 8])
        XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp], "a complete pair: nothing left held")
        XCTAssertTrue(events.allSatisfy { $0.flags.contains(.maskCommand) && !$0.flags.contains(.maskShift) })
        events.removeAll()
        XCTAssertTrue(injector.handleKeyboard(.init(sequence: 2, focus: "f", action: .key, text: nil, manual: true, key: "left", modifiers: ["shift"]),
                                              to: 1, post: { events.append($0) }, secureInput: { false }))
        XCTAssertEqual(events.first?.getIntegerValueField(.keyboardEventKeycode), 123)
        XCTAssertTrue(events.allSatisfy { $0.flags.contains(.maskShift) && $0.flags.contains(.maskNumericPad) && $0.flags.contains(.maskSecondaryFn) })
        events.removeAll()
        XCTAssertFalse(injector.handleKeyboard(.init(sequence: 3, focus: "f", action: .key, text: nil, manual: true, key: "escape"),
                                               to: 1, post: { events.append($0) }, secureInput: { true }), "Secure Event Input on")
        XCTAssertFalse(injector.handleKeyboard(.init(sequence: 4, focus: "f", action: .key, text: nil, manual: true, key: "q"),
                                               to: 1, post: { events.append($0) }, secureInput: { false }), "bare character is text, not a key")
        XCTAssertTrue(events.isEmpty)
    }

    func testReceiverNeverSendsPhysicalKeysWithoutTheMacCapability() {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Desk QA")
        XCTAssertFalse(receiver.macSupportsKeyboardKeys)
        XCTAssertFalse(receiver.sendDeskKeyboard(.key, key: "escape"))
        XCTAssertFalse(receiver.sendDeskKeyboard(.text, text: "a"), "no Mac keyboard / no focus: nothing sent")
        XCTAssertEqual(receiver.keyboardPendingCount, 0)
    }

    func testStatusExplainsWhyTypingIsUnavailable() {
        XCTAssertNotNil(DeskKeyboardStatus.text(macSupportsKeyboard: false, physicalKeys: false, focus: nil))
        XCTAssertEqual(DeskKeyboardStatus.text(macSupportsKeyboard: true, physicalKeys: true, focus: nil), "Click a text field on your Mac to type.")
        XCTAssertEqual(DeskKeyboardStatus.text(macSupportsKeyboard: true, physicalKeys: true, focus: focus("p", .secure)), focus("p", .secure).guidance)
        XCTAssertNil(DeskKeyboardStatus.text(macSupportsKeyboard: true, physicalKeys: true, focus: focus()))
        XCTAssertNotNil(DeskKeyboardStatus.text(macSupportsKeyboard: true, physicalKeys: false, focus: focus()))
        XCTAssertFalse(DeskKeyboardStatus.typingAvailable(macSupportsKeyboard: true, focus: focus("p", .secure)))
        XCTAssertTrue(DeskKeyboardStatus.typingAvailable(macSupportsKeyboard: true, focus: focus("x", .notEditable)))
    }

    func testHapticKeyIntensityFollowsTheSavedLevel() {
        XCTAssertNil(PhoneHapticPolicy.keyIntensity(.off))
        XCTAssertLessThan(PhoneHapticPolicy.keyIntensity(.light)!, PhoneHapticPolicy.keyIntensity(.strong)!)
    }

    // MARK: Layout plan

    static let windows: [(name: String, size: CGSize, insets: (CGFloat, CGFloat, CGFloat, CGFloat))] = [
        ("iphone-16-portrait", CGSize(width: 393, height: 852), (59, 0, 34, 0)),
        ("iphone-se-portrait", CGSize(width: 375, height: 667), (20, 0, 0, 0)),
        ("iphone-16-landscape", CGSize(width: 852, height: 393), (0, 59, 21, 59)),
        ("ipad-11-portrait", CGSize(width: 834, height: 1194), (24, 0, 20, 0)),
        ("ipad-11-landscape", CGSize(width: 1194, height: 834), (24, 0, 20, 0)),
        ("foldable-open-half", CGSize(width: 1000, height: 1421), (24, 0, 20, 0)),
    ]

    func testPlansAreNonOverlappingInsideSafeAreaWithUsableKeys() {
        for w in Self.windows {
            let plan = DeskLayoutPlan.make(size: w.size, insets: w.insets, video: CGSize(width: 1512, height: 982))
            let safe = CGRect(x: w.insets.1, y: w.insets.0, width: w.size.width - w.insets.1 - w.insets.3,
                              height: w.size.height - w.insets.0 - w.insets.2)
            for r in [plan.video, plan.toolbar, plan.keyboard, plan.trackpad] {
                XCTAssertTrue(safe.insetBy(dx: -0.5, dy: -0.5).contains(r), "\(w.name) \(r) outside \(safe)")
            }
            let parts = [plan.video, plan.toolbar, plan.keyboard, plan.trackpad]
            for i in parts.indices { for j in parts.indices where j > i {
                XCTAssertFalse(parts[i].insetBy(dx: 0.5, dy: 0.5).intersects(parts[j]), "\(w.name) overlap \(i)/\(j)")
            } }
            XCTAssertGreaterThanOrEqual(plan.keyHeight, DeskLayoutPlan.minimumKeyHeight, w.name)
            XCTAssertGreaterThanOrEqual(plan.trackpad.height, DeskLayoutPlan.minimumTrackpadHeight - 12, w.name)
            XCTAssertGreaterThan(plan.video.height, 120, w.name)
            XCTAssertEqual(plan.keyboard.height, DeskKeyboardView.height(functionRow: plan.functionRow, keyHeight: plan.keyHeight), accuracy: 0.5)
            let unit = (plan.keyboard.width - (DeskKeyboardLayout.rowUnits - 1) * DeskLayoutPlan.keySpacing) / DeskKeyboardLayout.rowUnits
            XCTAssertGreaterThanOrEqual(unit, 20, "\(w.name): letter keys stay tappable")
        }
        let portrait = DeskLayoutPlan.make(size: CGSize(width: 393, height: 852), insets: (59, 0, 34, 0), video: CGSize(width: 1512, height: 982))
        XCTAssertEqual(portrait.arrangement, .stacked); XCTAssertFalse(portrait.functionRow, "phone uses the fn layer for F-keys")
        XCTAssertLessThan(portrait.video.maxY, portrait.keyboard.minY); XCTAssertLessThan(portrait.keyboard.maxY, portrait.trackpad.minY)
        let land = DeskLayoutPlan.make(size: CGSize(width: 852, height: 393), insets: (0, 59, 21, 59), video: CGSize(width: 1512, height: 982))
        XCTAssertEqual(land.arrangement, .sideBySide)
        XCTAssertEqual(land.video.width / land.video.height, 1512.0 / 982.0, accuracy: 0.02, "landscape desktop keeps its aspect")
        let ipad = DeskLayoutPlan.make(size: CGSize(width: 834, height: 1194), insets: (24, 0, 20, 0), video: CGSize(width: 1512, height: 982))
        XCTAssertTrue(ipad.functionRow); XCTAssertLessThan(ipad.trackpad.width, ipad.keyboard.width, "laptop-style centred pad")
    }

    // MARK: Renders (macOS-hosted, shared components)

    func testRenderSharedDeskComponents() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/desk-refinement-20261116/renders")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var rendered = 0
        for w in Self.windows {
            for scheme in [ColorScheme.dark, .light] {
                let controller = DeskKeyboardController()          // default: every modifier neutral
                XCTAssertTrue(controller.state.active.isEmpty)
                let plan = DeskLayoutPlan.make(size: w.size, insets: w.insets, video: CGSize(width: 1512, height: 982))
                let view = DeskPreviewComposition(plan: plan, controller: controller, size: w.size)
                    .environment(\.colorScheme, scheme)
                try render(view, to: root.appendingPathComponent("\(w.name)-\(scheme == .dark ? "dark" : "light").png"))
                rendered += 1
            }
        }
        // One explicitly named sample of the transient armed state (⌘ tapped, waiting for its key).
        let armed = DeskKeyboardController()
        armed.press(key("mcommandL")); armed.release(key("mcommandL"))
        let w = Self.windows[0]
        let armedPlan = DeskLayoutPlan.make(size: w.size, insets: w.insets, video: CGSize(width: 1512, height: 982))
        try render(DeskPreviewComposition(plan: armedPlan, controller: armed, size: w.size).environment(\.colorScheme, .dark),
                   to: root.appendingPathComponent("state-command-armed-\(w.name)-dark.png")); rendered += 1
        let large = DeskToolbar(status: "Secure input is protected. Use the Mac’s keyboard for this field.", nativeKeyboardEnabled: false,
                                privacyAvailable: true, privacyOn: true, openNativeKeyboard: {}, togglePrivacy: {}, exit: {})
            .padding(8).frame(width: 393).background(Color(nsColor: .windowBackgroundColor))
            .environment(\.dynamicTypeSize, .accessibility3)
        try render(large, to: root.appendingPathComponent("toolbar-accessibility3.png")); rendered += 1
        XCTAssertEqual(rendered, Self.windows.count * 2 + 2)
    }

    private func render<V: View>(_ view: V, to url: URL) throws {
        let renderer = ImageRenderer(content: view); renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}

/// Test-only composition of the real shared Desk views at their planned frames.
/// The live video and UIKit trackpad gesture surface exist only on iOS; here the
/// video is a labelled placeholder and the pad is the shared DeskTrackpadChrome.
private struct DeskPreviewComposition: View {
    let plan: DeskLayoutPlan
    let controller: DeskKeyboardController
    let size: CGSize
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack(alignment: .topLeading) {
            (scheme == .dark ? Color.black : Color.white)
            ZStack {
                Color.black
                LinearGradient(colors: [Color(red: 0.16, green: 0.28, blue: 0.5), Color(red: 0.05, green: 0.08, blue: 0.16)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .aspectRatio(1512.0 / 982.0, contentMode: .fit)
                Text("Mac desktop (live video on iPhone)").font(.caption).foregroundColor(.white.opacity(0.7))
            }
            .frame(width: plan.video.width, height: plan.video.height).offset(x: plan.video.minX, y: plan.video.minY)
            DeskToolbar(status: "Click a text field on your Mac to type.", nativeKeyboardEnabled: true, privacyAvailable: true,
                        privacyOn: false, openNativeKeyboard: {}, togglePrivacy: {}, exit: {})
                .frame(width: plan.toolbar.width, height: plan.toolbar.height).offset(x: plan.toolbar.minX, y: plan.toolbar.minY)
            DeskKeyboardView(controller: controller, functionRow: plan.functionRow, keyHeight: plan.keyHeight)
                .frame(width: plan.keyboard.width, height: plan.keyboard.height).offset(x: plan.keyboard.minX, y: plan.keyboard.minY)
            DeskTrackpadChrome()
                .frame(width: plan.trackpad.width, height: plan.trackpad.height).offset(x: plan.trackpad.minX, y: plan.trackpad.minY)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}
