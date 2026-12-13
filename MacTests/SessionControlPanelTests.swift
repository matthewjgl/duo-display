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
        XCTAssertFalse(SessionPanelLayout.lines(snapshot, arrangement: .standard, columns: 5).joined().contains { $0.group == .mac })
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
        XCTAssertEqual(SessionControl.deskMode.caption, "Keyboard & Trackpad")
        XCTAssertEqual(SessionPanelSnapshot(facts).state(.fitMode), .on, "the deck's video area is what the Mac matches")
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

    func testApplyMetricsShowsFpsAndLatencyWhenStatsHUDOff() {
        var perf = PerfStats()
        perf.fps = 60
        perf.photonP50 = 24
        perf.e2eP50 = 19
        perf.mbps = 5.7

        var facts = SessionPanelFacts()
        facts.applyMetrics(perf: perf, liveLatencyMs: 0, liveFps: 0, liveActive: false)
        let snapshot = SessionPanelSnapshot(facts)
        XCTAssertEqual(snapshot.statsLine, "24 ms · 60 fps · 5.7 Mbps")
        XCTAssertEqual(snapshot.quality, .excellent)

        // Falls back to e2eP50 on the AVSBDL path where photonP50 is unmeasured.
        perf.photonP50 = 0
        facts.applyMetrics(perf: perf, liveLatencyMs: 99, liveFps: 12, liveActive: false)
        XCTAssertEqual(SessionPanelSnapshot(facts).statsLine, "19 ms · 60 fps · 5.7 Mbps",
                       "must ignore stale live HUD numbers when the HUD is off")
    }

    func testApplyMetricsPrefersLiveReadoutWhileStatsHUDIsActive() {
        var perf = PerfStats()
        perf.fps = 55
        perf.photonP50 = 32
        perf.mbps = 8.4

        var facts = SessionPanelFacts()
        facts.applyMetrics(perf: perf, liveLatencyMs: 18, liveFps: 60, liveActive: true)
        XCTAssertEqual(SessionPanelSnapshot(facts).statsLine, "18 ms · 60 fps · 8.4 Mbps")

        // Before the first 250 ms live tick fires, fall back to perf instead of hiding stats.
        facts.applyMetrics(perf: perf, liveLatencyMs: 0, liveFps: 0, liveActive: true)
        XCTAssertEqual(SessionPanelSnapshot(facts).statsLine, "32 ms · 55 fps · 8.4 Mbps")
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
            let lines = SessionPanelLayout.lines(snapshot, arrangement: .standard, columns: columns)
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

    func testTabletGridFitsBesideEitherDockedHandle() {
        for (width, height) in [(600, 840), (744, 1133), (1032, 1376), (1133, 744), (1376, 1032)] {
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            for x in [CGFloat(16), bounds.maxX - 64] {
                let handle = CGRect(x: x, y: bounds.midY - 24, width: 48, height: 48)
                for largeType in [false, true] {
                    let panel = SessionPanelMetrics(size: bounds.size, frame: bounds, avoiding: handle,
                                                    accessible: largeType, card: true)
                    let half = panel.contentWidth / 2 + SessionPanelLayout.cardPadding
                    let clearance = bounds.midX - half
                    XCTAssertGreaterThanOrEqual(clearance, 64 + SessionPanelLayout.bubbleGap)
                    XCTAssertGreaterThanOrEqual(panel.cell, SessionPanelLayout.button)
                    XCTAssertEqual(panel.insets.leading, panel.insets.trailing)
                    if largeType { XCTAssertFalse(panel.sideHeader) }
                }
            }
        }
    }

    func testTabletDragIntoViewKeepsTheOtherGroupsOnTheirRows() {
        let snapshot = SessionPanelSnapshot(everything)
        for size in [CGSize(width: 744, height: 1133), CGSize(width: 1032, height: 1376)] {
            let panel = SessionPanelMetrics(size: size, frame: CGRect(origin: .zero, size: size),
                                            avoiding: nil, accessible: false, card: true)
            func slots(_ arrangement: SessionPanelArrangement) -> [SessionControl: CGRect] {
                let lines = SessionPanelLayout.lines(snapshot, arrangement: arrangement, columns: panel.columns)
                return SessionPanelLayout.place(lines, cell: panel.cell, header: { _ in 14 },
                                                height: { _ in 86 }).controls
            }
            let before = slots(.standard)
            var order = SessionPanelArrangement.standard
            order.move(.disconnect, onto: .stats)
            let after = slots(order)
            XCTAssertNotNil(before[.stats])
            XCTAssertEqual(after[.disconnect], before[.stats])
            XCTAssertEqual(after[.keyboard], before[.disconnect])
            XCTAssertEqual(after[.settings], before[.settings])
        }
    }

    // MARK: - Arrangement

    private let standardOrder: [SessionControl.Group: [SessionControl]] = [
        .session: [.disconnect, .keyboard, .inputMode, .deskMode, .viewOnly],
        .view: [.displays, .followMouse, .zoom, .fitMode, .privacyScreen, .stats],
        .tools: [.clipboard, .screenshot, .copyText, .volume],
        .mac: [.missionControl, .lockMac],
        .more: [.diagnostics, .help, .settings],
    ]

    private func order(_ arrangement: SessionPanelArrangement) -> [SessionControl.Group: [SessionControl]] {
        Dictionary(uniqueKeysWithValues: SessionControl.Group.allCases.map { ($0, arrangement.controls(in: $0)) })
    }

    func testStandardArrangementIsTodaysOrder() {
        XCTAssertEqual(order(.standard), standardOrder)
        XCTAssertTrue(SessionPanelArrangement.standard.isStandard)
        XCTAssertEqual(SessionPanelArrangement.standard.rawValue,
                       "session:disconnect,keyboard,inputMode,deskMode,viewOnly;"
                       + "view:displays,followMouse,zoom,fitMode,privacyScreen,stats;"
                       + "tools:clipboard,screenshot,copyText,volume;mac:missionControl,lockMac;more:diagnostics,help,settings")
    }

    func testArrangementRoundTripsThroughText() {
        var arrangement = SessionPanelArrangement.standard
        arrangement.move(.disconnect, onto: .stats)
        arrangement.move(.missionControl, onto: .help)
        arrangement.move(.lockMac, onto: .settings)
        XCTAssertFalse(arrangement.isStandard)
        XCTAssertEqual(SessionPanelArrangement(rawValue: arrangement.rawValue), arrangement)
        XCTAssertTrue(arrangement.rawValue.contains("mac:;"), "an emptied group is kept as empty")
        for messy in ["", "nonsense", "view:stats,stats,teleport;session:disconnect", "mac:lockMac;mac:missionControl,lockMac"] {
            let once = SessionPanelArrangement(rawValue: messy)
            XCTAssertEqual(SessionPanelArrangement(rawValue: once.rawValue), once, messy)
            XCTAssertEqual(SessionPanelArrangement(rawValue: once.rawValue).rawValue, once.rawValue, messy)
        }
    }

    func testReadingDropsUnknownNamesAndKeepsTheFirstOfARepeat() {
        var expected = standardOrder
        expected[.session] = [.keyboard, .disconnect, .inputMode, .deskMode, .viewOnly]
        let saved = "session:keyboard,teleport,disconnect,inputMode,deskMode,viewOnly,keyboard;"
            + "view:displays,followMouse,zoom,fitMode,privacyScreen,stats,disconnect;"
            + "tools:clipboard,screenshot,copyText,volume;mac:missionControl,lockMac;more:diagnostics,help,settings;"
            + "attic:settings"
        XCTAssertEqual(order(SessionPanelArrangement(rawValue: saved)), expected)
    }

    func testReadingPlacesMissingControlsAfterTheirNearestEarlierSibling() {
        // Zoom is missing. Follow Mouse, its nearest earlier sibling, now lives
        // in Tools, so Zoom follows Displays, the next earlier one in View.
        let saved = "session:disconnect,keyboard,inputMode,deskMode,viewOnly;view:fitMode,displays,privacyScreen,stats;"
            + "tools:followMouse,clipboard,screenshot,copyText,volume;mac:missionControl,lockMac;more:diagnostics,help,settings"
        let arrangement = SessionPanelArrangement(rawValue: saved)
        XCTAssertEqual(arrangement.controls(in: .view), [.fitMode, .displays, .zoom, .privacyScreen, .stats])
        XCTAssertEqual(arrangement.controls(in: .tools), [.followMouse, .clipboard, .screenshot, .copyText, .volume])
        // A missing control with no earlier sibling in its group starts the group.
        let noDisplays = SessionPanelArrangement(rawValue: saved.replacingOccurrences(of: "displays,", with: "")
            .replacingOccurrences(of: "view:fitMode", with: "view:zoom,fitMode"))
        XCTAssertEqual(noDisplays.controls(in: .view), [.displays, .zoom, .fitMode, .privacyScreen, .stats])
        // Several new controls keep their default order among themselves.
        let noMore = SessionPanelArrangement(rawValue: "more:")
        XCTAssertEqual(noMore, .standard)
    }

    func testUnreadableTextGivesTheStandardArrangement() {
        for text in ["", ";;;", "🙃", "session", ":disconnect", "panel:disconnect,keyboard", "session:,,,"] {
            XCTAssertEqual(SessionPanelArrangement(rawValue: text), .standard, text)
        }
    }

    func testMoveWithinAGroup() {
        var forward = SessionPanelArrangement.standard
        forward.move(.keyboard, onto: .deskMode)
        XCTAssertEqual(forward.controls(in: .session), [.disconnect, .inputMode, .deskMode, .keyboard, .viewOnly])
        var back = SessionPanelArrangement.standard
        back.move(.viewOnly, onto: .keyboard)
        XCTAssertEqual(back.controls(in: .session), [.disconnect, .viewOnly, .keyboard, .inputMode, .deskMode])
        var still = SessionPanelArrangement.standard
        still.move(.zoom, onto: .zoom)
        XCTAssertEqual(still, .standard)
    }

    func testMoveAcrossGroups() {
        var arrangement = SessionPanelArrangement.standard
        arrangement.move(.disconnect, onto: .stats)
        XCTAssertEqual(arrangement.controls(in: .session), [.keyboard, .inputMode, .deskMode, .viewOnly])
        XCTAssertEqual(arrangement.controls(in: .view), [.displays, .followMouse, .zoom, .fitMode, .privacyScreen, .disconnect, .stats])
        // Coming back the other way it lands before its target too.
        arrangement.move(.stats, onto: .keyboard)
        XCTAssertEqual(arrangement.controls(in: .session), [.stats, .keyboard, .inputMode, .deskMode, .viewOnly])
    }

    func testWideControlKeepsItsSpanWhereverItMoves() {
        var arrangement = SessionPanelArrangement.standard
        arrangement.move(.volume, onto: .keyboard)
        XCTAssertEqual(arrangement.controls(in: .session), [.disconnect, .volume, .keyboard, .inputMode, .deskMode, .viewOnly])
        XCTAssertEqual(arrangement.controls(in: .tools), [.clipboard, .screenshot, .copyText])
        let session = SessionPanelLayout.lines(SessionPanelSnapshot(everything), arrangement: arrangement, columns: 4)
            .joined().first { $0.group == .session }
        XCTAssertEqual(session?.rows, [[.disconnect, .volume, .keyboard], [.inputMode, .deskMode, .viewOnly]])
    }

    func testHiddenControlsKeepTheirPlace() {
        var facts = everything
        facts.displays = nil
        let snapshot = SessionPanelSnapshot(facts)
        var arrangement = SessionPanelArrangement.standard
        XCTAssertEqual(snapshot.visible(.view, in: arrangement), [.zoom, .fitMode, .privacyScreen, .stats])
        arrangement.move(.stats, onto: .zoom)
        XCTAssertEqual(arrangement.controls(in: .view), [.displays, .followMouse, .stats, .zoom, .fitMode, .privacyScreen])
        XCTAssertEqual(snapshot.visible(.view, in: arrangement), [.stats, .zoom, .fitMode, .privacyScreen])
        // Once displays are offered again they show where they always were.
        XCTAssertEqual(SessionPanelSnapshot(everything).visible(.view, in: arrangement),
                       [.displays, .followMouse, .stats, .zoom, .fitMode, .privacyScreen])
    }

    func testMoveEarlierAndLaterStepThroughWhatIsShown() {
        var facts = everything
        facts.displays = nil
        let snapshot = SessionPanelSnapshot(facts)
        var arrangement = SessionPanelArrangement.standard
        func shown() -> [SessionControl] { SessionControl.Group.allCases.flatMap { snapshot.visible($0, in: arrangement) } }
        arrangement.step(.zoom, by: 1, among: shown())
        XCTAssertEqual(snapshot.visible(.view, in: arrangement), [.fitMode, .zoom, .privacyScreen, .stats])
        arrangement.step(.zoom, by: -1, among: shown())
        XCTAssertEqual(snapshot.visible(.view, in: arrangement), [.zoom, .fitMode, .privacyScreen, .stats])
        // The first shown control of a group steps into the group before it.
        arrangement.step(.zoom, by: -1, among: shown())
        XCTAssertEqual(snapshot.visible(.session, in: arrangement), [.disconnect, .keyboard, .inputMode, .deskMode, .zoom, .viewOnly])
        // Nothing comes before the first control or after the last.
        let before = arrangement
        arrangement.step(.disconnect, by: -1, among: shown())
        arrangement.step(.settings, by: 1, among: shown())
        XCTAssertEqual(arrangement, before)
    }

    func testLayoutFollowsACustomArrangement() {
        var arrangement = SessionPanelArrangement.standard
        arrangement.move(.missionControl, onto: .diagnostics)
        arrangement.move(.lockMac, onto: .diagnostics)
        arrangement.move(.settings, onto: .disconnect)
        let lines = SessionPanelLayout.lines(SessionPanelSnapshot(everything), arrangement: arrangement, columns: 5)
        let blocks = lines.joined()
        XCTAssertEqual(blocks.map(\.group), [.session, .view, .tools, .more], "an emptied group shows no title")
        XCTAssertEqual(blocks.first?.rows.first, [.settings, .disconnect, .keyboard, .inputMode])
        XCTAssertEqual(blocks.last?.rows.joined().map { $0 }, [.missionControl, .lockMac, .diagnostics, .help])
        XCTAssertEqual(Set(blocks.flatMap { $0.rows.joined() }), Set(SessionControl.allCases))
    }

    // MARK: - Placement and dragging

    /// Every control 87 points tall, titles 14, cells 70 wide.
    private func frames(_ arrangement: SessionPanelArrangement, columns: Int = 4,
                        height: (SessionControl) -> CGFloat = { _ in 87 }) -> SessionPanelPlacement {
        SessionPanelLayout.place(SessionPanelLayout.lines(SessionPanelSnapshot(everything), arrangement: arrangement, columns: columns),
                                 cell: 70, header: { _ in 14 }, height: height)
    }

    func testPlacementStacksTitlesRowsAndLines() {
        // Captions that wrap make Keyboard's row taller than the rest.
        let placement = frames(.standard) { $0 == .keyboard ? 104 : 87 }
        XCTAssertEqual(placement.headers[.session], CGRect(x: 0, y: 0, width: 310, height: 14))
        XCTAssertEqual(placement.controls[.disconnect], CGRect(x: 0, y: 24, width: 70, height: 104))
        XCTAssertEqual(placement.controls[.inputMode], CGRect(x: 160, y: 24, width: 150, height: 104))
        XCTAssertEqual(placement.controls[.deskMode], CGRect(x: 0, y: 138, width: 70, height: 87))
        // The next line starts 20 points below the tallest block of this one.
        XCTAssertEqual(placement.headers[.view]?.minY, 138 + 87 + 20)
        XCTAssertEqual(placement.size.width, 310)
        let last = placement.controls.values.map(\.maxY).max()
        XCTAssertEqual(placement.size.height, last)
    }

    func testDropTargetIsTheControlUnderTheFinger() {
        let frames: [SessionControl: CGRect] = [
            .disconnect: CGRect(x: 0, y: 0, width: 70, height: 87),
            .keyboard: CGRect(x: 80, y: 0, width: 70, height: 87),
            .inputMode: CGRect(x: 160, y: 0, width: 150, height: 87),
        ]
        XCTAssertEqual(SessionPanelLayout.control(at: CGPoint(x: 100, y: 40), in: frames, excluding: .disconnect), .keyboard)
        XCTAssertEqual(SessionPanelLayout.control(at: CGPoint(x: 300, y: 80), in: frames, excluding: .disconnect), .inputMode)
        XCTAssertNil(SessionPanelLayout.control(at: CGPoint(x: 75, y: 40), in: frames, excluding: .disconnect), "the gap")
        XCTAssertNil(SessionPanelLayout.control(at: CGPoint(x: 30, y: 40), in: frames, excluding: .disconnect), "its own slot")
        XCTAssertNil(SessionPanelLayout.control(at: CGPoint(x: 30, y: 120), in: frames, excluding: nil), "below the grid")
    }

    func testDraggingANarrowControlOverAWideOneDoesNotOscillate() {
        var arrangement = SessionPanelArrangement.standard
        let layout: (SessionPanelArrangement) -> [SessionControl: CGRect] = { self.frames($0).controls }
        var drag = SessionPanelDrag(control: .keyboard)
        // Keyboard (column 1) is dragged right into Input, the wide control at columns 2 and 3.
        let intoInput = CGPoint(x: 190, y: 60)
        XCTAssertTrue(drag.follow(to: intoInput, in: &arrangement, frames: layout))
        XCTAssertEqual(arrangement.controls(in: .session), [.disconnect, .inputMode, .keyboard, .deskMode, .viewOnly])
        // Input reflowed left and is still under the finger: holding there,
        // or wobbling inside it, moves nothing more.
        for point in [intoInput, CGPoint(x: 195, y: 62), CGPoint(x: 185, y: 58), CGPoint(x: 120, y: 60)] {
            XCTAssertFalse(drag.follow(to: point, in: &arrangement, frames: layout))
        }
        XCTAssertEqual(arrangement.controls(in: .session), [.disconnect, .inputMode, .keyboard, .deskMode, .viewOnly])
        // Off Input onto Keyboard's own new slot, then back into Input: they trade again.
        XCTAssertFalse(drag.follow(to: CGPoint(x: 270, y: 60), in: &arrangement, frames: layout))
        XCTAssertTrue(drag.follow(to: CGPoint(x: 160, y: 60), in: &arrangement, frames: layout))
        XCTAssertEqual(arrangement.controls(in: .session), [.disconnect, .keyboard, .inputMode, .deskMode, .viewOnly])
    }

    func testDraggingIntoAnotherGroupMovesThere() throws {
        var arrangement = SessionPanelArrangement.standard
        let placement = frames(arrangement)
        let layout: (SessionPanelArrangement) -> [SessionControl: CGRect] = { self.frames($0).controls }
        var drag = SessionPanelDrag(control: .disconnect)
        let stats = try XCTUnwrap(placement.controls[.stats])
        XCTAssertTrue(drag.follow(to: CGPoint(x: stats.midX, y: stats.midY), in: &arrangement, frames: layout))
        XCTAssertEqual(arrangement.controls(in: .view).suffix(2), [.disconnect, .stats])
        XCTAssertFalse(arrangement.controls(in: .session).contains(.disconnect))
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
            let panel = SessionControlPanel(snapshot: SessionPanelSnapshot(facts), arrangement: .constant(.standard),
                                            avoiding: bubble, perform: { _, _ in }, close: {})
            let screen = ZStack(alignment: .topLeading) {
                PreviewDesktop()
                panel.safeAreaInset(edge: .trailing, spacing: 0) { Color.clear.frame(width: column) }
                PreviewBubble().position(x: bubble.midX + 5, y: bubble.midY)
            }
            try renderHosted(screen.environment(\.dynamicTypeSize, type),
                             size: CGSize(width: width, height: height), to: root.appendingPathComponent(name + ".png"))
        }
    }

    func testArrangingRendersAtDuoSizes() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let root = repo.appendingPathComponent("build/session-panel-arrange-20261209/previews")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var wifi = everything
        wifi.route = SessionRouteLabel(phase: .streaming(.wifi), desktopRoute: nil, path: nil)
        wifi.matchMacResolution = nil
        wifi.privacyScreen = nil
        wifi.deskMode = nil
        var custom = SessionPanelArrangement.standard
        custom.move(.disconnect, onto: .stats)
        custom.move(.volume, onto: .keyboard)
        custom.move(.missionControl, onto: .diagnostics)
        custom.move(.lockMac, onto: .diagnostics)
        // Disconnect lifted and carried down to the right, over Help.
        let lifted = SessionPanelEdit.dragging(SessionPanelDrag(control: .disconnect, location: CGPoint(x: 260, y: 300),
                                                                grab: CGSize(width: 35, height: 32)))
        let examples: [(String, CGFloat, CGFloat, DynamicTypeSize, SessionPanelArrangement, SessionPanelEdit, CGFloat)] = [
            ("front-arranging", 466, 678, .large, .standard, .arranging, 86),
            ("front-custom-idle", 466, 678, .large, custom, .idle, 86),
            ("front-custom-arranging", 466, 678, .large, custom, .arranging, 86),
            ("front-mid-drag", 466, 678, .large, .standard, lifted, 86),
            ("inner-landscape-arranging", 951, 669, .large, custom, .arranging, 0),
            ("front-accessibility-arranging", 466, 678, .accessibility3, custom, .arranging, 86),
        ]
        for (name, width, height, type, arrangement, edit, column) in examples {
            let bubble = CGRect(x: width - 48, y: min(height, 678) * 0.68 - 24, width: 48, height: 48)
            let panel = SessionControlPanel(snapshot: SessionPanelSnapshot(wifi), arrangement: .constant(arrangement),
                                            avoiding: bubble, edit: edit, perform: { _, _ in }, close: {})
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
