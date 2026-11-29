import AppKit
import Combine

/// The permissions SideExtend asks for on first launch, in the order it asks.
/// Local Network is a one-tap system alert, so it goes first; Screen Recording
/// goes last because macOS asks to quit and reopen the app after granting it.
enum PermissionSetupStep: String, CaseIterable, Equatable {
    case localNetwork, deviceControl, phoneKeyboard, screenRecording
}

struct PermissionSnapshot: Equatable {
    var screenRecording: Bool
    var deviceControl: Bool
    var phoneKeyboard: Bool

    /// Screen Recording and device control are what a display and touch session need.
    var requiredGranted: Bool { screenRecording && deviceControl }
    var allGranted: Bool { requiredGranted && phoneKeyboard }

    /// macOS has no Local Network status API, so that step only counts as done once asked.
    func isGranted(_ step: PermissionSetupStep) -> Bool {
        switch step {
        case .localNetwork: return false
        case .deviceControl: return deviceControl
        case .phoneKeyboard: return phoneKeyboard
        case .screenRecording: return screenRecording
        }
    }

    func mayNeedReopen(asked: Set<PermissionSetupStep>) -> Bool {
        (asked.contains(.screenRecording) && !screenRecording) || (asked.contains(.deviceControl) && !deviceControl)
    }

    /// The next permission to ask for, skipping granted ones and ones already
    /// asked for during this launch so a declined prompt never repeats.
    func nextStep(asked: Set<PermissionSetupStep>) -> PermissionSetupStep? {
        PermissionSetupStep.allCases.first { !asked.contains($0) && !isGranted($0) }
    }
}

/// Walks a new user through every permission as soon as SideExtend opens:
/// one system prompt at a time, moving on when the user comes back to the app.
@MainActor
final class PermissionSetupGuide: ObservableObject {
    nonisolated static let completedKey = "duo.permissionSetupComplete.v1"
    /// Steps already asked for, kept across the Screen Recording relaunch so no prompt repeats.
    static let askedKey = "duo.permissionSetupAsked.v1"

    /// Runs on first launch and on later launches until setup is finished, so
    /// the flow resumes after macOS relaunches the app for Screen Recording.
    nonisolated static func shouldRun(_ snapshot: PermissionSnapshot, defaults: UserDefaults = .standard) -> Bool {
        if snapshot.allGranted { defaults.set(true, forKey: completedKey) }
        return !defaults.bool(forKey: completedKey)
    }

    nonisolated static func finish(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: completedKey)
    }

    @Published private(set) var active: Bool
    @Published private(set) var current: PermissionSetupStep?
    private var asked: Set<PermissionSetupStep> {
        get { Set((UserDefaults.standard.stringArray(forKey: Self.askedKey) ?? []).compactMap(PermissionSetupStep.init)) }
        set { UserDefaults.standard.set(newValue.map(\.rawValue).sorted(), forKey: Self.askedKey) }
    }
    private var pending: DispatchWorkItem?
    private var observation: AnyCancellable?

    init(active: Bool) {
        self.active = active
        observation = NotificationCenter.default
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.advanceSoon() }
    }

    /// Request closures are supplied by the view, which owns the permission monitors.
    var snapshot: () -> PermissionSnapshot = { PermissionSnapshot(screenRecording: true, deviceControl: true, phoneKeyboard: true) }
    var request: (PermissionSetupStep) -> Void = { _ in }

    func start() { advanceSoon(after: 0.4) }

    /// Screen Recording, and on some macOS versions device control, only take effect
    /// after a relaunch. True once one of them was asked for and still reads as off.
    func mayNeedReopen(_ state: PermissionSnapshot) -> Bool { state.mayNeedReopen(asked: asked) }

    /// Quits and opens SideExtend again. Setup progress is saved, so the new copy
    /// returns to the Permissions page and continues with the next step in order.
    static func reopen() {
        let script = "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, Bundle.main.bundlePath, String(ProcessInfo.processInfo.processIdentifier)]
        do {
            try process.run()
            NSApp.terminate(nil)
        } catch {
            Log.info("Permission setup reopen failed: \(error.localizedDescription)")
        }
    }

    func stop() {
        active = false
        current = nil
        pending?.cancel()
        PermissionSetupGuide.finish()
    }

    /// Each prompt is another process's window, so returning to SideExtend means
    /// the user answered it. Prompts macOS suppresses never deactivate the app,
    /// so a fallback moves on after a pause.
    private func advanceSoon(after delay: TimeInterval = 0.6) {
        guard active else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.advance() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func advance() {
        // A system prompt or System Settings is in front; wait until the user comes back.
        guard active, NSApp.isActive else { return }
        let state = snapshot()
        guard let step = state.nextStep(asked: asked) else {
            current = nil
            if state.requiredGranted { stop() }
            return
        }
        asked.insert(step)
        current = step
        request(step)
        advanceSoon(after: 4)
    }
}
