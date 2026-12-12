import CoreGraphics
import Foundation

/// Only modes advertised by the Mac can reflow a real desktop. Score usable
/// modes by the phone's shape first, then its resolution and the current rate.
struct RemoteDisplayModeCandidate: Equatable {
    let width: Int
    let height: Int
    let refreshRate: Double

    static func choose(current: Self, available: [Self], panel: PixelSize) -> Int? {
        guard panel.width >= 2, panel.height >= 2 else { return nil }
        let aspect = Double(panel.width) / Double(panel.height)
        func matches(_ mode: Self) -> Bool {
            guard mode.width > 0, mode.height > 0 else { return false }
            return abs(log(Double(mode.width) / Double(mode.height) / aspect)) <= 0.015
        }
        // Keep an already fitting desktop stable, including Retina scaling.
        if matches(current) { return nil }
        func score(_ mode: Self) -> (Double, Double) {
            (abs(log(Double(mode.width) / Double(panel.width)))
                + abs(log(Double(mode.height) / Double(panel.height))),
             abs(mode.refreshRate - current.refreshRate))
        }
        return available.indices.filter { matches(available[$0]) }
            .min { score(available[$0]) < score(available[$1]) }
    }
}

/// One authenticated Remote Control session owns these temporary changes.
/// The lock also orders mode changes against a disconnect during capture setup.
final class RemoteDisplayModeLease {
    private struct Change {
        let displayUUID: String
        let original: CGDisplayMode
        let applied: CGDisplayMode
    }

    private let lock = NSLock()
    private var active = true
    private var changes: [CGDirectDisplayID: Change] = [:]
    private var manuallyChanged: Set<CGDirectDisplayID> = []

    @discardableResult
    func match(_ display: CGDirectDisplayID, panel: PixelSize) -> Bool {
        lock.withLock {
            guard active, !manuallyChanged.contains(display), CGDisplayIsActive(display) != 0,
                  CGDisplayIsInMirrorSet(display) == 0, CGDisplayVendorNumber(display) != 0x5043,
                  let uuid = displayUUID(display), let current = CGDisplayCopyDisplayMode(display) else { return false }
            if let change = changes[display], change.displayUUID != uuid || !sameMode(current, change.applied) {
                // The owner changed the mode on the Mac. Respect that choice for this session.
                changes.removeValue(forKey: display)
                manuallyChanged.insert(display)
                return false
            }
            let original = changes[display]?.original ?? current
            let modes = (CGDisplayCopyAllDisplayModes(display, nil) as? [CGDisplayMode] ?? [])
                .filter { $0.isUsableForDesktopGUI() }
            let bounds = CGDisplayBounds(display)
            let rotated = (bounds.width < bounds.height && current.width > current.height)
                || (bounds.width > bounds.height && current.width < current.height)
            func candidate(_ mode: CGDisplayMode) -> RemoteDisplayModeCandidate {
                .init(width: rotated ? mode.pixelHeight : mode.pixelWidth,
                      height: rotated ? mode.pixelWidth : mode.pixelHeight, refreshRate: mode.refreshRate)
            }
            let proposed = RemoteDisplayModeCandidate.choose(current: candidate(original), available: modes.map(candidate), panel: panel)
            let target = proposed.map { modes[$0] } ?? original
            guard !sameMode(current, target), configure(display, mode: target) else { return false }
            if sameMode(target, original) { changes.removeValue(forKey: display) }
            else { changes[display] = Change(displayUUID: uuid, original: original, applied: target) }
            return true
        }
    }

    @discardableResult
    func restore(_ display: CGDirectDisplayID) -> Bool {
        lock.withLock { restoreLocked(display) }
    }

    @discardableResult
    func restoreAll(ending: Bool = false) -> Bool {
        lock.withLock {
            if ending { active = false }
            var restored = false
            for display in Array(changes.keys) {
                if restoreLocked(display) { restored = true }
            }
            return restored
        }
    }

    @discardableResult
    private func restoreLocked(_ display: CGDirectDisplayID) -> Bool {
        guard let change = changes[display] else { return false }
        guard displayUUID(display) == change.displayUUID, let current = CGDisplayCopyDisplayMode(display),
              sameMode(current, change.applied) else {
            changes.removeValue(forKey: display)
            manuallyChanged.insert(display)
            return false
        }
        guard configure(display, mode: change.original) else { return false }
        changes.removeValue(forKey: display)
        return true
    }

