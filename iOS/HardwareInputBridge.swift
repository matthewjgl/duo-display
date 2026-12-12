import SwiftUI
import UIKit
import GameController
import ObjectiveC

/// A Bluetooth or USB keyboard and mouse connected to this phone, captured
/// with GameController and sent to the Mac (PROTOCOL.md 6.14). Main thread:
/// GameController calls its handlers on the main queue by default.
final class HardwareInputBridge: ObservableObject {
    static let shared = HardwareInputBridge()
    static let enabledKey = "hardwareInputEnabled"
    /// Wheel units to scroll points. GameController's scroll scale is not
    /// documented; confirm on a device.
    static let scrollScale = 10.0

    /// What the session allows right now. Any change releases what is held.
    struct Route: Equatable {
        var active = false
        /// The Mac offers `hwKey` / `hwMouse`; otherwise the older wires.
        var hardwareWire = false
        /// The phone keyboard wire (`keyboardInput`), for the keyboard fallback.
        var keyboardWire = false
        /// Relative pointer (`trackpad`): mouse motion and the wheel on every Mac.
        var pointerWire = false

        var keyboard: Bool { active && (hardwareWire || keyboardWire) }
        var mouse: Bool { active && (hardwareWire || pointerWire) }
    }

    @Published private(set) var keyboardConnected = false
    @Published private(set) var mouseConnected = false

    private weak var receiver: StreamReceiver?
    private var route = Route()
    private var relay = HardwareInputRelay(wire: .fallback)
    private var timer: Timer?
    private var pendingMove = (dx: 0.0, dy: 0.0)
    private var moveFlushScheduled = false
    private var lastMoveFlush = 0.0
    /// GameController delivered motion during this capture.
    private var mouseDelivers = false
    private var keyLogged = false
    private var observers: [NSObjectProtocol] = []

    /// UIKit text input must not also receive keys this bridge sends.
    var capturesKeyboard: Bool { route.keyboard && keyboardConnected }
    /// Pointer touches on the Mac picture would repeat the mouse's clicks.
    var capturesMouse: Bool { route.mouse && mouseConnected && mouseDelivers }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private init() {
        let center = NotificationCenter.default
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect, .GCMouseDidConnect, .GCMouseDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.devicesChanged() })
        }
        observers.append(center.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main) { note in
            guard let state = note.object as? UIPointerLockState else { return }
            Log.info("hardware mouse: pointer lock \(state.isLocked ? "on" : "off")")
        })
        devicesChanged()
    }

    func update(receiver: StreamReceiver, route: Route) {
        guard receiver !== self.receiver || route != self.route else { return }
        stopCapture()
        self.receiver = receiver
        self.route = route
        relay = HardwareInputRelay(wire: route.hardwareWire ? .hardware : .fallback)
        mouseDelivers = false; keyLogged = false
        if route.active {
            Log.info("hardware input: capture on, \(route.hardwareWire ? "hardware" : "fallback") wire, keyboard \(route.keyboard), mouse \(route.mouse)")
        }
        updatePointerLock()
    }

    // MARK: Devices

    private func devicesChanged() {
        let keyboard = GCKeyboard.coalesced
        keyboard?.keyboardInput?.keyChangedHandler = { [weak self] _, _, code, pressed in
            self?.key(code.rawValue, down: pressed)
        }
        let mice = GCMouse.mice()
        mice.forEach(install)
        // A device that left cannot release its own keys or buttons.
        if relay.isHolding { stopCapture() }
        keyboardConnected = keyboard != nil
        mouseConnected = !mice.isEmpty
        updatePointerLock()
    }

    private func install(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput else { return }
        input.mouseMovedHandler = { [weak self] _, dx, dy in self?.moved(dx: Double(dx), dy: Double(dy)) }
        input.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(.left, down: pressed) }
        input.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(.right, down: pressed) }
        input.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(.middle, down: pressed) }
        input.scroll.valueChangedHandler = { [weak self] _, x, y in self?.scrolled(x: Double(x), y: Double(y)) }
    }

    // MARK: Events

    private func key(_ usage: Int, down: Bool) {
        guard route.keyboard else { return }
        if !keyLogged { keyLogged = true; Log.info("hardware keyboard: first key received") }
        flushMove()
        send(relay.key(usage, down: down, now: now))
        scheduleTimer()
    }

    private func button(_ button: HardwareMouseButton, down: Bool) {
        guard route.mouse else { return }
        flushMove()
        send(relay.button(button, down: down, now: now))
        scheduleTimer()
    }

    /// Coalesced to at most 120 sends a second; a mouse reports far faster.
    private func moved(dx: Double, dy: Double) {
        guard route.mouse, dx.isFinite, dy.isFinite else { return }
        if !mouseDelivers { mouseDelivers = true; Log.info("hardware mouse: first movement received") }
        // GameController's y grows upward; the Mac's grows downward.
        pendingMove.dx += dx; pendingMove.dy -= dy
        guard !moveFlushScheduled else { return }
        moveFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, lastMoveFlush + 1.0 / 120 - now)) { [weak self] in
            self?.flushMove()
        }
    }

    private func flushMove() {
        moveFlushScheduled = false
        let raw = pendingMove
        pendingMove = (0, 0)
        guard route.mouse, raw.dx != 0 || raw.dy != 0 else { return }
        lastMoveFlush = now
        let gain = HardwareMouseSpeed.gain(level: UserDefaults.standard.integer(forKey: HardwareMouseSpeed.defaultsKey))
        func bounded(_ value: Double) -> Double { min(2048, max(-2048, value * gain)) }
        send(relay.move(dx: bounded(raw.dx), dy: bounded(raw.dy)))
    }

    private func scrolled(x: Double, y: Double) {
        guard route.mouse, x.isFinite, y.isFinite, x != 0 || y != 0 else { return }
        flushMove()
        send(relay.scroll(dx: -x * Self.scrollScale, dy: y * Self.scrollScale))
    }

    // MARK: Repeat and heartbeat

    private func scheduleTimer() {
        timer?.invalidate(); timer = nil
        guard route.active, let deadline = relay.nextDeadline else { return }
        let timer = Timer(fire: Date(timeIntervalSinceNow: max(0, deadline - now)), interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.timer = nil
            self.send(self.relay.advance(now: self.now))
            self.scheduleTimer()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Releases on the route that pressed them, before anything changes.
    private func stopCapture() {
        timer?.invalidate(); timer = nil
        pendingMove = (0, 0); moveFlushScheduled = false
        send(relay.releaseAll())
    }

    private func send(_ sends: [HardwareInputSend]) {
        guard let receiver else { return }
        for item in sends {
            switch item {
            case .event(let event): receiver.sendHardwareInput(event)
            case .trackpad(let command): receiver.sendTrackpad(command, hardware: true)
            case .deskKey(let key, let modifiers): receiver.sendDeskKeyboard(.key, key: key, modifiers: modifiers)
            case .deskText(let text): receiver.sendDeskKeyboard(.text, text: text)
            case .systemKey(let key): receiver.sendSystemKey(key)
            }
        }
    }

    // MARK: iPad pointer lock

    /// Hides the iPad pointer so mouse motion only reaches the Mac. iPadOS
    /// grants it only to a full-screen app.
    private func updatePointerLock() {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        let wanted = route.mouse && mouseConnected
        guard PointerLock.wanted != wanted else { return }
        PointerLock.wanted = wanted
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                guard let root = window.rootViewController else { continue }
                PointerLock.install(on: root)
                root.setNeedsUpdateOfPrefersPointerLocked()
            }
        }
    }
}

