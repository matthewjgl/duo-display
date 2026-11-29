import XCTest
import CoreGraphics

/// Phone-rendered pointer: shared model, Mac coordinator, outbox metadata and a
/// deterministic latency/jitter/loss simulation. Every "Mac" here is a real
/// `InputInjector` with injected cursor/display/post closures: no test reads or
/// moves the owner's pointer, captures the screen or posts system input.
final class LocalPointerTests: XCTestCase {
    static let nonceA = "11111111-1111-4111-8111-111111111111"
    static let nonceB = "22222222-2222-4222-8222-222222222222"
    static let main = CGRect(x: 0, y: 0, width: 1000, height: 800)
    /// Negative origins, a rotated (portrait) display and one above the main display.
    static let topology = [CGRect(x: 0, y: 0, width: 1512, height: 982),
                           CGRect(x: -1080, y: -500, width: 1080, height: 1920),
                           CGRect(x: 200, y: -1117, width: 1728, height: 1117)]

    final class FakeMac {
        var pointer: CGPoint
        var posted: [CGEvent] = []
        var displays: [CGRect]
        var view: (bounds: CGRect, content: CGRect)
        var sent: [[String: Any]] = []
        lazy var injector = InputInjector(displayID: 1, boundsProvider: { [weak self] _ in self?.view.bounds ?? .zero },
                                          cursorProvider: { [weak self] in self?.pointer ?? .zero },
                                          displaysProvider: { [weak self] in self?.displays ?? [] },
                                          post: { [weak self] in self?.posted.append($0); self?.pointer = $0.location },
                                          warp: { [weak self] in self?.pointer = $0; return true },
                                          physicalButtonHeld: { false }, canControl: { true })
        lazy var coordinator = PointerFeedbackCoordinator(send: { [weak self] in self?.sent.append($0) },
                                                          view: { [weak self] in self?.view })
        init(pointer: CGPoint, displays: [CGRect], view: CGRect, content: CGRect = DisplayViewMapping.unit) {
            self.pointer = pointer; self.displays = displays; self.view = (view, content)
        }
        /// The production trackpad path minus app metrics.
        @discardableResult
        func trackpad(_ obj: [String: Any], stale: Bool = false) -> InputInjector.TrackpadResult? {
            let action = obj["action"] as? String ?? ""
            let gate = coordinator.before(obj, action: action, stale: stale, injector: injector)
            guard case .proceed(let expect) = gate else { return nil }
            let result = injector.handleTrackpad(action: action, dx: obj["dx"] as? Double ?? 0, dy: obj["dy"] as? Double ?? 0,
                                                 count: obj["count"] as? Int ?? 1, expect: expect)
            coordinator.after(obj, result: result, action: action, injector: injector)
            return result
        }
        func take() -> [[String: Any]] { defer { sent.removeAll() }; return sent }
    }