    private func displayUUID(_ display: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func sameMode(_ lhs: CGDisplayMode, _ rhs: CGDisplayMode) -> Bool {
        lhs.ioDisplayModeID == rhs.ioDisplayModeID && lhs.width == rhs.width && lhs.height == rhs.height
            && lhs.pixelWidth == rhs.pixelWidth && lhs.pixelHeight == rhs.pixelHeight
            && lhs.refreshRate == rhs.refreshRate
    }

    private func configure(_ display: CGDirectDisplayID, mode: CGDisplayMode) -> Bool {
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return false }
        guard CGConfigureDisplayWithDisplayMode(configuration, display, mode, nil) == .success else {
            CGCancelDisplayConfiguration(configuration)
            return false
        }
        let result = CGCompleteDisplayConfiguration(configuration, .forAppOnly)
        if result != .success { Log.info("Remote Control: display resolution change failed (\(result.rawValue))") }
        return result == .success
    }
}

enum PhoneDesktopPrivacy {
    case ready, automatic, manual

    mutating func desktopChanged(active: Bool) -> Bool? {
        switch (self, active) {
        case (.ready, true): self = .automatic
        case (.automatic, false): self = .ready
        default: return nil
        }
        return active
    }

    mutating func curtainDismissed() {
        if self == .automatic { self = .manual }
    }
}

/// The Mac's online displays, read before the phone desktop starts.
struct PhoneDesktopTopology: Equatable {
    struct Display: Equatable {
        let id: CGDirectDisplayID
        let sideExtend: Bool   // a SideExtend virtual display (vendor 0x5043)
        let mirrored: Bool     // already in a mirror set
    }
    let online: [Display]
    let main: CGDirectDisplayID

    /// The physical display that will follow the phone desktop, or nil when that
    /// is unsafe: another SideExtend display, an existing mirror set, or more than
    /// one physical display, whose arrangement would not come back intact.
    var follower: CGDirectDisplayID? {
        guard online.count == 1, let only = online.first, only.id == main,
              !only.sideExtend, !only.mirrored else { return nil }
        return only.id
    }
}

/// What macOS reports after a change. Nothing is used until it matches.
struct PhoneDesktopReadback: Equatable {
    let points: CGSize
    let pixels: PixelSize
    let main: CGDirectDisplayID
    /// The display the follower mirrors (`CGDisplayMirrorsDisplay`).
    let followerMaster: CGDirectDisplayID

    func sized(_ canvas: VirtualCanvasSize) -> Bool {
        points == canvas.cgSize && pixels == PixelSize(width: canvas.pixelsWide, height: canvas.pixelsHigh)
    }

    func live(_ canvas: VirtualCanvasSize, on display: CGDirectDisplayID) -> Bool {
        sized(canvas) && main == display && followerMaster == display
    }
}

/// Every Mac change the phone desktop makes. The live one is in VirtualDisplay.swift.
@MainActor
protocol PhoneDesktopSystem: AnyObject, Sendable {
    func topology() -> PhoneDesktopTopology
    func createDisplay(_ canvas: VirtualCanvasSize, descriptorMaxPixelsPerAxis: Int) -> CGDirectDisplayID?
    func resizeDisplay(_ canvas: VirtualCanvasSize) async -> Bool
    func readback(display: CGDirectDisplayID, follower: CGDirectDisplayID) -> PhoneDesktopReadback
    /// An app-only mirror. `kCGNullDirectDisplay` ends it.
    func mirror(_ follower: CGDirectDisplayID, of master: CGDirectDisplayID) -> Bool
    func releaseDisplay()
    /// Gives WindowServer a moment to apply the last change.
    func settle() async
}

/// One Remote Control session's desktop in the phone's shape: a temporary HiDPI
/// display, with the Mac's only physical display mirroring it so macOS moves the
/// menu bar and windows there. A failure restores the Mac and lasts for the
/// session, so the caller captures the physical display as before.
@MainActor
final class PhoneDesktopLease {
    struct Desktop: Equatable {
        let display: CGDirectDisplayID
        let canvas: VirtualCanvasSize
    }

