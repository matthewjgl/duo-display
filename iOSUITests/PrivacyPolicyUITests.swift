import XCTest

final class PrivacyPolicyUITests: XCTestCase {
    func testReadPolicyBeforePairingAndReturnToSetup() {
        let app = launch("welcome")
        openPolicy(in: app)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Find My Mac"].waitForExistence(timeout: 5))
    }

    func testReadPolicyFromSettings() {
        let app = launch("settings")
        openPolicy(in: app)
    }

    private func launch(_ scene: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-DuoUIPreviewScene", scene]
        app.launch()
        let anchor = scene == "welcome" ? app.buttons["Find My Mac"] : app.navigationBars["Session controls"]
        XCTAssertTrue(anchor.waitForExistence(timeout: 12))
        return app
    }

    private func openPolicy(in app: XCUIApplication) {
        let policy = app.buttons["Privacy Policy"].firstMatch
        for _ in 0..<8 {
            if policy.exists && policy.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(policy.isHittable)
        policy.tap()
        XCTAssertTrue(app.staticTexts["Your devices"].waitForExistence(timeout: 5))
        let help = app.staticTexts["Help and deletion requests"]
        for _ in 0..<6 {
            if help.exists && help.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(help.isHittable)
        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.lifetime = .keepAlways
        add(evidence)
    }
}