    /// Delivers Mac messages to the phone model exactly as the receiver does.
    @discardableResult
    static func deliver(_ messages: [[String: Any]], to model: inout LocalPointerModel) -> [[String: Any]] {
        var other: [[String: Any]] = []
        for m in messages {
            // Round-trip through JSON like the wire.
            let o = try! JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: m)) as! [String: Any]
            switch o["type"] as? String {
            case PointerWire.geometry:
                if let g = PointerGeometry(o), let n = o["n"] as? String { model.applyGeometry(g, session: n) }
            case PointerWire.state:
                model.applyState(s: o["s"] as! Int, a: o["a"] as! Int, epoch: o["g"] as! Int,
                                 point: CGPoint(x: o["x"] as! Double, y: o["y"] as! Double),
                                 remainder: CGPoint(x: o["rx"] as! Double, y: o["ry"] as! Double), session: o["n"] as! String)
            default: other.append(o)
            }
        }
        return other
    }
    static func moveMessage(_ m: LocalPointerModel.Pending, session: String) -> [String: Any] {
        ["type": "trackpad", "action": "move", "dx": m.dx, "dy": m.dy, "q": m.q, "n": session]
    }
    static func press(_ action: String, _ model: LocalPointerModel, now: Double, pid: Int = 1) -> [String: Any] {
        var o: [String: Any] = ["type": "trackpad", "action": action, "n": model.session ?? "", "pid": pid]
        if let e = model.expectation(now: now) { o["ex"] = e.x; o["ey"] = e.y; o["g"] = e.epoch }
        return o
    }
    func started(_ mac: FakeMac, nonce: String = nonceA) -> LocalPointerModel {
        var model = LocalPointerModel(); model.begin(session: nonce)
        XCTAssertTrue(mac.coordinator.begin(["n": nonce], injector: mac.injector))
        Self.deliver(mac.take(), to: &model)
        XCTAssertTrue(model.active)
        return model
    }

    // MARK: - Immediate local drawing and exact agreement

    func testAcceptedMoveIsDrawnBeforeAnyAcknowledgementAndMatchesMac() {
        let mac = FakeMac(pointer: CGPoint(x: 500, y: 400), displays: [Self.main], view: Self.main)
        var model = started(mac)
        let move = model.move(dx: 15, dy: -6, now: 1)!
        // No Mac message has been processed: the phone already shows the move.
        XCTAssertEqual(model.displayed(now: 1), CGPoint(x: 515, y: 394))
        let v = model.video(now: 1)!
        XCTAssertEqual(v.x, 0.515, accuracy: 1e-9); XCTAssertEqual(v.y, 394.0 / 800, accuracy: 1e-9); XCTAssertTrue(v.visible)
        mac.trackpad(Self.moveMessage(move, session: Self.nonceA))
        Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(mac.pointer, CGPoint(x: 515, y: 394))
        XCTAssertEqual(model.base?.a, move.q); XCTAssertTrue(model.pending.isEmpty)
        XCTAssertEqual(model.displayed(now: 1), mac.pointer)
    }

    func testTinyDeltasKeepSubPointAccumulationAcrossAcknowledgements() {
        let mac = FakeMac(pointer: CGPoint(x: 100, y: 100), displays: [Self.main], view: Self.main)
        var model = started(mac)
        // Legacy reference: the Mac accumulating the same raw deltas itself.
        let legacy = FakeMac(pointer: CGPoint(x: 100, y: 100), displays: [Self.main], view: Self.main)
        var sentCount = 0
        for i in 0..<40 {
            let dx = 0.3, dy = -0.15
            legacy.injector.handleTrackpad(action: "move", dx: dx, dy: dy)
            if let m = model.move(dx: dx, dy: dy, now: Double(i) * 0.008) {
                sentCount += 1
                XCTAssertEqual(m.dx.rounded(), m.dx); XCTAssertEqual(m.dy.rounded(), m.dy, "only whole points on the wire")
                mac.trackpad(Self.moveMessage(m, session: Self.nonceA))
                Self.deliver(mac.take(), to: &model)   // every acknowledgement retires; remainder stays on the phone
            }
        }
        XCTAssertLessThan(sentCount, 40)
        XCTAssertEqual(mac.pointer, legacy.pointer, "same total gain as the Mac's own remainder")
        XCTAssertEqual(model.displayed(now: 0.4), mac.pointer)
        XCTAssertEqual(model.sendRemainder.x, 0, accuracy: 1e-6)   // 40 * 0.3 = 12 exactly
        XCTAssertEqual(model.sendRemainder.y, 0, accuracy: 1e-6)
    }

    func testAcknowledgedMacRemainderIsReplayedNotLost() {
        // A legacy fractional move processed before the session's first q
        // leaves a Mac remainder; the acknowledgement carries it and replay uses it.
        let mac = FakeMac(pointer: CGPoint(x: 10, y: 10), displays: [Self.main], view: Self.main)
        var model = started(mac)
        mac.injector.handleTrackpad(action: "move", dx: 0.6, dy: 0)   // legacy, no q
        mac.coordinator.emit(injector: mac.injector)
        Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(model.base?.remainder.x ?? 0, 0.6, accuracy: 1e-9)
        let m = model.move(dx: 2, dy: 0, now: 0)!
        // Phone predicts the Mac's own step: 0.6 + 2 -> +2 whole, 0.6 left.
        XCTAssertEqual(model.displayed(now: 0), CGPoint(x: 12, y: 10))
        mac.trackpad(Self.moveMessage(m, session: Self.nonceA))
        Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(mac.pointer, CGPoint(x: 12, y: 10)); XCTAssertEqual(model.displayed(now: 0), mac.pointer)
    }

    func testReplayMatchesMacClippingAcrossNegativeOriginRotatedAndScaledDisplays() {
        var rng = SeededRandom(seed: 7)
        let mac = FakeMac(pointer: CGPoint(x: 700, y: 400), displays: Self.topology, view: Self.topology[0])
        var model = started(mac)
        var queued: [[String: Any]] = []
        for i in 0..<600 {
            let dx = rng.next(-60, 60), dy = rng.next(-60, 60)
            guard let m = model.move(dx: dx, dy: dy, now: 0) else { continue }
            queued.append(Self.moveMessage(m, session: Self.nonceA))
            if i % 7 == 0 {
                // Up to seven unacknowledged moves in flight: the prediction must
                // equal what the Mac then does with exactly those moves.
                let predicted = model.displayed(now: 0)
                queued.forEach { mac.trackpad($0) }; queued.removeAll()
                XCTAssertEqual(predicted, mac.pointer, "step \(i)")
                Self.deliver(mac.take(), to: &model)
                XCTAssertTrue(Self.topology.contains { $0.contains(mac.pointer) })
            }
        }
    }

    // MARK: - Ordering, replay, foreign sessions

    func testReorderedDuplicateForeignAndUnsentAcknowledgementsAreRejected() {
        let mac = FakeMac(pointer: CGPoint(x: 50, y: 50), displays: [Self.main], view: Self.main)
        var model = started(mac)
        let m = model.move(dx: 5, dy: 0, now: 0)!
        mac.trackpad(Self.moveMessage(m, session: Self.nonceA))
        let messages = mac.take()
        Self.deliver(messages, to: &model)
        let base = model.base
        Self.deliver(messages, to: &model)   // duplicate
        XCTAssertEqual(model.base, base)
        let g = model.geometry!.epoch
        XCTAssertFalse(model.applyState(s: 1, a: 0, epoch: g, point: CGPoint(x: 0, y: 0), remainder: .zero, session: Self.nonceA), "older s")
        XCTAssertFalse(model.applyState(s: 99, a: 5, epoch: g, point: .zero, remainder: .zero, session: Self.nonceA), "acknowledges an unsent move")
        XCTAssertFalse(model.applyState(s: 99, a: 1, epoch: g, point: .zero, remainder: .zero, session: Self.nonceB), "other session")
        XCTAssertFalse(model.applyState(s: 99, a: 1, epoch: g + 1, point: .zero, remainder: .zero, session: Self.nonceA), "unknown epoch")
        XCTAssertFalse(model.applyState(s: 99, a: 1, epoch: g, point: CGPoint(x: Double.nan, y: 0), remainder: .zero, session: Self.nonceA))
        XCTAssertFalse(model.applyState(s: 99, a: 1, epoch: g, point: .zero, remainder: CGPoint(x: 3, y: 0), session: Self.nonceA))
        XCTAssertFalse(model.applyGeometry(PointerGeometry(epoch: g, displays: [Self.main], view: Self.main, content: DisplayViewMapping.unit), session: Self.nonceA), "epoch must advance")
        XCTAssertFalse(model.applyGeometry(PointerGeometry(epoch: g + 1, displays: [Self.main], view: Self.main, content: DisplayViewMapping.unit), session: Self.nonceB))
        XCTAssertEqual(model.base, base)
        XCTAssertNil(PointerGeometry(["g": 3, "d": [[0, 0, 10]], "v": [0, 0, 10, 10], "c": [0, 0, 1, 1]]), "malformed rect")
        XCTAssertNil(PointerGeometry(["g": 3, "d": [[0, 0, 10, 10]], "v": [0, 0, 10, 10], "c": [0, 0, 2, 1]]), "content outside the frame")
    }

    func testOldOutboxDiscardAfterNewSessionDoesNotTouchNewSequences() {
        var model = LocalPointerModel(); model.begin(session: Self.nonceA)
        let old = model.move(dx: 3, dy: 0, now: 0)!
        model.begin(session: Self.nonceB)   // reconnect: new session restarts q
        let fresh = model.move(dx: 4, dy: 0, now: 0)!
        XCTAssertEqual(old.q, fresh.q)
        // The retired socket's outbox reports its discarded move late.
        XCTAssertFalse(model.discarded(from: old.q, through: old.q, session: Self.nonceA))
        XCTAssertEqual(model.pending.map(\.q), [fresh.q])
        XCTAssertTrue(model.discarded(from: fresh.q, through: fresh.q, session: Self.nonceB))
        XCTAssertTrue(model.pending.isEmpty)
    }

    // MARK: - Drops, stale skips, stalls

    func testDiscardedAndStaleSkippedMovesConvergeWithoutReplay() {
        let mac = FakeMac(pointer: CGPoint(x: 300, y: 300), displays: [Self.main], view: Self.main)
        var model = started(mac)
        let a = model.move(dx: 10, dy: 0, now: 0)!, b = model.move(dx: 10, dy: 0, now: 0)!, c = model.move(dx: 10, dy: 0, now: 0)!
        XCTAssertEqual(model.displayed(now: 0), CGPoint(x: 330, y: 300))
        // b never leaves the phone (outbox stale drop): the phone stops showing it.
        model.discarded(from: b.q, through: b.q, session: Self.nonceA)
        XCTAssertEqual(model.displayed(now: 0), CGPoint(x: 320, y: 300))
        mac.trackpad(Self.moveMessage(a, session: Self.nonceA))
        // c is skipped by the Mac's freshness check: consumed and acknowledged, not applied.
        mac.trackpad(Self.moveMessage(c, session: Self.nonceA), stale: true)
        Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(mac.pointer, CGPoint(x: 310, y: 300))
        XCTAssertEqual(model.base?.a, c.q); XCTAssertTrue(model.pending.isEmpty)
        XCTAssertEqual(model.displayed(now: 0), mac.pointer, "converged to the real pointer; nothing replayed")
    }

    func testStalledAcknowledgementsSuspendPredictionAndPressesThenConverge() {
        let mac = FakeMac(pointer: CGPoint(x: 300, y: 300), displays: [Self.main], view: Self.main)
        var model = started(mac)
        var inFlight: [[String: Any]] = []
        for i in 0..<5 { inFlight.append(Self.moveMessage(model.move(dx: 8, dy: 0, now: Double(i) * 0.01)!, session: Self.nonceA)) }
        XCTAssertEqual(model.displayed(now: 0.1), CGPoint(x: 340, y: 300))
        // 0.6 s without any acknowledgement: never subtract written movement,
        // never keep predicting from the stale anchor, never offer a press target.
        XCTAssertTrue(model.suspended(now: 0.6))
        XCTAssertNil(model.displayed(now: 0.6)); XCTAssertNil(model.expectation(now: 0.6))
        XCTAssertEqual(model.pending.count, 5, "late-but-written moves are kept, not dropped")
        // A press attempted now carries no expectation: the Mac refuses it.
        let refused = mac.trackpad(Self.press("click", model, now: 0.6))
        XCTAssertNil(refused); XCTAssertTrue(mac.posted.isEmpty)
        XCTAssertEqual(Self.deliver(mac.take(), to: &model).first?["accepted"] as? Bool, false)
        // The late moves arrive and are acknowledged: prediction resumes at the truth.
        inFlight.forEach { mac.trackpad($0) }
        Self.deliver(mac.take(), to: &model)
        XCTAssertFalse(model.suspended(now: 0.7))
        XCTAssertEqual(mac.pointer, CGPoint(x: 340, y: 300)); XCTAssertEqual(model.displayed(now: 0.7), mac.pointer)
    }

    func testPendingOverflowSuspendsUntilAcknowledgedThroughLostRange() {
        var model = LocalPointerModel(); model.begin(session: Self.nonceA)
        model.applyGeometry(PointerGeometry(epoch: 1, displays: [Self.main], view: Self.main, content: DisplayViewMapping.unit), session: Self.nonceA)
        model.applyState(s: 1, a: 0, epoch: 1, point: CGPoint(x: 1, y: 1), remainder: .zero, session: Self.nonceA)
        for _ in 0..<(LocalPointerModel.maxPending + 4) { _ = model.move(dx: 1, dy: 0, now: 0) }
        XCTAssertEqual(model.pending.count, LocalPointerModel.maxPending)
        XCTAssertTrue(model.suspended(now: 0))
        XCTAssertTrue(model.applyState(s: 2, a: 3, epoch: 1, point: CGPoint(x: 4, y: 1), remainder: .zero, session: Self.nonceA))
        XCTAssertTrue(model.suspended(now: 0), "still below the lost range")
        XCTAssertTrue(model.applyState(s: 3, a: 4, epoch: 1, point: CGPoint(x: 5, y: 1), remainder: .zero, session: Self.nonceA))
        XCTAssertFalse(model.suspended(now: 0))
        XCTAssertEqual(model.displayed(now: 0), CGPoint(x: 5 + Double(LocalPointerModel.maxPending), y: 1))
    }

    // MARK: - Physical mouse, centring, epochs, mapping

    func testPhysicalMouseMovementRebasesPredictionWithoutSnapback() {
        let mac = FakeMac(pointer: CGPoint(x: 200, y: 200), displays: [Self.main], view: Self.main)
        var model = started(mac)
        let m = model.move(dx: 10, dy: 0, now: 0)!
        mac.pointer = CGPoint(x: 600, y: 500)            // the owner's real mouse (simulated)
        mac.coordinator.emit(injector: mac.injector)     // the 120 Hz poll
        Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(model.displayed(now: 0), CGPoint(x: 610, y: 500), "pending move replayed from the real position")
        mac.trackpad(Self.moveMessage(m, session: Self.nonceA))
        Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(mac.pointer, CGPoint(x: 610, y: 500)); XCTAssertEqual(model.displayed(now: 0), mac.pointer)
    }

    func testManualCentringRebasesThePhonePointer() {
        let mac = FakeMac(pointer: CGPoint(x: 10, y: 10), displays: Self.topology, view: Self.topology[0])
        var model = started(mac)
        XCTAssertEqual(mac.injector.centerPointer(in: Self.topology[1]), .centered(CGPoint(x: -540, y: 460)))
        mac.view = (Self.topology[1], DisplayViewMapping.aspectFit(display: Self.topology[1].size, video: CGSize(width: 1920, height: 1080)))
        mac.coordinator.emit(injector: mac.injector)
        Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(model.geometry?.epoch, 2)
        XCTAssertEqual(model.displayed(now: 0), CGPoint(x: -540, y: 460))
        let v = model.video(now: 0)!
        XCTAssertEqual(v.x, 0.5, accuracy: 1e-9); XCTAssertEqual(v.y, 0.5, accuracy: 1e-9); XCTAssertTrue(v.visible)
    }

    func testTopologyChangeIsANewEpochAndOldEpochPressesAreRefused() {
        let mac = FakeMac(pointer: CGPoint(x: 500, y: 400), displays: [Self.main], view: Self.main)
        var model = started(mac)
        let press = Self.press("click", model, now: 0)
        mac.displays = [Self.main, CGRect(x: 1000, y: 0, width: 500, height: 500)]   // display attached
        mac.coordinator.emit(injector: mac.injector)
        let refusedMessages = { () -> [[String: Any]] in mac.trackpad(press); return mac.take() }()
        XCTAssertTrue(mac.posted.isEmpty)
        let answers = Self.deliver(refusedMessages, to: &model)
        XCTAssertEqual(answers.last?["reason"] as? String, "geometry")
        XCTAssertEqual(model.geometry?.epoch, 2); XCTAssertTrue(model.active)
        mac.coordinator.emit(injector: mac.injector)
        XCTAssertTrue(mac.take().isEmpty, "unchanged geometry/state is not re-sent")
    }

    func testVideoMappingHonoursLetterboxAndHidesOffTheShownDisplay() {
        let g = PointerGeometry(epoch: 1, displays: Self.topology, view: Self.topology[1],
                                content: CGRect(x: 0.25, y: 0, width: 0.5, height: 1))
        let inside = g.video(CGPoint(x: -1080, y: -500))
        XCTAssertEqual(inside.x, 0.25, accuracy: 1e-9); XCTAssertEqual(inside.y, 0, accuracy: 1e-9); XCTAssertTrue(inside.visible)
        XCTAssertFalse(g.video(CGPoint(x: 10, y: 10)).visible, "on another display: hidden, like the Mac's v:0")
    }

    // MARK: - Presses: exact target, refusal, release

    func testPressPostsOnlyWhereThePhoneShowedThePointer() {
        let mac = FakeMac(pointer: CGPoint(x: 400, y: 300), displays: [Self.main], view: Self.main)
        var model = started(mac)
        let m = model.move(dx: 20, dy: 10, now: 0)!
        let click = Self.press("click", model, now: 0)     // shown at 420,310 before the Mac saw the move
        mac.trackpad(Self.moveMessage(m, session: Self.nonceA))
        XCTAssertEqual(mac.trackpad(click), .handled)
        XCTAssertEqual(mac.posted.suffix(2).map(\.location), [CGPoint(x: 420, y: 310), CGPoint(x: 420, y: 310)])
        XCTAssertEqual(mac.posted.suffix(2).map(\.type), [.leftMouseDown, .leftMouseUp])
        let answers = Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(answers.first?["accepted"] as? Bool, true); XCTAssertEqual(answers.first?["pid"] as? Int, 1)
        // The real pointer moved (physical mouse) before the next press: refused, nothing posted.
        let before = mac.posted.count
        let second = Self.press("secondaryClick", model, now: 0, pid: 2)
        mac.pointer = CGPoint(x: 10, y: 700)
        XCTAssertEqual(mac.trackpad(second), .refused("moved"))
        XCTAssertEqual(mac.posted.count, before)
        let refusal = Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(refusal.first?["accepted"] as? Bool, false); XCTAssertEqual(refusal.first?["pid"] as? Int, 2)
        XCTAssertEqual(model.displayed(now: 0), CGPoint(x: 10, y: 700), "the real position follows the refusal")
    }

    func testActivePressWithMissingOrMalformedExpectationIsRefusedButReleaseAlwaysPosts() {
        let mac = FakeMac(pointer: CGPoint(x: 100, y: 100), displays: [Self.main], view: Self.main)
        var model = started(mac)
        let good = Self.press("dragBegan", model, now: 0)
        var cases: [[String: Any]] = []
        var missing = good; missing["ex"] = nil; cases.append(missing)
        var text = good; text["ey"] = "100"; cases.append(text)
        var inf = good; inf["ex"] = 1e9; cases.append(inf)
        var foreign = good; foreign["n"] = Self.nonceB; cases.append(foreign)
        var noEpoch = good; noEpoch["g"] = nil; cases.append(noEpoch)
        var oldEpoch = good; oldEpoch["g"] = 0; cases.append(oldEpoch)
        for (i, c) in cases.enumerated() {
            XCTAssertNil(mac.trackpad(c), "case \(i)")
            XCTAssertEqual(Self.deliver(mac.take(), to: &model).first?["accepted"] as? Bool, false, "case \(i)")
        }
        XCTAssertTrue(mac.posted.isEmpty, "no unchecked press while predicting")
        XCTAssertEqual(mac.trackpad(good), .handled)
        XCTAssertEqual(mac.posted.last?.type, .leftMouseDown)
        // The real pointer is moved away mid-drag: the release still posts (never stuck) and the phone is told.
        mac.pointer = CGPoint(x: 900, y: 50)
        var release: [String: Any] = ["type": "trackpad", "action": "dragEnded", "n": Self.nonceA]
        release["ex"] = 100.0; release["ey"] = 100.0; release["g"] = model.geometry!.epoch
        XCTAssertEqual(mac.trackpad(release), .handled)
        XCTAssertEqual(mac.posted.last?.type, .leftMouseUp)
        XCTAssertTrue(Self.deliver(mac.take(), to: &model).contains { $0["reason"] as? String == "releasedElsewhere" })
        XCTAssertEqual(mac.trackpad(["type": "trackpad", "action": "dragEnded"]), .ignored, "no button left to release")
    }

    func testMovesNeedThisSessionsNonceAndIncreasingSequence() {
        let mac = FakeMac(pointer: CGPoint(x: 100, y: 100), displays: [Self.main], view: Self.main)
        var model = started(mac)
        let m = model.move(dx: 5, dy: 0, now: 0)!
        XCTAssertNil(mac.trackpad(["type": "trackpad", "action": "move", "dx": 5.0, "dy": 0.0]), "q mandatory while predicting")
        XCTAssertNil(mac.trackpad(Self.moveMessage(m, session: Self.nonceB)), "foreign session")
        XCTAssertEqual(mac.trackpad(Self.moveMessage(m, session: Self.nonceA)), .handled)
        XCTAssertNil(mac.trackpad(Self.moveMessage(m, session: Self.nonceA)), "replayed q")
        XCTAssertEqual(mac.pointer, CGPoint(x: 105, y: 100))
    }

    func testInactiveCoordinatorLeavesTheLegacyPathUntouched() {
        let mac = FakeMac(pointer: CGPoint(x: 100, y: 100), displays: [Self.main], view: Self.main)
        XCTAssertEqual(mac.coordinator.before(["action": "click"], action: "click", stale: false, injector: mac.injector), .proceed(expect: nil))
        XCTAssertEqual(mac.trackpad(["type": "trackpad", "action": "move", "dx": 0.6, "dy": 0.0]), .handled)
        XCTAssertEqual(mac.trackpad(["type": "trackpad", "action": "move", "dx": 0.6, "dy": 0.0]), .handled)
        XCTAssertEqual(mac.pointer, CGPoint(x: 101, y: 100))
        XCTAssertTrue(mac.sent.isEmpty, "an old phone never receives pointer messages")
        XCTAssertFalse(mac.coordinator.begin(["n": "not-a-uuid"], injector: mac.injector))
        XCTAssertFalse(mac.coordinator.active)
    }

    // MARK: - Outbox metadata

    /// Root review L1: nearest-display clipping is not associative across an
    /// irregular layout, so summing two sequenced moves changes where the Mac
    /// lands. Model + real outbox + production coordinator, no merging allowed.
    func testSequencedMovesAreNeverCoalescedSoIrregularLayoutsStayExact() {
        let layout = [CGRect(x: 0, y: 0, width: 1000, height: 800), CGRect(x: 1000, y: 300, width: 1000, height: 800)]
        // The arithmetic that made merging unsafe, on the shared step itself.
        let once = RelativePointerStep.apply(from: CGPoint(x: 600, y: 100), remainder: .zero, dx: 600, dy: 100, displays: layout).point!
        let twice = RelativePointerStep.apply(from: once, remainder: .zero, dx: 600, dy: 100, displays: layout).point!
        let summed = RelativePointerStep.apply(from: CGPoint(x: 600, y: 100), remainder: .zero, dx: 1200, dy: 200, displays: layout).point!
        XCTAssertEqual(twice, CGPoint(x: 1800, y: 400)); XCTAssertEqual(summed, CGPoint(x: 1800, y: 300))

        let mac = FakeMac(pointer: CGPoint(x: 600, y: 100), displays: layout, view: layout[0])
        var model = started(mac)
        var writes: [[String: Any]] = []
        var release: ((Bool) -> Void)?
        let outbox = InputControlOutbox(clock: { 0 }, write: { frame, done in
            writes.append(try! JSONSerialization.jsonObject(with: frame.dropFirst(4)) as! [String: Any]); release = done
        }, failure: {})
        outbox.enqueue(["type": "ping"])   // holds the socket: the moves below queue together
        let a = model.move(dx: 600, dy: 100, now: 0)!, b = model.move(dx: 600, dy: 100, now: 0)!
        outbox.enqueue(Self.moveMessage(a, session: Self.nonceA)); outbox.enqueue(Self.moveMessage(b, session: Self.nonceA))
        XCTAssertEqual(model.displayed(now: 0), CGPoint(x: 1800, y: 400))
        let click = Self.press("dragBegan", model, now: 0)
        outbox.enqueue(click)
        while writes.count < 4, let done = release { release = nil; done(true) }
        XCTAssertEqual(writes.map { $0["q"] as? Int }, [nil, a.q, b.q, nil], "each sequenced move written on its own")
        for w in writes.dropFirst() { mac.trackpad(w) }
        XCTAssertEqual(mac.posted.last?.type, .leftMouseDown, "the press lands where the phone showed it")
        XCTAssertEqual(mac.posted.last?.location, CGPoint(x: 1800, y: 400))
        Self.deliver(mac.take(), to: &model)
        XCTAssertEqual(model.displayed(now: 0), mac.pointer)
        mac.injector.releaseAll()
    }

    func testOutboxKeepsLegacyMergingAndSheddingAndReportsSequencedDiscards() {
        var now = 0.0
        var writes: [[String: Any]] = []
        var release: ((Bool) -> Void)?
        let outbox = InputControlOutbox(clock: { now }, write: { frame, done in
            writes.append(try! JSONSerialization.jsonObject(with: frame.dropFirst(4)) as! [String: Any]); release = done
        }, failure: {})
        var discarded: [[String: Any]] = []
        outbox.onDiscard = { discarded.append($0) }
        func move(_ q: Int?, _ n: String = LocalPointerTests.nonceA) -> [String: Any] {
            var o: [String: Any] = ["type": "trackpad", "action": "move", "dx": 1.0, "dy": 0.0]
            if let q { o["q"] = q; o["n"] = n }
            return o
        }
        outbox.enqueue(move(nil))                              // written immediately
        outbox.enqueue(move(nil)); outbox.enqueue(move(nil))   // legacy: still merged exactly
        outbox.enqueue(move(1)); outbox.enqueue(move(2)); outbox.enqueue(move(3, Self.nonceB))
        release?(true)
        XCTAssertEqual(writes.count, 2); XCTAssertEqual(writes[1]["dx"] as? Double, 2); XCTAssertNil(writes[1]["q"])
        now = 1   // the rest are stale by the time the socket frees: shed, never replayed
        release?(true)
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(discarded.compactMap { $0["q"] as? Int }, [1, 2, 3])
        XCTAssertEqual(discarded.compactMap { $0["n"] as? String }, [Self.nonceA, Self.nonceA, Self.nonceB], "each carries its own session")
        XCTAssertTrue(discarded.allSatisfy { $0["q0"] == nil })
    }

    /// Touch mode two-finger tap: an absolute `touch moved` puts the real
    /// pointer at the touched point, then `secondaryClick` follows. The press
    /// must be checked against that point, not the older predicted position.
    func testTouchModeSecondaryTapIsCheckedAtTheTouchedPoint() {
        // A letterboxed, negative-origin viewed display: the phone must map the
        // touch with exactly the Mac's arithmetic.
        let shown = Self.topology[1]
        let content = DisplayViewMapping.aspectFit(display: shown.size, video: CGSize(width: 1920, height: 1080))
        let mac = FakeMac(pointer: CGPoint(x: -900, y: 100), displays: Self.topology, view: shown, content: content)
        mac.injector.setView(DisplayViewMapping(displayID: 1, content: content, own: false))
        var model = started(mac)
        let touch = (x: 0.43, y: 0.61)
        // What the phone sent before this fix: the predicted (old) position.
        let stale = Self.press("secondaryClick", model, now: 0, pid: 1)
        mac.injector.handleTouch(phase: "moved", x: touch.x, y: touch.y)
        XCTAssertEqual(mac.trackpad(stale), .refused("moved"), "old predicted position is refused, so the right-click never posted")
        XCTAssertFalse(mac.posted.contains { $0.type == .rightMouseDown })
        Self.deliver(mac.take(), to: &model)
        // The fix: expectation at the touched point, on the current epoch.
        mac.injector.handleTouch(phase: "moved", x: touch.x, y: touch.y)
        let target = model.expectation(atVideoX: touch.x, y: touch.y)!
        var press: [String: Any] = ["type": "trackpad", "action": "secondaryClick", "n": Self.nonceA, "pid": 2]
        press["ex"] = target.x; press["ey"] = target.y; press["g"] = target.epoch
        XCTAssertEqual(mac.trackpad(press), .handled)
        let expected = DisplayViewMapping(displayID: 1, content: content, own: false).globalPoint(x: touch.x, y: touch.y, bounds: shown)
        XCTAssertEqual(mac.posted.last?.type, .rightMouseUp)
        XCTAssertEqual(mac.posted.last?.location, expected)
        XCTAssertEqual(CGPoint(x: target.x, y: target.y), expected)
        // Not predicting (no geometry/state yet): no target, the phone refuses locally.
        var fresh = LocalPointerModel(); fresh.begin(session: Self.nonceB)
        XCTAssertNil(fresh.expectation(atVideoX: 0.5, y: 0.5))
    }

    // MARK: - Simulation: latency, jitter, coalescing, drops, physical input

    struct SimulationReport { var moves = 0, predicted = 0, exactPredictions = 0, presses = 0, posted = 0, refused = 0, localRefusals = 0
        var maxLegacyLagMs = 0.0, meanLegacyLagMs = 0.0, maxErrorAfterQuiet = 0.0 }

    func simulate(seed: UInt64, dropRate: Double, staleRate: Double, physicalAt: Double?) -> SimulationReport {
        var rng = SeededRandom(seed: seed)
        let mac = FakeMac(pointer: CGPoint(x: 700, y: 400), displays: Self.topology, view: Self.topology[0])
        var model = LocalPointerModel(); model.begin(session: Self.nonceA)
        XCTAssertTrue(mac.coordinator.begin(["n": Self.nonceA], injector: mac.injector))
        var toMac: [(t: Double, obj: [String: Any])] = [], toPhone: [(t: Double, obj: [String: Any])] = []
        var lastUp = 0.0, lastDown = 0.0
        func latency() -> Double { 0.008 + rng.next(0, 0.035) }   // 8–43 ms, jittered, in order (TCP)
        func flushMac(_ now: Double) {
            let messages = mac.take()
            for m in messages { lastDown = max(lastDown, now + latency()); toPhone.append((lastDown, m)) }
        }
        flushMac(0)
        var report = SimulationReport()
        var sentAt: [Int: Double] = [:], legacyLags: [Double] = []
        var shownAtSend: [Int: CGPoint] = [:]
        var pressExpect: [Int: CGPoint] = [:]
        var pid = 0
        var t = 0.0
        while t < 4.0 || !toMac.isEmpty || !toPhone.isEmpty {
            // Mac side, in arrival order.
            while let first = toMac.first, first.t <= t {
                toMac.removeFirst()
                let obj = first.obj, action = obj["action"] as? String ?? ""
                let stale = action == "move" && rng.next(0, 1) < staleRate
                let result = mac.trackpad(obj, stale: stale)
                if action == "move", let q = obj["q"] as? Int, !stale, let shown = shownAtSend[q], physicalAt == nil, dropRate == 0 {
                    if shown == mac.pointer { report.exactPredictions += 1 }
                }
                if let p = obj["pid"] as? Int, result == .handled, let e = pressExpect[p] {
                    XCTAssertLessThanOrEqual(abs(mac.posted.last!.location.x - e.x), PointerWire.pressTolerance)
                    XCTAssertLessThanOrEqual(abs(mac.posted.last!.location.y - e.y), PointerWire.pressTolerance)
                    report.posted += 1
                } else if obj["pid"] != nil { report.refused += 1 }
                flushMac(t)
            }
            if let physicalAt, abs(t - physicalAt) < 0.0005 { mac.pointer = CGPoint(x: 1300, y: 900) }
            if Int((t * 1000).rounded()) % 8 == 0 { mac.coordinator.emit(injector: mac.injector); flushMac(t) }   // poll
            // Phone side.
            while let first = toPhone.first, first.t <= t {
                toPhone.removeFirst(); Self.deliver([first.obj], to: &model)
                // Legacy rendering would only move the cursor now: Mac echo of q <= a.
                if first.obj["type"] as? String == PointerWire.state, let a = first.obj["a"] as? Int {
                    for (q, sent) in sentAt where q <= a { legacyLags.append(t - sent); sentAt[q] = nil }
                }
            }
            if t < 4.0, Int((t * 1000).rounded()) % 8 == 0 {
                if let m = model.move(dx: rng.next(-9, 12), dy: rng.next(-7, 7), now: t) {
                    report.moves += 1; sentAt[m.q] = t
                    if let shown = model.displayed(now: t) { shownAtSend[m.q] = shown; report.predicted += 1 }
                    if rng.next(0, 1) < dropRate {
                        model.discarded(from: m.q, through: m.q, session: Self.nonceA)   // outbox shed it
                    } else {
                        lastUp = max(lastUp, t + latency()); toMac.append((lastUp, Self.moveMessage(m, session: Self.nonceA)))
                    }
                }
                if Int((t * 1000).rounded()) % 200 == 0, t > 0.1 {
                    report.presses += 1
                    if let e = model.expectation(now: t) {
                        pid += 1; pressExpect[pid] = CGPoint(x: e.x, y: e.y)
                        lastUp = max(lastUp, t + latency()); toMac.append((lastUp, Self.press("click", model, now: t, pid: pid)))
                    } else { report.localRefusals += 1 }
                }
            }
            t = (t * 1000 + 1).rounded() / 1000
        }
        mac.coordinator.emit(injector: mac.injector); Self.deliver(mac.take(), to: &model)
        let final = model.displayed(now: t)!
        report.maxErrorAfterQuiet = hypot(final.x - mac.pointer.x, final.y - mac.pointer.y)
        report.maxLegacyLagMs = (legacyLags.max() ?? 0) * 1000
        report.meanLegacyLagMs = legacyLags.isEmpty ? 0 : legacyLags.reduce(0, +) / Double(legacyLags.count) * 1000
        return report
    }

    func testSimulatedLinkCleanRunPredictsExactlyAndEveryPressLandsWhereShown() {
        let r = simulate(seed: 11, dropRate: 0, staleRate: 0, physicalAt: nil)
        print("SIM clean: \(r)")
        XCTAssertGreaterThan(r.moves, 300)
        XCTAssertGreaterThan(r.predicted, r.moves - 10, "predicting from the first acknowledgement on")
        XCTAssertEqual(r.exactPredictions, r.predicted, "every shown position equals the Mac's position for the same moves")
        XCTAssertEqual(r.refused + r.localRefusals, 0)
        XCTAssertEqual(r.posted, r.presses)
        XCTAssertEqual(r.maxErrorAfterQuiet, 0)
        // Simulated link only (8–43 ms each way): the echo-driven cursor would
        // trail by a round trip; the local pointer is drawn at send time.
        XCTAssertGreaterThan(r.meanLegacyLagMs, 16)
    }

    func testSimulatedLinkWithDropsStaleSkipsAndPhysicalMouseNeverMisclicksAndConverges() {
        for seed in [3, 5, 8, 13] as [UInt64] {
            let r = simulate(seed: seed, dropRate: 0.03, staleRate: 0.03, physicalAt: 2.0)
            print("SIM faults seed \(seed): \(r)")
            XCTAssertEqual(r.maxErrorAfterQuiet, 0, "seed \(seed)")
            XCTAssertEqual(r.posted + r.refused + r.localRefusals, r.presses, "every press posted at the shown point or refused")
        }
    }
}

/// Deterministic generator for reproducible traces.
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next(_ lo: Double, _ hi: Double) -> Double {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return lo + (hi - lo) * Double(state % 1_000_000) / 1_000_000
    }
}
