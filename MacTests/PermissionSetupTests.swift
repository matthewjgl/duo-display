import XCTest
import SwiftUI

@MainActor
final class PermissionSetupTests: XCTestCase {
    private let none = PermissionSnapshot(screenRecording: false, deviceControl: false, phoneKeyboard: false)

    func testNewInstallAsksForEveryPermissionInOrderOnce() {
        var asked = Set<PermissionSetupStep>()
        var order: [PermissionSetupStep] = []
        while let step = none.nextStep(asked: asked) {
            order.append(step)
            asked.insert(step)
        }
        XCTAssertEqual(order, [.localNetwork, .deviceControl, .phoneKeyboard, .screenRecording])
    }

    func testGrantedPermissionsAreSkipped() {
        let state = PermissionSnapshot(screenRecording: false, deviceControl: true, phoneKeyboard: true)
        XCTAssertEqual(state.nextStep(asked: [.localNetwork]), .screenRecording)
        XCTAssertNil(state.nextStep(asked: [.localNetwork, .screenRecording]))
    }

    func testSetupRunsUntilFinishedAndStopsOnceEverythingIsGranted() {
        let defaults = isolatedDefaults()
        defaults.set(false, forKey: RemoteAccess.macEnabledKey)
        XCTAssertTrue(PermissionSetupGuide.shouldRun(none, defaults: defaults))
        XCTAssertTrue(PermissionSetupGuide.shouldRun(none, defaults: defaults), "resumes after a relaunch")
        let all = PermissionSnapshot(screenRecording: true, deviceControl: true, phoneKeyboard: true)
        XCTAssertFalse(PermissionSetupGuide.shouldRun(all, defaults: defaults))
        XCTAssertFalse(PermissionSetupGuide.shouldRun(none, defaults: defaults), "a finished setup never reopens")
    }

    func testReopenIsOfferedOnlyForAskedPermissionsThatStillReadOff() {
        XCTAssertFalse(none.mayNeedReopen(asked: [.localNetwork, .phoneKeyboard]))
        XCTAssertTrue(none.mayNeedReopen(asked: [.screenRecording]))
        let granted = PermissionSnapshot(screenRecording: true, deviceControl: true, phoneKeyboard: false)
        XCTAssertFalse(granted.mayNeedReopen(asked: Set(PermissionSetupStep.allCases)))
    }

    func testFinishLaterEndsSetup() {
        let defaults = isolatedDefaults()
        PermissionSetupGuide.finish(defaults: defaults)
        XCTAssertFalse(PermissionSetupGuide.shouldRun(none, defaults: defaults))
    }

    // MARK: Remote Control choice

    func testSystemGrantsCannotSkipAnUnansweredFirstLaunchChoice() {
        let all = PermissionSnapshot(screenRecording: true, deviceControl: true, phoneKeyboard: true)
        let defaults = isolatedDefaults()
        XCTAssertTrue(PermissionSetupGuide.shouldRun(all, defaults: defaults))
        XCTAssertTrue(PermissionSetupGuide.shouldRun(all, defaults: defaults), "quit before answering")
        let guide = makeGuide(defaults: defaults)
        defer { guide.stop() }
        XCTAssertTrue(guide.remoteControlChoicePending)
        guide.chooseRemoteControl(false)
        XCTAssertFalse(PermissionSetupGuide.shouldRun(all, defaults: defaults))
        XCTAssertEqual(defaults.object(forKey: RemoteAccess.macEnabledKey) as? Bool, false)
    }

