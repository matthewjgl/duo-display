import XCTest

/// Studio's screen preview on the offline Home fixture. No Mac, network or
/// screen capture is involved: a successful refresh stores the drawn
/// stand-in picture from `MacScreenPreview.fixtureImage()`.
final class StudioPreviewUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testTurnOnPreviewsFromHomeAsksFirstThenRefreshes() throws {
        let app = launch("previews-off")
        let turnOn = app.buttons["home-preview-turn-on"]
        XCTAssertTrue(turnOn.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["home-preview-refresh"].exists, "No refresh that can only fail while previews are off")
        XCTAssertFalse(app.buttons["home-preview-status"].exists, "No failure badge while previews are off")
        keep(app, "previews-off")

        turnOn.tap()
        let confirm = app.alerts["Show Mac screen previews?"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(mentions(confirm, "on Home and in your widgets"))
        XCTAssertTrue(mentions(confirm, "turn off Show Mac screen previews in Settings"))
        keep(app, "confirm")
        confirm.buttons["Not Now"].tap()
        XCTAssertTrue(turnOn.waitForExistence(timeout: 5), "Not Now leaves previews off")
        XCTAssertFalse(app.buttons["home-preview-refresh"].exists)

        turnOn.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.buttons["Turn On"].tap()
        XCTAssertTrue(app.staticTexts["home-preview-updated"].waitForExistence(timeout: 10),
                      "Turning on refreshes once and shows the picture")
        XCTAssertFalse(turnOn.exists)
        XCTAssertFalse(app.buttons["home-preview-status"].exists, "No failure from before previews were on")
        XCTAssertTrue(app.buttons["home-preview-refresh"].exists)
        keep(app, "previews-on")
    }

    func testPreviewsTurnedOnInSettingsCanRefreshFromHome() throws {
        let app = launch("previews-off")
        XCTAssertTrue(app.buttons["home-preview-turn-on"].waitForExistence(timeout: 15))
        app.buttons["home-settings"].tap()
        let toggle = app.switches["Show Mac screen previews"]
        for _ in 0..<10 where !(toggle.exists && toggle.isHittable) { app.swipeUp() }
        XCTAssertTrue(toggle.isHittable)
        XCTAssertEqual(toggle.value as? String, "0")
        let knob = toggle.switches.firstMatch
        if knob.exists { knob.tap() } else { toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
        try waitUntil { toggle.value as? String == "1" }
        app.buttons["Done"].firstMatch.tap()

        let refresh = app.buttons["home-preview-refresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["home-preview-turn-on"].exists)
        XCTAssertFalse(app.buttons["home-preview-status"].exists)
        refresh.tap()
        XCTAssertTrue(app.staticTexts["home-preview-updated"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["home-preview-status"].exists)
        keep(app, "settings-on")
    }

    func testMacWithSnapshotsOffSaysWhereToTurnThemOn() throws {
        let app = launch("preview-mac-off")
        let refresh = app.buttons["home-preview-refresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 15))
        refresh.tap()
        let status = app.buttons["home-preview-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertEqual(status.label, "Preview not refreshed: Off on Mac")
        status.tap()
        let explanation = app.alerts["Off on Mac"]
        XCTAssertTrue(explanation.waitForExistence(timeout: 5))
        XCTAssertTrue(mentions(explanation, "choose Remote Control"))
        XCTAssertTrue(mentions(explanation, "Allow widget snapshots"))
        keep(app, "mac-off")
        explanation.buttons["OK"].tap()
    }

    // MARK: - Helpers

    private func launch(_ home: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-DuoUIPreviewHome", home, "-onboardingDismissed", "YES",
                               "-sideextend.home.layout", "studio"]
        app.launch()
        return app
    }

    private func mentions(_ alert: XCUIElement, _ text: String) -> Bool {
        alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists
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
            if Date() > deadline { return XCTFail("Timed out", file: file, line: line) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }
}
