import XCTest
import Network
import CryptoKit
import AVFoundation

/// Connected flow: a real `StreamReceiver` (the phone) admits a paired TLS-PSK
/// stream from a scripted Mac that runs the production `PointerFeedbackCoordinator`
/// with an injected `InputInjector`. No owner pointer, capture or system input.
@MainActor
final class LocalPointerFlowTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 1000, height: 800)

    private func send(_ c: NWConnection, _ obj: [String: Any]) {
        let payload = try! JSONSerialization.data(withJSONObject: obj)
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: 4); frame.append(payload)
        c.send(content: frame, completion: .contentProcessed { _ in })
    }
    /// The existing generated H.264 fixture (TrustedConnectionTests), as one
    /// length-prefixed binary frame on the same paired connection.
    private func sendVideo(_ c: NWConnection) throws {
        let frame = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/paired-frame.h264"))
        var length = UInt32(frame.count).bigEndian
        var packet = Data(bytes: &length, count: 4); packet.append(frame)
        c.send(content: packet, completion: .contentProcessed { _ in })
    }
    private func read(_ c: NWConnection, _ handle: @escaping ([String: Any]) -> Void) {
        c.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] header, _, _, error in
            guard error == nil, let header, header.count == 4 else { return }
            let count = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard count > 0, count < 1 << 20 else { return }
            c.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { handle(obj) }
                Task { @MainActor in self?.read(c, handle) }
            }
        }
    }
    private func until(_ timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    private struct Harness {
        let receiver: StreamReceiver
        let connection: NWConnection
    }
    private func connect(offerPointer: Bool, offerKeyboard: Bool = false, mac: LocalPointerTests.FakeMac,
                         handle: @escaping ([String: Any], NWConnection) -> Bool) async throws -> Harness {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Pointer QA")
        let key = SymmetricKey(size: .bits256)
        var port: NWEndpoint.Port?
        let ready = expectation(description: "paired listener")
        try receiver.startPairedStream(key: key, identity: "pointer-flow", onReady: { port = $0; ready.fulfill() })
        await fulfillment(of: [ready], timeout: 5)
        let c = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(port), using: PairedTransport.parameters(key: key, identity: "pointer-flow"))
        c.stateUpdateHandler = { [weak self] state in
            guard case .ready = state else { return }
            Task { @MainActor in
                self?.read(c) { obj in
                    Task { @MainActor in
                        if handle(obj, c) { return }
                        switch obj["type"] as? String {
                        case "hello":
                            var welcome: [String: Any] = ["type": "welcome", "pv": WireProtocol.version, "min": 1, "trackpad": true]
                            if offerPointer { welcome[PointerWire.capability] = true }
                            if offerKeyboard { welcome["keyboard"] = true }
                            self?.send(c, welcome)
                        case PointerWire.sync:
                            mac.coordinator.begin(obj, injector: mac.injector)
                        case "trackpad":
                            mac.trackpad(obj)
                        case "touch":
                            mac.injector.handleTouch(phase: obj["phase"] as? String ?? "", x: obj["x"] as? Double ?? 0, y: obj["y"] as? Double ?? 0)
                            mac.coordinator.emit(injector: mac.injector)
                        case "inputReset":
                            mac.injector.releaseAll(); mac.coordinator.emit(injector: mac.injector)
                        default: break
                        }
                        for m in mac.take() { self?.send(c, m) }
                    }
                }
            }
        }
        c.start(queue: .main)
        return Harness(receiver: receiver, connection: c)
    }
    private func stop(_ h: Harness) async {
        h.connection.cancel()
        let stopped = expectation(description: "stopped"); h.receiver.stop { stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 5)
    }

    func testAuthenticatedSessionDrawsBeforeAcknowledgementAndPressesLandWhereShown() async throws {
        let mac = LocalPointerTests.FakeMac(pointer: CGPoint(x: 500, y: 400), displays: [main], view: main)
        var received: [[String: Any]] = []
        var paused = false, held: [[String: Any]] = []
        let h = try await connect(offerPointer: true, mac: mac) { obj, _ in
            received.append(obj)
            if paused, obj["type"] as? String == "trackpad" { held.append(obj); return true }
            return false
        }
        let receiver = h.receiver
        var speed = 2   // gain 1.5: fractional input
        receiver.trackpadSpeedLevel = { speed }
        var cursor: [(x: Double, y: Double, visible: Bool, localTrackpadMove: Bool)] = []
        receiver.onCursor = { cursor.append(($0, $1, $2, $3)) }
        var feedback: [PhoneInputFeedback] = []
        receiver.inputFeedback = { feedback.append($0) }
        let started = await until { receiver.pointerModel.active && receiver.macSupportsTrackpad && receiver.macSupportsPointerAck }
        XCTAssertTrue(started)
        XCTAssertTrue(received.contains { $0["type"] as? String == PointerWire.sync })
        XCTAssertEqual(receiver.videoSize, .zero)

        // 1. Drawn in the same call, before the Mac has seen the move, while real
        //    H.264 video is delivered on the same paired connection.
        try sendVideo(h.connection)
        let drawsBefore = cursor.count
        receiver.sendTrackpad(.move(10, 4))
        XCTAssertEqual(cursor.count, drawsBefore + 1)
        XCTAssertEqual(cursor.last?.localTrackpadMove, true)
        XCTAssertEqual(cursor.last?.x ?? 0, 0.515, accuracy: 1e-9); XCTAssertEqual(cursor.last?.y ?? 0, 406.0 / 800, accuracy: 1e-9)
        XCTAssertEqual(mac.pointer, CGPoint(x: 500, y: 400), "not yet processed by the Mac")
        let acked = await until { receiver.pointerModel.base?.a == 1 && receiver.pointerModel.pending.isEmpty }
        XCTAssertTrue(acked)
        XCTAssertEqual(cursor.last?.localTrackpadMove, false)
        let decoded = await until { receiver.videoSize == CGSize(width: 640, height: 360) }
        XCTAssertTrue(decoded, "H.264 format decoded and frame delivered alongside pointer acknowledgements")
        XCTAssertTrue(receiver.pointerModel.active)
        XCTAssertEqual(mac.pointer, CGPoint(x: 515, y: 406))
        XCTAssertEqual(receiver.pointerModel.displayed(now: ProcessInfo.processInfo.systemUptime), mac.pointer)
        let move = received.last { $0["action"] as? String == "move" }
        XCTAssertEqual(move?["q"] as? Int, 1); XCTAssertNotNil(move?["n"]); XCTAssertEqual(move?["dx"] as? Double, 15)

        // 2. Tiny deltas: sub-point accumulation survives acknowledgements.
        speed = 1   // gain 0.75
        try sendVideo(h.connection)   // video keeps flowing between acknowledgements
        for _ in 0..<8 { receiver.sendTrackpad(.move(0.5, 0)) }
        let tiny = await until { mac.pointer.x == 518 && receiver.pointerModel.pending.isEmpty }
        XCTAssertTrue(tiny, "\(mac.pointer)")
        XCTAssertTrue(receiver.connected); XCTAssertEqual(receiver.videoSize, CGSize(width: 640, height: 360))

        // 3. A click lands exactly where shown; feedback only after the Mac confirms.
        receiver.sendTrackpad(.click(1))
        XCTAssertTrue(feedback.isEmpty, "no click feedback before the Mac posted it")
        let clicked = await until { feedback == [.click] }
        XCTAssertTrue(clicked)
        XCTAssertEqual(mac.posted.suffix(2).map(\.type), [.leftMouseDown, .leftMouseUp])
        XCTAssertEqual(mac.posted.last?.location, CGPoint(x: 518, y: 406))

        // 4. The real pointer moved (simulated physical mouse) before the phone knew:
        //    nothing is pressed, guidance is shown, the real position is drawn.
        let postedBefore = mac.posted.count
        mac.pointer = CGPoint(x: 100, y: 100)
        receiver.sendTrackpad(.click(1))
        let refused = await until { receiver.keyboardError?.contains("Click not sent") == true }
        XCTAssertTrue(refused)
        XCTAssertEqual(mac.posted.count, postedBefore)
        XCTAssertEqual(feedback, [.click], "no success feedback for a refused click")
        let rebased = await until { receiver.pointerModel.displayed(now: ProcessInfo.processInfo.systemUptime) == CGPoint(x: 100, y: 100) }
        XCTAssertTrue(rebased)

        // 5. A drag released before its confirmation arrives: no phantom hold feedback.
        receiver.sendTrackpad(.dragBegan); receiver.sendTrackpad(.dragEnded)
        let dragged = await until { mac.posted.last?.type == .leftMouseUp && mac.posted.count == postedBefore + 2 }
        XCTAssertTrue(dragged)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(feedback.contains(.hold))

        // 6. Legacy `cursor` positions never move the predicted pointer.
        let s = receiver.pointerModel.base?.s ?? 0
        send(h.connection, ["type": "cursor", "x": 0.9, "y": 0.9, "v": 1, "s": 999_999])
        mac.coordinator.emit(injector: mac.injector, force: true); for m in mac.take() { send(h.connection, m) }
        let stateArrived = await until { (receiver.pointerModel.base?.s ?? 0) > s }
        XCTAssertTrue(stateArrived)
        XCTAssertNotEqual(receiver.cursorState.x, 0.9)

        // 7. Old-session discard callbacks cannot retire this session's moves.
        paused = true
        receiver.sendTrackpad(.move(4, 0))
        let q = receiver.pointerModel.lastSentQ
        XCTAssertEqual(receiver.pointerModel.pending.map(\.q), [q])
        receiver.pointerMovesDiscarded(["type": "trackpad", "action": "move", "n": UUID().uuidString, "q": q])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(receiver.pointerModel.pending.map(\.q), [q])

        // 8. Stalled acknowledgements (>0.5 s): prediction suspends, a press is
        //    refused locally (never sent), then everything converges.
        try await Task.sleep(nanoseconds: 600_000_000)
        let drawsStalled = cursor.count
        receiver.sendTrackpad(.move(4, 0))
        XCTAssertEqual(cursor.count, drawsStalled, "frozen, not predicting from a stale anchor")
        receiver.sendTrackpad(.click(1))
        XCTAssertEqual(receiver.keyboardError, PointerNoticeCopy.waiting)
        let heldClicks = { held.filter { $0["action"] as? String == "click" }.count }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(heldClicks(), 0)
        paused = false
        for obj in held { mac.trackpad(obj) }
        held.removeAll()
        for m in mac.take() { send(h.connection, m) }
        let converged = await until {
            receiver.pointerModel.pending.isEmpty
                && receiver.pointerModel.displayed(now: ProcessInfo.processInfo.systemUptime) == mac.pointer
        }
        XCTAssertTrue(converged)
        XCTAssertEqual(mac.pointer, CGPoint(x: 106, y: 100))

        // 9. Touch mode two-finger tap: move to the touched point, then a right-click
        //    checked there (not at the trackpad pointer); feedback after confirmation.
        let rightClicksBefore = mac.posted.filter { $0.type == .rightMouseDown }.count
        receiver.sendTouch(phase: "moved", x: 0.25, y: 0.5)
        receiver.sendTrackpad(.secondaryClick, atVideo: (0.25, 0.5))
        let rightClicked = await until { mac.posted.filter { $0.type == .rightMouseDown }.count == rightClicksBefore + 1 }
        XCTAssertTrue(rightClicked)
        XCTAssertEqual(mac.posted.last?.type, .rightMouseUp); XCTAssertEqual(mac.posted.last?.location, CGPoint(x: 250, y: 400))
        let rightFeedback = await until { feedback.contains(.secondaryClick) }
        XCTAssertTrue(rightFeedback)

        // 10. The session ends with the connection.
        h.connection.cancel()
        let ended = await until { receiver.pointerModel.session == nil && !receiver.macSupportsPointerAck }
        XCTAssertTrue(ended)
        await stop(h)
    }

    func testHeldTrackpadGestureDragsAcrossTheAuthenticatedConnection() async throws {
        let origin = CGPoint(x: 500, y: 400)
        let mac = LocalPointerTests.FakeMac(pointer: origin, displays: [main], view: main)
        let h = try await connect(offerPointer: true, offerKeyboard: true, mac: mac) { _, _ in false }
        let receiver = h.receiver
        receiver.trackpadSpeedLevel = { 4 }
        var feedback: [PhoneInputFeedback] = []
        receiver.inputFeedback = { feedback.append($0) }
        let started = await until { receiver.pointerModel.active && receiver.macSupportsTrackpad }
        XCTAssertTrue(started)
        send(h.connection, ["type": "keyboardFocus", "token": "editable-field", "kind": "editable", "interaction": 0, "phoneIntent": false])
        let focusArrived = await until { receiver.keyboardPresentation.focus != nil }
        XCTAssertTrue(focusArrived)
        receiver.showPhoneKeyboard()
        XCTAssertTrue(receiver.keyboardPresentation.visible)

        var gesture = TrackpadGestureState()
        _ = gesture.update(points: [.zero], time: 1)
        _ = gesture.update(points: [CGPoint(x: 1, y: 0)], time: 1.39)
        // UIKit's first deliberate move arrives before the scheduled timer callback.
        let commands = gesture.update(points: [CGPoint(x: 11, y: 0)], time: 1.41)
        XCTAssertEqual(commands, [.dragBegan, .move(10, 0)])
        for command in commands { receiver.sendTrackpad(command) }
        let dragging = await until { mac.posted.last?.type == .leftMouseDragged && feedback == [.hold] }
        XCTAssertTrue(dragging)
        XCTAssertEqual(mac.posted.map(\.type), [.leftMouseDown, .leftMouseDragged])
        XCTAssertEqual(mac.posted.first?.location, origin)
        let destination = CGPoint(x: 540, y: 400)
        XCTAssertEqual(mac.posted.last?.location, destination)

        send(h.connection, ["type": "keyboardFocus", "token": "window-title", "kind": "notEditable", "interaction": 0, "phoneIntent": false])
        let focusChanged = await until { receiver.keyboardPresentation.focus?.token == "window-title" }
        XCTAssertTrue(focusChanged)
        XCTAssertTrue(receiver.keyboardPresentation.presented)
        XCTAssertFalse(receiver.keyboardPresentation.acceptsNativeText)
        XCTAssertEqual(mac.posted.last?.type, .leftMouseDragged)

        for command in gesture.update(points: [], time: 1.6) { receiver.sendTrackpad(command) }
        let released = await until { mac.posted.last?.type == .leftMouseUp }
        XCTAssertTrue(released)
        XCTAssertEqual(mac.posted.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        let eventNumber = mac.posted.first?.getIntegerValueField(.mouseEventNumber) ?? 0
        XCTAssertGreaterThan(eventNumber, 0)
        XCTAssertEqual(mac.posted.map { $0.getIntegerValueField(.mouseEventNumber) }, [eventNumber, eventNumber, eventNumber])
        XCTAssertEqual(mac.posted.last?.location, destination)
        XCTAssertEqual(feedback, [.hold])
        XCTAssertFalse(receiver.keyboardPresentation.presented, "focus-driven dismissal takes effect after release")
        XCTAssertTrue(gesture.cancel().isEmpty)
        await stop(h)
    }

    func testMacWithoutCapabilityKeepsTheLegacyWireAndEcho() async throws {
        let mac = LocalPointerTests.FakeMac(pointer: CGPoint(x: 500, y: 400), displays: [main], view: main)
        var received: [[String: Any]] = []
        let h = try await connect(offerPointer: false, mac: mac) { obj, _ in received.append(obj); return false }
        let receiver = h.receiver
        receiver.trackpadSpeedLevel = { 2 }
        let ready = await until { receiver.macSupportsTrackpad }
        XCTAssertTrue(ready)
        receiver.sendTrackpad(.move(1, 0.5)); receiver.sendTrackpad(.click(1))
        let arrived = await until { received.contains { $0["action"] as? String == "click" } }
        XCTAssertTrue(arrived)
        XCTAssertFalse(received.contains { $0["type"] as? String == PointerWire.sync })
        for obj in received where obj["type"] as? String == "trackpad" {
            XCTAssertEqual(Set(obj.keys).intersection(["q", "q0", "n", "ex", "ey", "g", "pid"]), [], "byte-identical legacy fields")
        }
        let move = received.first { $0["action"] as? String == "move" }
        XCTAssertEqual(move?["dx"] as? Double, 1.5, "fractional deltas unchanged for an old Mac")
        XCTAssertNil(receiver.pointerModel.session)
        send(h.connection, ["type": "cursor", "x": 0.9, "y": 0.25, "v": 1, "s": 1])
        let echoed = await until { receiver.cursorState.x == 0.9 }
        XCTAssertTrue(echoed, "the Mac's echo still drives the cursor")
        await stop(h)
    }
}