    func testEarlierSetupIsNotTreatedAsANewInstall() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: PermissionSetupGuide.initialSetupKey)
        XCTAssertFalse(PermissionSetupGuide.needsRemoteControlChoice(defaults: defaults))
        let required = PermissionSnapshot(screenRecording: true, deviceControl: true, phoneKeyboard: false)
        XCTAssertFalse(PermissionSetupGuide.shouldRun(required, defaults: defaults))
        XCTAssertNil(defaults.object(forKey: RemoteAccess.macEnabledKey))
    }

    func testChangingTheSwitchWhileSetupIsOpenDismissesTheQuestion() {
        let defaults = isolatedDefaults()
        let guide = makeGuide(defaults: defaults) { _ in XCTFail("The switch already saved the answer") }
        defer { guide.stop() }
        defaults.set(true, forKey: RemoteAccess.macEnabledKey)
        guide.start()
        XCTAssertFalse(guide.remoteControlChoicePending)
        guide.chooseRemoteControl(false)
        XCTAssertTrue(defaults.bool(forKey: RemoteAccess.macEnabledKey))
    }

    func testNewSetupAsksAboutRemoteControlBeforeAnyPermission() {
        let defaults = isolatedDefaults()
        XCTAssertTrue(PermissionSetupGuide.needsRemoteControlChoice(defaults: defaults))
        let guide = makeGuide(defaults: defaults)
        defer { guide.stop() }
        XCTAssertTrue(guide.remoteControlChoicePending)
        XCTAssertFalse(guide.readyToAsk, "no permission prompt starts before the answer")
        XCTAssertNil(defaults.object(forKey: RemoteAccess.macEnabledKey), "asking never turns Remote Control on")
    }

    func testNotNowSavesOffOnceAndIsNotAskedAfterARelaunch() {
        let defaults = isolatedDefaults()
        var answers: [Bool] = []
        let guide = makeGuide(defaults: defaults) { answers.append($0) }
        defer { guide.stop() }
        guide.chooseRemoteControl(false)
        guide.chooseRemoteControl(true)
        XCTAssertEqual(answers, [false], "a second press changes nothing")
        XCTAssertEqual(defaults.object(forKey: RemoteAccess.macEnabledKey) as? Bool, false)
        XCTAssertFalse(guide.remoteControlChoicePending)
        XCTAssertFalse(PermissionSetupGuide.needsRemoteControlChoice(defaults: defaults))
        XCTAssertFalse(makeGuide(defaults: defaults).remoteControlChoicePending, "relaunch, e.g. for Screen Recording")
    }

    func testAllowSavesOnOnceAndIsNotAskedAfterARelaunch() {
        let defaults = isolatedDefaults()
        var answers: [Bool] = []
        let guide = makeGuide(defaults: defaults) { answers.append($0) }
        defer { guide.stop() }
        guide.chooseRemoteControl(true)
        guide.chooseRemoteControl(false)
        XCTAssertEqual(answers, [true], "a second press changes nothing")
        XCTAssertEqual(defaults.object(forKey: RemoteAccess.macEnabledKey) as? Bool, true)
        XCTAssertFalse(PermissionSetupGuide.needsRemoteControlChoice(defaults: defaults))
        XCTAssertFalse(makeGuide(defaults: defaults).remoteControlChoicePending, "relaunch, e.g. for Screen Recording")
    }

    func testSavedRemoteControlSettingIsKept() {
        for saved in [true, false] {
            let defaults = isolatedDefaults()
            defaults.set(saved, forKey: RemoteAccess.macEnabledKey)
            var answers: [Bool] = []
            let guide = makeGuide(defaults: defaults) { answers.append($0) }
            XCTAssertFalse(guide.remoteControlChoicePending)
            XCTAssertTrue(guide.readyToAsk, "permissions start right away")
            guide.chooseRemoteControl(!saved)
            guide.stop()
            XCTAssertEqual(answers, [])
            XCTAssertEqual(defaults.object(forKey: RemoteAccess.macEnabledKey) as? Bool, saved)
        }
    }

    func testReturningInstallsAreNotAsked() {
        // Setup already finished: SideExtend opens without the guide.
        let finished = isolatedDefaults()
        PermissionSetupGuide.finish(defaults: finished)
        XCTAssertFalse(PermissionSetupGuide.shouldRun(none, defaults: finished))
        XCTAssertFalse(makeGuide(active: false, defaults: finished).remoteControlChoicePending)

        // Setup that an earlier version started: a permission was already asked for.
        let resumed = isolatedDefaults()
        resumed.set([PermissionSetupStep.localNetwork.rawValue], forKey: PermissionSetupGuide.askedKey)
        XCTAssertTrue(PermissionSetupGuide.shouldRun(none, defaults: resumed))
        XCTAssertFalse(PermissionSetupGuide.needsRemoteControlChoice(defaults: resumed))
        let guide = makeGuide(defaults: resumed)
        defer { guide.stop() }
        XCTAssertFalse(guide.remoteControlChoicePending)
        XCTAssertTrue(guide.readyToAsk)
        XCTAssertNil(resumed.object(forKey: RemoteAccess.macEnabledKey))
    }

    func testPermissionsContinueInOrderAfterTheAnswer() {
        let defaults = isolatedDefaults()
        let guide = makeGuide(defaults: defaults)
        defer { guide.stop() }
        guide.chooseRemoteControl(true)
        XCTAssertTrue(guide.readyToAsk)
        XCTAssertNil(guide.current, "the answer is not a permission prompt")
        let asked = Set((defaults.stringArray(forKey: PermissionSetupGuide.askedKey) ?? []).compactMap(PermissionSetupStep.init))
        XCTAssertEqual(none.nextStep(asked: asked), .localNetwork)
        XCTAssertFalse(guide.mayNeedReopen(none))
    }

    func testFinishLaterLeavesRemoteControlUnanswered() {
        let defaults = isolatedDefaults()
        let guide = makeGuide(defaults: defaults)
        guide.stop()
        XCTAssertFalse(guide.remoteControlChoicePending)
        XCTAssertFalse(guide.readyToAsk)
        XCTAssertNil(defaults.object(forKey: RemoteAccess.macEnabledKey))
        XCTAssertFalse(PermissionSetupGuide.shouldRun(none, defaults: defaults))
    }

    func testRemoteControlChoiceCardRendersInStudioStyle() throws {
        // Minimum 620 pt workspace minus sidebar, divider and page padding.
        let width: CGFloat = 620 - 194 - 1 - 56
        let renderer = ImageRenderer(content: RemoteControlChoiceCard { _ in }
            .frame(width: width).macSurface())
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        XCTAssertEqual(image.size.width, width, accuracy: 1)
        XCTAssertGreaterThan(image.size.height, 120)
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        // The primary button draws in the Studio cobalt.
        var cobalt = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.blueComponent > 0.8 && c.redComponent < 0.25 && c.blueComponent - c.greenComponent > 0.4 { cobalt += 1 }
            }
        }
        XCTAssertGreaterThan(cobalt, 400)
        let previews = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/previews")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: previews.appendingPathComponent("permission-remote-control-choice.png"))
    }

    private func isolatedDefaults() -> UserDefaults {
        let name = "PermissionSetupTests-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    /// The answer is saved the way RemoteAccessHost.setEnabled saves it.
    private func makeGuide(active: Bool = true, defaults: UserDefaults,
                           answered: @escaping (Bool) -> Void = { _ in }) -> PermissionSetupGuide {
        PermissionSetupGuide(active: active, defaults: defaults) { allow in
            defaults.set(allow, forKey: RemoteAccess.macEnabledKey)
            answered(allow)
        }
    }
}
