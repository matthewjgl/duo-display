import XCTest
import AVFoundation
import CoreGraphics

/// A keyboard and mouse on the phone driving the Mac (PROTOCOL.md 6.14): the
/// shared key table and wire, the Mac's admission and posted events, and the
/// phone's repeats, heartbeat and fallback onto the older wires.
final class HardwareInputTests: XCTestCase {

    // MARK: Key table and wire

    func testUsageTableMapsLettersDigitsModifiersArrowsAndFunctionKeysToMacKeyCodes() {
        let expected: [Int: UInt16] = [
            0x04: 0, 0x16: 1, 0x07: 2, 0x09: 3, 0x0B: 4, 0x0A: 5, 0x1D: 6, 0x1B: 7, 0x06: 8, 0x19: 9,   // a s d f h g z x c v
            0x05: 11, 0x14: 12, 0x1A: 13, 0x08: 14, 0x15: 15, 0x1C: 16, 0x17: 17,                      // b q w e r y t
            0x1E: 18, 0x1F: 19, 0x20: 20, 0x21: 21, 0x22: 23, 0x23: 22, 0x24: 26, 0x25: 28, 0x26: 25, 0x27: 29, // 1-9, 0
            0x28: 36, 0x29: 53, 0x2A: 51, 0x2B: 48, 0x2C: 49,                                          // return esc delete tab space
            0x50: 123, 0x4F: 124, 0x51: 125, 0x52: 126,                                                // left right down up
            0x3A: 122, 0x3B: 120, 0x3C: 99, 0x3D: 118, 0x3E: 96, 0x3F: 97, 0x40: 98, 0x41: 100,
            0x42: 101, 0x43: 109, 0x44: 103, 0x45: 111,                                                // F1-F12
            0xE0: 59, 0xE1: 56, 0xE2: 58, 0xE3: 55, 0xE4: 62, 0xE5: 60, 0xE6: 61, 0xE7: 54,           // modifiers
        ]
        for (usage, code) in expected { XCTAssertEqual(HIDKeyMap.keyCodes[usage], code, "usage \(usage)") }
        XCTAssertEqual(Set((0x04...0x1D).compactMap { HIDKeyMap.keyCodes[$0] }).count, 26, "26 distinct letters")
        XCTAssertEqual(HIDKeyMap.modifierMasks[0xE3], CGEventFlags.maskCommand.rawValue | 0x8)
        XCTAssertEqual(HIDKeyMap.modifierMasks[0xE5], CGEventFlags.maskShift.rawValue | 0x4)
        XCTAssertEqual(HIDKeyMap.keyFlags(0x50), CGEventFlags.maskNumericPad.rawValue | CGEventFlags.maskSecondaryFn.rawValue)
        XCTAssertEqual(HIDKeyMap.keyFlags(0x3A), CGEventFlags.maskSecondaryFn.rawValue)
        XCTAssertEqual(HIDKeyMap.keyFlags(0x04), 0)
        XCTAssertTrue(HIDKeyMap.repeats(0x04))
        XCTAssertFalse(HIDKeyMap.repeats(0xE3), "modifiers never repeat")
        XCTAssertFalse(HIDKeyMap.repeats(HIDKeyMap.capsLock))
    }

