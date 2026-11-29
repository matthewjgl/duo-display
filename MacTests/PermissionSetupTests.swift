import XCTest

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
        let defaults = UserDefaults(suiteName: "PermissionSetupTests-\(UUID())")!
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
        let defaults = UserDefaults(suiteName: "PermissionSetupTests-\(UUID())")!
        PermissionSetupGuide.finish(defaults: defaults)
        XCTAssertFalse(PermissionSetupGuide.shouldRun(none, defaults: defaults))
    }
}
