import SwiftUI
import Network
import Combine
import Sparkle
import dnssd

/// How the app presents itself. One bundle, switched at runtime via the
/// activation policy — like Raycast/Hammerspoon style background agents.
enum AppPresentation: String, CaseIterable {
    case menuBar, dock, background

    var label: String {
        switch self {
        case .menuBar: return "Menu bar"
        case .dock: return "Dock"
        case .background: return "Background only"
        }
    }
}

@main
struct DuoDisplayMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = SenderController.shared

    var body: some Scene {
        MenuBarExtra(isInserted: Binding(
            get: { controller.presentation == .menuBar },
            set: { _ in }
        )) {
            MacStudioMenu(controller: controller, updater: appDelegate.updater)
        } label: {
            // Optional compact "18 ms" next to the icon (Settings: "Show
            // latency next to the menu bar icon"). Off by default.
            HStack(spacing: 4) {
                // The SideExtend mark, a template image macOS tints for the menu bar.
                Image(controller.running ? "MenuBarIconStreaming" : "MenuBarIcon")
                    .accessibilityLabel(controller.running ? "SideExtend, streaming" : "SideExtend")
                if controller.showLatencyInMenuBar, !controller.menuBarCompact.isEmpty {
                    Text(controller.menuBarCompact).monospacedDigit()
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var pairingApprovalWindow: PairingApprovalWindow?
    // Development builds keep their own identity and must never update to Release.
    #if DEBUG
    let updater: SPUStandardUpdaterController? = nil
    #else
    let updater: SPUStandardUpdaterController? = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        pairingApprovalWindow = PairingApprovalWindow(pairing: .shared)
        // Hand the updater to the control window, which is built outside the
        // SwiftUI App scene (NSHostingView), so it can offer the same button.
        MainWindow.updater = updater
        let presentation = SenderController.shared.presentation
        NSApp.setActivationPolicy(presentation == .dock ? .regular : .accessory)
        let permissions = PermissionSnapshot(screenRecording: CGPreflightScreenCaptureAccess(),
                                             deviceControl: InputInjector.hasInputControlPermission,
                                             phoneKeyboard: AXIsProcessTrusted())
        if PermissionSetupGuide.shouldRun(permissions) {
            MainWindow.show(initialPage: .permissions, guidedSetup: true)
        } else if presentation != .menuBar {
            MainWindow.show()
        }
    }

    // Background/Dock modes: opening the app again (Spotlight, Finder, Dock
    // click) brings up the control window — Hammerspoon-style.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows: Bool) -> Bool {
        MainWindow.show()
        return false
    }
}

/// The control panel as a regular window, for Dock/background presentation.
@MainActor
enum MainWindow {
    private static let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
    private static var window: NSWindow?
    private static var hasContent = false
    static let pageRequests = PassthroughSubject<DuoMacPage, Never>()
    // Set once at launch by AppDelegate so the control window can share the
    // app's single Sparkle updater.
    static var updater: SPUStandardUpdaterController?

    /// The workspace's AppKit window number, the one SideExtend window Remote
    /// Control may show (OwnWindowCapturePolicy). Allocates the empty,
    /// nondeferred shell if needed: no content, showing, activation or focus.
    /// The number stays the same through first show, close and reopen.
    static func captureWindowNumber() -> Int { shell().windowNumber }

    private static func shell() -> NSWindow {
        if let window { return window }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: ContentView.size),
                         styleMask: style, backing: .buffered, defer: false)
        w.title = "SideExtend"
        w.isReleasedWhenClosed = false
        window = w
        return w
    }

    static func show(initialPage: DuoMacPage? = nil, guidedSetup: Bool = false) {
        let w = shell()
        if !hasContent {
            let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(origin: .zero, size: ContentView.size)
            let available = NSWindow.contentRect(forFrameRect: visibleFrame, styleMask: style).size
            let initial = ContentView.fittingSize(in: available)
            let hosting = NSHostingView(
                rootView: ContentView(controller: SenderController.shared,
                                      updater: updater, initialPage: initialPage ?? .devices,
                                      guidedSetup: guidedSetup))
            hosting.sizingOptions = []
            w.contentView = hosting
            w.contentMinSize = CGSize(width: min(620, initial.width), height: min(400, initial.height))
            w.setContentSize(initial)
            w.center()
            hasContent = true
        } else if let initialPage {
            pageRequests.send(initialPage)
        }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct MacStudioMenu: View {
    @ObservedObject var controller: SenderController
    @StateObject private var permissions = PermissionMonitor()
    @Environment(\.dismiss) private var dismiss
    let updater: SPUStandardUpdaterController?

    private var needsSetup: Bool { !permissions.screenRecording || !permissions.inputControl }

    private var status: (title: String, symbol: String, color: Color) {
        if controller.running { return ("Connected", "display", StudioPalette.green) }
        if needsSetup { return ("Finish setup", "lock.shield", StudioPalette.amber) }
        return ("Ready to connect", "laptopcomputer", StudioPalette.link)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            MacWordmark()
            HStack(spacing: 11) {
                MacIconWell(symbol: status.symbol, tint: status.color)
                VStack(alignment: .leading, spacing: 4) {
                    Text(Host.current().localizedName ?? "This Mac")
                        .font(.headline).lineLimit(1)
                    Label {
                        Text(status.title)
                    } icon: {
                        Circle().fill(status.color).frame(width: 6, height: 6)
                    }
                    .font(.caption).foregroundStyle(MacTheme.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(12).macCard(prominent: true)
            Button(needsSetup ? "Open Permissions" : "Open Devices") {
                open(needsSetup ? .permissions : .devices)
            }
            .buttonStyle(.macPrimary).controlSize(.large)
            VStack(spacing: 3) {
                shortcut("Devices", symbol: "rectangle.on.rectangle", color: StudioPalette.link, page: .devices)
                shortcut("Streaming", symbol: "display", color: StudioPalette.edgeViolet, page: .picture)
                shortcut("Away from Home", symbol: "globe", color: StudioPalette.green, page: .remote)
                shortcut("Preferences", symbol: "gearshape", color: MacTheme.icon, page: .app)
                shortcut("Permissions", symbol: "lock.shield", color: MacTheme.icon, page: .permissions)
            }
            .padding(5).macCard()
            HStack(spacing: 10) {
                if controller.running {
                    Button("Disconnect All", role: .destructive) { controller.disconnectAll() }
                } else if let updater {
                    CheckForUpdatesView(updater: updater)
                }
                Spacer()
                Button("Quit SideExtend") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
        }
        .padding(15)
        .frame(width: 348)
        .macSurface()
    }

    private func shortcut(_ title: String, symbol: String, color: Color, page: DuoMacPage) -> some View {
        Button { open(page) } label: {
            HStack(spacing: 11) {
                Image(systemName: symbol).frame(width: 20).foregroundColor(color)
                Text(title)
                Spacer()
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(MacTheme.secondary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(MacSidebarItemStyle(selected: false))
    }

    private func open(_ page: DuoMacPage) {
        dismiss()
        MainWindow.show(initialPage: page)
    }
}

enum ConnectionTarget: Hashable {
    case usb(udid: String?)           // wired via built-in usbmuxd; nil = first device
    case wifi(NWBrowser.Result)       // discovered via Bonjour
    /// Phone-initiated paired Wi-Fi with no legacy Bonjour record: dialed at
    /// the authenticated request's endpoint over the paired TLS stream.
    case pairedWiFi(PairedWiFiRoute)

    /// Stable identity for sessions and persistence — survives Bonjour
    /// re-discovery (fresh NWBrowser.Result) and USB replugs (new DeviceID).
    var sessionID: String {
        switch self {
        case .usb(let udid): return "usb:\(udid ?? "first")"
        case .wifi(let result):
            if case .service(let name, _, _, _) = result.endpoint { return "wifi:\(name)" }
            return "wifi:unknown"
        case .pairedWiFi(let route): return route.sessionID
        }
    }
}

/// One connected (or connecting) device: its target, its sender pipeline,
/// and the per-device status the UI shows. Each session owns a full pipeline
/// — virtual display, capture, encoder, socket — so devices are independent:
/// one disconnecting never stalls the others.
@MainActor
final class DeviceSession: ObservableObject, Identifiable {
    nonisolated let id: String
    let target: ConnectionTarget
    /// The endpoint label the session was created with (a service name or a
    /// cable name). Used for legacy service matching, never shown once a
    /// resolved name exists: the UI shows `displayName`.
    let name: String
    let sender: MacSender
    var phoneInitiated = false
    var pairedPeerID: String?
    /// The resolved per-device name (custom, else automatic). Updated in
    /// place by a rename: label only, the stream is untouched.
    @Published var displayName: String

    @Published var status = "Starting…"
    @Published var framesSent = 0
    // Latest `live` report from the phone (~1 Hz): the phone's own measured
    // capture->display latency and received FPS. nil until one arrives, which
    // is also what an older phone app (no `live` message) looks like.
    @Published var live: LiveStats?
    var liveAt: Date?
    /// The report counts as current only while it keeps arriving.
    func liveIsFresh(at now: Date = Date()) -> Bool {
        guard let liveAt else { return false }
        return now.timeIntervalSince(liveAt) <= LiveStats.staleAfter
    }
    // The sender's start() threw: the pipeline is freed, only this row's
    // error text remains. A failed session must never swallow a fresh
    // connect for its device the way a live one does.
    @Published var failed = false
    var startTask: Task<Void, Never>?
    @Published var wirelessHandoffAllowed = false
    @Published var selectedQuality: StreamQuality = .best
    @Published var guidance: ConnectionGuidance?
    @Published var performanceHealth = PerformanceHealth()
    @Published var transportPending = true
    var usbUpgradeSuppressed = false
    var usbUnavailable = false
    // Receiver's per-install identity (from hello) — the key for recognizing
    // the same physical device across USB and WiFi.
    var deviceID: String?
    // "iPhone" / "iPad" from hello — naming fallback while (or in case)
    // lockdown hasn't resolved the device's real name.
    var deviceKind: String?
    // Power actions the receiver offers on the live path (PROTOCOL.md 6.6).
    // Every hello replaces it, so it follows the session on and off the cable.
    @Published var powerActions: [PowerAction] = []
    // `target` names the identity the session was created for; the live
    // transport can migrate (cable-in upgrade, unplug failover) — these
    // track where the sender actually is right now.
    @Published var onUSB: Bool
    // The udid the session is (or was last) cabled through, so a usbmuxd
    // detach can be matched back to this session for failover.
    var usbUDID: String?
    // The Bonjour service name this session was started from or failed over
    // to. Kept because browse results routinely arrive without their TXT
    // record (no install id to match on) and the USB device is detached
    // after a failover — the name is then the only link between the session
    // and its service row.
    var wifiServiceName: String?
    // Logged once per unplug while waiting for the Wi-Fi service to appear.
    var waitingForWiFiLogged = false

    // The live TCP path runs over a cable (Thunderbolt Bridge / Ethernet)
    // rather than WiFi — reported by the sender once connected.
    @Published var wired = false

    var transportLabel: String { onUSB ? "USB" : wired ? "Cable" : "WiFi" }

    // The Display size control (extend only): the choice for this device
    // and what each choice gives on it, from the latest hello.
    private var lastHello: PhoneInfo?
    @Published private(set) var displaySize: DisplaySize = .default
    @Published private(set) var displaySizeOutcomes: [DisplaySizeOutcome] = []

    func helloArrived(_ info: PhoneInfo) {
        lastHello = info
        wirelessHandoffAllowed = DeviceSetupStore.load(info.id).wirelessAllowed
        selectedQuality = DeviceSetupStore.quality(info.id, fallback: selectedQuality)
        refreshDisplaySize()
    }

    func beginTransportChange(_ message: String) {
        status = message
        transportPending = true
        live = nil
        liveAt = nil
        performanceHealth = PerformanceHealth()
        guidance = nil
    }

    func allowWirelessHandoff(_ allowed: Bool) {
        guard DeviceIdentity.valid(deviceID) != nil else { return }
        guard DeviceSetupStore.update(deviceID, { $0.wirelessAllowed = allowed }) else {
            guidance = .newerSettings; return
        }
        wirelessHandoffAllowed = allowed
    }

    func setQuality(_ quality: StreamQuality) {
        guard DeviceIdentity.valid(deviceID) != nil else { return }
        guard sender.setQuality(quality, for: deviceID) else { guidance = .newerSettings; return }
        selectedQuality = quality
    }

    func setDisplaySize(_ size: DisplaySize) {
        guard let info = lastHello else { return }
        sender.setDisplaySize(size, for: info)
        refreshDisplaySize()
    }

    /// Also called when the picker opens: the outcomes can change without a
    /// hello (an HEVC failure, a refused 2x mode).
    func refreshDisplaySize() {
        guard let info = lastHello else { return }
        displaySize = DisplaySizeStore.load(key: sender.displaySizeKey(for: info))
        let outcomes = sender.displaySizeOutcomes(for: info)
        if outcomes != displaySizeOutcomes { displaySizeOutcomes = outcomes }
    }

    init(id: String, target: ConnectionTarget, name: String, sender: MacSender) {
        self.id = id
        self.target = target
        self.name = name
        self.displayName = name
        self.sender = sender
        if case .usb(let udid) = target {
            onUSB = true
            usbUDID = udid
        } else {
            onUSB = false
        }
    }
}

@MainActor
final class SenderController: ObservableObject {
    static let shared = SenderController()

    @Published var presentation = AppPresentation(
        rawValue: UserDefaults.standard.string(forKey: "presentation") ?? "") ?? .menuBar {
        didSet {
            UserDefaults.standard.set(presentation.rawValue, forKey: "presentation")
            NSApp.setActivationPolicy(presentation == .dock ? .regular : .accessory)
            // Never strand the user without UI: leaving menu-bar mode opens
            // the window immediately.
            if presentation != .menuBar { MainWindow.show() }
        }
    }

    @Published var sessions: [DeviceSession] = []
    @Published var discovered: [NWBrowser.Result] = []
    private var trustedLifecycleObservers: [NSObjectProtocol] = []
    private var trustedSessionUnavailable = false
    private var pairedRoutes: [String: (peer: String, endpoint: NWEndpoint)] = [:]
    // Every cabled device: usbmuxd's iPhones and iPads plus Android devices
    // in accessory mode (udid `aoa:<serial>`). The connection policy treats
    // them alike.
    @Published var usbDevices: [UsbmuxDevice] = []
    private var usbmuxDevices: [UsbmuxDevice] = []
    private var cableStatusPolls: [Int: Task<Void, Never>] = [:]
    private var accessoryDevices: [UsbmuxDevice] = []
    // `-host x.x.x.x` / `-port n` bypass usbmuxd with a manual TCP endpoint
    // (debugging escape hatch, e.g. an iproxy or SSH tunnel).
    @Published var host = UserDefaults.standard.string(forKey: "host") ?? "127.0.0.1"
    @Published var port = UserDefaults.standard.string(forKey: "port") ?? "9000"
    // `-mode mirror` / `-mode extend` launch argument also works.
    @Published var mode = CaptureMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .extend
    @Published var quality = StreamQuality(rawValue: UserDefaults.standard.string(forKey: "quality") ?? "") ?? .best {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "quality") }
    }

    /// Codec A/B switch: Auto (HEVC when both ends can), or force HEVC / H.264.
    /// Takes effect by restarting the sessions (see the Codec picker).
    @Published var codecPreference = CodecPreference.stored {
        didSet { UserDefaults.standard.set(codecPreference.rawValue, forKey: CodecPreference.defaultsKey) }
    }
    /// Plug in the cable and the Mac dials the phone on its own (the phone app
    /// must be open in the foreground — iOS cannot be launched from the Mac).
    /// On by default. Off = the cable only lists the phone; click Connect.
    @Published var autoConnectOnCable = UserDefaults.standard.object(forKey: "autoConnectOnCable") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoConnectOnCable, forKey: "autoConnectOnCable") }
    }

    /// Optional compact latency next to the menu bar icon. Off by default.
    @Published var showLatencyInMenuBar = UserDefaults.standard.bool(forKey: "showLatencyInMenuBar") {
        didSet {
            UserDefaults.standard.set(showLatencyInMenuBar, forKey: "showLatencyInMenuBar")
            refreshMenuBarReadout()
        }
    }
    /// "18 ms" (worst current latency across sessions), or "" with no reading.
    /// Only updated while the setting above is on, so it costs nothing when off.
    @Published var menuBarCompact = ""
    private var liveTimer: Timer?

    var running: Bool { !sessions.isEmpty }

    /// ~1 Hz: re-evaluates freshness (a phone that stops reporting goes back to
    /// "—"), updates the icon's hover tooltip and the optional compact label.
    func refreshMenuBarReadout() {
        let now = Date()
        var lines: [String] = []
        var worst: Double?
        for session in sessions {
            let fresh = session.liveIsFresh(at: now)
            lines.append("\(session.displayName): \(LiveStats.summary(session.live, fresh: fresh))")
            if fresh, let ms = session.live?.latencyMs { worst = max(worst ?? 0, ms) }
        }
        StatusItemTooltip.set(lines.isEmpty ? nil
            : "SideExtend\n" + lines.joined(separator: "\n")
              + "\nLatency: Mac capture → phone display, measured on the phone")
        let compact = (showLatencyInMenuBar && worst != nil) ? String(format: "%.0f ms", worst!) : ""
        if compact != menuBarCompact { menuBarCompact = compact }
    }

    @Published private(set) var discoveryDiagnostic = "Starting receiver discovery"
    @Published var discoveryGuidance: ConnectionGuidance?
    @Published var lastConnectionGuidance: ConnectionGuidance?

    func retryDiscovery() {
        browser?.cancel()
        discovered = []
        startBrowsing()
    }

    private var usbProbes: [String: UUID] = [:]
    private var usbProbeAttempted: Set<String> = []
    private var browser: BonjourBrowser?
    private var usbWatcher: UsbmuxDeviceWatcher?
    private var accessoryWatcher: AccessoryDeviceWatcher?

    // Connection policy — one session per physical device, and the cable
    // wins whenever it's available (lower, steadier latency than WiFi):
    //
    //  - USB devices connect on attach ("plug in and go") unless the user
    //    explicitly disconnected them once (usbDisabled).
    //  - Plugging the cable in while the device streams over WiFi migrates
    //    the live session onto USB; unplugging it fails over to WiFi when
    //    the device's service is visible — otherwise the session ends after
    //    the usual grace. Migrations swap only the socket (switchTransport):
    //    the virtual display survives, so no screen flash, no window
    //    reshuffle — the earlier no-switching policy existed because
    //    migration used to mean destroying and recreating the session.
    //  - WiFi devices the user connected before (wifiRemembered) reconnect
    //    in a short window at LAUNCH only — never mid-session.
    // `-autostart NO` disables all auto-connecting, including migrations.
    private var usbDisabled = Set(UserDefaults.standard.stringArray(forKey: "usbDisabled") ?? []) {
        didSet { UserDefaults.standard.set(Array(usbDisabled), forKey: "usbDisabled") }
    }
    private var wifiRemembered = Set(UserDefaults.standard.stringArray(forKey: "wifiRemembered") ?? []) {
        didSet { UserDefaults.standard.set(Array(wifiRemembered), forKey: "wifiRemembered") }
    }
    // Install id learned from each USB device's hello, persisted, so the
    // same hardware is recognized across transports even when the user
    // renamed the advertised service. @Published so the device list regroups
    // the moment an identity is learned.
    @Published private var installIDByUDID: [String: String] =
        UserDefaults.standard.dictionary(forKey: "installIDByUDID") as? [String: String] ?? [:] {
        didSet {
            UserDefaults.standard.set(installIDByUDID, forKey: "installIDByUDID")
            // A name set while the device was known only by its cable serial
            // moves to its install id, so it follows it onto Wi-Fi too.
            var moved = false
            for (udid, id) in installIDByUDID where oldValue[udid] != id {
                moved = DeviceNameStore.adopt(udid: udid, into: id) || moved
            }
            if moved { namesChanged() }
        }
    }
    /// Bumped whenever a stored device name changes, so the list re-renders.
    @Published private(set) var nameRevision = 0 {
        didSet { storedNameIDs = DeviceNameStore.allIDs() }
    }
    /// Devices with a stored name record (cached: the list renders often).
    private var storedNameIDs = DeviceNameStore.allIDs()
    private let autoConnectEnabled = UserDefaults.standard.object(forKey: "autostart") == nil
        || UserDefaults.standard.bool(forKey: "autostart")

    // Bonjour usually reports devices before usbmuxd does — WiFi reconnects
    // wait out this window so a cabled device is dialed over USB first. The
    // deadline closes the window for good: a remembered WiFi device that
    // appears later was brought near the Mac mid-session, which is a user
    // action to confirm, not auto-grab.
    private var wifiAutoConnectArmed = false
    private let wifiAutoConnectDeadline = Date().addingTimeInterval(12)
    // Services whose Bonjour record is currently seen over the direct
    // host-to-host cable. Plugging that cable in is a deliberate act, so a
    // record newly gaining such an interface connects like a cabled iPhone
    // does; plain WiFi discovery never grabs a (possibly shared) receiver
    // after the launch window. Transition-based, so a record that stays on
    // the cable connects once, not on every browse update.
    private var onDirectCable: Set<String> = []
    // Service names the user disconnected while cabled. The record can
    // vanish and return without a replug (the receiver's display sleeps and
    // wakes, it restarts), and a cable-only receiver's unplug looks the
    // same, so the opt-out simply holds until the user connects by hand.
    // In memory: a relaunched sender starts fresh.
    private var cableOptOut: Set<String> = []
    // Accessory-mode devices whose receiver app quit (`closing`). Dialing one
    // opens the app again, so the next wired-list change must not redial it:
    // the opt-out holds until the device is unplugged or the user connects it.
    // In memory, like cableOptOut.
    private var receiverClosedOnCable: Set<String> = []
    // Every service seen on the cable this run: a Disconnect counts as a
    // cable opt-out even while the record is briefly gone (receiver asleep).
    private var everOnCable: Set<String> = []

    #if DEBUG
    /// Offscreen layout previews can render Devices without starting any connection services.
    init(forLayoutPreview: Void) {}
    #endif

    init() {
        liveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshMenuBarReadout()
                self?.pollCableRemoteControl()
            }
        }
        startBrowsing()
        RemoteAccessHost.shared.refresh()
        PairingDiscovery.shared.restoreNearbyVisibility(name: Host.current().localizedName ?? "Mac")
        TrustedConnections.shared.remoteHandler = { peer, request in
            RemoteAccessHost.shared.requestFromTrustedLAN(peer, request: request)
        }
        TrustedConnections.shared.widgetSnapshotHandler = { peer in
            await RemoteAccessHost.shared.captureWidgetSnapshot(for: peer)
        }
        TrustedConnections.shared.serve(name: Host.current().localizedName ?? "Mac", availability: { [weak self] in
            guard let self, !self.trustedSessionUnavailable else { return "Mac session unavailable. Wake and unlock the Mac before connecting." }
            guard CGPreflightScreenCaptureAccess() else { return "On the Mac, enable Screen Recording for SideExtend, then reopen it." }
            guard InputInjector.hasInputControlPermission else { return "On the Mac, enable input control for SideExtend, then reopen it." }
            return nil
        }, retryableRejection: { $0 == TrustedConnections.receiverDiscoveryPending }) { [weak self] peer, receiverID, endpoint in
            guard let self else { return "Mac unavailable." }
            return self.handlePhoneConnectRequest(peer: peer, receiverID: receiverID, endpoint: endpoint)
        }
        TrustedConnections.shared.onRevoked = { [weak self] peer in
            guard let self else { return }
            RemoteAccessHost.shared.refresh()
            // Keep USB (OS-trusted cable) intact. Existing Wi-Fi sessions lose access.
            for session in self.sessions where !session.onUSB && session.pairedPeerID == peer {
                self.end(session)
            }
        }
        TrustedConnections.shared.onDisabled = { [weak self] in
            guard let self else { return }
            RemoteAccessHost.shared.endTrustedLANSession()
            for session in self.sessions where session.phoneInitiated && !session.onUSB { self.end(session) }
        }
        TrustedConnections.shared.onNetworkPathChanged = { RemoteAccessHost.shared.recoverRelayReachability() }
        let workspace = NSWorkspace.shared.notificationCenter
        trustedLifecycleObservers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                RemoteAccessHost.shared.announceSleep()
                TrustedConnections.shared.suspendForSleep()
            }
        })
        for event in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            trustedLifecycleObservers.append(workspace.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.trustedSessionUnavailable = false
                    self?.browser?.recover()
                    PairingDiscovery.shared.recover(afterNetworkChange: event == NSWorkspace.didWakeNotification)
                    TrustedConnections.shared.resumeAfterWake()
                    if event == NSWorkspace.didWakeNotification { RemoteAccessHost.shared.recoverRelayReachability() }
                    else { RemoteAccessHost.shared.refresh() }
                }
            })
        }
        trustedLifecycleObservers.append(workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.trustedSessionUnavailable = true
                TrustedConnections.shared.recoverAfterEnvironmentChange()
                RemoteAccessHost.shared.refresh()
            }
        })
        let distributed = DistributedNotificationCenter.default()
        trustedLifecycleObservers.append(distributed.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                RemoteAccessHost.shared.handleSessionLocked()
                for session in self?.sessions ?? [] {
                    session.sender.handleMacSessionLocked()
                }
            }
        })
        trustedLifecycleObservers.append(distributed.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.trustedSessionUnavailable = false
                for session in self?.sessions ?? [] {
                    session.sender.handleMacSessionUnlocked()
                }
                TrustedConnections.shared.recoverAfterEnvironmentChange()
                RemoteAccessHost.shared.refresh()
            }
        })
        trustedLifecycleObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.browser?.recover()
                PairingDiscovery.shared.recover()
                TrustedConnections.shared.recoverAfterEnvironmentChange()
                RemoteAccessHost.shared.refresh()
            }
        })
        usbWatcher = UsbmuxDeviceWatcher { [weak self] devices in
            self?.usbmuxDevices = devices
            self?.wiredDevicesChanged()
        }
        accessoryWatcher = AccessoryDeviceWatcher { [weak self] devices in
            self?.accessoryDevices = devices
            self?.wiredDevicesChanged()
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            self.wifiAutoConnectArmed = true
            self.autoConnect()
        }
    }

    /// An authenticated phone asked this Mac to start streaming to it. The
    /// TLS-PSK channel and HMAC challenge already proved `peer`; `endpoint` is
    /// the request's own socket host plus the phone's paired-stream port. A
    /// legacy `_opensidecar` Bonjour record is optional metadata: when it is
    /// missing the session dials the authenticated endpoint directly, and the
    /// sender still requires the paired TLS key and a hello with `receiverID`.
    private func handlePhoneConnectRequest(peer: String, receiverID: String, endpoint: NWEndpoint) -> String? {
        PhoneConnectRouting.handle(host: self, peer: peer, receiverID: receiverID, endpoint: endpoint)
    }

    private func legacyResult(receiverID: String) -> NWBrowser.Result? {
        discovered.first(where: { txtID(of: $0) == receiverID })
    }

    private func recordReceiverBinding(_ receiverID: String, peer: String) {
        var bindings = UserDefaults.standard.dictionary(forKey: "duo.receiverPairBindings.v1") as? [String: String] ?? [:]
        guard bindings[receiverID] != peer else { return }
        bindings[receiverID] = peer
        UserDefaults.standard.set(bindings, forKey: "duo.receiverPairBindings.v1")
    }

    /// The Mac's own last Bonjour session identity for a receiver whose hello
    /// proved its install ID — reused so a direct paired session keeps the same
    /// virtual display serial. Written only from verified hellos, never from requests.
    private static let sessionAliasKey = "duo.receiverSessionAliases.v1"
    private static func rememberedSessionAlias(for receiverID: String) -> String? {
        guard let alias = (UserDefaults.standard.dictionary(forKey: sessionAliasKey) as? [String: String])?[receiverID],
              alias.hasPrefix("wifi:"), !alias.hasPrefix(PairedWiFiRoute.sessionPrefix), alias.count <= 300 else { return nil }
        return alias
    }
    private static func rememberSessionAlias(_ alias: String, for receiverID: String) {
        guard alias.hasPrefix("wifi:"), alias != "wifi:unknown", !alias.hasPrefix(PairedWiFiRoute.sessionPrefix),
              DeviceIdentity.valid(receiverID) != nil else { return }
        var aliases = UserDefaults.standard.dictionary(forKey: sessionAliasKey) as? [String: String] ?? [:]
        guard aliases[receiverID] != alias else { return }
        aliases[receiverID] = alias
        if aliases.count > 64 { aliases = aliases.filter { $0.key == receiverID } }   // bounded
        UserDefaults.standard.set(aliases, forKey: sessionAliasKey)
    }

    /// Any live/pending session already serving this receiver install ID,
    /// whatever its transport or how it was started.
    private func activeSession(coveringReceiver receiverID: String) -> DeviceSession? {
        sessions.first { s in
            guard !s.failed else { return false }
            if DeviceIdentity.matches(s.deviceID, receiverID) { return true }
            if case .pairedWiFi(let route) = s.target { return route.receiverID == receiverID }
            if case .wifi(let result) = s.target { return txtID(of: result) == receiverID }
            return false
        }
    }

    private func startBrowsing() {
        // TXT records carry the receiver's install id (new receivers).
        browser?.cancel()
        let browser = BonjourBrowser(type: "_opensidecar._tcp")
        browser.onResults = { [weak self, weak browser] results in
            DispatchQueue.main.async {
                guard let self, let browser, self.browser === browser else { return }
                self.discovered = Array(results)
                self.discoveryDiagnostic = "Receiver browser: \(results.count) services (_opensidecar._tcp / local.)"
                Log.info("discovery: receiver browser results=\(results.count)")
                self.recordAdvertisedNames()
                self.endSessionsWhoseServiceVanished()
                // A cable pulled before the device's Wi-Fi service was seen
                // fails over the moment it shows up (inside the grace).
                self.failoverIfCableGone()
                self.autoConnect()
                self.connectNewlyCabled()
            }
        }
        browser.onState = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.discoveryDiagnostic = browser.diagnostic
                Log.info("discovery: browser \(state)")
                switch state {
                case .ready: self.discoveryGuidance = nil
                case .waiting(let error), .failed(let error):
                    self.discoveryGuidance = .discoveryError(error, on: .mac)
                default: break
                }
            }
        }
        self.browser = browser
        browser.start()
    }

    // MARK: - Physical-device identity

    private func serviceName(of result: NWBrowser.Result) -> String? {
        if case .service(let name, _, _, _) = result.endpoint { return name }
        return nil
    }

    private func txtID(of result: NWBrowser.Result) -> String? {
        if case .bonjour(let txt) = result.metadata { return txt["id"] }
        return nil
    }

    /// The name a receiver advertises (TXT `n` / `ns`, PROTOCOL.md 6.9).
    private func txtName(of result: NWBrowser.Result) -> (name: String?, source: String?) {
        if case .bonjour(let txt) = result.metadata { return (txt["n"], txt["ns"]) }
        return (nil, nil)
    }

    /// Same hardware? Strong match: the service's install id equals the id
    /// this USB device announced in a (past or present) hello. Fallback for
    /// old receivers: lockdown device name equals the service name.
    private func sameDevice(_ result: NWBrowser.Result, _ device: UsbmuxDevice) -> Bool {
        if txtID(of: result) != nil || installIDByUDID[device.udid] != nil {
            return DeviceIdentity.matches(txtID(of: result), installIDByUDID[device.udid])
        }
        if let name = serviceName(of: result), let usbName = device.name,
           usbName == name { return true }
        return false
    }

    /// The session (over either transport) already serving this USB device.
    /// A failed session serves nothing — it must not block auto-connecting
    /// the same physical device over the other transport.
    private func activeSession(coveringUSB device: UsbmuxDevice) -> DeviceSession? {
        if let direct = session(for: "usb:\(device.udid)"), !direct.failed { return direct }
        return sessions.first { s in
            guard !s.failed else { return false }
            switch s.target {
            case .wifi, .pairedWiFi: return DeviceIdentity.matches(installIDByUDID[device.udid], s.deviceID)
            case .usb: return false
            }
        }
    }

    /// The session (over either transport) already serving this WiFi service.
    /// Failed sessions are excluded for the same reason as above.
    private func activeSession(coveringWiFi result: NWBrowser.Result) -> DeviceSession? {
        if let name = serviceName(of: result), let direct = session(for: "wifi:\(name)"),
           !direct.failed {
            return direct
        }
        // A direct paired session (started without this record) for the same
        // receiver install ID: the record appearing later must not create a twin.
        if let id = txtID(of: result), let paired = sessions.first(where: { s in
            guard !s.failed, case .pairedWiFi(let route) = s.target else { return false }
            return route.receiverID == id || DeviceIdentity.matches(s.deviceID, id)
        }) { return paired }
        return sessions.first { s in
            guard !s.failed, case .usb(let udid) = s.target else { return false }
            if let id = txtID(of: result), s.deviceID == id { return true }
            if let udid, let device = usbDevices.first(where: { $0.udid == udid }),
               sameDevice(result, device) { return true }
            // Browse results routinely lack their TXT record and the USB
            // device is gone after a failover — the service name is then
            // the only remaining link to the session.
            let name = serviceName(of: result)
            return name != nil && (name == s.wifiServiceName || name == s.name)
        }
    }

    // MARK: - Connection policy

    private func autoConnect() {
        guard autoConnectEnabled else { return }
        dedupeSessions()
        // The -host/-port escape hatch is an explicit choice — dial it like
        // the wired devices (it joins them, not replaces them).
        if UserDefaults.standard.object(forKey: "host") != nil,
           !usbDisabled.contains("usb:first"), session(for: "usb:first") == nil {
            connect(to: .usb(udid: nil))
        }
        for device in usbDevices {
            let remote = RemoteAccessHost.shared
            let peer = installIDByUDID[device.udid].flatMap(boundPeer)
            guard !remote.ownsCable(device.udid), peer == nil || peer != remote.active?.peer else { continue }
            // Not even a cable upgrade: the dial would reopen the app.
            guard !receiverClosedOnCable.contains(device.udid) else { continue }
            if installIDByUDID[device.udid] == nil,
               !usbDisabled.contains("usb:\(device.udid)"),
               sessions.contains(where: { !$0.failed && !$0.onUSB }),
               session(for: "usb:\(device.udid)") == nil {
                probeUSBIdentity(device)
                continue
            }
            if let covering = activeSession(coveringUSB: device) {
                // usbDisabled gates auto-connecting a device, not the
                // transport of a session the user deliberately has running —
                // however it was started, the cable is better: take it.
                upgradeToUSB(covering, device: device)
            } else if autoConnectOnCable,
                      !usbDisabled.contains("usb:\(device.udid)"), connectsOnAttach(device) {
                connect(to: .usb(udid: device.udid))
            }
        }
        guard wifiAutoConnectArmed, Date() < wifiAutoConnectDeadline else { return }
        for result in discovered {
            let target = ConnectionTarget.wifi(result)
            let id = txtID(of: result)
            // A remembered Bonjour/install ID is copyable metadata, not trust.
            // Only an existing Keychain-bound peer may reconnect unattended.
            let boundPeer = id.flatMap { pairedRoutes[$0]?.peer
                ?? (UserDefaults.standard.dictionary(forKey: "duo.receiverPairBindings.v1") as? [String: String])?[$0] }
            guard let boundPeer, (try? SecurePairingKeyStore.load(peerID: boundPeer)) != nil else { continue }
            let remembered = wifiRemembered.contains(target.sessionID)
            // One-time migration: a device the user connected over Wi-Fi
            // before per-device setup existed keeps reconnecting at launch.
            // An existing record (including a later Disconnect) always wins.
            if remembered, DeviceIdentity.valid(id) != nil, !DeviceSetupStore.hasRecord(id) {
                DeviceSetupStore.update(id) { $0.wirelessAllowed = true; $0.reconnectAtLaunch = true }
            }
            let setup = DeviceSetupStore.load(id)
            // Receivers without an install id cannot hold a record; they keep
            // the earlier remembered-by-service behavior.
            let wanted = DeviceIdentity.valid(id) == nil
                ? remembered
                : setup.reconnectAtLaunch && setup.wirelessAllowed
            if wanted,
               activeSession(coveringWiFi: result) == nil,
               !cabled(result) {
                connect(to: target)
            }
        }
    }

    /// An attached, auto-connectable USB device is (about to be) dialed over
    /// the cable — its WiFi service must not be grabbed in the launch race.
    private func cabled(_ result: NWBrowser.Result) -> Bool {
        usbDevices.contains {
            sameDevice(result, $0) && !usbDisabled.contains("usb:\($0.udid)") && connectsOnAttach($0)
        }
    }

    /// Dialing an Android device in accessory mode switches its USB mode and
    /// opens the receiver app on it, so plugging in only connects a device
    /// that streamed over the cable before (its install id is known).
    /// Anything else is any Android phone plugged in to charge: the first
    /// connect is a click in the device list.
    private func connectsOnAttach(_ device: UsbmuxDevice) -> Bool {
        guard AOA.serial(fromUDID: device.udid) != nil else { return true }
        return !receiverClosedOnCable.contains(device.udid) && installIDByUDID[device.udid] != nil
    }

    /// A Mac receiver just appeared on the direct cable: connect to it unless
    /// a session already covers it (a live WiFi session moves onto the cable
    /// through the sender's own upgrade probe instead).
    private func connectNewlyCabled() {
        let nowOnCable = Set(discovered.compactMap { result in
            result.interfaces.contains(where: DirectCable.isDirectLink) ? serviceName(of: result) : nil
        })
        let plugged = nowOnCable.subtracting(onDirectCable)
        onDirectCable = nowOnCable
        everOnCable.formUnion(nowOnCable)
        guard autoConnectEnabled, !plugged.isEmpty else { return }
        for result in discovered {
            guard let name = serviceName(of: result), plugged.contains(name),
                  !cableOptOut.contains(name),
                  activeSession(coveringWiFi: result) == nil,
                  !alreadyServedOnCable(result),
                  // A USB-attached phone belongs to the usbmux path and its
                  // own opt-out, never this one.
                  !usbDevices.contains(where: { sameDevice(result, $0) }) else { continue }
            Log.info("\(name) appeared on the direct cable — connecting")
            connect(to: .wifi(result))
        }
    }

    /// A live session may already talk to this receiver under another
    /// service name (renamed while streaming). Match the install id when the
    /// browse result carries TXT; it often does not, so also treat any live
    /// session already on the cable as covering it: a second cabled Mac
    /// receiver at the same time is rare, and a click still connects it.
    private func alreadyServedOnCable(_ result: NWBrowser.Result) -> Bool {
        let id = txtID(of: result)
        return sessions.contains { s in
            guard !s.failed else { return false }
            if let id, s.deviceID == id { return true }
            return s.wired && s.deviceKind == "Mac"
        }
    }

    private func wiredDevicesChanged() {
        let devices = usbmuxDevices + accessoryDevices
        let newlyAttached = Set(devices.map(\.udid)).subtracting(usbDevices.map(\.udid))
        let detached = Set(usbDevices.map(\.udid)).subtracting(devices.map(\.udid))
        usbDevices = devices
        recordCableNames()
        for udid in detached {
            usbProbes.removeValue(forKey: udid)
            usbProbeAttempted.remove(udid)
        }
        receiverClosedOnCable.subtract(detached)
        // SideExtend: physically unplugging and replugging is a fresh "go".
        // A past Disconnect click opts an iPhone out of auto-connect until the
        // user clicks Connect; unplugging clears that, so plug-in-and-stream
        // keeps working after an earlier manual disconnect.
        if autoConnectOnCable {
            for udid in detached where AOA.serial(fromUDID: udid) == nil {
                usbDisabled.remove("usb:\(udid)")
            }
        }
        for session in sessions {
            if let udid = session.usbUDID, detached.contains(udid) || newlyAttached.contains(udid) {
                session.usbUpgradeSuppressed = false
                session.usbUnavailable = detached.contains(udid)
            }
        }
        failoverIfCableGone()
        autoConnect()
    }

    private func probeUSBIdentity(_ device: UsbmuxDevice) {
        guard AOA.serial(fromUDID: device.udid) == nil,
              !usbProbeAttempted.contains(device.udid), let port = UInt16(port) else { return }
        usbProbeAttempted.insert(device.udid)
        let token = UUID()
        usbProbes[device.udid] = token
        Task { [weak self] in
            do {
                let id = try await USBPeerProbe.installID(deviceID: device.deviceID, port: port)
                guard let self, self.usbProbes[device.udid] == token,
                      self.usbDevices.contains(where: { $0.udid == device.udid && $0.deviceID == device.deviceID }) else { return }
                self.usbProbes.removeValue(forKey: device.udid)
                self.installIDByUDID[device.udid] = id
                self.autoConnect()
            } catch {
                guard let self, self.usbProbes[device.udid] == token else { return }
                self.usbProbes.removeValue(forKey: device.udid)
                self.lastConnectionGuidance = ConnectionGuidance(
                    finding: "USB identity could not be confirmed for automatic switching.",
                    action: "Unlock the phone and open SideExtend. If you recognize it, choose Connect manually; this may restart its display. The existing session has not been moved.")
            }
        }
    }

    private func pollCableRemoteControl() {
        for device in usbmuxDevices.prefix(8) where cableStatusPolls[device.deviceID] == nil {
            let id = device.deviceID
            cableStatusPolls[id] = Task { [weak self] in
                await RemoteAccessHost.shared.pollCable(device)
                self?.cableStatusPolls.removeValue(forKey: id)
            }
        }
    }

    /// How to dial a cabled device: usbmuxd, or accessory mode for Android.
    private func wiredTransport(udid: String?, port: UInt16) -> SenderTransport {
        if let serial = udid.flatMap(AOA.serial(fromUDID:)) {
            return .accessory(serial: serial)
        }
        return .usb(udid: udid, port: port)
    }

    /// Cable plugged in while the device streams over WiFi: migrate the live
    /// session onto USB. No-op when the session is already cabled.
    private func upgradeToUSB(_ session: DeviceSession, device: UsbmuxDevice) {
        guard !session.onUSB, !session.usbUpgradeSuppressed, !session.usbUnavailable,
              let peerID = DeviceIdentity.valid(session.deviceID),
              DeviceIdentity.matches(peerID, installIDByUDID[device.udid]),
              let portNum = UInt16(port) else { return }
        Log.info("cable attached for \(session.id) — migrating to USB")
        session.beginTransportChange(TransportFailover.statusToUSB)
        session.onUSB = true
        session.usbUDID = device.udid
        // The match may have been by name only — pin the strong identity so
        // future matching (and the next launch) recognizes the pair.
        if let id = session.deviceID { installIDByUDID[device.udid] = id }
        session.sender.switchTransport(to: wiredTransport(udid: device.udid, port: portNum), expectedPeerID: peerID)
    }

    /// Cable unplugged under a live USB session: keep the pipeline (virtual
    /// display, capture, encoder) and redial the same device over its Wi-Fi
    /// (Bonjour) service. The phone dims its last frame and shows "Switching
    /// to Wi-Fi · wireless mode" meanwhile. With no visible service the session
    /// keeps its normal fate: it retries through the sender's 10 s grace, picks
    /// the service up if it appears in that window (browse updates call this
    /// again), and otherwise ends like any disconnect.
    ///
    /// A deliberate Disconnect never gets here: `disconnect` removes the
    /// session first, so there is nothing to fail over.
    private func failoverIfCableGone() {
        let attached = Set(usbDevices.map(\.udid))
        for session in sessions where !session.failed {
            let service = authorizedWiFiService(for: session)
            let direct = service == nil ? directPairedWiFiEndpoint(for: session) : nil
            switch TransportFailover.decide(autoConnectEnabled: autoConnectEnabled,
                                            sessionOnUSB: session.onUSB,
                                            sessionUDID: session.usbUDID,
                                            attachedUDIDs: session.usbUnavailable
                                                ? attached.subtracting(session.usbUDID.map { [$0] } ?? []) : attached,
                                            wifiServiceVisible: service != nil || direct != nil) {
            case .none:
                session.waitingForWiFiLogged = false
            case .waitForWiFi:
                if !session.waitingForWiFiLogged {
                    session.beginTransportChange("USB unavailable — waiting briefly for an approved Wi-Fi route…")
                    session.waitingForWiFiLogged = true
                    Log.info("cable detached for \(session.id) — waiting for its Wi-Fi service")
                }
                session.guidance = .waitingForWiFi
            case .switchToWiFi:
                guard let peerID = DeviceIdentity.valid(session.deviceID) else { continue }
                if let service {
                    Log.info("cable detached for \(session.id) — failing over to WiFi")
                    session.waitingForWiFiLogged = false
                    session.beginTransportChange(TransportFailover.statusToWiFi)
                    session.onUSB = false
                    session.wifiServiceName = serviceName(of: service)
                    session.sender.switchTransport(to: .tcp(service.endpoint), expectedPeerID: peerID)
                } else if let direct {
                    Log.info("cable detached for \(session.id) — failing over to its authenticated paired Wi-Fi route")
                    session.waitingForWiFiLogged = false
                    session.beginTransportChange(TransportFailover.statusToWiFi)
                    session.onUSB = false
                    session.sender.switchTransport(to: .tcp(direct), expectedPeerID: peerID)
                }
            }
        }
    }

    /// A quit receiver app loses its Bonjour advertisement within ~1s, far
    /// faster than WiFi dial timeouts can notice (dials to a withdrawn
    /// service stall rather than getting refused). Report the withdrawal to
    /// each live WiFi session's sender; it only acts if its connection is
    /// already down too, which together proves the app is gone. Debounced
    /// 3s: an mDNS record can drop briefly during a WiFi roam — only a
    /// withdrawal that persists counts. One-shot, guarded re-check, so
    /// overlapping browse events at worst repeat an idempotent call.
    private func endSessionsWhoseServiceVanished() {
        for session in sessions where !session.onUSB {
            // A direct paired session never relied on the legacy record; its
            // TLS link liveness (pings, 5 s silence) decides instead.
            if case .pairedWiFi = session.target { continue }
            guard wifiService(for: session) == nil else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak session] in
                guard let self, let session,
                      self.sessions.contains(where: { $0 === session }),
                      self.wifiService(for: session) == nil else { return }
                session.sender.peerServiceWithdrawn()
            }
        }
    }

    /// The discovered WiFi service belonging to this session's device.
    private func wifiService(for session: DeviceSession) -> NWBrowser.Result? {
        discovered.first { result in
            if let id = txtID(of: result), let deviceID = session.deviceID {
                return id == deviceID
            }
            let name = serviceName(of: result)
            return name != nil && (name == session.wifiServiceName || name == session.name)
        }
    }

    /// The last authenticated paired route for this session's proven receiver
    /// (see PairedWiFiHandoff): used only when no legacy record is visible.
    private func directPairedWiFiEndpoint(for session: DeviceSession) -> NWEndpoint? {
        guard let receiverID = DeviceIdentity.valid(session.deviceID) else { return nil }
        let route = pairedRoutes[receiverID]
        let peer = session.pairedPeerID
        return PairedWiFiHandoff.endpoint(.init(
            sessionDeviceID: session.deviceID, sessionPeer: peer, wirelessAllowed: session.wirelessHandoffAllowed,
            routeReceiverID: route == nil ? nil : receiverID, routePeer: route?.peer, routeEndpoint: route?.endpoint,
            keyPresent: peer.map { (try? SecurePairingKeyStore.load(peerID: $0)) != nil } ?? false,
            revoked: peer.map { TrustedPeerRegistry.isRevoked($0) } ?? true))
    }

    private func authorizedWiFiService(for session: DeviceSession) -> NWBrowser.Result? {
        guard let index = AutomaticHandoff.wirelessIndex(
            expectedID: session.deviceID, advertisedIDs: discovered.map { txtID(of: $0) },
            allowed: session.wirelessHandoffAllowed) else { return nil }
        return discovered[index]
    }

    /// Safety net, not a feature: if identity was learned too late (old
    /// receiver, renamed service) and one physical device ended up with two
    /// sessions, the transports steal the receiver's single connection from
    /// each other forever. Keep the cable, drop the WiFi twin.
    private func dedupeSessions() {
        // Failed sessions hold no pipeline: a USB corpse must never win the
        // "keep the cable" rule against a working WiFi session.
        let usbSessionIDs = Set(sessions.compactMap { s -> String? in
            if case .usb = s.target, !s.failed { return s.deviceID }
            return nil
        })
        for s in sessions {
            let claimed: String?
            switch s.target {
            case .wifi(let result): claimed = txtID(of: result)
            case .pairedWiFi(let route): claimed = route.receiverID
            case .usb: continue
            }
            let duplicate = (s.deviceID.map { usbSessionIDs.contains($0) } ?? false)
                || (claimed.map { usbSessionIDs.contains($0) } ?? false)

            if duplicate {
                Log.info("two sessions for one device — keeping the cable, dropping \(s.id)")
                end(s)
            }
        }
    }

    /// Human-readable device name for a target (no transport suffix — the
    /// UI shows transports separately).
    func label(for target: ConnectionTarget) -> String {
        switch target {
        case .usb(let udid):
            if let device = usbDevices.first(where: { $0.udid == udid }), let name = device.name {
                return name
            }
            if udid == nil { return "Manual (\(host):\(port))" }
            return udid.flatMap(AOA.serial(fromUDID:)) == nil ? "iPhone / iPad" : "Android device"
        case .wifi(let result):
            return serviceName(of: result) ?? "WiFi device"
        case .pairedWiFi(let route):
            // Never a claimed Bonjour name: this Mac's own name record for the
            // authenticated install ID, then the pairing's saved name.
            let pairing = (UserDefaults.standard.dictionary(forKey: "duo.securePeerNames.v1") as? [String: String])?[route.peer]
            return DeviceNaming.resolve(DeviceNameStore.load(DeviceNameKey.make(installID: route.receiverID, udid: nil)),
                                        live: [pairing], kind: nil).name
        }
    }

    func session(for id: String) -> DeviceSession? {
        sessions.first { $0.id == id }
    }

    /// Derive a stable, per-device display serial from the session identity.
    /// FNV-1a over the id string; macOS keys saved display arrangement on
    /// vendor/product/serial, so each device keeps its screen position.
    static func displaySerial(for id: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in id.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return hash == 0 ? 1 : hash
    }

    // A display identity macOS saved hostile state for (see
    // MacSender.setupExtend) is abandoned permanently: the validated offset
    // from the device's base identity is persisted per session id and every
    // future session starts from it.
    private static func identityOffsetKey(for id: String) -> String { "displaySerialBump.\(id)" }
    private func identityOffset(for id: String) -> UInt32 {
        UInt32(clamping: UserDefaults.standard.integer(forKey: Self.identityOffsetKey(for: id)))
    }

    func connect(to target: ConnectionTarget, userInitiated: Bool = false,
                 awaitingWake: Bool = false,
                 paired: (peer: String, endpoint: NWEndpoint)? = nil, phoneInitiated: Bool = false) {
        let paired: (peer: String, endpoint: NWEndpoint)? = {
            if case .pairedWiFi(let route) = target {
                // Only ever the route's own Keychain-bound peer; a later redial
                // (wake, restart) reuses the last authenticated endpoint.
                guard paired == nil || paired?.peer == route.peer else { return nil }
                if let paired { pairedRoutes[route.receiverID] = paired; return paired }
                if let known = pairedRoutes[route.receiverID], known.peer == route.peer { return known }
                return (route.peer, PairedTransport.endpoint(mac: PairingApprovalCoordinator.localID, phone: route.peer))
            }
            if let paired {
                if case .wifi(let result) = target, let receiverID = txtID(of: result) { pairedRoutes[receiverID] = paired }
                return paired
            }
            if case .wifi(let result) = target, let receiverID = txtID(of: result) {
                if let route = pairedRoutes[receiverID] { return route }
                if let peer = (UserDefaults.standard.dictionary(forKey: "duo.receiverPairBindings.v1") as? [String: String])?[receiverID] {
                    return (peer, PairedTransport.endpoint(mac: PairingApprovalCoordinator.localID, phone: peer))
                }
            }
            return nil
        }()
        if paired == nil, case .wifi(let result) = target,
           case .bonjour(let txt) = result.metadata, txt["auth"] == "paired2" {
            lastConnectionGuidance = ConnectionGuidance(
                finding: "This device needs secure pairing before Wi-Fi streaming.",
                action: "On the phone, choose this Mac, compare the code on both screens and approve. Then use Connect on either device. Update SideExtend on both devices if pairing asks you to update.")
            return
        }
        if case .pairedWiFi(let route) = target {
            // No plaintext or unpaired fallback exists for this target: it needs
            // the same peer's current Keychain key (revocation/forget ends it).
            guard let paired, paired.peer == route.peer,
                  (try? SecurePairingKeyStore.load(peerID: route.peer)) != nil,
                  !TrustedPeerRegistry.isRevoked(route.peer) else {
                Log.info("paired Wi-Fi: no current pairing key for this receiver — not connecting")
                lastConnectionGuidance = ConnectionGuidance(
                    finding: "This device is no longer paired with this Mac.",
                    action: "On the phone, choose this Mac, compare the code on both screens and approve. Then use Connect.")
                return
            }
        }
        let id = target.sessionID
        if userInitiated, case .usb(let udid?) = target,
           installIDByUDID[udid] == nil,
           sessions.contains(where: { !$0.failed && !$0.onUSB && DeviceIdentity.valid($0.deviceID) == nil }) {
            lastConnectionGuidance = ConnectionGuidance(
                finding: "An older wireless receiver has no stable identity for a safe cable handoff.",
                action: "Disconnect the older wireless session first, then connect USB manually. Update the receiver to enable automatic handoff without recreating its display.")
            return
        }
        if let existing = session(for: id) {
            // A failed session holds no pipeline — replace the corpse
            // instead of letting it swallow the fresh attempt.
            guard existing.failed else { return }
            end(existing)
        }

        // Never create a second session for the same physical device — the
        // receiver holds one connection, so a twin would steal it. But an
        // explicit user click overrides: e.g. right after unplugging the
        // cable, the dying USB session sits in its 10s reconnect grace and
        // would otherwise swallow the tap on the WiFi row.
        let covering: DeviceSession?
        switch target {
        case .usb(let udid?):
            covering = usbDevices.first(where: { $0.udid == udid })
                .flatMap { activeSession(coveringUSB: $0) }
        case .wifi(let result):
            covering = activeSession(coveringWiFi: result)
        case .pairedWiFi(let route):
            covering = activeSession(coveringReceiver: route.receiverID)
        default:
            covering = nil
        }
        if let covering {
            guard userInitiated else { return }
            Log.info("user chose \(id) — taking over from \(covering.id)")
            end(covering)
        }

        // Connecting a device clears its "don't auto-connect" state.
        switch target {
        case .usb(let udid):
            usbDisabled.remove(id)
            if userInitiated, let udid { receiverClosedOnCable.remove(udid) }
        case .wifi(let result):
            wifiRemembered.insert(id)
            if userInitiated, let name = serviceName(of: result) { cableOptOut.remove(name) }
        case .pairedWiFi:
            break   // phone-initiated only; Mac auto-connect never dials it
        }

        let transport: SenderTransport
        switch target {
        case .usb(let udid):
            guard let portNum = UInt16(port) else { return }
            if UserDefaults.standard.object(forKey: "host") != nil, udid == nil {
                // Manual override: dial a plain TCP endpoint instead of usbmuxd.
                transport = .tcp(.hostPort(host: NWEndpoint.Host(host),
                                           port: NWEndpoint.Port(rawValue: portNum)!))
            } else {
                transport = wiredTransport(udid: udid, port: portNum)
            }
        case .wifi(let result):
            transport = .tcp(paired?.endpoint ?? result.endpoint)
        case .pairedWiFi:
            guard let paired else { return }
            transport = .tcp(paired.endpoint)
        }

        let name = label(for: target)
        let expectedID: String?
        switch target {
        case .usb(let udid): expectedID = userInitiated && !phoneInitiated ? nil : udid.flatMap { installIDByUDID[$0] }
        case .wifi(let result): expectedID = txtID(of: result)
        case .pairedWiFi(let route): expectedID = route.receiverID   // hello must prove it
        }
        let knownID: String?
        switch target {
        case .usb(let udid): knownID = udid.flatMap { installIDByUDID[$0] }
        case .wifi(let result): knownID = txtID(of: result)
        case .pairedWiFi(let route): knownID = route.receiverID
        }
        let usbUDID: String? = if case .usb(let udid) = target { udid } else { nil }
        let selectedQuality = DeviceSetupStore.quality(expectedID, fallback: quality)
        let sender = MacSender(transport: transport, name: name, mode: phoneInitiated ? .extend : mode,
                               quality: selectedQuality, displaySerial: Self.displaySerial(for: id),
                               identityOffset: identityOffset(for: id),
                               awaitingWake: awaitingWake, expectedPeerID: expectedID)
        if let paired {
            sender.requiredPairedPeer = (paired.peer, TrustedConnections.identity(PairingApprovalCoordinator.localID, paired.peer))
            let discovered = PairedTransport.endpoint(mac: PairingApprovalCoordinator.localID, phone: paired.peer)
            sender.pairedWiFiEndpoint = TrustedSessionRouting.initialEndpoint(phoneInitiated:phoneInitiated,
                verifiedEndpoint:paired.endpoint,discoveryEndpoint:discovered)
            sender.pairedWiFiFallbackEndpoint = phoneInitiated ? discovered : nil
        }
        let session = DeviceSession(id: id, target: target, name: name, sender: sender)
        session.phoneInitiated = phoneInitiated
        session.pairedPeerID = paired?.peer
        session.selectedQuality = selectedQuality
        let initialName = resolvedName(key: DeviceNameKey.make(installID: knownID, udid: usbUDID),
                                       live: liveNames(udid: usbUDID, wifi: wifiResult(of: target),
                                                       endpoint: name),
                                       kind: nil).name
        session.displayName = initialName
        sender.setDisplayName(initialName)
        // Thread-safe: reads only UserDefaults and these captured values.
        let liveAtConnect = liveNames(udid: usbUDID, wifi: wifiResult(of: target), endpoint: name)
        sender.displayNameResolver = { info in
            let key = DeviceNameKey.make(installID: info.id, udid: usbUDID)
            var record = DeviceNameStore.load(key) ?? DeviceNameStore.Record()
            DeviceNameStore.applyReported(info.name, source: info.nameSource,
                                          kind: info.device, to: &record)
            return DeviceNaming.resolve(record, live: liveAtConnect, kind: info.device).name
        }
        lastConnectionGuidance = nil
        if case .wifi(let result) = target {
            session.wifiServiceName = serviceName(of: result)
        }
        sender.onStatus = { [weak session] text in
            // Retry loops re-announce the same status every second (e.g. the
            // asleep wait) — only a change is worth the UI churn and the log line.
            guard let session, session.status != text else { return }
            session.status = text
            Log.info("status[\(id)]: \(text)")
        }
        sender.onHello = { [weak self, weak session] info in
            guard let self, let session else { return }
            let firstHello = session.deviceID == nil
            session.deviceID = info.id
            session.deviceKind = info.device
            if info.cableHold == true { session.usbUpgradeSuppressed = true }
            self.recordNames(fromHello: info, session: session)
            if firstHello, userInitiated {
                switch target {
                case .wifi, .pairedWiFi:   // same consent as a phone-initiated legacy-record session
                    DeviceSetupStore.update(info.id) { $0.wirelessAllowed = true; $0.reconnectAtLaunch = true }
                case .usb: break
                }
            }
            // A legacy-record session whose hello proved its install ID: keep its
            // identity for later direct paired sessions (same display serial).
            if firstHello, case .wifi(let result) = target, let proven = DeviceIdentity.valid(info.id),
               txtID(of: result) == proven, session.pairedPeerID != nil {
                Self.rememberSessionAlias(target.sessionID, for: proven)
            }
            session.helloArrived(info)
            let power = (info.power ?? []).compactMap(PowerAction.init(rawValue:))
            if power != session.powerActions {
                Log.info("session \(session.id) power actions: "
                    + (power.isEmpty ? "none" : power.map(\.rawValue).joined(separator: ",")))
                session.powerActions = power
            }
            if case .usb(let udid?) = session.target, let installID = info.id {
                self.installIDByUDID[udid] = installID
                if let peer = (UserDefaults.standard.dictionary(forKey: "duo.receiverPairBindings.v1") as? [String: String])?[installID] {
                    session.pairedPeerID = peer
                    session.sender.configurePairedPeer(peerID: peer,
                        identity: PairedTransport.identity(PairingApprovalCoordinator.localID, peer),
                        endpoint: PairedTransport.endpoint(mac: PairingApprovalCoordinator.localID, phone: peer))
                }
            }
            self.dedupeSessions()
            // The learned identity may reveal that this WiFi session's device
            // is cabled — take the upgrade opportunity right away.
            self.autoConnect()
        }
        sender.onStats = { [weak session] frames, _ in
            session?.framesSent = frames
        }
        sender.onLiveStats = { [weak session] live in
            guard let session, !session.transportPending else { return }
            session.live = live
            session.liveAt = Date()
            session.performanceHealth.receive(live, at: Date())
        }
        sender.onDisconnected = { [weak self, weak session] in
            // Device unplugged / left the network and stayed gone: end this
            // session fully (virtual display + capture + indicator). No
            // transport fallback — reconnecting is the user's call.
            guard let self, let session else { return }
            Log.info("device disconnected — session \(session.id) stopped")
            self.lastConnectionGuidance = session.guidance ?? .disconnected
            self.end(session)
        }
        sender.onTransportReady = { [weak session] onUSB in
            guard let session, session.onUSB == onUSB else { return }
            if onUSB { session.usbUnavailable = false }
            session.transportPending = false
            session.guidance = nil
        }
        sender.onUSBUnavailable = { [weak self, weak session] in
            guard let self, let session, self.sessions.contains(where: { $0 === session }), session.onUSB else { return }
            session.usbUnavailable = true
            self.failoverIfCableGone()
        }
        sender.onIdentityMismatch = { [weak session] in
            session?.guidance = .identityMismatch
        }
        sender.onTransportUnavailable = { [weak self, weak session] in
            guard let self, let session,
                  self.sessions.contains(where: { $0 === session }), session.onUSB,
                  let endpoint = self.authorizedWiFiService(for: session)?.endpoint ?? self.directPairedWiFiEndpoint(for: session),
                  let peerID = DeviceIdentity.valid(session.deviceID) else { return }
            session.usbUpgradeSuppressed = true
            session.onUSB = false
            session.beginTransportChange("USB did not respond — returning to approved Wi-Fi…")
            session.sender.switchTransport(to: .tcp(endpoint), expectedPeerID: peerID)
        }
        sender.onPeerSleeping = { [weak self, weak session] in
            // The device locked. Unlike a plain disconnect this is a
            // known-temporary state announced by the receiver, so ending
            // the session (which frees the cursor from the now-invisible
            // display) is paired with a replacement session that dials
            // patiently until the device wakes and accepts again.
            guard let self, let session else { return }
            let target = session.target
            Log.info("session \(session.id) asleep — display down, waiting for wake")
            self.end(session)
            self.connect(to: target, awaitingWake: true)
        }
        sender.onCaptureStoppedByUser = { [weak self, weak session] in
            // The user stopped the capture in the system UI — same intent as
            // the in-app Disconnect, so it also opts the device out of
            // auto-connect (or the next browse event would resurrect it).
            guard let self, let session else { return }
            Log.info("session \(session.id) capture stopped via the system UI — honoring as disconnect")
            self.disconnect(session)
        }
        sender.onDisplayIdentityBumped = { [weak session] totalOffset in
            // The sender reports the validated absolute offset — store it
            // as-is. Adding would double-count when a rotation rebuild
            // re-discovers the same poisoned identity within one session.
            guard let session else { return }
            UserDefaults.standard.set(Int(totalOffset), forKey: Self.identityOffsetKey(for: session.id))
            Log.info("display identity for \(session.id) moved to offset \(totalOffset) — "
                + "macOS saved hostile state for the old one")
        }
        sender.onTransportPath = { [weak session] wired in
            session?.wired = wired
        }
        sender.onPeerClosed = { [weak self, weak session] cableHold in
            // The receiver app quit — a deliberate goodbye, so no reconnect
            // waits around. Reopening the app is a fresh start handled by
            // the normal discovery/auto-connect paths. A user Disconnect on
            // the phone (`cableHold`) also leaves the cable alone — no
            // plug-in dial, no move onto USB — until the device is
            // replugged or connected by hand.
            guard let self, let session else { return }
            Log.info("session \(session.id) closed by the receiver — ending")
            if session.onUSB, let udid = session.usbUDID, cableHold || AOA.serial(fromUDID: udid) != nil {
                self.receiverClosedOnCable.insert(udid)
            }
            self.end(session)
        }
        sessions.append(session)
        session.startTask = Task {
            do {
                try await sender.start()
            } catch is CancellationError {
                // stopped by the user while waiting — nothing to report
            } catch {
                Log.info("sender failed to start: \(error)")
                session.status = "Failed: \(error.localizedDescription)"
                // Free the half-built pipeline: a leaked virtual display
                // would keep holding this device's serial, and a parked
                // live-looking session would swallow every future connect.
                session.failed = true
                sender.stop()
            }
        }
    }

    /// User-initiated disconnect: also opt the device out of auto-connect.
    func disconnect(_ session: DeviceSession) {
        // An unconfirmed USB probe must never resurrect a session after Stop.
        for udid in usbProbes.keys { usbDisabled.insert("usb:\(udid)") }
        usbProbes.removeAll()
        DeviceSetupStore.update(session.deviceID) { $0.reconnectAtLaunch = false }
        switch session.target {
        case .usb: usbDisabled.insert(session.id)
        case .wifi:
            wifiRemembered.remove(session.id)
            if let name = session.wifiServiceName, everOnCable.contains(name) {
                cableOptOut.insert(name)
            }
        case .pairedWiFi:
            wifiRemembered.remove(session.id)   // phone-initiated only; nothing else to opt out
        }
        // A migrated session is also reachable the other way — opt that side
        // out too, or auto-connect resurrects the device moments later.
        if session.onUSB, let udid = session.usbUDID { usbDisabled.insert("usb:\(udid)") }
        if let name = session.wifiServiceName { wifiRemembered.remove("wifi:\(name)") }
        end(session)
    }

    func disconnectAll() {
        sessions.forEach { disconnect($0) }
    }

    /// Restart a session that failed to start (its pipeline is already
    /// freed): tear the corpse out and dial the same target fresh. The
    /// socket-only Reconnect can't help there — nothing was ever built.
    func retry(_ session: DeviceSession) {
        let target = session.target
        end(session)
        connect(to: target, userInitiated: true)
    }

    private func end(_ session: DeviceSession) {
        session.startTask?.cancel(); session.startTask = nil
        session.sender.stop()
        sessions.removeAll { $0.id == session.id }
    }

    // MARK: - Device names

    private func wifiResult(of target: ConnectionTarget) -> NWBrowser.Result? {
        if case .wifi(let result) = target { return result }
        return nil
    }

    /// Names seen right now for a device, best first: the cable's Settings
    /// name, the receiver's advertised name, then the endpoint label.
    private func liveNames(udid: String?, wifi: NWBrowser.Result?, endpoint: String?) -> [String?] {
        var names: [String?] = [udid.flatMap { u in usbDevices.first { $0.udid == u }?.name }]
        if let wifi {
            let advertised = txtName(of: wifi)
            if advertised.source != DeviceNameSource.generic.rawValue { names.append(advertised.name) }
            names.append(serviceName(of: wifi))
        }
        names.append(endpoint)
        return names
    }

    private func resolvedName(key: String?, live: [String?], kind: String?) -> ResolvedDeviceName {
        DeviceNaming.resolve(DeviceNameStore.load(key), live: live, kind: kind)
    }

    private func nameKey(for session: DeviceSession) -> String? {
        let udid: String? = if case .usb(let u) = session.target { u } else { session.usbUDID }
        return DeviceNameKey.make(installID: session.deviceID ?? udid.flatMap { installIDByUDID[$0] },
                                  udid: udid)
    }

    /// A hello names the device: it is now a remembered, paired device.
    private func recordNames(fromHello info: PhoneInfo, session: DeviceSession) {
        guard let key = nameKey(for: session) else { return }
        let cable = session.onUSB ? session.usbUDID.flatMap { u in usbDevices.first { $0.udid == u }?.name } : nil
        let changed = DeviceNameStore.update(key) { record in
            record.kind = DeviceNameText.clean(info.device) ?? record.kind
            record.lastSeen = Date()
            if info.nameSource != nil {
                DeviceNameStore.applyReported(info.name, source: info.nameSource,
                                              kind: info.device, to: &record)
            } else if !session.onUSB, let service = session.wifiServiceName {
                // An older receiver: its service name is all it says.
                DeviceNameStore.applyReported(service, source: nil, kind: info.device, to: &record)
            }
            DeviceNameStore.applyCableName(cable, kind: info.device, to: &record)
        }
        if changed { namesChanged() }
    }

    /// usbmuxd resolved (or re-resolved) a cabled device's Settings name.
    private func recordCableNames() {
        defer { refreshSessionNames() }   // live names count even unrecorded
        var changed = false
        for device in usbDevices {
            guard let name = device.name else { continue }
            let key = DeviceNameKey.make(installID: installIDByUDID[device.udid], udid: device.udid)
            changed = DeviceNameStore.update(key, createIfMissing: false) { record in
                DeviceNameStore.applyCableName(name, kind: record.kind, to: &record)
            } || changed
        }
        if changed { nameRevision &+= 1 }
    }

    /// A remembered device's advertised name changed (renamed in the receiver
    /// app, or its Settings name became available). Only for devices that
    /// already have a record; never creates one from a broadcast.
    private func recordAdvertisedNames() {
        defer { refreshSessionNames() }
        var changed = false
        for result in discovered {
            let advertised = txtName(of: result)
            guard advertised.source != nil,
                  let id = DeviceIdentity.valid(txtID(of: result)) else { continue }
            changed = DeviceNameStore.update(id, createIfMissing: false) { record in
                DeviceNameStore.applyReported(advertised.name, source: advertised.source,
                                              kind: record.kind, to: &record)
            } || changed
        }
        if changed { nameRevision &+= 1 }
    }

    private func namesChanged() {
        nameRevision &+= 1
        refreshSessionNames()
    }

    /// Push resolved names into live sessions: their rows, status text and
    /// the sender's own messages. Label only: nothing restarts.
    func refreshSessionNames() {
        let entries = deviceEntries
        for session in sessions {
            guard let entry = entries.first(where: { self.session(for: $0) === session }) else { continue }
            let label = entry.detail.map { "\(entry.name) (\($0))" } ?? entry.name
            guard label != session.displayName else { continue }
            let old = session.displayName
            session.displayName = label
            session.sender.setDisplayName(label)
            if !old.isEmpty { session.status = session.status.replacingOccurrences(of: old, with: label) }
        }
    }

    /// Rename a device on this Mac. Returns false for blank input or a device
    /// without a stable identity. Never touches the stream or its settings.
    @discardableResult
    func rename(_ entry: DeviceEntry, to name: String) -> Bool {
        guard DeviceNameStore.setCustomName(name, for: entry.nameKey) else { return false }
        Log.info("renamed \(entry.nameKey ?? "?") on this Mac")
        namesChanged()
        return true
    }

    func resetName(_ entry: DeviceEntry) {
        DeviceNameStore.resetCustomName(for: entry.nameKey)
        namesChanged()
    }

    /// Drop a remembered device from the list (its name only; connection
    /// settings stay). It reappears the next time it connects.
    func forget(_ entry: DeviceEntry) {
        guard entry.remembered, let key = entry.nameKey else { return }
        DeviceNameStore.remove(key)
        namesChanged()
    }

    /// Mode/quality apply per-pipeline at construction — rebuild every session.
    func restartAll() {
        guard running else { return }
        let restarting = sessions
        let targets = restarting.map { ($0.target, $0.phoneInitiated) }
        restarting.forEach { end($0) } // also cancels pending start tasks
        targets.forEach { connect(to: $0.0, phoneInitiated: $0.1) }
        autoConnect()   // a rebuilt WiFi session may deserve its cable back
    }

    // MARK: - Device list (one row per physical device)

    struct DeviceEntry: Identifiable {
        let id: String
        let usbTarget: ConnectionTarget?
        let wifiTarget: ConnectionTarget?
        /// The stable identity the name is stored under; nil = no identity
        /// yet (Rename unavailable until the device connects once).
        var nameKey: String? = nil
        var resolved = ResolvedDeviceName(name: "Device", isCustom: false, automatic: "Device")
        /// Tells apart devices with the same name ("ID 3F2A", or the kind).
        var detail: String? = nil
        var kind: String? = nil
        /// A device connected before that is not here now.
        var remembered = false
        var lastSeen: Date? = nil
        /// Names seen right now, used when nothing is stored yet.
        fileprivate var live: [String?] = []

        var name: String { resolved.name }

        var transportLabel: String {
            switch (usbTarget != nil, wifiTarget != nil) {
            case (true, true): return "USB · WiFi"
            case (true, false): return "USB"
            case (false, true): return "WiFi"
            default: return remembered ? "Not connected" : ""
            }
        }
        /// Lowest latency first.
        var preferredTarget: ConnectionTarget? { usbTarget ?? wifiTarget }
    }

    /// Nearby and connected devices, one row per physical device.
    var deviceEntries: [DeviceEntry] { allEntries.filter { !$0.remembered } }
    /// Devices connected before that are not nearby now.
    var rememberedEntries: [DeviceEntry] { allEntries.filter(\.remembered) }

    private var allEntries: [DeviceEntry] {
        _ = nameRevision
        var entries: [DeviceEntry] = []
        var mergedServices = Set<String>()
        var coveredSessionIDs = Set<String>()

        for device in usbDevices {
            // A discovered WiFi service for the same hardware folds into
            // this row instead of appearing as a second device.
            let twin = discovered.first { sameDevice($0, device) }
            if let twin, let name = serviceName(of: twin) { mergedServices.insert(name) }
            let usbTarget = ConnectionTarget.usb(udid: device.udid)
            coveredSessionIDs.insert(usbTarget.sessionID)
            if let twin { coveredSessionIDs.insert(ConnectionTarget.wifi(twin).sessionID) }
            // A WiFi-identity session migrated onto this cable serves the
            // device even when its service is no longer advertised.
            let covering = activeSession(coveringUSB: device)
            if let covering { coveredSessionIDs.insert(covering.id) }
            let installID = installIDByUDID[device.udid] ?? covering?.deviceID ?? twin.flatMap(txtID)
            var entry = DeviceEntry(id: "device:\(device.udid)", usbTarget: usbTarget,
                                    wifiTarget: twin.map { .wifi($0) })
            entry.nameKey = DeviceNameKey.make(installID: installID, udid: device.udid)
            entry.kind = covering?.deviceKind ?? session(for: usbTarget.sessionID)?.deviceKind
            entry.live = liveNames(udid: device.udid, wifi: twin, endpoint: nil)
                + [label(for: usbTarget)]
            entries.append(entry)
        }
        if UserDefaults.standard.object(forKey: "host") != nil {
            let target = ConnectionTarget.usb(udid: nil)
            coveredSessionIDs.insert(target.sessionID)
            var entry = DeviceEntry(id: target.sessionID, usbTarget: target, wifiTarget: nil)
            entry.nameKey = session(for: target.sessionID)?.deviceID.flatMap(DeviceIdentity.valid)
            entry.live = [label(for: target)]
            entries.append(entry)
        }
        for result in discovered {
            guard let name = serviceName(of: result), !mergedServices.contains(name)
            else { continue }
            let target = ConnectionTarget.wifi(result)
            coveredSessionIDs.insert(target.sessionID)
            // A USB-identity session that failed over to WiFi serves this
            // service — claim it, or it would dangle as a second row and
            // this one would offer a Connect that steals the receiver.
            let covering = activeSession(coveringWiFi: result)
            if let covering { coveredSessionIDs.insert(covering.id) }
            var entry = DeviceEntry(id: "service:\(name)", usbTarget: nil, wifiTarget: target)
            entry.nameKey = DeviceNameKey.make(installID: txtID(of: result) ?? covering?.deviceID,
                                               udid: nil)
            entry.kind = covering?.deviceKind
            entry.live = liveNames(udid: nil, wifi: result, endpoint: nil)
            entries.append(entry)
        }
        // Sessions whose device vanished from discovery (e.g. Bonjour record
        // gone while the stream is still alive) keep a row to disconnect.
        for session in sessions where !coveredSessionIDs.contains(session.id) {
            var entry = DeviceEntry(id: session.id, usbTarget: nil, wifiTarget: nil)
            entry.nameKey = nameKey(for: session)
            entry.kind = session.deviceKind
            entry.live = [session.name]
            entries.append(entry)
        }
        // A device seen under two keys at once (its cable serial before the
        // install id was learned) must still be one row: keys are unique.
        var presentKeys = Set<String>()
        for index in entries.indices {
            guard let key = entries[index].nameKey else { continue }
            if !presentKeys.insert(key).inserted { entries[index].nameKey = nil }
        }
        let sessionKeys = Set(sessions.compactMap { nameKey(for: $0) })
        let remembered = storedNameIDs.compactMap { key -> (String, DeviceNameStore.Record)? in
            guard !presentKeys.contains(key), !sessionKeys.contains(key),
                  let record = DeviceNameStore.load(key) else { return nil }
            return (key, record)
        }.sorted { ($0.1.lastSeen ?? .distantPast) > ($1.1.lastSeen ?? .distantPast) }
        for (key, record) in remembered {
            var entry = DeviceEntry(id: "remembered:\(key)", usbTarget: nil, wifiTarget: nil)
            entry.nameKey = key
            entry.kind = record.kind
            entry.remembered = true
            entry.lastSeen = record.lastSeen
            entries.append(entry)
        }
        for index in entries.indices {
            let record = DeviceNameStore.load(entries[index].nameKey)
            entries[index].resolved = DeviceNaming.resolve(record, live: entries[index].live,
                                                           kind: entries[index].kind)
            entries[index].kind = record?.kind ?? entries[index].kind
        }
        let details = DeviceNaming.distinguishingDetails(entries.map {
            DeviceNaming.Item(key: $0.nameKey, name: $0.name, kind: $0.kind)
        })
        for index in entries.indices { entries[index].detail = details[index] }
        return entries
    }

    func session(for entry: DeviceEntry) -> DeviceSession? {
        if let target = entry.usbTarget {
            if let s = session(for: target.sessionID) { return s }
            if case .usb(let udid?) = target,
               let device = usbDevices.first(where: { $0.udid == udid }),
               let s = activeSession(coveringUSB: device) { return s }
        }
        if let target = entry.wifiTarget {
            if let s = session(for: target.sessionID) { return s }
            // Transport-migrated sessions keep their original identity — a
            // USB-identity session failed over to WiFi still owns this row.
            if case .wifi(let result) = target,
               let s = activeSession(coveringWiFi: result) { return s }
        }
        return session(for: entry.id)   // dangling-session rows
    }
}

