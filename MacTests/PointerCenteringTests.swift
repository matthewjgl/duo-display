import XCTest
import CoreGraphics

/// Manual display pick centres the Mac pointer once: policy (latest confirmed
/// pick only, never Follow/restore/fallback/failure) and the injector warp
/// (permission, held input, ledger rebase). Every warp here is injected; no test
/// moves the real pointer or changes displays.
final class PointerCenteringTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let externalLeft = CGRect(x: -2560, y: -458, width: 2560, height: 1440)  // negative origin
    private let rotated = CGRect(x: 1512, y: -600, width: 1080, height: 1920)       // portrait (rotated) monitor
    private let scaled = CGRect(x: 0, y: 982, width: 1920, height: 1080)            // 4K at "looks like 1920x1080"

    // MARK: Geometry

    func testCentreUsesGlobalLogicalBoundsIncludingNegativeRotatedAndScaled() throws {
        XCTAssertEqual(ManualPointerCentering.center(of: main), CGPoint(x: 756, y: 491))
        XCTAssertEqual(ManualPointerCentering.center(of: externalLeft), CGPoint(x: -1280, y: 262))
        XCTAssertEqual(ManualPointerCentering.center(of: rotated), CGPoint(x: 2052, y: 360))
        XCTAssertEqual(ManualPointerCentering.center(of: scaled), CGPoint(x: 960, y: 1522))
        // Odd sizes round down and stay inside the half-open display rect.
        let odd = CGRect(x: -3, y: -3, width: 5, height: 5)
        let c = try XCTUnwrap(ManualPointerCentering.center(of: odd))
        XCTAssertTrue(FollowMouseArbiter.contains(odd, c))
        for bad in [CGRect.zero, .null, .infinite, CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10)] {
            XCTAssertNil(ManualPointerCentering.center(of: bad))
        }
    }

    // MARK: Policy

    func testManualPickCentresOnlyAfterItsConfirmationAndOnlyOnce() {
        var p = ManualPointerCentering()
        XCTAssertEqual(p.request(resolved: 2, restore: false, showing: false, now: 0), .awaitConfirmation(2))
        XCTAssertFalse(p.confirmed(1, now: 0.2), "a revert/other source never centres")
        XCTAssertTrue(p.confirmed(2, now: 0.3))
        XCTAssertFalse(p.confirmed(2, now: 0.4), "a later refit of the same display does not centre again")
    }

    func testPickingTheDisplayAlreadyShownCentresImmediately() {
        var p = ManualPointerCentering()
        XCTAssertEqual(p.request(resolved: 1, restore: false, showing: true, now: 0), .centerNow(1))
        XCTAssertNil(p.target)
        XCTAssertFalse(p.confirmed(1, now: 0.1))
    }

    func testRestoreUnavailableAndFollowNeverCentre() {
        var p = ManualPointerCentering()
        XCTAssertEqual(p.request(resolved: 2, restore: true, showing: false, now: 0), .none)
        XCTAssertEqual(p.request(resolved: 1, restore: true, showing: true, now: 0), .none, "restored view, already shown")
        XCTAssertFalse(p.confirmed(2, now: 0.1))
        XCTAssertEqual(p.request(resolved: nil, restore: false, showing: false, now: 0), .none, "unplugged target")
        XCTAssertEqual(p.request(resolved: 0, restore: false, showing: false, now: 0), .none)
        _ = p.request(resolved: 2, restore: false, showing: false, now: 0)
        p.cancel()                                   // Follow Mouse turned on / fallback / capture restart
        XCTAssertFalse(p.confirmed(2, now: 0.1))
    }

    func testRapidPicksCentreOnlyTheLatestTarget() {
        var p = ManualPointerCentering()
        _ = p.request(resolved: 2, restore: false, showing: false, now: 0)
        _ = p.request(resolved: 3, restore: false, showing: false, now: 0.05)
        XCTAssertFalse(p.confirmed(2, now: 0.2), "the superseded in-flight switch must not move the pointer")
        XCTAssertTrue(p.confirmed(3, now: 0.5))
        // A pick of the shown display supersedes an earlier pending pick.
        _ = p.request(resolved: 2, restore: false, showing: false, now: 1)
        XCTAssertEqual(p.request(resolved: 1, restore: false, showing: true, now: 1.1), .centerNow(1))
        XCTAssertFalse(p.confirmed(2, now: 1.2))
        // A later restore cancels a pending manual pick.
        _ = p.request(resolved: 2, restore: false, showing: false, now: 2)
        _ = p.request(resolved: 3, restore: true, showing: false, now: 2.1)
        XCTAssertFalse(p.confirmed(2, now: 2.2)); XCTAssertFalse(p.confirmed(3, now: 2.2))
    }

    func testFailedOrLateSwitchNeverCentres() {
        var p = ManualPointerCentering()
        _ = p.request(resolved: 2, restore: false, showing: false, now: 0)
        p.failed(3)
        XCTAssertEqual(p.target, 2, "another display's failure does not cancel")
        p.failed(2)
        XCTAssertFalse(p.confirmed(2, now: 0.5), "failed switch: no jump, even if a later retry confirms")
        _ = p.request(resolved: 2, restore: false, showing: false, now: 10)
        XCTAssertFalse(p.confirmed(2, now: 10 + ManualPointerCentering.lifetime + 0.01), "expired intent")
        XCTAssertNil(p.target)
    }

    // MARK: Injector

    private struct Rig {
        var pointer = CGPoint(x: 100, y: 100)
        var warps: [CGPoint] = []
        var events: [CGEvent] = []
        var permission = true
        var physicalHeld = false
        var readbackFollowsWarp = true
    }

    private func makeInjector(_ rig: UnsafeMutablePointer<Rig>) -> InputInjector {
        let all = [main, externalLeft, rotated, scaled]
        return InputInjector(displayID: 1, boundsProvider: { _ in CGRect(x: 0, y: 0, width: 1512, height: 982) },
                             cursorProvider: { rig.pointee.pointer }, displaysProvider: { all },
                             post: { rig.pointee.events.append($0); rig.pointee.pointer = $0.location },
                             pixelsWideProvider: { _ in 2556 },
                             warp: { p in
                                 rig.pointee.warps.append(p)
                                 if rig.pointee.readbackFollowsWarp { rig.pointee.pointer = p }
                                 return true },
                             physicalButtonHeld: { rig.pointee.physicalHeld },
                             canControl: { rig.pointee.permission })
    }

    func testCentreWarpsWithoutPostingAnyClickOrFocusEvent() {
        let rig = UnsafeMutablePointer<Rig>.allocate(capacity: 1); rig.initialize(to: Rig()); defer { rig.deallocate() }
        let input = makeInjector(rig)
        XCTAssertEqual(input.centerPointer(in: externalLeft), .centered(CGPoint(x: -1280, y: 262)))
        XCTAssertEqual(rig.pointee.warps, [CGPoint(x: -1280, y: 262)])
        XCTAssertTrue(rig.pointee.events.isEmpty, "no mouse down/up, no key, no synthetic click")
    }

    func testDeniedPermissionAndInvalidTargetNeverWarp() {
        let rig = UnsafeMutablePointer<Rig>.allocate(capacity: 1); rig.initialize(to: Rig()); defer { rig.deallocate() }
        rig.pointee.permission = false
        let input = makeInjector(rig)
        XCTAssertEqual(input.centerPointer(in: main), .permissionDenied)
        rig.pointee.permission = true
        XCTAssertEqual(input.centerPointer(in: .zero), .invalidTarget)
        XCTAssertTrue(rig.pointee.warps.isEmpty)
    }

    func testHeldInputsAreNeverTeleported() {
        let rig = UnsafeMutablePointer<Rig>.allocate(capacity: 1); rig.initialize(to: Rig()); defer { rig.deallocate() }
        let input = makeInjector(rig)
        input.handleTrackpad(action: "dragBegan")
        XCTAssertEqual(input.centerPointer(in: externalLeft), .inputHeld, "trackpad hold-drag")
        input.handleTrackpad(action: "dragEnded")
        input.handleTouch(phase: "began", x: 0.5, y: 0.5)
        XCTAssertEqual(input.centerPointer(in: externalLeft), .inputHeld, "finger pressed in Touch mode")
        input.handleTouch(phase: "ended", x: 0.5, y: 0.5)
        rig.pointee.physicalHeld = true
        XCTAssertEqual(input.centerPointer(in: externalLeft), .inputHeld, "physical mouse button held at the Mac")
        XCTAssertTrue(rig.pointee.warps.isEmpty)
        rig.pointee.physicalHeld = false
        XCTAssertEqual(input.centerPointer(in: externalLeft), .centered(CGPoint(x: -1280, y: 262)))
    }

    func testNextRelativeSampleContinuesFromCentreEvenWithStaleReadback() {
        let rig = UnsafeMutablePointer<Rig>.allocate(capacity: 1); rig.initialize(to: Rig()); defer { rig.deallocate() }
        rig.pointee.readbackFollowsWarp = false      // WindowServer readback lags the warp
        let input = makeInjector(rig)
        input.handleTrackpad(action: "move", dx: 3, dy: 0)   // establishes ledger history at the old spot
        XCTAssertEqual(input.centerPointer(in: main), .centered(CGPoint(x: 756, y: 491)))
        rig.pointee.pointer = CGPoint(x: 103, y: 100)        // readback still reports pre-warp location
        rig.pointee.events.removeAll()
        input.handleTrackpad(action: "move", dx: 10, dy: 5)
        XCTAssertEqual(rig.pointee.events.last?.location, CGPoint(x: 766, y: 496), "no snap back to the old position")
        // Click lands where the pointer now is.
        input.handleTrackpad(action: "click")
        XCTAssertEqual(rig.pointee.events.last?.location, CGPoint(x: 766, y: 496))
    }

    func testPhysicalMovementAfterCentreStillWins() {
        let rig = UnsafeMutablePointer<Rig>.allocate(capacity: 1); rig.initialize(to: Rig()); defer { rig.deallocate() }
        let input = makeInjector(rig)
        XCTAssertEqual(input.centerPointer(in: main), .centered(CGPoint(x: 756, y: 491)))
        rig.pointee.pointer = CGPoint(x: 1200, y: 900)       // owner moved the real mouse
        rig.pointee.events.removeAll()
        input.handleTrackpad(action: "move", dx: 2, dy: 0)
        XCTAssertEqual(rig.pointee.events.last?.location, CGPoint(x: 1202, y: 900))
    }

    func testLedgerWarpGuardExpiresAndYieldsToObservation() {
        var ledger = RelativePointerLedger()
        let old = CGPoint(x: 10, y: 10), centre = CGPoint(x: 500, y: 500)
        ledger.warped(from: old, to: centre, now: 0)
        XCTAssertEqual(ledger.base(observation: old, now: 0.1), centre, "stale readback")
        XCTAssertEqual(ledger.base(observation: centre, now: 0.2), centre, "caught up")
        ledger.warped(from: old, to: centre, now: 1)
        XCTAssertEqual(ledger.base(observation: old, now: 1 + RelativePointerLedger.warpReadbackWindow + 0.01), old,
                       "a readback still at the old spot after the window is real")
        ledger.warped(from: old, to: centre, now: 2)
        XCTAssertEqual(ledger.base(observation: CGPoint(x: 40, y: 40), now: 2.05), CGPoint(x: 40, y: 40), "physical move wins")
    }
}
