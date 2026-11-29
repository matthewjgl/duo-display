import XCTest
import SwiftUI

@MainActor final class SessionControlPanelTests: XCTestCase {
    /// A session where the Mac and this device offer everything.
    private var everything: SessionPanelFacts {
        var facts = SessionPanelFacts()
        facts.macName = "Studio MacBook Pro"
        facts.latencyMs = 18
        facts.fps = 60
        facts.mbps = 22.4
        facts.route = SessionRouteLabel(phase: .streaming(.remote), desktopRoute: .awayFromHome, path: .direct)
        facts.keyboard = .init(visible: false, canShow: true)
        facts.trackpadSupported = true
        facts.inputMode = .trackpad
        facts.deskMode = false
        facts.displays = .init(follow: true)
        facts.zoom = 1
        facts.matchMacResolution = true
        facts.privacyScreen = false
        facts.stats = false
        facts.clipboardSync = true
        facts.audioLevel = 0.6
        facts.frameCapture = true
        facts.macActions = Set(MacAction.allCases)
        return facts
    }

    func testEveryControlShowsWhenTheSessionOffersIt() {
        let snapshot = SessionPanelSnapshot(everything)
        XCTAssertEqual(SessionControl.allCases.filter { snapshot.state($0) == .hidden }, [])
        XCTAssertEqual(snapshot.state(.inputMode), .mode(.trackpad))
        XCTAssertEqual(snapshot.state(.volume), .level(0.6))
        XCTAssertEqual(snapshot.state(.followMouse), .on)
        XCTAssertEqual(snapshot.state(.clipboard), .on)
        XCTAssertEqual(snapshot.state(.privacyScreen), .off)
    }

    func testControlsAreHiddenWhenTheirCapabilityIsAbsent() {
        var facts = everything
        facts.macActions = []
        facts.trackpadSupported = false
        facts.audioLevel = nil
        facts.keyboard = nil
        facts.deskMode = nil
        facts.displays = nil
        facts.matchMacResolution = nil
        facts.privacyScreen = nil
        facts.frameCapture = false
        let snapshot = SessionPanelSnapshot(facts)
        for control in [SessionControl.missionControl, .lockMac, .inputMode, .volume, .keyboard, .deskMode,
                        .displays, .followMouse, .fitMode, .privacyScreen, .screenshot, .copyText] {
            XCTAssertEqual(snapshot.state(control), .hidden, "\(control)")
        }
        // An old Mac leaves no empty Mac group behind.
        XCTAssertFalse(SessionPanelLayout.lines(snapshot, columns: 5).joined().contains { $0.group == .mac })
        for control in [SessionControl.disconnect, .viewOnly, .zoom, .stats, .clipboard, .diagnostics, .help, .settings] {
            XCTAssertNotEqual(snapshot.state(control), .hidden, "\(control)")
        }
    }

    func testMacActionsShowOnlyThoseTheMacOffers() {
        var facts = everything
        facts.macActions = [.missionControl]
        let snapshot = SessionPanelSnapshot(facts)
        XCTAssertNotEqual(snapshot.state(.missionControl), .hidden)
        XCTAssertEqual(snapshot.state(.lockMac), .hidden)
    }