    func testUnknownUsagesAndMalformedMessagesAreDropped() {
        for usage in [0, 1, 3, 0x66, 0xA0, 0xFF, 0x1000, -4] {
            XCTAssertNil(HardwareInputEvent(["type": "hwKey", "usage": usage, "down": true]), "usage \(usage)")
        }
        XCTAssertNil(HardwareInputEvent(["type": "hwKey", "usage": 4.5, "down": true]))
        XCTAssertNil(HardwareInputEvent(["type": "hwKey", "usage": "4", "down": true]))
        XCTAssertNil(HardwareInputEvent(["type": "hwKey", "usage": 4, "down": "yes"]))
        XCTAssertNil(HardwareInputEvent(["type": "hwKey", "usage": 4]))
        XCTAssertNil(HardwareInputEvent(["type": "hwKey", "usage": 4, "down": true, "repeat": "yes"]))
        XCTAssertNil(HardwareInputEvent(["type": "hwMouse", "button": "fourth", "down": true]))
        XCTAssertNil(HardwareInputEvent(["type": "hwMouse", "button": "left"]))
        XCTAssertNil(HardwareInputEvent(["type": "trackpad", "action": "click"]))
        XCTAssertEqual(HardwareInputEvent(["type": "hwKey", "usage": 0x80, "down": true]), .key(usage: 0x80, down: true, isRepeat: false),
                       "volume keys are in the table")
        XCTAssertEqual(HardwareInputEvent(["type": "hwKey", "usage": 4, "down": false, "repeat": true]),
                       .key(usage: 4, down: false, isRepeat: false), "a release is never a repeat")
    }

    func testMessagesSurviveJSONBothWays() throws {
        let events: [HardwareInputEvent] = [.key(usage: 4, down: true, isRepeat: false), .key(usage: 4, down: true, isRepeat: true),
                                            .key(usage: 0xE3, down: false, isRepeat: false),
                                            .button(.left, down: true), .button(.right, down: false), .button(.middle, down: true)]
        for event in events {
            let data = try JSONSerialization.data(withJSONObject: event.message)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(HardwareInputEvent(object), event)
        }
        XCTAssertNil(HardwareInputEvent.key(usage: 4, down: true, isRepeat: false).message["repeat"], "repeat is sent only when true")
        XCTAssertEqual(HardwareInputEvent.welcomeField(authorized: true), ",\"hardwareInput\":true")
        XCTAssertEqual(HardwareInputEvent.welcomeField(authorized: false), ",\"hardwareInput\":false")
    }

    // MARK: Mac admission

    func testAdmissionNeedsAuthorizedKeyboardInput() {
        var gate = HardwareInputAdmission()
        let a = HardwareInputEvent.key(usage: 4, down: true, isRepeat: false).message
        let click = HardwareInputEvent.button(.left, down: true).message
        XCTAssertNil(gate.admit(a, authorized: false, secureInput: false, now: 1), "no keyboard authorization on this session")
        XCTAssertNil(gate.admit(click, authorized: false, secureInput: false, now: 1))
        XCTAssertEqual(gate.admit(a, authorized: true, secureInput: false, now: 1), .key(usage: 4, down: true, isRepeat: false))
        XCTAssertNil(gate.admit(["type": "hwKey", "usage": 0x1000, "down": true], authorized: true, secureInput: false, now: 1))
    }

    func testSecureEventInputRefusesKeyPressesButNotReleasesOrClicks() {
        var gate = HardwareInputAdmission()
        XCTAssertNil(gate.admit(HardwareInputEvent.key(usage: 4, down: true, isRepeat: false).message, authorized: true, secureInput: true, now: 1))
        XCTAssertNil(gate.admit(HardwareInputEvent.key(usage: 0xE3, down: true, isRepeat: false).message, authorized: true, secureInput: true, now: 1),
                     "modifiers too")
        XCTAssertEqual(gate.admit(HardwareInputEvent.key(usage: 4, down: false, isRepeat: false).message, authorized: true, secureInput: true, now: 1),
                       .key(usage: 4, down: false, isRepeat: false))
        XCTAssertEqual(gate.admit(HardwareInputEvent.button(.left, down: true).message, authorized: true, secureInput: true, now: 1),
                       .button(.left, down: true))
    }

    func testPressesAreRateLimitedWhileReleasesAlwaysPass() {
        var gate = HardwareInputAdmission()
        let press = HardwareInputEvent.key(usage: 4, down: true, isRepeat: true).message
        let release = HardwareInputEvent.key(usage: 4, down: false, isRepeat: false).message
        let admitted = (0..<100).filter { _ in gate.admit(press, authorized: true, secureInput: false, now: 5) != nil }.count
        XCTAssertEqual(admitted, Int(HardwareInputAdmission.burst), "a burst beyond the bucket is dropped")
        XCTAssertNotNil(gate.admit(release, authorized: true, secureInput: false, now: 5), "a release is never rate limited")
        XCTAssertNotNil(gate.admit(press, authorized: true, secureInput: false, now: 5.1), "the bucket refills")
    }

