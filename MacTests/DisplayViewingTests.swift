import XCTest
import CoreGraphics

/// Display viewing: letterbox mapping, Follow Mouse arbitration, wire/restore
/// rules, and that a view switch never drops or redirects a held drag.
final class DisplayViewingTests: XCTestCase {
    // Main 1512x982 at the origin, an external monitor LEFT of it (negative x),
    // and the phone's virtual display to the right.
    private let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let external = CGRect(x: -2560, y: -458, width: 2560, height: 1440)
    private let phone = CGRect(x: 1512, y: 200, width: 852, height: 393)
    private lazy var bounds: [CGDirectDisplayID: CGRect] = [1: main, 2: external, 3: phone]

    func testWindowPreviewReplyMatchesOnlyTheCurrentWindowList() throws {
        let image = try XCTUnwrap(MacScreenPreview.fixtureImage(width: 80, height: 60))
        let jpeg = try XCTUnwrap(MacScreenPreview.jpeg(image))
        let notes = WindowViewDescriptor(id: "window-7", title: "Notes", app: "Notes", frame: main)
        let batch = try XCTUnwrap(WindowViewPreviews(seq: 9, images: ["window-7": jpeg, "window-8": jpeg]))
        let reply = try JSONDecoder().decode(WindowViewPreviews.self, from: JSONEncoder().encode(batch))
        XCTAssertEqual(reply.matching(WindowViewList(windows: [notes], seq: 9)), ["window-7": jpeg])
        XCTAssertTrue(reply.matching(WindowViewList(windows: [notes], seq: 10)).isEmpty)
        XCTAssertTrue(reply.matching(nil).isEmpty)
    }

