import XCTest

final class LockedMacUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(mode: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-DuoUIPreviewHome", "ready", "-onboardingDismissed", "YES",
                               "-DuoUIPreviewLockedMac", mode]
        app.launch()
        return app
    }

    func testFaceIDFallbackShowsHonestCopyAndNoPasswordField() {
        let app = launch(mode: "faceID")
        XCTAssertTrue(app.staticTexts["locked-mac-title"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.staticTexts["locked-mac-title"].label, "Unlock on your Mac")
        XCTAssertTrue(app.staticTexts["locked-mac-explanation"].label.contains("directly on your Mac"))

        let approve = app.buttons["locked-mac-approve"]
        XCTAssertTrue(approve.waitForExistence(timeout: 5))
        XCTAssertTrue(approve.label.contains("Continue with Face ID"))
        XCTAssertTrue(app.staticTexts["locked-mac-auth-note"].label.contains("does not unlock your Mac"))

        // Never show a remote Mac password field.
        XCTAssertEqual(app.secureTextFields.count, 0)
        XCTAssertEqual(app.textFields.count, 0)

        app.buttons["locked-mac-cancel"].tap()
        XCTAssertTrue(app.buttons["home-plans"].waitForExistence(timeout: 5))
    }

    func testTouchIDAndUnavailableBiometricsAdaptButtonAndCopy() {
        let touchApp = launch(mode: "touchID")
        XCTAssertTrue(touchApp.buttons["locked-mac-approve"].waitForExistence(timeout: 15))
        XCTAssertTrue(touchApp.buttons["locked-mac-approve"].label.contains("Continue with Touch ID"))
        XCTAssertTrue(touchApp.staticTexts["locked-mac-auth-note"].label.contains("Touch ID"))
        XCTAssertEqual(touchApp.secureTextFields.count, 0)

        let unavailableApp = launch(mode: "unavailable")
        XCTAssertTrue(unavailableApp.buttons["locked-mac-approve"].waitForExistence(timeout: 15))
        XCTAssertTrue(unavailableApp.buttons["locked-mac-approve"].label.contains("Approve SideExtend connection"))
        XCTAssertTrue(unavailableApp.staticTexts["locked-mac-auth-note"].label.contains("isn’t set up"))
        XCTAssertEqual(unavailableApp.secureTextFields.count, 0)
    }

    func testCancelledBiometricsShowsNoticeAndInterruptedSessionExplainsPause() {
        let cancelApp = launch(mode: "cancel")
        let approve = cancelApp.buttons["locked-mac-approve"]
        XCTAssertTrue(approve.waitForExistence(timeout: 15))
        approve.tap()
        XCTAssertTrue(cancelApp.staticTexts["locked-mac-notice"].waitForExistence(timeout: 5))
        XCTAssertTrue(cancelApp.staticTexts["locked-mac-notice"].label.contains("canceled"))
        XCTAssertTrue(approve.exists, "User can retry after cancelling")

        let interruptedApp = launch(mode: "interrupted")
        XCTAssertTrue(interruptedApp.staticTexts["locked-mac-explanation"].waitForExistence(timeout: 15))
        XCTAssertTrue(interruptedApp.staticTexts["locked-mac-explanation"].label.contains("paused the stream"))
    }
}