/// Polls the permission states the app depends on so the UI can surface
/// exactly what's missing instead of failing silently.
@MainActor
final class PermissionMonitor: ObservableObject {
    @Published var screenRecording = false
    @Published var inputControl = false
    @Published var keyboardFocusAccess = false
    private var observations = Set<AnyCancellable>()
    private var lastDiagnostic: String?

    init() {
        refresh()
        Timer.publish(every: 3, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observations)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observations)
    }

    func refresh() {
        screenRecording = CGPreflightScreenCaptureAccess()
        inputControl = InputInjector.hasInputControlPermission
        keyboardFocusAccess = AXIsProcessTrusted()
        let diagnostic = "screenCapture=\(screenRecording) eventPosting=\(inputControl) axClient=\(AXIsProcessTrusted())"
        if diagnostic != lastDiagnostic {
            Log.info("Permission check: \(diagnostic) bundle=\(Bundle.main.bundleIdentifier ?? "unknown") path=\(Bundle.main.bundlePath)")
            lastDiagnostic = diagnostic
        }
    }

    /// Request only on the user's Grant action, never while polling.
    func requestScreenRecording() {
        CGRequestScreenCaptureAccess()
        refresh()
    }

    func requestInputControl() {
        _ = InputInjector.requestInputControlPermission()
        refresh()
    }

    /// This optional focus permission is requested only by the explicit Grant button.
    func requestKeyboardFocus() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refresh()
    }

    static func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct ContentView: View {
    @ObservedObject var controller: SenderController
    @AppStorage(PhoneClipboardItem.macEnabledKey) private var clipboardSharing = false
    @AppStorage(FileTransferWire.macEnabledKey) private var receiveFiles = false
    @ObservedObject private var pairingDiscovery = PairingDiscovery.shared
    @ObservedObject private var trustedConnections = TrustedConnections.shared
    @StateObject private var permissions = PermissionMonitor()
    @StateObject private var localNetwork = LocalNetworkPermissionMonitor()
    // Retained for the future signed SideExtend update integration.
    let updater: SPUStandardUpdaterController?

    static let size = CGSize(width: 820, height: 640)
    static func fittingSize(in available: CGSize) -> CGSize {
        CGSize(width: min(size.width, available.width), height: min(size.height, available.height))
    }
    @State private var page: DuoMacPage
    @State private var showPairingQR = false

    @StateObject private var setupGuide: PermissionSetupGuide

    init(controller: SenderController, updater: SPUStandardUpdaterController?, initialPage: DuoMacPage = .devices,
         guidedSetup: Bool = false) {
        self.controller = controller
        self.updater = updater
        _page = State(initialValue: initialPage)
        _setupGuide = StateObject(wrappedValue: PermissionSetupGuide(
            active: guidedSetup, setRemoteControl: { RemoteAccessHost.shared.setEnabled($0) }))
    }

    private var missingPermissions: Int {
        (permissions.screenRecording ? 0 : 1) + (permissions.inputControl ? 0 : 1)
    }

    var body: some View {
        content.macSurface()
            .sheet(isPresented: $showPairingQR) { NearbyPairingQRSheet() }
            .onReceive(MainWindow.pageRequests) { page = $0 }
    }

    private var content: some View {
        HStack(spacing: 0) {
            sidebar
                .background(MacTheme.background.opacity(0.78))
            Divider()
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(page.rawValue).font(.system(size: 27, weight: .bold))
                        Text(page.subtitle).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if page == .devices {
                        Button(action: arrangeDisplays) {
                            Label("Arrange Displays…", systemImage: "rectangle.3.group")
                        }
                        .help("Open System Settings to position your extended displays.")
                    }
                }
                .padding(.horizontal, 28).padding(.top, 26).padding(.bottom, 20)
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        PrivacyScreenBanner()
                        switch page {
                        case .devices: devicesPage
                        case .picture: picturePage
                        case .remote:
                            RemoteControlPage(needsPermissions: missingPermissions > 0, openPermissions: { page = .permissions })
                        case .app: appPage
                        case .permissions: permissionsPage
                        }
                    }
                    .padding(.horizontal, 28).padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                HStack(spacing: 12) {
                    DuoMacStatusPill(title: controller.running ? "Connected" : "Ready to connect",
                                     color: controller.running ? MacTheme.green : MacTheme.idleIcon)
                    Spacer()
                    if let updater { CheckForUpdatesView(updater: updater) }
                    else { Link("Updates", destination: URL(string: "https://myduodisplay.com/download")!) }
                    Button("Quit") { NSApp.terminate(nil) }
                }
                .controlSize(.small)
                .padding(.horizontal, 24).padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toggleStyle(.switch)
    }

    private var sidebar: some View {
        GeometryReader { geometry in
            ScrollView {
                sidebarContents.frame(minHeight: geometry.size.height, alignment: .top)
            }
        }
        .frame(width: 194)
    }

    private var sidebarContents: some View {
        VStack(alignment: .leading, spacing: 28) {
            MacWordmark()
                .padding(.horizontal, 8).padding(.top, 10)
            VStack(alignment: .leading, spacing: 8) {
                Text("Workspace").macSectionTitle()
                    .padding(.horizontal, 10)
                ForEach(DuoMacPage.allCases) { item in
                    Button { page = item } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.symbol).frame(width: 18)
                                .foregroundColor(page == item ? MacTheme.accent : nil)
                            Text(item.rawValue)
                            Spacer(minLength: 0)
                            if item == .permissions && missingPermissions > 0 {
                                Text("\(missingPermissions)").font(.caption2.weight(.bold))
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.orange.opacity(0.16)))
                            }
                        }
                    }
                    .buttonStyle(MacSidebarItemStyle(selected: page == item))
                    .accessibilityAddTraits(page == item ? .isSelected : [])
                }
            }
            Spacer()
            Button { page = .permissions } label: {
                MacRow(chevron: true) {
                    MacIconWell(symbol: missingPermissions == 0 ? "checkmark.shield" : "lock.shield",
                                tint: missingPermissions == 0 ? MacTheme.green : .orange)
                } content: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(missingPermissions == 0 ? "Permissions ready" : "Finish setup")
                            .font(.caption.weight(.semibold))
                        Text(missingPermissions == 0 ? "Ready for your devices" : "\(missingPermissions) permission\(missingPermissions == 1 ? "" : "s") needed")
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10).macCard()
            }
            .buttonStyle(.plain)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func arrangeDisplays() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func connectionGuidance(_ guidance: ConnectionGuidance) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(guidance.finding, systemImage: "info.circle").font(.subheadline.weight(.medium))
            Text(guidance.action).font(.caption).foregroundStyle(.secondary)
            if guidance == .localNetworkDenied {
                Button("Open Local Network settings") { PermissionMonitor.openPrivacyPane("Privacy_LocalNetwork") }
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .macCard()
    }

    private var devicesPage: some View {
        VStack(alignment: .leading, spacing: 20) {
            DuoWorkspaceOverview(connected: controller.running,
                                 extended: controller.mode == .extend)
            NearbyPairingVisibilityCard(discovery: pairingDiscovery) { showPairingQR = true }
            HStack {
                Text(controller.running ? "Your displays" : "Nearby devices").font(.headline)
                Text("\(controller.deviceEntries.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Label("USB & Wi-Fi", systemImage: "antenna.radiowaves.left.and.right")
                    .macChip()
            }
            if let guidance = controller.discoveryGuidance ?? controller.lastConnectionGuidance {
                connectionGuidance(guidance)
            }
            if controller.deviceEntries.isEmpty {

                VStack(spacing: 12) {
                    Image(systemName: "iphone.radiowaves.left.and.right")
                        .font(.system(size: 28, weight: .light)).foregroundStyle(MacTheme.accent)
                    Text("Bring your next screen online").font(.headline)
                    Text("Open SideExtend on your iPhone, iPad or Mac.\nConnect a USB cable or join the same Wi-Fi network.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Set up Away from Home") { page = .remote }
                }
                .padding(28).frame(maxWidth: .infinity)
                .macCard()
            }
            ForEach(controller.deviceEntries) { entry in
                deviceCard(entry)
            }
            if !controller.rememberedEntries.isEmpty {
                HStack {
                    Text("Not connected").font(.headline)
                    Text("\(controller.rememberedEntries.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.top, 4)
                ForEach(controller.rememberedEntries) { entry in
                    deviceCard(entry)
                }
            }
            if controller.running {
                HStack {
                    Text("Stream controls apply to every connected display.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Disconnect All") { controller.disconnectAll() }
                }
            }
            DisclosureGroup("Diagnostics") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(controller.discoveryDiagnostic).font(.caption.monospaced())
                    Text(pairingDiscovery.status).font(.caption)
                    Text(pairingDiscovery.diagnostics).font(.caption.monospaced())
                    Text(trustedConnections.serverStatus).font(.caption)
                    HStack {
                        Button("Retry discovery") { controller.retryDiscovery() }
                        Button("Show logs") { Log.revealInFinder() }
                    }
                }.padding(.top, 10).textSelection(.enabled)
            }.font(.caption).foregroundStyle(.secondary)
        }
    }

    private func deviceCard(_ entry: SenderController.DeviceEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let session = controller.session(for: entry) {
                SessionRow(entry: entry, session: session, controller: controller)
            } else {
                MacRow {
                    MacIconWell(symbol: DeviceGlyph.symbol(kind: entry.kind),
                                tint: entry.remembered ? MacTheme.idleIcon : MacTheme.accent)
                } content: {
                    VStack(alignment: .leading, spacing: 5) {
                        DeviceTitle(entry: entry).font(.headline)
                        if entry.remembered {
                            Text(entry.lastSeen.map { "Not connected · last seen \($0.formatted(.relative(presentation: .named)))" }
                                 ?? "Not connected")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Label(entry.transportLabel, systemImage: entry.usbTarget == nil ? "wifi" : "cable.connector")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } trailing: {
                    RenameButton(entry: entry, controller: controller)
                    if entry.remembered {
                        Menu {
                            Button("Remove from List") { controller.forget(entry) }
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("Removes \(entry.name) and its name from this list. Its connection settings are kept; it reappears when it connects again.")
                    }
                    if let target = entry.preferredTarget {
                        Button("Connect") { controller.connect(to: target, userInitiated: true) }
                            .buttonStyle(.macPrimary).controlSize(.large)
                    }
                }
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .macCard()
    }

    private var picturePage: some View {
        DuoMacCard("Picture & performance", symbol: "display") {
                Text("Display mode").font(.headline)
                Picker("Mode", selection: $controller.mode) {
                    Text("Extend").tag(CaptureMode.extend)
                    Text("Mirror").tag(CaptureMode.mirror)
                }
                .pickerStyle(.segmented)
                .onChange(of: controller.mode) { controller.restartAll() }
                Text(controller.mode == .extend ? "Add an independent desktop beside your Mac." : "Show the same desktop on both screens.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Divider().padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 4) {
                    Picker("Quality", selection: $controller.quality) {
                        ForEach(StreamQuality.allCases, id: \.self) { q in
                            Text(q.label).tag(q)
                        }
                    }
                    .onChange(of: controller.quality) { controller.restartAll() }
                    Text(controller.quality.explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Picker("Codec", selection: $controller.codecPreference) {
                        ForEach(CodecPreference.allCases, id: \.self) { c in
                            Text(c.label).tag(c)
                        }
                    }
                    .onChange(of: controller.codecPreference) { controller.restartAll() }
                    Text("Auto chooses HEVC when both devices support it. Choose H.264 or HEVC to compare compatibility and performance. Live latency and FPS appear beside each connected device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }


        }
    }

    private var appPage: some View {
        VStack(alignment: .leading, spacing: 20) {
        DuoMacCard("Trusted phones", symbol: "lock.shield") {
            Toggle("Share clipboard with paired phones", isOn: $clipboardSharing)
            Text("When sharing is also on in the phone’s Advanced settings, SideExtend can share newly copied text and small images with that device.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Receive files from paired phones", isOn: $receiveFiles)
            Text("Files you send with Send to Mac on a connected phone are saved to Downloads, up to 100 MB each. Existing files are never replaced.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Allow paired phones to connect over Wi-Fi", isOn: $trustedConnections.allowTrustedPhones)
            Text("After one matching-code approval, trusted phones can connect while this Mac is awake, unlocked, running SideExtend and has capture/control permissions. No Pair a phone click is needed again. Turning this off closes phone-initiated Wi-Fi sessions; USB and Mac-initiated connections remain available.")
                .font(.caption).foregroundStyle(.secondary)
            Text(trustedConnections.serverStatus).font(.callout)
            ForEach(trustedConnections.rememberedPeers) { peer in
                HStack {
                    Text(peer.name)
                    Spacer()
                    Button("Revoke access", role: .destructive) { trustedConnections.revoke(peer.id) }
                }
            }
            Button("Refresh trusted connections") { trustedConnections.recoverAfterEnvironmentChange() }
        }
        DuoMacCard("Make it yours", symbol: "slider.horizontal.3") {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Auto-connect when a cable is plugged in", isOn: $controller.autoConnectOnCable)
                    Text("Open SideExtend on the iPhone (it must be in the foreground; the Mac cannot launch it). Streaming starts as soon as the app is up. Unplugging and replugging also clears an earlier Disconnect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Show latency next to the menu bar icon", isOn: $controller.showLatencyInMenuBar)
                    Text("Adds a small \"18 ms\" beside the icon while a device streams. Hovering the icon always shows latency and FPS for each device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Picker("Show app in", selection: $controller.presentation) {
                        ForEach(AppPresentation.allCases, id: \.self) { p in
                            Text(p.label).tag(p)
                        }
                    }
                    if controller.presentation == .background {
                        Text("No menu bar or Dock icon — streaming keeps running. Open the SideExtend app again (Spotlight/Finder) to show this window.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }


        }
        DuoMacCard("About SideExtend", symbol: "info.circle") {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Installed version")
                    Text("Use this version and build number when testing or reporting an issue.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(MacAppVersion.current)
                    .font(.callout.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
            if let updater {
                CheckForUpdatesView(updater: updater)
            }
        }
        }
    }

    private var permissionsPage: some View {
        VStack(alignment: .leading, spacing: 20) {
        if setupGuide.remoteControlChoicePending {
            RemoteControlChoiceCard { setupGuide.chooseRemoteControl($0) }
        } else if setupGuide.active { setupIntro }
        DuoMacCard("Allow the connection", symbol: "lock.shield") {
                    permissionRow(
                        "Screen Recording",
                        granted: permissions.screenRecording,
                        help: "Required to capture the display.",
                        anchor: "Privacy_ScreenCapture",
                        request: { permissions.requestScreenRecording() }
                    )
                    permissionRow(
                        InputInjector.permissionSettingsName,
                        granted: permissions.inputControl,
                        help: "Allows taps, drags and scrolling from your device. Enable SideExtend in Privacy & Security → \(InputInjector.permissionSettingsName).",
                        anchor: "Privacy_Accessibility",
                        request: { permissions.requestInputControl() }
                    )
                    permissionRow(
                        "Automatic phone keyboard",
                        granted: permissions.keyboardFocusAccess,
                        help: "Optional Accessibility access identifies editable controls without reading their contents. Your Mac keyboard and display stream work without it.",
                        anchor: "Privacy_Accessibility",
                        request: { permissions.requestKeyboardFocus() }
                    )
                    LocalNetworkPermissionRow(status: localNetwork.status) {
                        PermissionMonitor.openPrivacyPane("Privacy_LocalNetwork")
                    }
            Button("Recheck permissions") {
                permissions.refresh()
                recheckLocalNetwork()
            }
                .controlSize(.small)
        }
        }
        .onAppear {
            // The Local Network check can raise the system alert, so a new setup
            // waits for the Remote Control answer; the guide's first step runs it.
            if !setupGuide.remoteControlChoicePending { recheckLocalNetwork() }
            guard setupGuide.active else { return }
            setupGuide.snapshot = { [permissions] in
                permissions.refresh()
                return PermissionSnapshot(screenRecording: permissions.screenRecording,
                                          deviceControl: permissions.inputControl,
                                          phoneKeyboard: permissions.keyboardFocusAccess)
            }
            setupGuide.request = { [permissions] step in
                switch step {
                case .localNetwork: recheckLocalNetwork()
                case .deviceControl: permissions.requestInputControl()
                case .phoneKeyboard: permissions.requestKeyboardFocus()
                case .screenRecording: permissions.requestScreenRecording()
                }
            }
            setupGuide.start()
        }
        .onDisappear { localNetwork.stop() }
    }

    /// First-launch guidance above the permission list while SideExtend asks for each one.
    private var setupIntro: some View {
        DuoMacCard("Set up SideExtend", symbol: "sparkles") {
            Text(permissions.screenRecording && permissions.inputControl
                 ? "SideExtend has what it needs. You can change these any time in System Settings → Privacy & Security."
                 : "SideExtend asks for each permission in turn. Answer each prompt or turn SideExtend on in System Settings, then come back here for the next one. After Screen Recording, macOS may ask you to quit and reopen SideExtend.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let step = setupGuide.current {
                Label("Now asking: \(Self.setupTitle(step))", systemImage: "arrow.right.circle")
                    .font(.callout)
            }
            let current = PermissionSnapshot(screenRecording: permissions.screenRecording,
                                             deviceControl: permissions.inputControl,
                                             phoneKeyboard: permissions.keyboardFocusAccess)
            if setupGuide.mayNeedReopen(current) {
                Text("Turned it on in System Settings but it still shows off? Reopen SideExtend to apply it. Setup picks up where you left off.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if setupGuide.mayNeedReopen(current) {
                    Button("Reopen SideExtend") { PermissionSetupGuide.reopen() }.buttonStyle(.macPrimary)
                }
                if permissions.screenRecording && permissions.inputControl {
                    Button("Continue") { setupGuide.stop(); page = .devices }.buttonStyle(.macPrimary)
                    Button("Set up Away from Home") { setupGuide.stop(); page = .remote }
                } else {
                    Button("Finish later") { setupGuide.stop(); page = .devices }
                }
            }
        }
    }

    private static func setupTitle(_ step: PermissionSetupStep) -> String {
        switch step {
        case .localNetwork: return "Local Network"
        case .deviceControl: return InputInjector.permissionSettingsName
        case .phoneKeyboard: return "Automatic phone keyboard"
        case .screenRecording: return "Screen Recording"
        }
    }

    private func recheckLocalNetwork() {
        localNetwork.recheck(connectionEvidence: { [weak controller = controller] in
            controller?.sessions.contains { session in
                !session.failed && !session.transportPending && !session.onUSB
                    && session.liveIsFresh()
            } == true
        })
    }

    @ViewBuilder
    private func permissionRow(_ title: String, granted: Bool, uncertain: Bool = false,
                               help: String, anchor: String,
                               request: (() -> Void)? = nil) -> some View {
        MacRow {
            MacIconWell(symbol: uncertain ? "questionmark.circle.fill"
                            : granted ? "checkmark.circle.fill" : "xmark.circle.fill",
                        tint: uncertain ? .orange : granted ? MacTheme.green : .red)
        } content: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if uncertain || !granted {
                    Text(help)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } trailing: {
            if uncertain || !granted {
                if let request {
                    Button("Grant…") { request() }
                        .controlSize(.small)
                        .help("Ask macOS for this permission. If the system dialog was already dismissed once, this registers the app under \(title) in System Settings — flip the toggle there.")
                }
                Button("Open Settings") {
                    PermissionMonitor.openPrivacyPane(anchor)
                }
                .controlSize(.small)
            }
        }
    }
}

/// One connected device: live status, throughput, reconnect + disconnect.
@MainActor
struct SessionRow: View {
    let entry: SenderController.DeviceEntry
    @ObservedObject var session: DeviceSession
    let controller: SenderController
    @State private var confirmingShutdown = false
    @State private var choosingDisplaySize = false

    private var statusColor: Color {
        if session.status.hasPrefix("Extending") || session.status.hasPrefix("Mirroring")
            || session.status.hasPrefix("Connected") {
            return MacTheme.green
        }
        if session.status.hasPrefix("Failed") || session.status.contains("stopped") {
            return .red
        }
        return .orange
    }

    private static func latencyColor(_ ms: Double?) -> Color {
        guard let ms else { return .secondary }
        return ms <= 30 ? MacTheme.green : ms <= 60 ? .yellow : .orange
    }

    private static func fpsColor(_ fps: Int?) -> Color {
        guard let fps else { return .secondary }
        return fps >= 50 ? MacTheme.green : fps >= 28 ? .yellow : .orange
    }

    var body: some View {
        MacRow(alignment: .top) {
            MacIconWell(symbol: DeviceGlyph.symbol(kind: entry.kind), tint: statusColor)
                .accessibilityHidden(true)
        } content: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 9, height: 9)
                    DeviceTitle(entry: entry)
                }
                Text(session.failed ? "Connection failed" : session.transportLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if !session.onUSB && session.pairedPeerID == nil {
                    Label("Not encrypted · legacy receiver", systemImage: "lock.open")
                        .font(.caption).foregroundStyle(.orange)
                        .help("Manual legacy network video is unencrypted. Use only on a trusted network; remote input is disabled. Phone/tablet Wi-Fi requires pairing.")
                }
                // Live numbers measured on the phone, refreshed ~1 Hz while
                // the menu is open. "—" until the phone reports (or if it is
                // an older app that never does).
                DisclosureGroup("Connection details") {
                    Text(session.status).font(.caption).foregroundStyle(.secondary)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let fresh = session.liveIsFresh(at: context.date)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 6) {
                            Text(LiveStats.latencyText(session.live, fresh: fresh))
                                .foregroundStyle(fresh ? Self.latencyColor(session.live?.latencyMs) : .secondary)
                            Text("·").foregroundStyle(.secondary)
                            Text(LiveStats.fpsText(session.live, fresh: fresh))
                                .foregroundStyle(fresh ? Self.fpsColor(session.live?.fps) : .secondary)
                        }
                        .font(.system(.callout, design: .monospaced).weight(.semibold))
                        if let guidance = session.guidance ?? (fresh && session.performanceHealth.elevated ? .slow : (!fresh ? .noMeasurements : nil)) {
                            Text(guidance.finding).font(.caption).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            Text(guidance.action).font(.caption2).foregroundStyle(.secondary).lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(LiveStats.measurementLabel(session.live, fresh: fresh))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .help("Measured on the phone: latency is the time from the Mac capturing a frame to the phone showing it (needs the phone's clock sync with this Mac, so it can read a few ms off); fps is frames the phone actually received per second.")
                }
                }
            }
        } trailing: {
            RenameButton(entry: entry, controller: controller)
            // A live session recovers on its own (liveness watchdog, redial,
            // transport failover), so only a failed start gets a button.
            if session.failed {
                Button("Retry") { controller.retry(session) }
                    .controlSize(.small)
                    .help("Start this connection over")
            }
            if session.powerActions.contains(.shutdown) {
                Button {
                    confirmingShutdown = true
                } label: {
                    Image(systemName: "power")
                }
                .controlSize(.small)
                .help("Shut down \(session.displayName)")
                .confirmationDialog("Shut down \(session.displayName) now?", isPresented: $confirmingShutdown) {
                    Button("Shut Down", role: .destructive) { session.sender.requestPower(.shutdown) }
                } message: {
                    Text("Apps on it with unsaved changes can still stop the shutdown.")
                }
            }
            if !session.displaySizeOutcomes.isEmpty {
                Button {
                    choosingDisplaySize = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .controlSize(.small)
                .help("Display size of \(session.displayName)")
                .popover(isPresented: $choosingDisplaySize, arrowEdge: .bottom) {
                    DisplaySizePicker(session: session)
                }
            }
            Button("Disconnect") { controller.disconnect(session) }
                .controlSize(.small)
        }
    }
}

enum DeviceGlyph {
    static func symbol(kind: String?) -> String {
        switch kind?.lowercased() {
        case "ipad"?: return "ipad"
        case "mac"?: return "laptopcomputer"
        case "iphone"?: return "iphone"
        default: return "display.2"
        }
    }
}

/// A device's name, one line, with the distinguishing detail when another
/// device shares the name. The full name is in the tooltip when truncated.
struct DeviceTitle: View {
    let entry: SenderController.DeviceEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(entry.name).lineLimit(1).truncationMode(.middle)
                .layoutPriority(1)
            if let detail = entry.detail {
                Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .lineLimit(1).fixedSize()
            }
        }
        .help(entry.resolved.isCustom && entry.resolved.automatic != entry.name
              ? "\(entry.name) — automatic name: \(entry.resolved.automatic)" : entry.name)
    }
}

/// The Rename control on every device row. Renaming is a label on this Mac:
/// it never restarts a stream, changes pairing or touches device settings.
struct RenameButton: View {
    let entry: SenderController.DeviceEntry
    let controller: SenderController
    @State private var editing = false

    var body: some View {
        Button {
            editing = true
        } label: {
            Image(systemName: "pencil")
        }
        .controlSize(.small)
        .disabled(entry.nameKey == nil)
        .help(entry.nameKey == nil
              ? "Connect this device once to rename it. It hasn’t shared a stable identity yet."
              : "Rename \(entry.name)")
        .accessibilityLabel("Rename \(entry.name)")
        .popover(isPresented: $editing, arrowEdge: .bottom) {
            DeviceNameEditor(entry: entry, controller: controller) { editing = false }
        }
    }
}

struct DeviceNameEditor: View {
    let entry: SenderController.DeviceEntry
    let controller: SenderController
    let dismiss: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    private var cleaned: String? { DeviceNameText.clean(text) }
    private var canSave: Bool { cleaned != nil && cleaned != entry.name }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename Device").font(.headline)
            TextField("Name", text: $text, prompt: Text(entry.resolved.automatic))
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
                .focused($focused)
                .onSubmit { save() }
                .onChange(of: text) {
                    if text.count > DeviceNameText.maxCharacters {
                        text = String(text.prefix(DeviceNameText.maxCharacters))
                    }
                }
            Group {
                if cleaned == nil {
                    Text("Enter a name, or reset to the automatic name.")
                } else {
                    Text("Automatic name: \(entry.resolved.automatic)")
                }
            }
            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            .frame(width: 260, alignment: .leading)
            HStack {
                if entry.resolved.isCustom {
                    Button("Reset to Automatic") {
                        controller.resetName(entry)
                        dismiss()
                    }
                    .help("Use \(entry.resolved.automatic)")
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .buttonStyle(.macPrimary)
            }
            .controlSize(.small)
        }
        .padding(14)
        .macSurface()
        .onAppear {
            text = entry.name
            focused = true
        }
    }

    private func save() {
        guard canSave, let cleaned else { return }
        if controller.rename(entry, to: cleaned) { dismiss() }
    }
}

/// The per-device desktop size, macOS Displays style: each choice with the
/// exact desktop it gives underneath, and the stream when it is not 1:1.
@MainActor
struct DisplaySizePicker: View {
    @ObservedObject var session: DeviceSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Device setup").font(.headline)
            if DeviceIdentity.valid(session.deviceID) != nil {
                Picker("Quality for this device", selection: Binding(
                    get: { session.selectedQuality }, set: { session.setQuality($0) })) {
                    ForEach(StreamQuality.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("Allow Wi-Fi handoff", isOn: Binding(
                    get: { session.wirelessHandoffAllowed }, set: { session.allowWirelessHandoff($0) }))
                Text(session.pairedPeerID != nil
                     ? "Wi-Fi uses this device’s pairing key for encryption. USB and Wi-Fi must report the same receiver identity."
                     : "This device is not paired, so its Wi-Fi stream is not encrypted. Allow only on a trusted network. USB and Wi-Fi must report the same receiver identity.")
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: 300)
                Text("Scaling and position are remembered. Rotation follows the receiver’s current orientation to keep video and touch aligned.")
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: 300)
            }
            Text("Display size").font(.headline)
            Picker("Display size", selection: Binding(
                get: { session.displaySize },
                set: { session.setDisplaySize($0) })) {
                ForEach(session.displaySizeOutcomes, id: \.choice) { outcome in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(outcome.choice.title)
                        Text(caption(for: outcome))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    .tag(outcome.choice)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
        .padding(14)
        .fixedSize()
        .macSurface()
        .onAppear { session.refreshDisplaySize() }
    }

    private func caption(for outcome: DisplaySizeOutcome) -> String {
        let sameAsDefault = outcome.choice != .default
            && outcome.desktop == session.displaySizeOutcomes.first(where: { $0.choice == .default })?.desktop
        return outcome.caption + (sameAsDefault ? " (same as Default)" : "")
    }
}


/// Production host for authenticated phone-initiated requests. An
/// authenticated request (TLS-PSK + HMAC proof) carries the endpoint; a legacy
/// `_opensidecar` Bonjour record is used when visible, never required.
extension SenderController: PhoneConnectHost {
    var phoneConnectCaptureAllowed: Bool { CGPreflightScreenCaptureAccess() }
    var phoneConnectInputAllowed: Bool { InputInjector.hasInputControlPermission }
    func legacyServiceVisible(receiverID: String) -> Bool { legacyResult(receiverID: receiverID) != nil }
    func coveringSession(receiverID: String) -> PhoneConnectRouting.Existing? {
        let session = legacyResult(receiverID: receiverID).flatMap { activeSession(coveringWiFi: $0) }
            ?? activeSession(coveringReceiver: receiverID)
        return session.map {
            PhoneConnectRouting.Existing(id: $0.id, failed: $0.failed, onUSB: $0.onUSB, peer: $0.pairedPeerID,
                                         pending: $0.transportPending, endpoint: pairedRoutes[receiverID]?.endpoint)
        }
    }
    func boundPeer(receiverID: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: "duo.receiverPairBindings.v1") as? [String: String])?[receiverID]
    }
    func recordBinding(receiverID: String, peer: String) { recordReceiverBinding(receiverID, peer: peer) }
    func endSession(id: String) {
        if let session = sessions.first(where: { $0.id == id }) { end(session) }
    }
    func startPhoneInitiated(receiverID: String, peer: String, endpoint: NWEndpoint, viaLegacyService: Bool, preferVerifiedUSB: Bool) {
        if preferVerifiedUSB, let cable = usbDevices.first(where: { installIDByUDID[$0.udid] == receiverID }) {
            pairedRoutes[receiverID] = (peer, endpoint)
            connect(to: .usb(udid: cable.udid), userInitiated: true, paired: (peer, endpoint), phoneInitiated: true)
            return
        }
        if viaLegacyService, let result = legacyResult(receiverID: receiverID) {
            connect(to: .wifi(result), userInitiated: true, paired: (peer, endpoint), phoneInitiated: true)
        } else {
            let route = PairedWiFiRoute(receiverID: receiverID, peer: peer,
                                        sessionAlias: Self.rememberedSessionAlias(for: receiverID))
            connect(to: .pairedWiFi(route), userInitiated: true, paired: (peer, endpoint), phoneInitiated: true)
        }
    }
    func logPhoneConnect(_ line: String) { Log.info(line) }
}