    // MARK: Mac posting

    /// The Mac side of a test: every posted event, and a pointer that
    /// follows posted mouse events the way WindowServer would.
    private final class Recorder {
        var events: [CGEvent] = []
        var pointer = CGPoint(x: 400, y: 300)
    }

    private func withMac(_ body: (InputInjector, () -> [CGEvent], () -> Void) throws -> Void) rethrows {
        let mac = Recorder()
        let input = InputInjector(displayID: 1, cursorProvider: { mac.pointer },
                                  displaysProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] },
                                  post: { mac.events.append($0); if $0.type.isMouse { mac.pointer = $0.location } },
                                  warp: { _ in XCTFail("no warp"); return false }, physicalButtonHeld: { false })
        try body(input, { mac.events }, { mac.events.removeAll() })
    }

    private func keyCode(_ event: CGEvent) -> Int64 { event.getIntegerValueField(.keyboardEventKeycode) }

    func testKeysPostAsRealKeyEventsWithHeldModifierFlags() {
        withMac { input, events, _ in
            XCTAssertTrue(input.handleHardware(.key(usage: 0xE3, down: true, isRepeat: false), now: 1))   // left Command
            XCTAssertTrue(input.handleHardware(.key(usage: 0x06, down: true, isRepeat: false), now: 1.1)) // c
            XCTAssertTrue(input.handleHardware(.key(usage: 0x06, down: false, isRepeat: false), now: 1.2))
            XCTAssertTrue(input.handleHardware(.key(usage: 0xE3, down: false, isRepeat: false), now: 1.3))
            let posted = events()
            XCTAssertEqual(posted.map(\.type), [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
            XCTAssertEqual(posted.map(keyCode), [55, 8, 8, 55])
            XCTAssertTrue(posted[0].flags.contains(.maskCommand), "Command down")
            XCTAssertTrue(posted[1].flags.contains(.maskCommand), "Command-C carries Command")
            XCTAssertTrue(posted[2].flags.contains(.maskCommand))
            XCTAssertFalse(posted[3].flags.contains(.maskCommand), "Command up clears it")
        }
    }

    func testArrowsRepeatAsAutorepeatAndCarryTheirKeyboardFlags() {
        withMac { input, events, _ in
            input.handleHardware(.key(usage: 0x52, down: true, isRepeat: false), now: 1)   // up arrow
            input.handleHardware(.key(usage: 0x52, down: true, isRepeat: true), now: 1.4)
            input.handleHardware(.key(usage: 0x52, down: true, isRepeat: true), now: 1.43)
            input.handleHardware(.key(usage: 0x52, down: false, isRepeat: false), now: 1.5)
            let posted = events()
            XCTAssertEqual(posted.map(\.type), [.keyDown, .keyDown, .keyDown, .keyUp])
            XCTAssertEqual(posted.map(keyCode), [126, 126, 126, 126])
            XCTAssertEqual(posted.map { $0.getIntegerValueField(.keyboardEventAutorepeat) }, [0, 1, 1, 0])
            XCTAssertTrue(posted.allSatisfy { $0.flags.contains(.maskSecondaryFn) && $0.flags.contains(.maskNumericPad) })
        }
    }

    func testDuplicatePressesOnlyRefreshAndStrayReleasesPostNothing() {
        withMac { input, events, _ in
            input.handleHardware(.key(usage: 0xE1, down: true, isRepeat: false), now: 1)
            XCTAssertTrue(input.handleHardware(.key(usage: 0xE1, down: true, isRepeat: false), now: 2), "heartbeat")
            XCTAssertFalse(input.handleHardware(.key(usage: 0x04, down: false, isRepeat: false), now: 2))
            XCTAssertFalse(input.handleHardware(.button(.left, down: false), now: 2))
            XCTAssertEqual(events().count, 1, "only the first Shift press posted")
        }
    }

    func testCapsLockTogglesShiftLockOnLaterKeys() {
        withMac { input, events, _ in
            input.handleHardware(.key(usage: HIDKeyMap.capsLock, down: true, isRepeat: false), now: 1)
            input.handleHardware(.key(usage: HIDKeyMap.capsLock, down: false, isRepeat: false), now: 1.1)
            input.handleHardware(.key(usage: 0x04, down: true, isRepeat: false), now: 1.2)
            XCTAssertTrue(events().last!.flags.contains(.maskAlphaShift))
            input.handleHardware(.key(usage: 0x04, down: false, isRepeat: false), now: 1.3)
            input.handleHardware(.key(usage: HIDKeyMap.capsLock, down: true, isRepeat: false), now: 2)
            XCTAssertEqual(events().last?.type, .flagsChanged)
            XCTAssertFalse(events().last!.flags.contains(.maskAlphaShift), "second press turns it off")
        }
    }

    func testDoubleClickCountsFromTheMacsOwnTimingAndClicksCarryModifiers() {
        withMac { input, events, clear in
            input.handleHardware(.key(usage: 0xE3, down: true, isRepeat: false), now: 1)
            clear()
            input.handleHardware(.button(.left, down: true), now: 2)
            input.handleHardware(.button(.left, down: false), now: 2.05)
            input.handleHardware(.button(.left, down: true), now: 2.1)
            input.handleHardware(.button(.left, down: false), now: 2.15)
            let clicks = events()
            XCTAssertEqual(clicks.map(\.type), [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
            XCTAssertEqual(clicks.map { $0.getIntegerValueField(.mouseEventClickState) }, [1, 1, 2, 2])
            XCTAssertTrue(clicks.allSatisfy { $0.flags.contains(.maskCommand) }, "Command-click")
            XCTAssertEqual(clicks.map(\.location), Array(repeating: CGPoint(x: 400, y: 300), count: 4))
            clear()
            input.handleHardware(.button(.left, down: true), now: 30)
            XCTAssertEqual(events().last?.getIntegerValueField(.mouseEventClickState), 1, "long after: a new single click")
            input.handleHardware(.button(.left, down: false), now: 30.05)
            input.handleHardware(.button(.right, down: true), now: 30.1)
            XCTAssertEqual(events().last?.type, .rightMouseDown)
            XCTAssertEqual(events().last?.getIntegerValueField(.mouseEventClickState), 1, "another button starts its own count")
            input.handleHardware(.button(.right, down: false), now: 30.15)
            input.handleHardware(.button(.middle, down: true), now: 31)
            XCTAssertEqual(events().last?.type, .otherMouseDown)
            XCTAssertEqual(events().last?.getIntegerValueField(.mouseEventButtonNumber), 2)
        }
    }

    func testHeldButtonDragsWithItsPressNumberAndShiftFlag() {
        withMac { input, events, clear in
            input.handleHardware(.key(usage: 0xE1, down: true, isRepeat: false), now: 1)
            clear()
            input.handleHardware(.button(.left, down: true), now: 1)
            input.handleTrackpad(action: "move", dx: 30, dy: 10)
            input.handleTrackpad(action: "move", dx: 30, dy: 10)
            input.handleHardware(.button(.left, down: false), now: 1.5)
            let drag = events()
            XCTAssertEqual(drag.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
            let number = drag[0].getIntegerValueField(.mouseEventNumber)
            XCTAssertGreaterThan(number, 0)
            XCTAssertEqual(drag.map { $0.getIntegerValueField(.mouseEventNumber) }, Array(repeating: number, count: 4))
            XCTAssertTrue(drag.allSatisfy { $0.flags.contains(.maskShift) }, "Shift-drag")
            XCTAssertEqual(drag.last?.location, CGPoint(x: 460, y: 320))
            clear()
            input.handleHardware(.button(.right, down: true), now: 3)
            input.handleTrackpad(action: "move", dx: 5, dy: 0)
            XCTAssertEqual(events().last?.type, .rightMouseDragged)
        }
    }

    func testResetReleasesEveryHeldKeyAndButtonWithoutAClick() {
        withMac { input, events, clear in
            input.handleHardware(.key(usage: 0xE0, down: true, isRepeat: false), now: 1)  // Control
            input.handleHardware(.key(usage: 0x04, down: true, isRepeat: false), now: 1)  // a
            input.handleHardware(.button(.left, down: true), now: 1)
            clear()
            input.releaseAll()   // inputReset, connection close or replacement, session switch
            let released = events()
            XCTAssertEqual(released.map(\.type), [.leftMouseUp, .keyUp, .flagsChanged])
            XCTAssertEqual(released[0].getIntegerValueField(.mouseEventClickState), 0, "a forced release is not a click")
            XCTAssertEqual(keyCode(released[1]), 0)
            XCTAssertEqual(keyCode(released[2]), 59)
            XCTAssertFalse(released[2].flags.contains(.maskControl))
            clear()
            input.releaseAll()
            XCTAssertTrue(events().isEmpty, "nothing left to release")
            XCTAssertFalse(input.expireHardwareInput(now: 100, secureInput: false))
        }
    }

    func testWatchdogReleasesAStaleKeyThenEverythingWhenThePhoneGoesQuiet() {
        withMac { input, events, clear in
            input.handleHardware(.key(usage: 0xE3, down: true, isRepeat: false), now: 10)
            input.handleHardware(.key(usage: 0x04, down: true, isRepeat: false), now: 10)
            input.handleHardware(.button(.left, down: true), now: 10)
            clear()
            XCTAssertTrue(input.expireHardwareInput(now: 10.9, secureInput: false))
            XCTAssertTrue(events().isEmpty, "a key repeated within a second stays down")
            input.handleHardware(.key(usage: 0xE3, down: true, isRepeat: false), now: 11.5) // heartbeat: modifier and traffic
            XCTAssertTrue(input.expireHardwareInput(now: 12, secureInput: false))
            XCTAssertEqual(events().map(\.type), [.keyUp], "the unrepeated key is released, the heartbeat keeps the rest")
            XCTAssertEqual(events().first.map(keyCode), 0)
            clear()
            XCTAssertFalse(input.expireHardwareInput(now: 14.6, secureInput: false))
            XCTAssertEqual(events().map(\.type), [.leftMouseUp, .flagsChanged], "quiet for over three seconds: all released")
        }
    }

    func testSecureEventInputReleasesHeldKeysAtOnce() {
        withMac { input, events, clear in
            input.handleHardware(.key(usage: 0xE3, down: true, isRepeat: false), now: 1)
            input.handleHardware(.key(usage: 0x04, down: true, isRepeat: false), now: 1)
            input.handleHardware(.button(.left, down: true), now: 1)
            clear()
            XCTAssertTrue(input.expireHardwareInput(now: 1.1, secureInput: true), "the button stays")
            XCTAssertEqual(events().map(\.type), [.keyUp, .flagsChanged])
        }
    }

    // MARK: Phone: repeats, heartbeat, release

    func testPhoneRepeatsHeldKeysAfterADelayAndNotModifiers() {
        var relay = HardwareInputRelay(wire: .hardware)
        XCTAssertEqual(relay.key(0xE1, down: true, now: 0), [.event(.key(usage: 0xE1, down: true, isRepeat: false))])
        XCTAssertEqual(relay.key(0x04, down: true, now: 0), [.event(.key(usage: 0x04, down: true, isRepeat: false))])
        XCTAssertEqual(relay.key(0x04, down: true, now: 0.1), [], "a duplicate press sends nothing")
        XCTAssertEqual(relay.nextDeadline, HardwareInputRelay.repeatDelay)
        XCTAssertEqual(relay.advance(now: 0.3), [])
        XCTAssertEqual(relay.advance(now: 0.4), [.event(.key(usage: 0x04, down: true, isRepeat: true))])
        // A timer ticking every millisecond for half a second.
        let repeats = (401...900).flatMap { relay.advance(now: Double($0) / 1000) }
        XCTAssertTrue((13...15).contains(repeats.count), "about 30 a second, got \(repeats.count)")
        XCTAssertTrue(repeats.allSatisfy { $0 == .event(.key(usage: 0x04, down: true, isRepeat: true)) }, "Shift never repeats")
        XCTAssertEqual(relay.key(0x04, down: false, now: 0.95), [.event(.key(usage: 0x04, down: false, isRepeat: false))])
        XCTAssertEqual(relay.nextDeadline, 1.0, "only Shift's heartbeat remains")
        XCTAssertEqual(relay.advance(now: 1.0), [.event(.key(usage: 0xE1, down: true, isRepeat: false))])
    }

    func testPhoneHeartbeatKeepsHeldModifiersAndButtonsAlive() {
        var relay = HardwareInputRelay(wire: .hardware)
        _ = relay.key(0xE3, down: true, now: 0)
        _ = relay.button(.left, down: true, now: 0.5)
        XCTAssertEqual(relay.nextDeadline, 1.0)
        XCTAssertEqual(relay.advance(now: 1.0), [.event(.key(usage: 0xE3, down: true, isRepeat: false)), .event(.button(.left, down: true))])
        _ = relay.key(0xE3, down: false, now: 1.2)
        _ = relay.button(.left, down: false, now: 1.3)
        XCTAssertEqual(relay.advance(now: 2.0), [], "nothing held: no heartbeat")
        XCTAssertNil(relay.nextDeadline)
    }

    func testPhoneStopReleasesEverythingHeldKeysBeforeModifiers() {
        var relay = HardwareInputRelay(wire: .hardware)
        _ = relay.key(0xE3, down: true, now: 0)
        _ = relay.key(0x2B, down: true, now: 0)   // Command-Tab held
        _ = relay.button(.right, down: true, now: 0)
        XCTAssertEqual(relay.releaseAll(), [.event(.button(.right, down: false)),
                                            .event(.key(usage: 0x2B, down: false, isRepeat: false)),
                                            .event(.key(usage: 0xE3, down: false, isRepeat: false))])
        XCTAssertFalse(relay.isHolding)
        XCTAssertNil(relay.nextDeadline)
        XCTAssertEqual(relay.releaseAll(), [], "stopping twice sends nothing more")
        XCTAssertEqual(relay.key(0x2B, down: false, now: 1), [], "a release after stop is not sent")
    }

    func testPhoneDropsUnknownKeysAndMovesPassThrough() {
        var relay = HardwareInputRelay(wire: .hardware)
        XCTAssertEqual(relay.key(0xFFF, down: true, now: 0), [])
        XCTAssertEqual(relay.move(dx: 3, dy: -2), [.trackpad(.move(3, -2))])
        XCTAssertEqual(relay.scroll(dx: 0, dy: 10), [.trackpad(.scroll(0, 10))])
        XCTAssertEqual(relay.move(dx: 0, dy: 0), [])
    }

    // MARK: Phone: fallback onto the older wires

    func testFallbackKeyboardUsesTextForCharactersAndKeysForShortcuts() {
        var relay = HardwareInputRelay(wire: .fallback)
        XCTAssertEqual(relay.key(0x04, down: true, now: 0), [.deskText("a")])
        _ = relay.key(0x04, down: false, now: 0.1)
        XCTAssertEqual(relay.key(0xE1, down: true, now: 0.2), [], "a modifier alone sends nothing")
        XCTAssertEqual(relay.key(0x04, down: true, now: 0.3), [.deskText("A")])
        XCTAssertEqual(relay.key(0x1F, down: true, now: 0.3), [.deskText("@")])
        XCTAssertEqual(relay.key(0x2B, down: true, now: 0.3), [.deskKey("tab", modifiers: ["shift"])])
        _ = relay.releaseAll()
        _ = relay.key(0xE7, down: true, now: 1)   // right Command
        XCTAssertEqual(relay.key(0x06, down: true, now: 1), [.deskKey("c", modifiers: ["command"])])
        XCTAssertEqual(relay.key(0x1E, down: true, now: 1), [.deskKey("1", modifiers: ["command"])])
        _ = relay.releaseAll()
        XCTAssertEqual(relay.key(0x50, down: true, now: 2), [.deskKey("left", modifiers: [])])
        XCTAssertEqual(relay.key(0x28, down: true, now: 2), [.deskKey("return", modifiers: [])])
        XCTAssertEqual(relay.key(0x3A, down: true, now: 2), [.deskKey("f1", modifiers: [])])
        XCTAssertEqual(relay.key(0x80, down: true, now: 2), [.systemKey(.volumeUp)])
        XCTAssertEqual(relay.key(HIDKeyMap.capsLock, down: true, now: 2), [], "no Caps Lock on the old wire")
        XCTAssertEqual(relay.advance(now: 2.4).count, 3, "left, return and F1 repeat; volume does not")
    }

    func testFallbackMouseClicksDoubleClicksDragsAndRightClicks() {
        var relay = HardwareInputRelay(wire: .fallback)
        XCTAssertEqual(relay.button(.left, down: true, now: 0), [])
        XCTAssertEqual(relay.button(.left, down: false, now: 0.08), [.trackpad(.click(1))])
        XCTAssertEqual(relay.button(.left, down: true, now: 0.2), [])
        XCTAssertEqual(relay.button(.left, down: false, now: 0.28), [.trackpad(.click(2))])
        _ = relay.button(.left, down: true, now: 0.4)
        XCTAssertEqual(relay.button(.left, down: false, now: 0.45), [.trackpad(.click(1))], "a third click starts over")
        _ = relay.button(.left, down: true, now: 2)
        XCTAssertEqual(relay.move(dx: 4, dy: 1), [.trackpad(.dragBegan), .trackpad(.move(4, 1))])
        XCTAssertEqual(relay.move(dx: 4, dy: 1), [.trackpad(.move(4, 1))])
        XCTAssertEqual(relay.button(.left, down: false, now: 2.5), [.trackpad(.dragEnded)])
        XCTAssertEqual(relay.button(.right, down: true, now: 3), [.trackpad(.secondaryClick)])
        XCTAssertEqual(relay.button(.right, down: false, now: 3.1), [])
        XCTAssertEqual(relay.button(.middle, down: true, now: 4), [], "no middle button on the old wire")
        _ = relay.button(.left, down: true, now: 5)
        _ = relay.move(dx: 1, dy: 0)
        XCTAssertEqual(relay.releaseAll(), [.trackpad(.dragEnded)], "stopping mid-drag releases it")
    }

    func testReceiverSendsHardwareInputOnlyWhenTheMacOffersIt() {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Hardware QA")
        XCTAssertFalse(receiver.macSupportsHardwareInput)
        XCTAssertFalse(receiver.sendHardwareInput(.key(usage: 4, down: true, isRepeat: false)), "no Mac capability: nothing sent")
    }

    func testMouseSpeedAndStatusCopy() {
        XCTAssertEqual(HardwareMouseSpeed.gain(level: 0), 1, "unset reads as the default level")
        XCTAssertEqual(HardwareMouseSpeed.gain(level: 1), 0.4)
        XCTAssertEqual(HardwareMouseSpeed.gain(level: 7), 3)
        XCTAssertEqual(HardwareInputStatus.text(keyboard: true, mouse: true), "Keyboard and mouse connected")
        XCTAssertEqual(HardwareInputStatus.text(keyboard: true, mouse: false), "Keyboard connected")
        XCTAssertEqual(HardwareInputStatus.text(keyboard: false, mouse: false), "Nothing connected")
    }
}

private extension CGEventType {
    var isMouse: Bool {
        [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
         .otherMouseDown, .otherMouseUp, .otherMouseDragged, .mouseMoved].contains(self)
    }
}