/// SwiftUI owns the root view controller, so its class gets a
/// `prefersPointerLocked` at run time that answers only `wanted`.
private enum PointerLock {
    static var wanted = false
    private static var patched = Set<ObjectIdentifier>()

    static func install(on controller: UIViewController) {
        let cls: AnyClass = type(of: controller)
        guard patched.insert(ObjectIdentifier(cls)).inserted else { return }
        let answer: @convention(block) (UIViewController) -> Bool = { _ in wanted }
        if !class_addMethod(cls, #selector(getter: UIViewController.prefersPointerLocked),
                            imp_implementationWithBlock(answer), "B@:") {
            Log.info("hardware mouse: root controller already decides pointer lock")
        }
    }
}

// MARK: - Settings

struct HardwareInputSettingsSection: View {
    @ObservedObject var receiver: StreamReceiver
    @ObservedObject private var bridge = HardwareInputBridge.shared
    @AppStorage(HardwareInputBridge.enabledKey) private var enabled = true

    var body: some View {
        Section {
            Toggle("Use connected keyboard and mouse", isOn: $enabled)
            Label(HardwareInputStatus.text(keyboard: bridge.keyboardConnected, mouse: bridge.mouseConnected),
                  systemImage: bridge.keyboardConnected || bridge.mouseConnected ? "keyboard" : "keyboard.badge.ellipsis")
                .font(.subheadline).foregroundStyle(.secondary)
            if enabled {
                TrackpadSpeedControl(defaultsKey: HardwareMouseSpeed.defaultsKey, title: "Mouse speed", levelName: "Mouse speed")
            }
        } header: { Text("Keyboard & mouse") } footer: { Text(footer) }
    }

    /// One Text: a Form footer shows only its first view.
    private var footer: String {
        var lines = ["A Bluetooth or USB keyboard and mouse connected to this \(deviceKind) control your Mac while input is on. Some system shortcuts stay with this \(deviceKind)."]
        if receiver.connected && !receiver.macSupportsHardwareInput {
            lines.append("Update SideExtend on your Mac for every key and shortcut. Until then, typing needs a selected Mac text field.")
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            lines.append("If the mouse doesn’t move the Mac pointer, turn on AssistiveTouch: its taps work like touches.")
        }
        return lines.joined(separator: "\n\n")
    }
}