    func testTrackpadSwitchFollowsTrackpadSupportAndDeskMode() {
        var facts = everything
        facts.trackpadSupported = false
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.inputMode), .hidden)
        facts.trackpadSupported = true
        facts.deskMode = true
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.inputMode), .hidden)
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.deskMode), .on)
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.fitMode), .disabled(reason: "Unavailable in Desk Mode."))
    }

    func testKeyboardIsDisabledUntilTheMacHasATextField() {
        var facts = everything
        facts.keyboard = .init(visible: false, canShow: false)
        guard case .disabled = SessionPanelSnapshot(facts).state(.keyboard) else { return XCTFail("keyboard should be disabled") }
        facts.keyboard = .init(visible: true, canShow: false)
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.keyboard), .on)
        facts.keyboard = .init(visible: false, canShow: true)
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.keyboard), .off)
        facts.viewOnly = true
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.keyboard), .disabled(reason: "Turn off View Only to type."))
    }

    func testConnectionQualityThresholds() {
        XCTAssertNil(ConnectionQuality(latencyMs: nil))
        XCTAssertNil(ConnectionQuality(latencyMs: 0))
        XCTAssertNil(ConnectionQuality(latencyMs: .nan))
        XCTAssertEqual(ConnectionQuality(latencyMs: 4), .excellent)
        XCTAssertEqual(ConnectionQuality(latencyMs: 29.9), .excellent)
        XCTAssertEqual(ConnectionQuality(latencyMs: 30), .good)
        XCTAssertEqual(ConnectionQuality(latencyMs: 59.9), .good)
        XCTAssertEqual(ConnectionQuality(latencyMs: 60), .fair)
        XCTAssertEqual(ConnectionQuality(latencyMs: 119.9), .fair)
        XCTAssertEqual(ConnectionQuality(latencyMs: 120), .poor)
        XCTAssertEqual(ConnectionQuality(latencyMs: 900), .poor)
        XCTAssertEqual(ConnectionQuality.excellent.title, "Excellent")
        XCTAssertEqual(ConnectionQuality.poor.title, "Poor")
    }

    func testStatsLineOmitsUnknownParts() {
        var facts = everything
        XCTAssertEqual(SessionPanelSnapshot(facts).statsLine, "18 ms · 60 fps · 22.4 Mbps")
        facts.latencyMs = nil
        facts.mbps = nil
        XCTAssertEqual(SessionPanelSnapshot(facts).statsLine, "60 fps")
        facts.fps = nil
        XCTAssertNil(SessionPanelSnapshot(facts).statsLine)
        XCTAssertNil(SessionPanelSnapshot(facts).quality)
    }

    func testRouteLabelNamesTheLinkAndTheRemotePath() {
        XCTAssertEqual(SessionRouteLabel(phase: .streaming(.wifi), desktopRoute: nil, path: nil).title, "Wi-Fi")
        XCTAssertEqual(SessionRouteLabel(phase: .streaming(.usb), desktopRoute: nil, path: nil).title, "USB")
        XCTAssertEqual(SessionRouteLabel(phase: .streaming(.remote), desktopRoute: .awayFromHome, path: .relay).title, "Away from Home · Relay")
        XCTAssertEqual(SessionRouteLabel(phase: .streaming(.remote), desktopRoute: .awayFromHome, path: .direct).title, "Away from Home · Direct")
        XCTAssertEqual(SessionRouteLabel(phase: .streaming(.remote), desktopRoute: .usb, path: .usb).title, "USB")
        XCTAssertEqual(SessionRouteLabel(phase: .streaming(.remote), desktopRoute: nil, path: .connecting).title, "Away from Home")
    }

    func testZoomStepsCycleThroughFixedLevels() {
        XCTAssertEqual(SessionZoom.next(after: 1), 1.5)
        XCTAssertEqual(SessionZoom.next(after: 1.5), 2)
        XCTAssertEqual(SessionZoom.next(after: 2), 3)
        XCTAssertEqual(SessionZoom.next(after: 3), 1)
        // A pinch between steps goes to the next step up, and past the last back to 1x.
        XCTAssertEqual(SessionZoom.next(after: 1.2), 1.5)
        XCTAssertEqual(SessionZoom.next(after: 1.4999), 2)
        XCTAssertEqual(SessionZoom.next(after: 4.5), 1)
        XCTAssertEqual(SessionZoom.label(1), "1×")
        XCTAssertEqual(SessionZoom.label(1.5), "1.5×")
        XCTAssertEqual(SessionZoom.label(2.04), "2×")
        var facts = everything
        facts.zoom = 1.5
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.zoom), .value("1.5×", active: true))
        facts.zoom = 1
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.zoom), .value("1×", active: false))
    }

    func testLayoutKeepsGroupOrderAndFitsColumns() {
        let snapshot = SessionPanelSnapshot(everything)
        for columns in 2...9 {
            let lines = SessionPanelLayout.lines(snapshot, columns: columns)
            XCTAssertEqual(lines.joined().map(\.group), SessionControl.Group.allCases)
            XCTAssertEqual(lines.joined().flatMap { $0.rows.joined() }, SessionControl.allCases)
            for line in lines {
                XCTAssertLessThanOrEqual(line.map(\.width).reduce(0, +), columns)
                for row in line.flatMap(\.rows) {
                    XCTAssertLessThanOrEqual(row.map(\.span).reduce(0, +), columns)
                }
            }
        }
    }

    // MARK: - macAction wire message

    func testMacActionParsesOnlyTheAllowlist() {
        XCTAssertEqual(MacAction(["type": "macAction", "action": "missionControl"]), .missionControl)
        XCTAssertEqual(MacAction(["type": "macAction", "action": "lock"]), .lock)
        XCTAssertNil(MacAction(["type": "macAction", "action": "shutdown"]))
        XCTAssertNil(MacAction(["type": "macAction", "action": "Lock"]))
        XCTAssertNil(MacAction(["type": "macAction"]))
        XCTAssertNil(MacAction(["type": "macAction", "action": 1]))
        XCTAssertNil(MacAction(["type": "power", "action": "lock"]))
        XCTAssertNil(MacAction([:]))
        let message = try! JSONSerialization.data(withJSONObject: MacAction.lock.message)
        let decoded = try! XCTUnwrap(JSONSerialization.jsonObject(with: message) as? [String: Any])
        XCTAssertEqual(MacAction(decoded), .lock)
    }

    func testMacSideGateRequiresAuthorizedRelativeInputAndRateLimits() {
        let mission: [String: Any] = ["type": "macAction", "action": "missionControl"]
        var gate = MacActionAdmission()
        XCTAssertNil(gate.admit(mission, authorized: false, now: 10))
        XCTAssertEqual(gate.admit(mission, authorized: true, now: 10), .missionControl)
        XCTAssertNil(gate.admit(["type": "macAction", "action": "lock"], authorized: true, now: 10.5))
        XCTAssertEqual(gate.admit(["type": "macAction", "action": "lock"], authorized: true, now: 11), .lock)
        XCTAssertNil(gate.admit(["type": "macAction", "action": "reboot"], authorized: true, now: 20))
        XCTAssertNil(gate.admit(["type": "macAction", "action": "lock"], authorized: true, now: .nan))
        // A refused request does not use up the next second.
        var fresh = MacActionAdmission()
        XCTAssertNil(fresh.admit(mission, authorized: false, now: 30))
        XCTAssertEqual(fresh.admit(mission, authorized: true, now: 30.1), .missionControl)
    }

    func testWelcomeAdvertisesMacActionsOnlyWhenAuthorized() throws {
        func welcome(_ field: String) throws -> [String: Any] {
            let json = "{\"type\":\"welcome\",\"pv\":8,\"min\":1,\"trackpad\":true\(field)}"
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }
        XCTAssertEqual(MacAction.offered(by: try welcome(MacAction.welcomeField(authorized: true))), Set(MacAction.allCases))
        XCTAssertEqual(MacAction.offered(by: try welcome(MacAction.welcomeField(authorized: false))), [])
        // Mac build 35 and older send no list.
        XCTAssertEqual(MacAction.offered(by: try welcome("")), [])
        XCTAssertEqual(MacAction.offered(by: try welcome(",\"macActions\":[\"lock\",\"selfDestruct\",3]")), [.lock])
        XCTAssertEqual(MacAction.offered(by: try welcome(",\"macActions\":\"lock\"")), [])
    }

    func testLockPostsTheStandardControlCommandQChord() {
        let injector = InputInjector(displayID: 1, post: { _ in XCTFail("no pointer input") })
        var events: [CGEvent] = []
        XCTAssertFalse(injector.postLockScreenShortcut(post: { events.append($0) }, secureInput: true))
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(injector.postLockScreenShortcut(post: { events.append($0) }, secureInput: false))
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [12, 12])
        XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp])
        for event in events {
            XCTAssertEqual(event.flags.intersection([.maskControl, .maskCommand, .maskShift, .maskAlternate]),
                           [.maskControl, .maskCommand])
        }
    }

    // MARK: - Previews

    func testPanelRendersAtDuoSizes() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let root = repo.appendingPathComponent("build/session-panel-20261127/previews")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var wifi = everything
        wifi.route = SessionRouteLabel(phase: .streaming(.wifi), desktopRoute: nil, path: nil)
        wifi.matchMacResolution = nil
        wifi.privacyScreen = nil
        wifi.deskMode = nil
        var inner = everything
        inner.deskMode = false
        inner.zoom = 1.5
        var oldMac = SessionPanelFacts()
        oldMac.macName = "Mac mini"
        oldMac.latencyMs = 74
        oldMac.fps = 48
        oldMac.route = SessionRouteLabel(phase: .streaming(.wifi), desktopRoute: nil, path: nil)
        oldMac.frameCapture = true
        // The Duo front screen keeps a status and camera column on the right
        // as safe area; the bubble docks at the screen edge inside it.
        let examples: [(String, CGFloat, CGFloat, DynamicTypeSize, SessionPanelFacts, CGFloat)] = [
            ("front", 466, 678, .large, wifi, 86),
            ("front-remote", 466, 678, .large, everything, 86),
            ("inner-portrait", 669, 951, .large, inner, 0),
            ("inner-landscape", 951, 669, .large, inner, 0),
            ("front-old-mac", 466, 678, .large, oldMac, 86),
            ("front-accessibility", 466, 678, .accessibility3, wifi, 86),
            ("front-accessibility-full", 466, 2600, .accessibility3, wifi, 86),
        ]
        for (name, width, height, type, facts, column) in examples {
            let bubble = CGRect(x: width - 48, y: min(height, 678) * 0.68 - 24, width: 48, height: 48)
            let panel = SessionControlPanel(snapshot: SessionPanelSnapshot(facts), avoiding: bubble,
                                            perform: { _, _ in }, close: {})
            let screen = ZStack(alignment: .topLeading) {
                PreviewDesktop()
                panel.safeAreaInset(edge: .trailing, spacing: 0) { Color.clear.frame(width: column) }
                PreviewBubble().position(x: bubble.midX + 5, y: bubble.midY)
            }
            try renderHosted(screen.environment(\.dynamicTypeSize, type),
                             size: CGSize(width: width, height: height), to: root.appendingPathComponent(name + ".png"))
        }
    }

    /// ImageRenderer leaves ScrollView content blank; a hosting view draws it.
    private func renderHosted<V: View>(_ view: V, size: CGSize, to url: URL) throws {
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}

/// The session bubble as it sits docked on the right edge.
private struct PreviewBubble: View {
    var body: some View {
        ZStack {
            Circle().fill(Color(red: 0.08, green: 0.16, blue: 0.23).opacity(0.8))
            Circle().strokeBorder(Color(red: 0.68, green: 0.91, blue: 1).opacity(0.7), lineWidth: 1)
            Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).foregroundColor(.white)
        }
        .frame(width: 38, height: 38)
    }
}

/// A stand-in for the streamed desktop as the panel's material shows it:
/// already soft, because offscreen macOS rendering drops blur filters.
private struct PreviewDesktop: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.16, green: 0.30, blue: 0.52), Color(red: 0.42, green: 0.25, blue: 0.48)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Color.white.opacity(0.55), .clear], center: UnitPoint(x: 0.3, y: 0.22),
                           startRadius: 0, endRadius: 220)
            RadialGradient(colors: [Color.black.opacity(0.5), .clear], center: UnitPoint(x: 0.68, y: 0.62),
                           startRadius: 0, endRadius: 260)
        }
    }
}
