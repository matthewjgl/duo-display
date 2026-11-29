import XCTest

final class RemoteDisplaySizingTests: XCTestCase {
    private let wide = RemoteDisplayModeCandidate(width: 2560, height: 1440, refreshRate: 60)
    private let portrait = RemoteDisplayModeCandidate(width: 1200, height: 2600, refreshRate: 60)
    private let landscape = RemoteDisplayModeCandidate(width: 2600, height: 1200, refreshRate: 60)

    func testSelectsSupportedShapeInEitherOrientation() {
        let modes = [wide, portrait, landscape]
        XCTAssertEqual(RemoteDisplayModeCandidate.choose(current: wide, available: modes,
                                                         panel: .init(width: 1200, height: 2600)), 1)
        XCTAssertEqual(RemoteDisplayModeCandidate.choose(current: wide, available: modes,
                                                         panel: .init(width: 2600, height: 1200)), 2)
    }

    func testRetainsAnAlreadyMatchingModeAndRejectsUnsupportedAspect() {
        XCTAssertNil(RemoteDisplayModeCandidate.choose(current: wide, available: [.init(width: 1920, height: 1080, refreshRate: 60)],
                                                       panel: .init(width: 1920, height: 1080)))
        XCTAssertNil(RemoteDisplayModeCandidate.choose(current: wide, available: [wide, landscape],
                                                       panel: .init(width: 1200, height: 2600)))
    }

    func testSelectsClosestResolutionThenRetainsRefreshRate() {
        let modes = [RemoteDisplayModeCandidate(width: 1300, height: 600, refreshRate: 60),
                     RemoteDisplayModeCandidate(width: 2600, height: 1200, refreshRate: 30), landscape]
        XCTAssertEqual(RemoteDisplayModeCandidate.choose(current: wide, available: modes,
                                                         panel: .init(width: 2600, height: 1200)), 2)
    }

    func testDeviceFillKeepsSourceShapeAndBoundsOffscreenPixels() {
        let source = PixelSize(width: 3840, height: 2160)
        let portraitPanel = PixelSize(width: 1200, height: 2600)
        let target = VideoStreamConfiguration.remotePresentationLimit(source: source, panel: portraitPanel)
        XCTAssertGreaterThan(target.width, portraitPanel.width, "the portrait crop keeps more source detail")
        XCTAssertLessThanOrEqual(Double(target.width * target.height),
                                 1.35 * Double(portraitPanel.width * portraitPanel.height))
        XCTAssertEqual(Double(target.width) / Double(target.height), 16.0 / 9, accuracy: 0.002)
        XCTAssertEqual(VideoStreamConfiguration.remotePresentationLimit(source: source, panel: .init(width: 1920, height: 1080)),
                       PixelSize(width: 1920, height: 1080))
        XCTAssertEqual(VideoStreamConfiguration.remotePresentationLimit(source: .init(width: 800, height: 600),
                                                                                   panel: portraitPanel),
                       PixelSize(width: 800, height: 600))
    }

