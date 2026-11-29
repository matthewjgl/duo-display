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