    private enum State {
        case idle
        case live(Desktop, follower: CGDirectDisplayID)
        case failed
        case finished
    }

    static let settleTries = 30

    private let system: PhoneDesktopSystem
    private var state = State.idle
    /// Bumped by every restore, so a prepare that resumes after one changes nothing.
    private var generation = 0

    nonisolated init(system: PhoneDesktopSystem) {
        self.system = system
    }

    var desktop: Desktop? {
        if case .live(let desktop, _) = state { return desktop }
        return nil
    }

    /// The verified desktop for the panel's current orientation, or nil.
    func prepare(panel: PixelSize) async -> Desktop? {
        guard !Task.isCancelled, panel.width <= 8_192, panel.height <= 8_192,
              let plan = VirtualCanvasSizing.plan(pixelsWide: panel.width, pixelsHigh: panel.height) else {
            return fail("cancelled or unsupported panel size")
        }
        switch state {
        case .failed, .finished:
            return nil
        case .live(let current, let follower):
            return await place(Desktop(display: current.display, canvas: plan.requested), follower: follower,
                               resize: current.canvas != plan.requested, mirror: false)
        case .idle:
            guard let follower = system.topology().follower else {
                return fail("the Mac's displays can't follow the phone (another display, mirror or SideExtend display)")
            }
            guard let display = system.createDisplay(plan.bootstrap,
                                                     descriptorMaxPixelsPerAxis: plan.descriptorMaxPixelsPerAxis) else {
                return fail("the temporary display could not be created")
            }
            state = .live(Desktop(display: display, canvas: plan.bootstrap), follower: follower)
            return await place(Desktop(display: display, canvas: plan.requested), follower: follower,
                               resize: plan.requested != plan.bootstrap, mirror: true)
        }
    }

    /// Back to the Mac's own desktop. With a reason the session keeps the old
    /// capture; without one (the phone turned it off) it may start again.
    func end(failing reason: String? = nil) {
        if let reason { _ = fail(reason); return }
        guard case .live = state else { return }
        restore()
        state = .idle
    }

    /// The session ended.
    func finish() {
        restore()
        state = .finished
    }

    private func place(_ target: Desktop, follower: CGDirectDisplayID, resize: Bool, mirror: Bool) async -> Desktop? {
        let generation = self.generation
        func wait(until done: (PhoneDesktopReadback) -> Bool) async -> Bool {
            for _ in 0..<Self.settleTries {
                if done(system.readback(display: target.display, follower: follower)) { return true }
                await system.settle()
                guard generation == self.generation, !Task.isCancelled else { return false }
            }
            return done(system.readback(display: target.display, follower: follower))
        }
        let size = "\(target.canvas.pixelsWide)x\(target.canvas.pixelsHigh)"
        if resize {
            let resized = await system.resizeDisplay(target.canvas)
            guard generation == self.generation else { return nil }
            guard resized else { return fail("macOS refused \(size)") }
        }
        guard await wait(until: { $0.sized(target.canvas) }) else {
            return generation == self.generation ? fail("the display never reached \(size) @2x") : nil
        }
        if Task.isCancelled { return fail("the connection ended during setup") }
        if mirror, !system.mirror(follower, of: target.display) {
            return fail("macOS refused to move the desktop")
        }
        guard await wait(until: { $0.live(target.canvas, on: target.display) }) else {
            return generation == self.generation ? fail("the desktop did not move to display \(target.display)") : nil
        }
        state = .live(target, follower: follower)
        Log.info("Remote Control: phone desktop \(target.display) is the main display at \(size) @2x")
        return target
    }

    private func fail(_ reason: String) -> Desktop? {
        Log.info("Remote Control: phone desktop unavailable (\(reason)), capturing the Mac's display")
        restore()
        state = .failed
        return nil
    }

    /// Leaves a follower the user already took back alone.
    private func restore() {
        generation &+= 1
        guard case .live(let desktop, let follower) = state else { return }
        if system.readback(display: desktop.display, follower: follower).followerMaster == desktop.display,
           !system.mirror(follower, of: kCGNullDirectDisplay) {
            Log.info("Remote Control: display \(follower) did not leave the phone desktop; removing it")
        }
        system.releaseDisplay()
        Log.info("Remote Control: phone desktop ended")
    }
}
