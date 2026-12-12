import AppKit

/// Optional Privacy Screen for Remote Control: black windows over the Mac's
/// physical screens while the phone keeps receiving the desktop. Remote
/// Control capture shows only SideExtend's workspace window
/// (OwnWindowCapturePolicy), so the phone never sees the curtain.
///
/// This is NOT a lock or security boundary: anyone at the Mac can end it, and
/// macOS's lock screen, secure input and privacy indicators are never covered
/// or suppressed (the curtain sits below the menu bar and the system shield).
/// UNVERIFIED on real screens/Spaces. Local exits that need no permission: the
/// SideExtend menu bar item is above the curtain (an auto-hidden or fullscreen
/// menu bar must be revealed first) and offers "Turn Off Privacy Screen"; the curtain
/// text says how. Pressing Esc three times also ends it when macOS lets
/// SideExtend observe keys. Every session teardown path disengages it, and the
/// windows die with the process, so a crash cannot leave screens black.
@MainActor
final class PrivacyCurtain {
    private(set) var engaged = false
    private var windows: [NSWindow] = []
    private var screenObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var escapes: [TimeInterval] = []
    var onDisengaged: ((String) -> Void)?
    /// Test seam: created windows are reported, not shown, when false.
    var showsWindows = true

    /// Returns a short status message for the phone.
    @discardableResult
    func engage() -> String {
        guard !engaged else { return "Privacy Screen is on." }
        engaged = true
        rebuild()
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.rebuild() }
        }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }       // Esc
            // Injected remote keys carry SideExtend's PID; only physical keys count.
            if let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUnixProcessID) == Int64(ProcessInfo.processInfo.processIdentifier) { return }
            Task { @MainActor in self?.noteEscape() }
        }
        Log.info("privacy screen: engaged on \(windows.count) screen(s)")
        return "Privacy Screen is on. Someone at the Mac can turn it off from the SideExtend menu."
    }

    func disengage(reason: String) {
        guard engaged else { return }
        engaged = false
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows = []
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil; escapes = []
        Log.info("privacy screen: disengaged (\(reason))")
        onDisengaged?(reason)
    }

    private func noteEscape() {
        let now = ProcessInfo.processInfo.systemUptime
        escapes = escapes.filter { now - $0 < 2 } + [now]
        if escapes.count >= 3 { disengage(reason: "Turned off at the Mac") }
    }

    /// One window per screen, rebuilt on hot-plug/arrangement changes.
    private func rebuild() {
        guard engaged else { return }
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows = NSScreen.screens.map(makeWindow)
    }

    private func makeWindow(for screen: NSScreen) -> NSWindow {
        // Leave the menu bar visible so the local exit is always reachable.
        var frame = screen.frame
        let menuBar = screen.frame.maxY - screen.visibleFrame.maxY
        if menuBar > 0 { frame.size.height -= menuBar }
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true           // remote input reaches the apps underneath
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let label = NSTextField(labelWithString: "Privacy Screen is on for SideExtend Remote Control.\nTo turn it off, open the SideExtend menu in the menu bar (move the pointer to the top edge if it is hidden) or press Esc three times.")
        label.alignment = .center
        label.textColor = NSColor(white: 0.35, alpha: 1)
        label.font = .systemFont(ofSize: 13)
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        content.wantsLayer = true; content.layer?.backgroundColor = NSColor.black.cgColor
        content.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                                     label.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -32),
                                     label.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -48)])
        window.contentView = content
        if showsWindows { window.orderFrontRegardless() }
        return window
    }

    /// For tests/diagnostics: how many screens are covered.
    var coveredScreens: Int { windows.count }
}