    func testWindowPreviewReplyRejectsLargeInvalidAndUnexpectedImages() throws {
        let large = try XCTUnwrap(MacScreenPreview.fixtureImage(width: 320, height: 240))
        let largeJPEG = try XCTUnwrap(MacScreenPreview.jpeg(large))
        let small = try XCTUnwrap(MacScreenPreview.fixtureImage(width: 80, height: 60))
        let jpeg = try XCTUnwrap(MacScreenPreview.jpeg(small))
        XCTAssertNil(WindowViewPreviews(seq: 1, images: ["window-7": largeJPEG]))
        XCTAssertNil(WindowViewPreviews(seq: 1, images: ["window-7": Data(repeating: 1, count: 16 * 1024 + 1)]))
        XCTAssertNil(WindowViewPreviews(seq: 1, images: ["own": jpeg]))
        let invalidWire = Data(#"{"seq":1,"images":{"window-7":"bm90IGFuIGltYWdl"}}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(WindowViewPreviews.self, from: invalidWire))
    }

    // MARK: Mapping

    func testAspectFitLetterboxesAndPillarboxesCentred() {
        let video = CGSize(width: 2556, height: 1179)   // phone panel, ~2.17:1
        let pillar = DisplayViewMapping.aspectFit(display: CGSize(width: 2560, height: 1440), video: video)
        XCTAssertEqual(pillar.height, 1, accuracy: 1e-12)
        XCTAssertEqual(pillar.width, (1179.0 * 2560 / 1440) / 2556, accuracy: 1e-12)
        XCTAssertEqual(pillar.midX, 0.5, accuracy: 1e-12)
        let letter = DisplayViewMapping.aspectFit(display: CGSize(width: 1000, height: 100), video: video)
        XCTAssertEqual(letter.width, 1, accuracy: 1e-12); XCTAssertEqual(letter.midY, 0.5, accuracy: 1e-12)
        XCTAssertEqual(DisplayViewMapping.aspectFit(display: video, video: video), DisplayViewMapping.unit)
        XCTAssertEqual(DisplayViewMapping.aspectFit(display: .zero, video: video), DisplayViewMapping.unit)
        XCTAssertEqual(DisplayViewMapping.aspectFit(display: CGSize(width: CGFloat.nan, height: 1), video: video), DisplayViewMapping.unit)
    }

    func testOwnDisplayMappingIsBitIdenticalToTheLegacyFormula() {
        let own = DisplayViewMapping(displayID: 3)
        for x in stride(from: 0.0, through: 1.0, by: 0.0625) {
            for y in stride(from: 0.0, through: 1.0, by: 0.125) {
                let legacy = CGPoint(x: phone.origin.x + x * phone.width, y: phone.origin.y + y * phone.height)
                XCTAssertEqual(own.globalPoint(x: x, y: y, bounds: phone), legacy)
            }
        }
    }

    func testViewedDisplayMapsThroughPictureWithNegativeOriginAndClampsBars() {
        let content = DisplayViewMapping.aspectFit(display: external.size, video: CGSize(width: 2556, height: 1179))
        let m = DisplayViewMapping(displayID: 2, content: content, own: false, videoPixelsWide: 2556)
        let centre = m.globalPoint(x: 0.5, y: 0.5, bounds: external)
        XCTAssertEqual(centre.x, external.midX, accuracy: 1e-6); XCTAssertEqual(centre.y, external.midY, accuracy: 1e-6)
        XCTAssertEqual(m.globalPoint(x: content.minX, y: 0, bounds: external).x, external.minX, accuracy: 1e-6)
        // A touch in the black bar lands on the nearest edge, never another display.
        XCTAssertEqual(m.globalPoint(x: 0.01, y: 0.5, bounds: external).x, external.minX, accuracy: 1e-9)
        XCTAssertEqual(m.globalPoint(x: 0.99, y: 0.5, bounds: external).x, external.maxX, accuracy: 1e-9)
        // Cursor echo is the exact inverse inside the picture.
        let d = CGPoint(x: 0.3, y: 0.7)
        let back = m.displayNormalized(x: m.videoNormalized(d).x, y: m.videoNormalized(d).y)
        XCTAssertEqual(back.x, d.x, accuracy: 1e-12); XCTAssertEqual(back.y, d.y, accuracy: 1e-12)
    }

    // MARK: Drag continuity through InputInjector

    private func injector(events: @escaping (CGEvent) -> Void, cursor: @escaping () -> CGPoint = { .zero }) -> InputInjector {
        let all = [main, external, phone]
        let map = bounds
        return InputInjector(displayID: 3, boundsProvider: { map[$0] ?? .zero }, cursorProvider: cursor,
                             displaysProvider: { all }, post: events, pixelsWideProvider: { _ in 2556 })
    }

    func testTouchDragSurvivesSwitchAndContinuesOnTheNewDisplay() {
        var events: [CGEvent] = []
        let input = injector(events: { events.append($0) })
        input.handleTouch(phase: "began", x: 0.5, y: 0.5)
        XCTAssertTrue(input.absoluteContactActive)
        let content = DisplayViewMapping.aspectFit(display: external.size, video: CGSize(width: 2556, height: 1179))
        input.setView(DisplayViewMapping(displayID: 2, content: content, own: false, videoPixelsWide: 2556))
        XCTAssertTrue(input.absoluteContactActive, "a view switch never releases the press")
        input.handleTouch(phase: "moved", x: 0.5, y: 0.25)
        input.handleTouch(phase: "ended", x: 0.5, y: 0.25)
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        XCTAssertTrue(phone.contains(events[0].location))
        XCTAssertTrue(external.contains(events[1].location), "the held window follows onto the shown display")
        XCTAssertEqual(events[1].location.x, external.midX, accuracy: 1e-6)
        XCTAssertEqual(events[2].location, events[1].location)
        XCTAssertFalse(input.absoluteContactActive)
    }

    func testTrackpadHoldDragCrossesDisplaysAndSwitchesWithoutRelease() {
        var events: [CGEvent] = []
        var pointer = CGPoint(x: 1500, y: 400)        // on the main display, near the phone's edge
        let input = injector(events: { events.append($0); pointer = $0.location }, cursor: { pointer })
        input.handleTrackpad(action: "dragBegan")
        for _ in 0..<6 { input.handleTrackpad(action: "move", dx: 5, dy: 0) }
        XCTAssertTrue(phone.contains(pointer), "relative motion crosses onto the phone display")
        input.setView(DisplayViewMapping(displayID: 1, content: .init(x: 0.1, y: 0, width: 0.8, height: 1),
                                         own: false, videoPixelsWide: 2556))
        input.handleTrackpad(action: "move", dx: -40, dy: 0)
        input.handleTrackpad(action: "dragEnded")
        let types = events.map(\.type)
        XCTAssertEqual(types.first, .leftMouseDown); XCTAssertEqual(types.last, .leftMouseUp)
        XCTAssertEqual(types.filter { $0 == .leftMouseUp }.count, 1, "no release before the user lets go")
        XCTAssertEqual(types.dropFirst().dropLast().filter { $0 != .leftMouseDragged }.count, 0)
        XCTAssertTrue(main.contains(events.last!.location))
    }

    func testScrollOnViewedDisplayConvertsVideoPixelsThroughThePicture() {
        var events: [CGEvent] = []
        let input = injector(events: { events.append($0) })
        // External 2560pt wide drawn 1278 video pixels wide: 10 px = ~20 pt.
        input.setView(DisplayViewMapping(displayID: 2, content: .init(x: 0.25, y: 0, width: 0.5, height: 1),
                                         own: false, videoPixelsWide: 2556))
        input.handleScroll(dx: 0, dy: 10)
        XCTAssertEqual(events.map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }.reduce(0, +), 20)
        events.removeAll()
        // Back on the own display the original pixel-based conversion applies.
        input.setView(DisplayViewMapping(displayID: 3))
        input.handleScroll(dx: 0, dy: 30)   // 2556 px / 852 pt = 3x
        XCTAssertEqual(events.map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }.reduce(0, +), 10)
    }

    func testPencilFollowsTheViewedDisplay() {
        var events: [CGEvent] = []
        let input = injector(events: { events.append($0) })
        input.setView(DisplayViewMapping(displayID: 1, content: DisplayViewMapping.unit, own: false, videoPixelsWide: 2556))
        input.handlePencil(phase: "down", x: 0.25, y: 0.5, pressure: 0.5, azimuth: 0, altitude: .pi / 2, rotation: 0)
        input.handlePencil(phase: "up", x: 0.25, y: 0.5, pressure: 0, azimuth: 0, altitude: .pi / 2, rotation: 0)
        let down = events.first { $0.type == .leftMouseDown }
        XCTAssertNotNil(down); XCTAssertTrue(main.contains(down!.location))
        input.releaseAll()
    }

    // MARK: Follow Mouse

    private var frames: [(id: DisplayViewID, frame: CGRect)] { [(1, main), (2, external), (3, phone)] }

    func testFollowSwitchesAfterDwellOnceDeepEnough() {
        var arbiter = FollowMouseArbiter()
        XCTAssertNil(arbiter.update(pointer: CGPoint(x: 100, y: 100), displays: frames, viewing: 3, now: 0))
        XCTAssertNil(arbiter.update(pointer: CGPoint(x: 100, y: 100), displays: frames, viewing: 3, now: 0.03))
        XCTAssertEqual(arbiter.update(pointer: CGPoint(x: 100, y: 100), displays: frames, viewing: 3, now: 0.06), 1)
        XCTAssertNil(arbiter.update(pointer: CGPoint(x: 100, y: 100), displays: frames, viewing: 1, now: 0.1))
    }

    func testFollowDoesNotFlapAlongASharedEdge() {
        var arbiter = FollowMouseArbiter()
        var viewing: DisplayViewID = 3, switches = 0
        // Pointer wobbles ±2pt across the main/phone edge for two seconds.
        for i in 0..<120 {
            let x: CGFloat = i % 2 == 0 ? 1510 : 1514
            if let to = arbiter.update(pointer: CGPoint(x: x, y: 400), displays: frames, viewing: viewing, now: Double(i) / 60) {
                viewing = to; switches += 1
            }
        }
        XCTAssertEqual(switches, 0)
    }

    func testFollowSettlesNearAnEdgeAndRespectsMinimumInterval() {
        var arbiter = FollowMouseArbiter()
        // Just 3pt inside the main display: switches only after `settle`.
        XCTAssertNil(arbiter.update(pointer: CGPoint(x: 1509, y: 400), displays: frames, viewing: 3, now: 0))
        XCTAssertNil(arbiter.update(pointer: CGPoint(x: 1509, y: 400), displays: frames, viewing: 3, now: 0.2))
        XCTAssertEqual(arbiter.update(pointer: CGPoint(x: 1509, y: 400), displays: frames, viewing: 3, now: 0.26), 1)
        // Immediately back onto the phone, deep: waits for the minimum interval.
        XCTAssertNil(arbiter.update(pointer: CGPoint(x: 1900, y: 400), displays: frames, viewing: 1, now: 0.32))
        XCTAssertNil(arbiter.update(pointer: CGPoint(x: 1900, y: 400), displays: frames, viewing: 1, now: 0.5))
        XCTAssertEqual(arbiter.update(pointer: CGPoint(x: 1900, y: 400), displays: frames, viewing: 1, now: 0.57), 3)
    }

    func testFollowIgnoresGapsAndNonFinitePointers() {
        var arbiter = FollowMouseArbiter()
        XCTAssertNil(arbiter.update(pointer: CGPoint(x: 5000, y: 5000), displays: frames, viewing: 3, now: 1))
        XCTAssertNil(arbiter.update(pointer: CGPoint(x: CGFloat.nan, y: 0), displays: frames, viewing: 3, now: 2))
        XCTAssertTrue(FollowMouseArbiter.contains(main, CGPoint(x: 0, y: 0)))
        XCTAssertFalse(FollowMouseArbiter.contains(main, CGPoint(x: 1512, y: 0)), "a shared edge belongs to one display")
    }

    // MARK: Wire and restore

    private func state(viewing: String = DisplayViewWire.ownToken, follow: Bool = false) -> DisplayViewState {
        DisplayViewState(displays: [
            .init(id: DisplayViewWire.ownToken, name: "This iPhone", kind: .own, frame: phone, main: false),
            .init(id: "UUID-MAIN", name: "Built-in Retina Display", kind: .builtIn, frame: main, main: true),
            .init(id: "UUID-EXT", name: "LG UltraFine", kind: .external, frame: external, main: false),
        ], viewing: viewing, follow: follow, switching: false, notice: nil, seq: 1)
    }

    func testStateRoundTripsAndKnowsWhenThereIsNothingToSwitch() throws {
        let s = state(viewing: "UUID-EXT", follow: true)
        let decoded = try JSONDecoder().decode(DisplayViewState.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(decoded, s)
        XCTAssertEqual(decoded.viewingDisplay?.name, "LG UltraFine")
        XCTAssertFalse(decoded.viewingOwn); XCTAssertTrue(decoded.hasAlternatives)
        let single = DisplayViewState(displays: [s.displays[0]], viewing: DisplayViewWire.ownToken, follow: false,
                                      switching: false, notice: nil, seq: 1)
        XCTAssertFalse(single.hasAlternatives)
    }

    func testRequestParsingRejectsEmptyAndOversizedInput() {
        XCTAssertEqual(DisplayViewRequest(["type": "displayView", "target": "UUID-EXT"]), DisplayViewRequest(target: "UUID-EXT"))
        XCTAssertEqual(DisplayViewRequest(["type": "displayView", "follow": false]), DisplayViewRequest(follow: false))
        XCTAssertNil(DisplayViewRequest(["type": "displayView"]))
        XCTAssertNil(DisplayViewRequest(["type": "displayView", "target": ""]))
        XCTAssertNil(DisplayViewRequest(["type": "displayView", "target": String(repeating: "x", count: 129)]))
        XCTAssertNil(DisplayViewRequest(["type": "touch", "target": "UUID-EXT"]))
        let object = DisplayViewRequest(target: "UUID-MAIN", restore: true).object
        XCTAssertEqual(DisplayViewRequest(object), DisplayViewRequest(target: "UUID-MAIN", restore: true))
    }

    func testRestorePrefersFollowThenAnAvailableSelectionElseNothing() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "DisplayViewingTests-\(UUID().uuidString)"))
        XCTAssertEqual(DisplayViewPreference.load(defaults), DisplayViewPreference(follow: false, selection: nil))
        XCTAssertNil(DisplayViewPreference.load(defaults).restoreRequest(for: state()))
        DisplayViewPreference(follow: false, selection: "UUID-EXT").save(defaults)
        XCTAssertEqual(DisplayViewPreference.load(defaults).restoreRequest(for: state()), DisplayViewRequest(target: "UUID-EXT", restore: true))
        XCTAssertNil(DisplayViewPreference(follow: false, selection: "UUID-EXT").restoreRequest(for: state(viewing: "UUID-EXT")))
        XCTAssertNil(DisplayViewPreference(follow: false, selection: "UUID-GONE").restoreRequest(for: state()),
                     "a removed monitor falls back to the own display silently")
        DisplayViewPreference(follow: true, selection: nil).save(defaults)
        XCTAssertEqual(DisplayViewPreference.load(defaults).restoreRequest(for: state()), DisplayViewRequest(follow: true, restore: true))
        XCTAssertNil(DisplayViewPreference(follow: true, selection: nil).restoreRequest(for: state(follow: true)))
    }

    func testSecondDisplayStartupDefaultsToOwnDisplayWithFollowMouseOff() {
        let savedFollow = DisplayViewPreference(follow: true, selection: nil)
        let savedMain = DisplayViewPreference(follow: false, selection: "UUID-MAIN")

        // When the Mac already reports the extended display with Follow Mouse off,
        // Second Display does not restore Follow Mouse or another display.
        XCTAssertNil(StreamReceiver.initialDisplayViewRequest(
            for: state(viewing: DisplayViewWire.ownToken, follow: false),
            secondDisplay: true, preference: savedFollow))
        XCTAssertNil(StreamReceiver.initialDisplayViewRequest(
            for: state(viewing: DisplayViewWire.ownToken, follow: false),
            secondDisplay: true, preference: savedMain))

        // If the Mac starts on another display or with Follow Mouse on, Second Display
        // switches back to its own extended display with Follow Mouse off.
        XCTAssertEqual(
            StreamReceiver.initialDisplayViewRequest(
                for: state(viewing: "UUID-MAIN", follow: true),
                secondDisplay: true, preference: savedFollow),
            DisplayViewRequest(target: DisplayViewWire.ownToken, follow: false, restore: true))
        XCTAssertEqual(
            StreamReceiver.initialDisplayViewRequest(
                for: state(viewing: DisplayViewWire.ownToken, follow: true),
                secondDisplay: true, preference: savedFollow),
            DisplayViewRequest(follow: false, restore: true))
        XCTAssertEqual(
            StreamReceiver.initialDisplayViewRequest(
                for: state(viewing: "UUID-MAIN", follow: false),
                secondDisplay: true, preference: savedMain),
            DisplayViewRequest(target: DisplayViewWire.ownToken, restore: true))

        // Regular Remote Control keeps restoring saved preferences as before.
        XCTAssertEqual(
            StreamReceiver.initialDisplayViewRequest(
                for: state(viewing: DisplayViewWire.ownToken, follow: false),
                secondDisplay: false, preference: savedFollow),
            DisplayViewRequest(follow: true, restore: true))
        XCTAssertEqual(
            StreamReceiver.initialDisplayViewRequest(
                for: state(viewing: DisplayViewWire.ownToken, follow: false),
                secondDisplay: false, preference: savedMain),
            DisplayViewRequest(target: "UUID-MAIN", restore: true))
    }

    // MARK: Keyboard focus region (AX field → video frame)

    func testFocusRegionOnOwnDisplayIsUnchangedFromLegacyNormalization() {
        let own = DisplayViewMapping(displayID: 3)
        let field = CGRect(x: phone.minX + 100, y: phone.minY + 50, width: 200, height: 30)
        let r = own.videoRegion(global: field, bounds: phone)!
        XCTAssertEqual(r.minX, 100 / phone.width, accuracy: 1e-12); XCTAssertEqual(r.minY, 50 / phone.height, accuracy: 1e-12)
        XCTAssertEqual(r.width, 200 / phone.width, accuracy: 1e-12); XCTAssertEqual(r.height, 30 / phone.height, accuracy: 1e-12)
    }

    func testFocusRegionOnSwitchedLetterboxedDisplayWithNegativeOrigin() {
        let content = DisplayViewMapping.aspectFit(display: external.size, video: CGSize(width: 2556, height: 1179))
        let m = DisplayViewMapping(displayID: 2, content: content, own: false, videoPixelsWide: 2556)
        let field = CGRect(x: external.midX - 100, y: external.midY - 20, width: 200, height: 40)
        let r = m.videoRegion(global: field, bounds: external)!
        XCTAssertEqual(r.midX, 0.5, accuracy: 1e-9); XCTAssertEqual(r.midY, 0.5, accuracy: 1e-9)
        XCTAssertEqual(r.width, 200 / external.width * content.width, accuracy: 1e-12)
        XCTAssertGreaterThanOrEqual(r.minX, content.minX); XCTAssertLessThanOrEqual(r.maxX, content.maxX)
        // Partly off the shown display: clipped; fully off: nil (no zoom to a hidden field).
        let edge = m.videoRegion(global: CGRect(x: external.minX - 50, y: external.minY, width: 100, height: 20), bounds: external)!
        XCTAssertEqual(edge.minX, content.minX, accuracy: 1e-12)
        XCTAssertNil(m.videoRegion(global: CGRect(x: main.minX + 10, y: 10, width: 50, height: 20), bounds: external))
        XCTAssertNil(m.videoRegion(global: field, bounds: .zero))
    }
}

