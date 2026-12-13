import AppKit
import Combine
import SwiftUI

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
/// A new setup first asks whether to allow Remote Control.
@MainActor
final class PermissionSetupGuide: ObservableObject {
    nonisolated static let completedKey = "duo.permissionSetupComplete.v1"
    nonisolated static let initialSetupKey = "duo.hasShownInitialSetup"
    /// Steps already asked for, kept across the Screen Recording relaunch so no prompt repeats.
    nonisolated static let askedKey = "duo.permissionSetupAsked.v1"

    /// Runs on first launch and on later launches until setup is finished, so
    /// the flow resumes after macOS relaunches the app for Screen Recording.
    nonisolated static func shouldRun(_ snapshot: PermissionSnapshot, defaults: UserDefaults = .standard) -> Bool {
        // A system grant is not an answer to the in-app Remote Control choice.
        // Leave a fresh setup resumable if the user quits before answering.
        if needsRemoteControlChoice(defaults: defaults) { return true }
        let returning = defaults.bool(forKey: initialSetupKey)
        defaults.set(true, forKey: initialSetupKey)
        if snapshot.allGranted || (returning && snapshot.requiredGranted) { finish(defaults: defaults) }
        return !defaults.bool(forKey: completedKey)
    }

    nonisolated static func finish(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: completedKey)
    }

    /// The Remote Control switch saves its value under RemoteAccess.macEnabledKey,
    /// so a saved value is the answer, whether it came from setup or the switch.
    /// A setup that already asked for a permission began before this choice and
    /// continues as it was.
    nonisolated static func needsRemoteControlChoice(defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: completedKey) && !defaults.bool(forKey: initialSetupKey)
            && defaults.object(forKey: RemoteAccess.macEnabledKey) == nil
            && (defaults.stringArray(forKey: askedKey) ?? []).isEmpty
    }

    @Published private(set) var active: Bool
    @Published private(set) var current: PermissionSetupStep?
    /// No permission prompt starts while this is true.
    @Published private(set) var remoteControlChoicePending: Bool
    private let defaults: UserDefaults
    private let setRemoteControl: (Bool) -> Void
    private var asked: Set<PermissionSetupStep> {
        get { Set((defaults.stringArray(forKey: Self.askedKey) ?? []).compactMap(PermissionSetupStep.init)) }
        set { defaults.set(newValue.map(\.rawValue).sorted(), forKey: Self.askedKey) }
    }
    private var pending: DispatchWorkItem?
    private var observation: AnyCancellable?

    /// `setRemoteControl` saves the answer through the Remote Control switch.
    init(active: Bool, defaults: UserDefaults = .standard, setRemoteControl: @escaping (Bool) -> Void) {
        self.active = active
        self.defaults = defaults
        self.setRemoteControl = setRemoteControl
        remoteControlChoicePending = active && Self.needsRemoteControlChoice(defaults: defaults)
        observation = NotificationCenter.default
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.advanceSoon() }
    }

    /// Request closures are supplied by the view, which owns the permission monitors.
    var snapshot: () -> PermissionSnapshot = { PermissionSnapshot(screenRecording: true, deviceControl: true, phoneKeyboard: true) }
    var request: (PermissionSetupStep) -> Void = { _ in }

    func start() {
        // The switch on the Remote Control page can also answer this choice.
        if remoteControlChoicePending && !Self.needsRemoteControlChoice(defaults: defaults) {
            remoteControlChoicePending = false
        }
        advanceSoon(after: 0.4)
    }

    /// Ready for the next permission prompt: setup is running and Remote Control is answered.
    var readyToAsk: Bool { active && !remoteControlChoicePending }

    /// Saves the Remote Control answer once, then continues with the permissions.
    func chooseRemoteControl(_ allow: Bool) {
        guard remoteControlChoicePending else { return }
        remoteControlChoicePending = false
        if Self.needsRemoteControlChoice(defaults: defaults) { setRemoteControl(allow) }
        defaults.set(true, forKey: Self.initialSetupKey)
        advanceSoon(after: 0.4)
    }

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
        remoteControlChoicePending = false
        pending?.cancel()
        PermissionSetupGuide.finish(defaults: defaults)
    }

    /// Each prompt is another process's window, so returning to SideExtend means
    /// the user answered it. Prompts macOS suppresses never deactivate the app,
    /// so a fallback moves on after a pause.
    private func advanceSoon(after delay: TimeInterval = 0.6) {
        guard readyToAsk else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.advance() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func advance() {
        // A system prompt or System Settings is in front; wait until the user comes back.
        guard readyToAsk, NSApp.isActive else { return }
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

/// The first step of a new setup, shown before any permission prompt. Both
/// buttons save an answer; the switch stays on the Remote Control page.
struct RemoteControlChoiceCard: View {
    let choose: (Bool) -> Void

    var body: some View {
        DuoMacCard("Remote Control", symbol: "desktopcomputer") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Use this Mac from your phone").font(.headline)
                Text("Paired phones can see your screen, click and type on this network. Away from Home also needs a relay. You can change this later in Remote Control.")
                    .font(.callout).foregroundStyle(MacTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Allow Remote Control") { choose(true) }.buttonStyle(.macPrimary)
                Button("Not Now") { choose(false) }.buttonStyle(.macSecondary)
            }
        }
    }
}
