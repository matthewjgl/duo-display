import XCTest

/// Rearranging the in-session controls on a real iOS runtime, using the app's
/// DEBUG `session-panel` scene: every control offered, the arrangement saved
/// in UserDefaults, no connection.
final class SessionPanelArrangeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testHoldDragDropPersistsAndResets() throws {
        var app = launch(resetArrangement: true)
        let disconnect = control("disconnect", in: app)
        let stats = control("stats", in: app)
        let keyboard = control("keyboard", in: app)
        XCTAssertTrue(disconnect.waitForExistence(timeout: 15))
        keep(app, "1-idle")
        let disconnectBefore = disconnect.center
        let statsBefore = stats.center
        let previousPrivacySlot = control("privacyScreen", in: app).center
        XCTAssertEqual(stats.value as? String, "Off")

        // Hold Disconnect, then carry it onto Stats without lifting the finger.
        disconnect.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            .press(forDuration: 0.8,
                   thenDragTo: stats.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)),
                   withVelocity: .slow, thenHoldForDuration: 0.6)
        XCTAssertTrue(app.buttons["session-panel-done"].waitForExistence(timeout: 5), "dropping leaves the panel arranging")
        keep(app, "3-after-drop")

        try waitUntil { disconnect.center.isNear(statsBefore) }
        XCTAssertTrue(keyboard.center.isNear(disconnectBefore), "keyboard \(keyboard.center) vs \(disconnectBefore)")
        if abs(disconnectBefore.y - statsBefore.y) < 4 {
            XCTAssertTrue(stats.center.isNear(previousPrivacySlot), "Dragging along one row shifts Stats to the left")
        } else {
            XCTAssertTrue(stats.center.x > disconnect.center.x || stats.center.y > disconnect.center.y + 20)
        }
        XCTAssertTrue(app.buttons["session-panel-reset"].exists, "a changed arrangement offers Reset")
        let arranged = (disconnect: disconnect.center, stats: stats.center)

        // While arranging, a tap on a control does not use it.
        stats.tap()
        XCTAssertEqual(stats.value as? String, "Off")
        XCTAssertTrue(app.buttons["session-panel-done"].exists)

        // A tap on empty space locks the order in and keeps the panel open.
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 8, dy: app.frame.height * 0.5)).tap()
        XCTAssertTrue(app.buttons["session-panel-close"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["session-panel-done"].exists)
        XCTAssertTrue(disconnect.exists, "the panel stays open")
        keep(app, "4-locked")
        stats.tap()
        try waitUntil { stats.value as? String == "On" }

        // The order survives a relaunch.
        app.terminate()
        app = launch(resetArrangement: false)
        let relaunched = control("disconnect", in: app)
        XCTAssertTrue(relaunched.waitForExistence(timeout: 15))
        XCTAssertTrue(relaunched.center.isNear(arranged.disconnect), "\(relaunched.center) vs \(arranged.disconnect)")
        XCTAssertTrue(control("stats", in: app).center.isNear(arranged.stats))
        keep(app, "5-relaunched")

        // Holding still and letting go starts arranging and sets the control
        // back down, so another control can be picked up straight away.
        relaunched.press(forDuration: 0.8)
        let reset = app.buttons["session-panel-reset"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        let privacy = control("privacyScreen", in: app)
        let privacyBefore = privacy.center
        let relaunchedStats = control("stats", in: app)
        relaunchedStats.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            .press(forDuration: 0.1, thenDragTo: privacy.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)),
                   withVelocity: .slow, thenHoldForDuration: 0.5)
        try waitUntil { relaunchedStats.center.isNear(privacyBefore) }

        // Reset puts everything back.
        reset.tap()
        try waitUntil { relaunched.center.isNear(disconnectBefore) }
        XCTAssertTrue(control("stats", in: app).center.isNear(statsBefore))
        XCTAssertFalse(app.buttons["session-panel-reset"].exists, "nothing to reset in the standard order")
        app.buttons["session-panel-done"].tap()
        XCTAssertTrue(app.buttons["session-panel-close"].waitForExistence(timeout: 5))
    }

    /// While arranging, a drag picks a control up at once. The slow drag and
    /// long hold leave time for the host to record the mid-drag state.
    func testArrangingPicksUpPromptly() throws {
        let app = launch(resetArrangement: true)
        let disconnect = control("disconnect", in: app)
        XCTAssertTrue(disconnect.waitForExistence(timeout: 15))
        disconnect.press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["session-panel-done"].waitForExistence(timeout: 5))
        keep(app, "2-arranging")
        let zoom = control("zoom", in: app)
        let zoomBefore = zoom.center
        disconnect.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            .press(forDuration: 0.1,
                   thenDragTo: zoom.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)),
                   withVelocity: XCUIGestureVelocity(60), thenHoldForDuration: 2.5)
        try waitUntil { disconnect.center.isNear(zoomBefore) }
        XCTAssertTrue(app.buttons["session-panel-reset"].waitForExistence(timeout: 5))
        app.buttons["session-panel-reset"].tap()
        app.buttons["session-panel-done"].tap()
        XCTAssertTrue(app.buttons["session-panel-close"].waitForExistence(timeout: 5))
    }

    func testSwipeOnAControlScrollsAndATapStillWorks() throws {
        let app = launch(resetArrangement: true,
                         extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        let keyboard = control("keyboard", in: app)
        XCTAssertTrue(keyboard.waitForExistence(timeout: 15))
        let last = control("settings", in: app)
        let fits = last.isHittable && app.frame.contains(last.frame)
        let before = keyboard.frame
        XCTAssertEqual(keyboard.value as? String, "Off")
        keyboard.swipeUp()
        if fits {
            try waitUntil { abs(keyboard.frame.minY - before.minY) < 4 }
            XCTAssertTrue(last.isHittable, "A panel that fits stays fully accessible after a swipe")
        } else {
            try waitUntil { keyboard.frame.minY < before.minY - 40 }
        }
        XCTAssertFalse(app.buttons["session-panel-done"].exists, "a swipe never starts arranging")
        XCTAssertEqual(keyboard.value as? String, "Off", "a swipe does not press the control")
        keep(app, fits ? "6-fits" : "6-scrolled")

        let stats = control("stats", in: app)
        for _ in 0..<4 where !stats.isHittable { app.swipeUp() }
        XCTAssertEqual(stats.value as? String, "Off")
        stats.tap()
        try waitUntil { stats.value as? String == "On" }
        XCTAssertFalse(app.buttons["session-panel-done"].exists)
    }

    // MARK: - Helpers

    private func launch(resetArrangement: Bool, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-DuoUIPreviewScene", "session-panel"]
            + (resetArrangement ? ["-DuoUIPreviewResetArrangement", "YES"] : [])
            + extra
        app.launch()
        return app
    }

    private func control(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons["session-control-\(name)"]
    }

    private func keep(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func waitUntil(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("condition not met in \(timeout) s", file: file, line: line) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }
}

private extension XCUIElement {
    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
}

private extension CGPoint {
    /// Within a few points: arranging controls rock slightly about their centre.
    func isNear(_ other: CGPoint) -> Bool { abs(x - other.x) < 4 && abs(y - other.y) < 4 }
}
