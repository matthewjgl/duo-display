import XCTest

final class UnlimitedPlansUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(seconds: Int, layout: String = "studio", connected: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-DuoUIPreviewHome", "ready", "-onboardingDismissed", "YES",
                               "-sideextend.home.layout", layout, "-SideExtendPreviewSecondsLeft", "\(seconds)"]
        if connected { app.launchArguments += ["-DuoUIPreviewConnected", "YES"] }
        app.launchEnvironment = ["TEST_MONTHLY_PRICE": "$2.99", "TEST_LIFETIME_PRICE": "$29.99"]
        app.launch()
        return app
    }

    func testFreeTimeOffersAndPrivacyFromHomeAndSettings() {
        let app = launch(seconds: 600)
        let home = app.buttons["home-plans"]
        XCTAssertTrue(home.waitForExistence(timeout: 15))
        XCTAssertTrue(home.label.contains("10:00"))
        keep(app, "free-home")
        home.tap()
        XCTAssertTrue(app.buttons["plans-monthly"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["plans-monthly"].label.contains("$2.99"))
        XCTAssertTrue(app.buttons["plans-lifetime"].label.contains("$29.99"))
        keep(app, "unlimited-plans")
        let privacy = app.buttons["Privacy Policy"].firstMatch
        if !privacy.isHittable { app.swipeUp() }
        XCTAssertTrue(privacy.isHittable)
        privacy.tap()
        XCTAssertTrue(app.staticTexts["Your devices"].waitForExistence(timeout: 5))
        // Compact layouts can place Back in a separate system toolbar.
        let toolbarBack = app.buttons["BackButton"].firstMatch
        let back = toolbarBack.exists ? toolbarBack : app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.isHittable)
        back.tap()
        XCTAssertTrue(app.buttons["plans-done"].waitForExistence(timeout: 5))
        app.buttons["plans-done"].tap()
        app.buttons["home-settings"].tap()
        let plans = app.buttons["settings-plans"]
        XCTAssertTrue(plans.waitForExistence(timeout: 5))
        plans.tap()
        XCTAssertTrue(app.buttons["plans-lifetime"].waitForExistence(timeout: 5))
    }

    func testSpentTimeBlocksSessionActionsButLeavesHomeAvailable() {
        let app = launch(seconds: 0)
        XCTAssertTrue(app.buttons["home-plans"].waitForExistence(timeout: 15))
        for action in ["home-quick-connect", "desktop-availability-wifi", "home-second-display",
                       "desktop-availability-awayFromHome", "desktop-availability-usb", "home-trackpad"] {
            let button = app.buttons[action]
            if !button.isHittable { app.swipeUp() }
            button.tap()
            XCTAssertTrue(app.staticTexts["plans-remaining"].waitForExistence(timeout: 5), action)
            XCTAssertTrue(app.staticTexts["plans-remaining"].label.contains("used your free time"))
            app.buttons["plans-done"].tap()
        }
        XCTAssertTrue(app.buttons["home-pair-new-mac"].isEnabled)
        XCTAssertTrue(app.buttons["home-settings"].isEnabled)
    }

    func testClassicShowsRemainingMinutes() {
        let app = launch(seconds: 125, layout: "classic")
        XCTAssertTrue(app.buttons["home-plans"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["home-plans"].label.contains("2:05"))
        app.buttons["home-plans"].tap()
        XCTAssertTrue(app.staticTexts["plans-remaining"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["plans-remaining"].label.contains("2:05"))
    }

    func testActiveFreeSessionWarnsThenReturnsToHomeAtExpiry() {
        let app = launch(seconds: 7, connected: true)
        XCTAssertTrue(app.staticTexts["free-time-warning"].waitForExistence(timeout: 15))
        keep(app, "free-time-warning")
        XCTAssertTrue(app.staticTexts["plans-remaining"].waitForExistence(timeout: 12))
        keep(app, "free-time-used")
        app.buttons["plans-done"].tap()
        XCTAssertTrue(app.buttons["home-plans"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["home-plans"].label.contains("Free time used"))
    }

    func testTabletSessionButtonsStayInsideDisplayAfterRotation() throws {
        let app = launch(seconds: 390, connected: true)
        let handle = app.buttons["session-controls-handle"]
        XCTAssertTrue(handle.waitForExistence(timeout: 15))
        try XCTSkipIf(min(app.frame.width, app.frame.height) < 700, "Requires a tablet-sized window")
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original.isLandscape ? original : .portrait }
        func checkButton(_ button: XCUIElement, landscape: Bool) {
            let positioned = NSPredicate { _, _ in
                let bounds = app.frame
                guard (bounds.width > bounds.height) == landscape, button.isHittable else { return false }
                let frame = button.frame
                return frame.width >= 44 && frame.height >= 44 &&
                    bounds.insetBy(dx: 12, dy: 12).contains(frame)
            }
            let placement = XCTNSPredicateExpectation(predicate: positioned, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [placement], timeout: 5), .completed,
                           "\(button.label) \(button.frame) in \(app.frame)")
        }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let wide = orientation.isLandscape
            checkButton(handle, landscape: wide)
            handle.tap()
            checkButton(app.buttons["session-panel-close"], landscape: wide)
            let settings = app.buttons["session-control-settings"]
            if !settings.isHittable { app.swipeUp() }
            checkButton(settings, landscape: wide)
            settings.tap()
            XCTAssertTrue(app.navigationBars["Session controls"].waitForExistence(timeout: 5))
            let done = app.buttons["Done"].firstMatch
            let disconnect = app.buttons["Disconnect"].firstMatch
            checkButton(done, landscape: wide)
            checkButton(disconnect, landscape: wide)
            XCTAssertFalse(done.frame.intersects(disconnect.frame))
            // On a wide iPad the middle of this row is empty space between
            // the text and the ring. It should open plans just like the text.
            let plans = app.buttons["settings-plans"]
            XCTAssertTrue(plans.isHittable)
            plans.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(app.buttons["plans-lifetime"].waitForExistence(timeout: 5))
            app.buttons["plans-done"].tap()
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            done.tap()
        }
    }

    private func keep(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