/// Single-window viewing: wire tokens, frame geometry from SCK metadata,
/// switch confirmation, and fail-closed input routing to the shown window.
final class WindowViewingTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 2056, height: 1329)
    // Measured with SCK (desktop-independent window, 1280x720 output): a
    // 400x332 pt window is drawn top-left, contentRect 433.7x360 pt at scale 2.
    private let window = CGRect(x: 200, y: 797, width: 400, height: 332)
    private let targetPID: Int32 = 501
    private var target: WindowViewTarget { WindowViewTarget(id: 77, pid: targetPID, frame: window) }
    private var picture: CGRect {
        WindowFrameGeometry.content(contentRect: CGRect(x: 0, y: 0, width: 433.73494148254395, height: 360.0000014305115),
                                    scaleFactor: 2, buffer: CGSize(width: 1280, height: 720))!
    }
    private var mapping: DisplayViewMapping {
        DisplayViewMapping(displayID: 1, content: picture, own: false, videoPixelsWide: 1280, window: target)
    }

    func testWindowTokensRoundTripAndRejectDisplayTokens() {
        XCTAssertEqual(WindowViewWire.token(77), "window-77")
        XCTAssertEqual(WindowViewWire.windowID("window-77"), 77)
        for bad in ["window-", "window-0", "window-x1", "window--3", DisplayViewWire.ownToken, "37D8832A-2D66-02CA-B9F7-8F30A301B230", "77"] {
            XCTAssertNil(WindowViewWire.windowID(bad), bad)
        }
        // A window pick is an ordinary displayView target, so old wire parsing holds.
        XCTAssertEqual(DisplayViewRequest(DisplayViewRequest(target: "window-77").object)?.target, "window-77")
    }

    func testFrameGeometryNormalizesTopLeftAnchoredPicture() {
        XCTAssertEqual(picture.minX, 0); XCTAssertEqual(picture.minY, 0)
        XCTAssertEqual(picture.width, 433.73494148254395 * 2 / 1280, accuracy: 1e-9)
        XCTAssertEqual(picture.height, 1, accuracy: 1e-6)
        XCTAssertNil(WindowFrameGeometry.content(contentRect: .zero, scaleFactor: 2, buffer: CGSize(width: 1280, height: 720)))
        XCTAssertNil(WindowFrameGeometry.content(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), scaleFactor: .nan,
                                                 buffer: CGSize(width: 1280, height: 720)))
        XCTAssertNil(WindowFrameGeometry.content(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), scaleFactor: 2, buffer: .zero))
        XCTAssertFalse(WindowFrameGeometry.changed(window, window.offsetBy(dx: 0.1, dy: 0), tolerance: 0.25))
        XCTAssertTrue(WindowFrameGeometry.changed(window, window.offsetBy(dx: 300, dy: -100), tolerance: 0.25))
    }

    func testTouchMapsIntoTheWindowAndFollowsItsMove() {
        let m = mapping
        XCTAssertEqual(m.bounds(display: { _ in self.main }), window)
        // Centre of the picture -> centre of the window, not of the display.
        let centre = m.globalPoint(x: picture.midX, y: picture.midY, bounds: m.bounds(display: { _ in self.main }))
        XCTAssertEqual(centre.x, window.midX, accuracy: 1e-6); XCTAssertEqual(centre.y, window.midY, accuracy: 1e-6)
        // Taps in the unused part of the frame clamp to the window edge.
        let outside = m.globalPoint(x: 0.95, y: 0.5, bounds: window)
        XCTAssertEqual(outside.x, window.maxX, accuracy: 1e-6)
        var moved = m; moved.window?.frame = window.offsetBy(dx: 300, dy: -100)
        let after = moved.globalPoint(x: picture.midX, y: picture.midY, bounds: moved.bounds(display: { _ in self.main }))
        XCTAssertEqual(after.x, window.midX + 300, accuracy: 1e-6); XCTAssertEqual(after.y, window.midY - 100, accuracy: 1e-6)
        // Without a window the display bounds still apply, unchanged.
        XCTAssertEqual(DisplayViewMapping(displayID: 1).bounds(display: { _ in self.main }), main)
    }

    func testWindowSwitchIsConfirmedBySizeEvenIfItMovedButNeverByTheOldDisplay() {
        var gate = SourceConfirmationGate()
        gate.arm(window, sizeOnly: true)
        XCTAssertEqual(gate.evaluate(screenRect: nil), .drop, "missing metadata never confirms")
        XCTAssertEqual(gate.evaluate(screenRect: main), .drop, "a stale display frame")
        XCTAssertEqual(gate.evaluate(screenRect: window.insetBy(dx: -4, dy: 0)), .drop, "another size")
        XCTAssertEqual(gate.evaluate(screenRect: window.offsetBy(dx: 120, dy: 40)), .confirm, "moved while switching")
        XCTAssertFalse(gate.armed)
        gate.arm(main)
        XCTAssertEqual(gate.evaluate(screenRect: main.offsetBy(dx: 10, dy: 0)), .drop, "displays still match exactly")
    }

    func testSequencerSwitchesBetweenWindowAndDisplayAndRevertsAFailedWindow() {
        var s = ViewSourceSequencer<ViewSource>(confirmed: .display(1))
        XCTAssertEqual(s.request(.window(77)), .window(77))
        XCTAssertNil(s.request(.display(1)), "queued behind the window")
        XCTAssertEqual(s.finish(.window(77), success: true), .display(1), "switching back to the display runs next")
        XCTAssertEqual(s.confirmed, .window(77))
        XCTAssertNil(s.finish(.display(1), success: true)); XCTAssertEqual(s.confirmed, .display(1))
        XCTAssertNil(s.request(.display(1)), "already showing")
        XCTAssertEqual(s.request(.window(78)), .window(78))
        XCTAssertEqual(s.finish(.window(78), success: false), .display(1), "a vanished window re-applies the verified display")
        XCTAssertTrue(s.reverting)
    }

    func testGateAdmitsOnlyTheShownWindow() {
        let point = CGPoint(x: window.midX, y: window.midY)
        let shown = WindowControlGate.Window(id: 77, pid: targetPID, frame: window)
        let other = WindowControlGate.Window(id: 90, pid: 900, frame: window.insetBy(dx: 50, dy: 50))
        let sameAppWindow = WindowControlGate.Window(id: 91, pid: targetPID, frame: window.insetBy(dx: 40, dy: 40))
        XCTAssertTrue(WindowControlGate.admitsPress(at: point, target: target, windows: [shown]))
        XCTAssertFalse(WindowControlGate.admitsPress(at: point, target: target, windows: [other, shown]), "covered by another app")
        XCTAssertTrue(WindowControlGate.admitsPress(at: CGPoint(x: window.minX + 5, y: window.minY + 5), target: target,
                                                    windows: [other, shown]), "an uncovered part still works")
        XCTAssertFalse(WindowControlGate.admitsPress(at: point, target: target, windows: [sameAppWindow, shown]))
        XCTAssertFalse(WindowControlGate.admitsPress(at: point, target: target, windows: [sameAppWindow]), "closed, minimized or another Space")
        XCTAssertFalse(WindowControlGate.admitsPress(at: CGPoint(x: CGFloat.nan, y: 0), target: target, windows: [shown]))
        XCTAssertTrue(WindowControlGate.admitsKeys(frontmost: targetPID, target: target, windows: [shown]))
        XCTAssertFalse(WindowControlGate.admitsKeys(frontmost: targetPID, target: target, windows: [sameAppWindow, shown]))
        XCTAssertFalse(WindowControlGate.admitsKeys(frontmost: targetPID, target: target, windows: []))
        XCTAssertFalse(WindowControlGate.admitsKeys(frontmost: 900, target: target, windows: [other, shown]))
    }

    private func injector(events: @escaping (CGEvent) -> Void, windows: @escaping () -> [WindowControlGate.Window],
                          frontmost: @escaping () -> Int32? = { 501 }, cursor: @escaping () -> CGPoint = { .zero }) -> InputInjector {
        let main = self.main
        return InputInjector(displayID: 1, boundsProvider: { _ in main }, cursorProvider: cursor, displaysProvider: { [main] },
                             post: events, pixelsWideProvider: { _ in 4112 }, windows: windows, frontmostPID: frontmost)
    }

    func testInjectorRoutesPressesToTheWindowAndFailsClosed() {
        var events: [CGEvent] = []
        var windows = [WindowControlGate.Window(id: 77, pid: targetPID, frame: window)]
        var refusals = 0
        let input = injector(events: { events.append($0) }, windows: { windows })
        input.onWindowRefused = { refusals += 1 }
        input.setView(mapping)
        input.handleTouch(phase: "began", x: picture.midX, y: picture.midY)
        input.handleTouch(phase: "ended", x: picture.midX, y: picture.midY)
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseUp])
        XCTAssertEqual(events[0].location.x, window.midX, accuracy: 0.5); XCTAssertEqual(events[0].location.y, window.midY, accuracy: 0.5)
        XCTAssertEqual(refusals, 0)

        // Another app's window now covers it: no press, the owner is asked to raise it.
        events.removeAll()
        windows.insert(WindowControlGate.Window(id: 90, pid: 900, frame: window), at: 0)
        input.handleTouch(phase: "began", x: picture.midX, y: picture.midY)
        input.handleTouch(phase: "ended", x: picture.midX, y: picture.midY)
        XCTAssertTrue(events.allSatisfy { $0.type != .leftMouseDown && $0.type != .leftMouseUp }, "nothing pressed on the covering window")
        XCTAssertEqual(refusals, 1)
        XCTAssertFalse(input.absoluteContactActive)

        // The window vanished: still nothing is pressed anywhere.
        windows = []
        input.handlePencil(phase: "down", x: picture.midX, y: picture.midY, pressure: 0.5, azimuth: 0, altitude: .pi / 2, rotation: 0)
        input.handleTrackpad(action: "click")
        XCTAssertTrue(events.allSatisfy { $0.type != .leftMouseDown }, "pencil and trackpad clicks fail closed too")
        XCTAssertEqual(refusals, 3)

        // Back on a display: the gate is gone and input behaves as before.
        events.removeAll()
        input.setView(DisplayViewMapping(displayID: 1, content: DisplayViewMapping.unit, own: false, videoPixelsWide: 1280))
        input.handleTouch(phase: "began", x: 0.5, y: 0.5)
        input.handleTouch(phase: "ended", x: 0.5, y: 0.5)
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseUp])
        XCTAssertEqual(events[0].location, CGPoint(x: main.midX, y: main.midY))
    }

    func testKeysReachOnlyTheShownWindowAndReleasesAlwaysPass() {
        var events: [CGEvent] = []
        var front: Int32? = 501
        let shown = WindowControlGate.Window(id: 77, pid: targetPID, frame: window)
        let input = injector(events: { events.append($0) }, windows: { [shown] }, frontmost: { front })
        input.setView(mapping)
        let text = KeyboardCommand(sequence: 1, focus: "f", action: .text, text: "a")
        XCTAssertTrue(input.handleKeyboard(text, to: 501, post: { events.append($0) }, secureInput: { false }))
        XCTAssertFalse(input.handleKeyboard(text, to: 900, post: { events.append($0) }, secureInput: { false }),
                       "focus moved to another app")
        XCTAssertEqual(events.count, 2, "one down/up pair, from the admitted command only")
        events.removeAll()
        XCTAssertTrue(input.handleHardware(.key(usage: 4, down: true, isRepeat: false)))
        front = 900
        XCTAssertTrue(input.handleHardware(.key(usage: 4, down: false, isRepeat: false)), "a held key is still released")
        XCTAssertFalse(input.handleHardware(.key(usage: 5, down: true, isRepeat: false)))
        XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp])
        XCTAssertFalse(input.handleGestureShortcut(TrackpadShortcut(key: 48, modifiers: TrackpadShortcut.command),
                                                   post: { events.append($0) }, secureInput: false),
                       "system shortcuts don't run while one window is shown")
    }

    func testStateCarriesTheShownWindowAndOldPayloadsStillDecode() throws {
        let descriptor = WindowViewDescriptor(id: "window-77", title: "Notes", app: "Notes", frame: window)
        let s = DisplayViewState(displays: [DisplayViewDescriptor(id: DisplayViewWire.ownToken, name: "Main", kind: .builtIn, frame: main, main: true)],
                                 viewing: "window-77", follow: false, switching: false, notice: nil, seq: 3,
                                 content: picture, window: descriptor)
        let decoded = try JSONDecoder().decode(DisplayViewState.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(decoded, s); XCTAssertNil(decoded.viewingDisplay, "no display row is selected")
        let legacy = #"{"displays":[],"viewing":"own","follow":false,"switching":false,"seq":1}"#
        XCTAssertNil(try JSONDecoder().decode(DisplayViewState.self, from: Data(legacy.utf8)).window)
        let list = WindowViewList(windows: [descriptor], seq: 2)
        XCTAssertEqual(try JSONDecoder().decode(WindowViewList.self, from: JSONEncoder().encode(list)), list)
    }
}