    func testOlderReceiverDoesNotRequestDesktopModeChanges() throws {
        let legacy = Data(#"{"pixelsWide":1200,"pixelsHigh":2600,"scale":3,"session":"remote"}"#.utf8)
        let current = Data(#"{"pixelsWide":1200,"pixelsHigh":2600,"scale":3,"session":"remote","remoteMatchesDisplay":true}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(PhoneInfo.self, from: legacy).remoteMatchesDisplay)
        XCTAssertEqual(try JSONDecoder().decode(PhoneInfo.self, from: current).remoteMatchesDisplay, true)
    }

    func testRemoteAutoRaisesTheDesktopRasterAndLowKeepsTheReducedRaster() throws {
        let source = PixelSize(width: 2784, height: 1800)
        let capabilities = [VideoCapability(codec: "hevc", maxWidth: 3000, maxHeight: 3000, maxFrameRate: 60)]
        func selected(_ preset: PhoneStreamingOptions.Quality?) throws -> VideoStreamConfiguration {
            try .make(source: source, quality: .remote(for: preset), codec: "hevc", receiverCapabilities: capabilities)
        }
        XCTAssertEqual(try selected(nil), try selected(.auto))
        XCTAssertEqual(try selected(.auto).encodedSize, source)
        XCTAssertEqual(try selected(.auto).bitrate, 18_000_000)
        XCTAssertEqual(try selected(.balanced).encodedSize, PixelSize(width: 2088, height: 1350))
        XCTAssertEqual(try selected(.balanced).bitrate, 10_000_000)
        XCTAssertEqual(try selected(.low).encodedSize, PixelSize(width: 1392, height: 900))
        XCTAssertEqual(try selected(.high).encodedSize, source)
        XCTAssertEqual(try selected(.ultra).encodedSize, source)
    }

    func testAutoSharpensRecordedInnerDisplayWithDecoderLimits() throws {
        let source = PixelSize(width: 4112, height: 2658)
        let panel = PixelSize(width: 2670, height: 1878)
        let caps = [VideoCapability(codec: "hevc", maxWidth: 2670, maxHeight: 2670, maxFrameRate: 60)]
        let selected = try VideoStreamConfiguration.make(source: source,
            quality: .remote(for: .auto), codec: "hevc", receiverCapabilities: caps,
            presentable: VideoStreamConfiguration.remotePresentationLimit(source: source, panel: panel))
        XCTAssertEqual(selected.encodedSize.width, 2670)
        XCTAssertGreaterThanOrEqual(selected.encodedSize.height, 1720)
        XCTAssertEqual(Double(selected.encodedSize.width) / Double(selected.encodedSize.height),
                       Double(source.width) / Double(source.height), accuracy: 0.004)
        XCTAssertEqual(selected.framesPerSecond, 60)
    }

    func testRemoteDetailStillRespectsTheDecoderCeiling() throws {
        let caps = [VideoCapability(codec: "hevc", maxWidth: 1800, maxHeight: 1200, maxFrameRate: 30)]
        let selected = try VideoStreamConfiguration.make(source: .init(width: 2784, height: 1800),
            quality: .remote(for: .high), codec: "hevc", receiverCapabilities: caps)
        XCTAssertLessThanOrEqual(selected.encodedSize.width, 1800)
        XCTAssertLessThanOrEqual(selected.encodedSize.height, 1200)
        XCTAssertEqual(selected.framesPerSecond, 30)
    }
}

final class SessionControlPositionTests: XCTestCase {
    func testReachesBothEdgesOutsideTheCutout() {
        let area = CGRect(x: 0, y: 0, width: 890, height: 626)
        let cutout = CGRect(x: 856, y: 180, width: 34, height: 200)
        let start = SessionControlPosition(x: 0.5, y: 0)
        for (delta, expected) in [(-900.0, 24.0), (900.0, 866.0)] {
            let point = start.center(in: area, inset: 24, drag: CGSize(width: delta, height: 0))
            XCTAssertEqual(SessionControlPosition.dock(point, in: area, inset: 24, occlusions: [cutout]),
                           CGPoint(x: expected, y: 24))
        }
    }

    func testCutoutMovesTheBubbleLocallyInsteadOfBlockingTheEntireEdge() {
        let area = CGRect(x: 0, y: 0, width: 890, height: 626)
        let cutout = CGRect(x: 856, y: 180, width: 34, height: 200)
        let adjacent = SessionControlPosition.dock(CGPoint(x: 866, y: 182), in: area,
                                                   inset: 24, occlusions: [cutout])
        XCTAssertEqual(adjacent.x, 866)
        XCTAssertLessThan(adjacent.y + 24, cutout.minY)
        let centered = SessionControlPosition.dock(CGPoint(x: 866, y: 280), in: area,
                                                   inset: 24, occlusions: [cutout])
        XCTAssertEqual(centered.x, 866)
        XCTAssertFalse(cutout.insetBy(dx: -24, dy: -24).contains(centered))
    }

    func testOldMiddlePositionDocksInEitherOrientation() {
        let position = SessionControlPosition(x: 0.42, y: 0.71)
        for size in [CGSize(width: 390, height: 780), CGSize(width: 780, height: 390)] {
            let area = CGRect(origin: .zero, size: size)
            let start = position.center(in: area, inset: 24)
            let docked = SessionControlPosition.dock(start, in: area, inset: 24)
            let expected = size.width < size.height ? CGPoint(x: 24, y: start.y)
                : CGPoint(x: start.x, y: size.height - 24)
            XCTAssertEqual(docked, expected)
        }
    }

    func testDragCrossesTheMiddleAndDocksOnTheOppositeSideAtRelease() {
        let area = CGRect(x: 0, y: 0, width: 410, height: 780)
        let travel = SessionControlPosition.travelBounds(in: area, inset: 24)
        let start = CGPoint(x: travel.maxX, y: travel.midY)
        let center = SessionControlPosition.dragged(from: start,
            by: CGSize(width: -travel.width / 2, height: 14), in: travel)
        XCTAssertEqual(center, CGPoint(x: travel.midX, y: travel.midY + 14))
        let released = SessionControlPosition.dragged(from: start,
            by: CGSize(width: -travel.width + 40, height: 44), in: travel)
        XCTAssertEqual(released, CGPoint(x: travel.minX + 40, y: travel.midY + 44))
        XCTAssertEqual(SessionControlPosition.dock(released, in: area, inset: 24),
                       CGPoint(x: travel.minX, y: travel.midY + 44))
        let outside = SessionControlPosition.dragged(from: start,
            by: CGSize(width: -800, height: -900), in: travel)
        XCTAssertEqual(outside, CGPoint(x: travel.minX, y: travel.minY))
    }

    func testDragsClampToTheInteractiveFrame() {
        let area = CGRect(x: 12, y: 20, width: 350, height: 250)
        let start = SessionControlPosition()
        let moved = start.moved(by: CGSize(width: -600, height: 600), in: area, inset: 28)
        XCTAssertEqual(moved, .init(x: 0, y: 1))
        XCTAssertEqual(moved.center(in: area, inset: 28), CGPoint(x: 40, y: 242))
    }

    func testTheSameSavedPositionFitsRotationAndKeyboardChanges() {
        let landscape = CGRect(x: 60, y: 8, width: 720, height: 370)
        let portrait = CGRect(x: 0, y: 50, width: 390, height: 740)
        let position = SessionControlPosition(x: 0.2, y: 0.8)
        for area in [landscape, portrait, portrait.insetBy(dx: 0, dy: 165)] {
            let center = position.center(in: area, inset: 28)
            XCTAssertTrue(area.insetBy(dx: 27, dy: 27).contains(center))
            XCTAssertEqual((center.x - area.minX - 28) / (area.width - 56), 0.2, accuracy: 0.0001)
            XCTAssertEqual((center.y - area.minY - 28) / (area.height - 56), 0.8, accuracy: 0.0001)
        }
        let small = CGRect(x: 0, y: 0, width: 46, height: 42)
        XCTAssertEqual(position.center(in: small, inset: 28), CGPoint(x: 23, y: 21))
        XCTAssertEqual(position.moved(by: .init(width: 20, height: 20), in: small, inset: 28), position)
    }
}
