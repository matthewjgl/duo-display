import SwiftUI
import VideoToolbox
import AVFoundation
import UIKit
import Combine
import CoreImage

/// "iPad" or "iPhone" — so UI copy names the device the user is holding.
let deviceKind = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"

/// The name this device announces to the Mac. iOS 16+ only shares the
/// user-assigned name (Settings > General > About > Name) with apps that hold
/// Apple's user-assigned-device-name entitlement; without it
/// `UIDevice.current.name` is just the model. That is detected, never assumed:
/// a generic name is announced as such and the Mac uses its own sources (the
/// cable's lockdown name, or a name set on the Mac).
enum PhoneName {
    /// The name typed into this app's settings ("" = automatic).
    static var appName: String { UserDefaults.standard.string(forKey: "deviceName") ?? "" }

    static func current(appName: String = PhoneName.appName) -> (name: String, source: DeviceNameSource) {
        DeviceNameAnnouncement.choose(appName: appName, systemName: UIDevice.current.name,
                                      model: UIDevice.current.model)
    }

    /// The system name, when iOS shares a personalized one with this app.
    static var personalizedSystemName: String? {
        let name = DeviceNameText.clean(UIDevice.current.name)
        return DeviceNameText.isGeneric(name, kind: UIDevice.current.model) ? nil : name
    }
}

/// Landing page — hosts the Mac app download and explains the two-app setup.
let macAppURL = URL(string: "https://sideextend.com/download/")!

@main
struct DuoDisplayPhoneApp: App {
    @UIApplicationDelegateAdaptor(DuoPhoneAppDelegate.self) private var appDelegate
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if Bundle.allBundles.contains(where: { $0.bundleIdentifier == "com.matthewjgl.duodisplay.ios.purchasetests" }) {
                // The StoreKit tests need a host window but no discovery or live session.
                Color.clear
            } else if let scene = UserDefaults.standard.string(forKey:"DuoUIPreviewScene") {
                PhoneUIPreviewHost(scene:scene)
            } else { ReceiverScreen() }
            #else
            ReceiverScreen()
            #endif
        }
    }
}

// MARK: - Shake to open settings

extension Notification.Name {
    static let deviceDidShake = Notification.Name("deviceDidShake")
}

extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            NotificationCenter.default.post(name: .deviceDidShake, object: nil)
        }
        super.motionEnded(motion, with: event)
    }
}

// MARK: - Root screen

struct ReceiverScreen: View {
    @StateObject private var model = ReceiverModel()
    @AppStorage(ReceiverOrientation.defaultsKey) private var savedOrientation = ReceiverOrientation.automatic.rawValue
    @StateObject private var versionGate = VersionGate()
    @State private var showSettings = false
    @State private var showPlans = false
    @State private var showSessionControls = false
    @State private var showMacWindows = false
    /// The stream ignores touches until turned off. Ends with the session.
    @State private var viewOnly = false
    @State private var openKeyboardAfterSettings = false
    @ObservedObject private var pairingApproval = PairingApprovalCoordinator.shared
    @State private var showPairingApproval = false
    /// Send to Mac: opened when the app comes forward with newly shared files.
    @State private var showSendToMac = false
    @State private var sendToMacSeen: Set<String> = []
    @AppStorage(PhoneInputMode.defaultsKey) private var inputMode = PhoneInputMode.touch.rawValue
    @State private var showOnboarding = false
    @State private var pairAfterOnboarding: PairingEntryMode?
    @State private var pairingEntryMode: PairingEntryMode?
    @State private var nagDismissed = false
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("showAnalytics") private var showAnalytics = false
    @AppStorage("showLatencyHUD") private var showLatencyHUD = false
    @AppStorage("metalRenderer") private var metalRenderer = StreamReceiver.metalRendererDefault
    @AppStorage(MetalVideoRenderer.drawableCountKey) private var metalDrawables = 2
    // First-run onboarding (issue #49): explain the Mac app is required.
    // Shown until either the user dismisses it or the device connects once.
    @AppStorage("hasConnectedBefore") private var hasConnectedBefore = false
    @AppStorage("onboardingDismissed") private var onboardingDismissed = false
    @ObservedObject private var remoteClient = RemoteAccessClient.shared
    @ObservedObject private var quickConnectRequests = QuickConnectRequests.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var previewedRemoteAttempt: Data?
    @State private var revealedRemoteAttempt: Data?
    @State private var revealingRemoteAttempt: Data?
    @State private var remoteConnectedBadge: Data?
    @AppStorage(MacHomeWidgetState.showScreenKey) private var showScreenInWidgets = false
    @State private var widgetPreviewSession: String?
    @State private var widgetSnapshotURL: URL?
    @State private var widgetSnapshotMessage: String?
    #if DEBUG
    @State private var previewLockedMacState: LockedMacSessionState? = Self.initialPreviewLockedMacState()
    private static func initialPreviewLockedMacState() -> LockedMacSessionState? {
        guard let mode = UserDefaults.standard.string(forKey: "DuoUIPreviewLockedMac"), !mode.isEmpty else { return nil }
        return LockedMacSessionState(
            macID: "preview-mac", name: "Matthew’s MacBook Pro",
            mode: .desktop, route: .wifi, fallbackRoutes: nil,
            interruptedActiveSession: mode == "interrupted",
            connectionApproved: false,
            macUnlocked: mode == "unlocked"
        )
    }
    private var previewLockedMacCapability: BiometricCapability? {
        guard let mode = UserDefaults.standard.string(forKey: "DuoUIPreviewLockedMac"), !mode.isEmpty else { return nil }
        switch mode {
        case "touchID": return .touchID
        case "unavailable": return .unavailable(reason: "Face ID or Touch ID isn’t set up on this device.")
        default: return .faceID
        }
    }
    #endif

    private var lockedMacState: LockedMacSessionState? {
        #if DEBUG
        if let preview = previewLockedMacState { return preview }
        #endif
        if case .macLocked(let state) = remoteClient.phase { return state }
        return nil
    }

    private func approveLockedMac() async {
        #if DEBUG
        if var preview = previewLockedMacState {
            let mode = UserDefaults.standard.string(forKey: "DuoUIPreviewLockedMac")
            if mode == "cancel" {
                preview.approvalNotice = "Face ID was canceled. SideExtend stays paused until you approve."
                previewLockedMacState = preview
                return
            }
            preview.connectionApproved = true
            preview.approvalNotice = nil
            previewLockedMacState = preview
            return
        }
        #endif
        await remoteClient.approveLockedMacConnection()
    }

    private func cancelLockedMac() {
        #if DEBUG
        if previewLockedMacState != nil {
            previewLockedMacState = nil
            return
        }
        #endif
        remoteClient.cancel()
    }

    /// The Mac whose Control Desktop screen the widgets may keep right now.
    private var widgetPreviewMac: String? { showScreenInWidgets ? model.desktopSessionMac : nil }

    private var remoteEntry: (attempt: Data, name: String, progress: RemoteConnectionStage.Progress)? {
        guard let attempt = remoteClient.attemptNonce, attempt != revealedRemoteAttempt else { return nil }
        switch remoteClient.phase {
        case .connecting(let name, let stage):
            let progress: RemoteConnectionStage.Progress = remoteClient.waitingForMacWake ? .waitingForMacWake
                : remoteClient.isRecoveringConnection ? .reconnecting : .connecting(stage)
            return (attempt, name, progress)
        case .connected(let name):
            return remoteClient.activeMode == .trackpad && model.receiver.trackpadOnlySessionID == attempt
                ? nil : (attempt, name, .connecting(.stream))
        case .reconnecting(let name): return (attempt, name, remoteClient.waitingForMacWake ? .waitingForMacWake : .reconnecting)
        default: return nil
        }
    }

    private var trackpadMacName: String? {
        guard case .connected(let name) = remoteClient.phase, let attempt = remoteClient.attemptNonce,
              remoteClient.activeMode == .trackpad, model.receiver.connected,
              model.receiver.trackpadOnlySessionID == attempt else { return nil }
        return name
    }

    private var readyRemoteAttempt: Data? {
        guard case .connected = remoteClient.phase, let attempt = remoteClient.attemptNonce,
              model.receiver.remoteSessionID == attempt, model.receiver.link.phase == .streaming(.remote), isStreaming else { return nil }
        return attempt
    }

    // Streaming = connected and the video format is known. A USB <-> Wi-Fi
    // switch in progress counts too: the video view (and its last frame)
    // stays up under the "Switching to …" dim instead of dropping to the
    // idle screen while the new link comes up.
    private var isStreaming: Bool {
        guard model.receiver.videoSize != .zero else { return false }
        return model.receiver.connected || model.receiver.transportSwitch != nil
    }

    // Below the force floor → present the blocking gate (issue #135). The
    // fullScreenCover binding's setter is a no-op so the user can't dismiss it.
    private var requiredUpdate: VersionGate.Update? {
        if case let .required(update) = versionGate.status { return update }
        return nil
    }

    // Soft nag: shown once per launch, dismissible.
    private var recommendedUpdate: VersionGate.Update? {
        if case let .recommended(update) = versionGate.status, !nagDismissed { return update }
        return nil
    }

    /// Files shared from another app since they were last shown open the
    /// Send to Mac sheet, unless pairing or Settings is on screen.
    private func presentSharedFiles() {
        guard !model.isOfflineUIPreview else { return }
        let waiting = Set(SendToMacOutbox.items().map(\.id))
        guard !waiting.isSubset(of: sendToMacSeen), pairingApproval.prompt == nil, !showSettings,
              !showPairingApproval, !showOnboarding, pairingEntryMode == nil, !showSendToMac, !showMacWindows else { return }
        sendToMacSeen.formUnion(waiting)
        showSessionControls = false
        model.receiver.hidePhoneKeyboard(); model.receiver.resetInputs()
        showSendToMac = true
    }

    private func openMacWindows() {
        model.receiver.hidePhoneKeyboard()
        model.receiver.resetInputs()
        showMacWindows = true
    }

    var body: some View {
        let showsSessionHandle = isStreaming && remoteEntry == nil && revealingRemoteAttempt == nil && !showSettings
        AdaptiveNavigation {
            receiverContent
                .accessibilityHidden(showSessionControls || showMacWindows)
                .onAppear { model.receiver.inputFeedback = { feedback in DispatchQueue.main.async { PhoneHaptics.emit(feedback) } } }
                .onChange(of: matchMacResolution) { model.receiver.setRemoteDisplayMatching($0) }
                .navigationBarTitleDisplayMode(.inline)
                .hideReceiverNavigation(immersive: isStreaming || remoteEntry != nil || trackpadMacName != nil || lockedMacState != nil)
                .overlay(alignment: .topLeading) {
                    if showsMacWindowsButton && !showMacWindows && model.receiver.keyboardError == nil {
                        let pad = UIDevice.current.userInterfaceIdiom == .pad
                        MacWindowsButton(open: openMacWindows)
                            .padding(.leading, pad ? 24 : 14)
                            .padding(.top, pad ? 16 : 8)
                    }
                }
                .overlay {
                    if showsSessionHandle {
                        SessionControlOverlay(receiver: model.receiver, isOpen: $showSessionControls,
                                              inputMode: $inputMode, deskMode: controlDeckBinding,
                                              desktopRoute: remoteClient.activeRoute, viewOnly: $viewOnly,
                                              stream: model.streamBridge, showsHandle: !showsControlDeck) {
                            showSettings = true
                        }
                    }
                }
                .onChange(of: showsSessionHandle) { if !$0 { showSessionControls = false } }
                .onChange(of: showsMacWindowsButton) { if !$0 { showMacWindows = false } }
                .onChange(of: isStreaming) { streaming in
                    if !streaming {
                        viewOnly = false
                        controlDeckRequested = false
                        deskFoldDismissed = false
                    }
                }
                .onChange(of: controlDeckOffered) { offered in
                    if !offered { controlDeckRequested = false }
                }
                .onChange(of: showsControlDeck) { _ in
                    model.receiver.hidePhoneKeyboard()
                    model.receiver.resetInputs()
                }
                .onChange(of: viewOnly) { if $0 { model.receiver.hidePhoneKeyboard(); model.receiver.resetInputs() } }
                .onAppear { HardwareInputBridge.shared.update(receiver: model.receiver, route: hardwareInputRoute) }
                .onChange(of: hardwareInputRoute) { HardwareInputBridge.shared.update(receiver: model.receiver, route: $0) }
        }
    }

    @AppStorage(HardwareInputBridge.enabledKey) private var hardwareInputEnabled = true
    /// The phone's own keyboard and mouse reach the Mac only while this
    /// session takes input from the phone (PROTOCOL.md 6.14).
    private var hardwareInputRoute: HardwareInputBridge.Route {
        let receiver = model.receiver
        let input = trackpadMacName != nil ? scenePhase == .active && !showSettings && !showPairingApproval
            : isStreaming && sessionInputEnabled
        return .init(active: hardwareInputEnabled && receiver.connected && input,
                     hardwareWire: receiver.macSupportsHardwareInput,
                     keyboardWire: receiver.macSupportsKeyboard,
                     pointerWire: receiver.macSupportsTrackpad)
    }

    @AppStorage(ControlDeckPresence.enabledKey) private var controlDeckEnabled = ControlDeckPresence.enabledByDefault
    @State private var controlDeckRequested = false
    @State private var hasHorizontalDeskFold = false
    @State private var deskFoldDismissed = false
    /// Control Desktop, not Second Display or Trackpad: the phone controls a Mac screen.
    private var controlDesktopSession: Bool {
        model.receiver.remoteSession && !model.receiver.remoteSecondDisplay && model.receiver.trackpadOnlySessionID == nil
    }
    private var showsMacWindowsButton: Bool {
        isStreaming && controlDesktopSession && model.receiver.connected && model.receiver.macSupportsWindowViews
            && remoteEntry == nil && revealingRemoteAttempt == nil && !model.receiver.link.phase.isInTransition
            && !showSettings && !showSessionControls && !showPairingApproval && !showSendToMac && !viewOnly
    }
    private var controlDeckOffered: Bool {
        ControlDeckPresence.offered(enabled: controlDeckEnabled, controlDesktop: controlDesktopSession,
                                    deskFold: hasHorizontalDeskFold)
    }
    private var automaticDeskFold: Bool {
        hasHorizontalDeskFold && controlDesktopSession && model.receiver.macSupportsTrackpad
    }
    private var showsControlDeck: Bool {
        if automaticDeskFold { return !deskFoldDismissed }
        return ControlDeckPresence.shows(enabled: controlDeckEnabled, requested: controlDeckRequested,
                                         controlDesktop: controlDesktopSession, deskFold: hasHorizontalDeskFold)
    }

    private var controlDeckBinding: Binding<Bool>? {
        guard automaticDeskFold || controlDeckOffered else { return nil }
        return Binding(get: { showsControlDeck }, set: { shown in
            if automaticDeskFold {
                deskFoldDismissed = !shown
                if !shown { controlDeckRequested = false }
            } else {
                controlDeckRequested = shown
            }
        })
    }

    private func updateDeskPosture(_ isHalfFoldedSideways: Bool) {
        guard hasHorizontalDeskFold != isHalfFoldedSideways else { return }
        hasHorizontalDeskFold = isHalfFoldedSideways
        deskFoldDismissed = false
    }
    @AppStorage("remoteFillsScreen") private var matchMacResolution = true
    private var sessionInputEnabled: Bool {
        scenePhase == .active && !showSettings && !showSessionControls && !showMacWindows && !showPairingApproval && !viewOnly
            && model.receiver.displayViewState?.windowUnavailable != true
            && !model.receiver.link.phase.isInTransition && remoteEntry == nil && revealingRemoteAttempt == nil
            && lockedMacState == nil
    }
    private var videoLayer: some View {
        VideoLayerView(displayLayer: model.receiver.displayLayer,
                       receiver: model.receiver,
                       useMetal: metalRenderer,
                       inputMode: model.receiver.macSupportsTrackpad ? (PhoneInputMode(rawValue: inputMode) ?? .touch) : .touch,
                       inputEnabled: sessionInputEnabled,
                       keyboardZoom: !showsControlDeck,
                       remoteViewport: model.remoteViewport,
                       stream: model.streamBridge)
            .id("\(metalRenderer)-\(metalDrawables)")   // rebuild the layer tree on toggle
    }

    private var receiverContent: some View {
        // Kept for its layout (fill the window, top-leading); the panel size
        // comes from WindowObserver below, not from the proxy.
        GeometryReader { geometry in
            let entry = remoteEntry
            let livePreview = entry.map { $0.attempt == previewedRemoteAttempt && $0.attempt == readyRemoteAttempt } ?? false
            let animatePreview = entry != nil && !reduceMotion && !showsControlDeck
            ZStack {
                if entry != nil || revealingRemoteAttempt != nil { RemoteConnectionBackground() }
                if let locked = lockedMacState {
                    #if DEBUG
                    let cap = previewLockedMacCapability ?? remoteClient.biometricCapability
                    #else
                    let cap = remoteClient.biometricCapability
                    #endif
                    LockedMacView(state: locked, capability: cap, compact: geometry.size.height < 360,
                                  approve: { await approveLockedMac() },
                                  cancel: { cancelLockedMac() })
                } else if let trackpadMacName {
                    TrackpadWorkspace(name: trackpadMacName, receiver: model.receiver,
                                      inputEnabled: scenePhase == .active && !showSettings && !showPairingApproval,
                                      route: remoteClient.activeRoute) {
                        remoteClient.userDisconnect()
                    }
                } else if isStreaming {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        if showsControlDeck {
                            // Control Deck: the Mac screen above a keyboard or trackpad.
                            ControlDeckWorkspace(receiver: model.receiver, inputEnabled: sessionInputEnabled,
                                                 folded: hasHorizontalDeskFold,
                                                 openSessionControls: { showSessionControls = true },
                                                 reportVideoArea: { model.setDeckVideoArea($0) }) { videoLayer }
                        } else {
                            videoLayer.ignoresSafeArea(.container)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: animatePreview ? 24 : 0))
                    .scaleEffect(animatePreview ? 0.46 : 1)
                    .opacity(entry == nil || livePreview ? 1 : 0)
                    .accessibilityHidden(entry != nil)
                    .allowsHitTesting(entry == nil && revealingRemoteAttempt == nil)
                    .ignoresSafeArea(.container)
                    if entry == nil && revealingRemoteAttempt == nil {
                    if model.receiver.displayViewState?.windowUnavailable == true && !showSessionControls && !showMacWindows
                        && !model.receiver.link.phase.isInTransition {
                        Button {
                            if showsMacWindowsButton { openMacWindows() }
                            else { showSessionControls = true }
                        } label: {
                            VStack(spacing: 6) {
                                Label("Window unavailable", systemImage: "macwindow")
                                    .font(.headline)
                                Text("Choose another window or display")
                                    .font(.subheadline)
                            }
                            .multilineTextAlignment(.center)
                            .padding(16)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        }
                        .buttonStyle(.plain)
                    }
                    // Optional latency + FPS HUD, bottom-right corner. OFF by
                    // default: the live numbers now live in the Mac app's menu
                    // bar (the phone reports them over the control channel), so
                    // the phone screen stays clean. Settings → Latency turns this
                    // on for debugging; tap the HUD to hide it again. No gauge
                    // button and no gesture: nothing is drawn while it is off.
                    if showLatencyHUD && !showAnalytics {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            LatencyHUD(live: model.receiver.live,
                                       phase: model.receiver.link.phase,
                                       codec: model.receiver.perf.codec)
                                .onTapGesture { showLatencyHUD = false }
                                .accessibilityHint("Tap to hide.")
                        }
                        .padding(.trailing, 14)
                        .padding(.bottom, 14)
                    }
                    }
                    // Sidecar-style mode transition: the last frame, dimmed (not
                    // hidden), with a centered label while the link changes.
                    // The words are the centered notice below, shared with
                    // the idle screen; this layer only dims.
                    ZStack {
                        if model.receiver.link.phase.isInTransition {
                            TransportSwitchOverlay()
                                .transition(.opacity)
                        }
                    }
                    .animation(.easeInOut(duration: 0.25), value: model.receiver.link.phase.isInTransition)
                    .allowsHitTesting(false)
                    if showAnalytics {
                        VStack {
                            Spacer()
                            PerfOverlay(stats: model.receiver.perf,
                                        videoSize: model.receiver.videoSize,
                                        phase: model.receiver.link.phase)
                                .padding(.bottom, 10)
                        }
                        .allowsHitTesting(false)   // never block touch input
                    }
                    if viewOnly {
                        if !showSessionControls { ViewOnlyPill { viewOnly = false } }
                    } else {
                        RemoteKeyboardControls(receiver:model.receiver,deskMode:showsControlDeck)
                    }
                    #if DEBUG
                    Color.clear.allowsHitTesting(false).onAppear {
                        if UserDefaults.standard.bool(forKey:"DuoUIPreviewKeyboardZoom") {
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.5) { model.receiver.showPhoneKeyboard() }
                        }
                    }
                    #endif
                    #if DEBUG
                    if UserDefaults.standard.bool(forKey:"DuoUIPreviewConnected") {
                        Text("UI preview · no live Mac").font(.caption).foregroundStyle(.white.opacity(0.7)).allowsHitTesting(false)
                    }
                    #endif
                    }
                } else if entry == nil {
                    IdleView(receiver: model.receiver,
                             refreshScreenPreview: model.refreshScreenPreview(for:),
                             acceptsQuickConnect: !showSettings && !showPlans && !showOnboarding && !showPairingApproval && pairingEntryMode == nil
                                 && requiredUpdate == nil && recommendedUpdate == nil,
                             pairingEntryMode: $pairingEntryMode,
                             openSettings: { showSettings = true })
                }
                if let entry, !livePreview {
                    RemoteConnectionStage(name: entry.name, mode: remoteClient.activeMode ?? .desktop, route: remoteClient.activeRoute, progress: entry.progress,
                                          compact: geometry.size.height < 360) { remoteClient.cancel() }
                }
                // Brief, centered transport notice. Shown whatever the stats
                // setting; never takes touches.
                if entry == nil, revealingRemoteAttempt == nil {
                    ConnectionNoticeView(notice: model.receiver.link.notice)
                }
                if let badge = remoteConnectedBadge, badge == readyRemoteAttempt {
                    VStack {
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Color(white: 0.12).opacity(0.94), in: Capsule())
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 10)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            // The window, not this view: a sheet, the keyboard or the
            // hidden status bar change the view's frame but not the panel.
            .background(WindowObserver { model.updatePanel(window: $0) })
            .fullScreenCover(isPresented: $showOnboarding,onDismiss:{
                let mode = pairAfterOnboarding
                pairAfterOnboarding = nil
                if pairingApproval.prompt != nil { showPairingApproval = true }
                else if !model.receiver.connected { pairingEntryMode = mode }
                presentSharedFiles()
            }) {
                OnboardingView(onClose: { onboardingDismissed = true },
                               onPair: { pairAfterOnboarding = $0 })
            }
        }
        .background {
            // Measure posture independently of the keyboard's video viewport.
            GeometryReader { geometry in
                let deskFold = geometry.horizontalDeskFold != nil
                Color.clear
                    .onAppear { updateDeskPosture(deskFold) }
                    .onChange(of: deskFold) { updateDeskPosture($0) }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .ignoresSafeArea(.container, edges: isStreaming ? .all : [])
        .overlay(alignment: .top) {
            if isStreaming || trackpadMacName != nil {
                FreeTimeWarning()
            }
        }
        .onReceive(SessionAccess.shared.showPlans) {
            showSessionControls = false
            showMacWindows = false
            showPlans = true
        }
        .sheet(isPresented: Binding(get: {
            showPlans && !showSettings && !showMacWindows && !showPairingApproval && !showOnboarding
                && !showSendToMac && pairingEntryMode == nil && requiredUpdate == nil
        }, set: { showPlans = $0 })) {
            UnlimitedPlansView()
        }
        .fullScreenCover(isPresented: $showSettings, onDismiss: {
            if pairingApproval.prompt != nil { openKeyboardAfterSettings = false;showPairingApproval = true;return }
            guard openKeyboardAfterSettings else { return }
            openKeyboardAfterSettings = false
            guard model.receiver.connected, model.receiver.macSupportsKeyboard else { return }
            // Wait for actual sheet dismissal, not a fixed delay. The editor
            // can become first responder without competing with the sheet.
            model.receiver.showPhoneKeyboard()
        }) {
            SettingsView(receiver: model.receiver, openKeyboard: {
                openKeyboardAfterSettings = true
                showSettings = false
            })
        }
        .sheet(isPresented:$showPairingApproval,onDismiss:{
            if pairingApproval.prompt != nil { pairingApproval.cancel() }
        }) { PhonePairingSheet(pairing:pairingApproval) }
        .sheet(isPresented: $showSendToMac, onDismiss: { model.receiver.clearFileTransfer() }) {
            SendToMacSheet(receiver: model.receiver)
        }
        .sheet(isPresented: $showMacWindows, onDismiss: {
            if pairingApproval.prompt != nil { showPairingApproval = true }
            else { presentSharedFiles() }
        }) {
            MacWindowsPanel(receiver: model.receiver)
        }
        .onReceive(model.receiver.$fileTransfer) { progress in
            // A saved file has left the phone; its staged copy is no longer needed.
            if let progress, case .saved = progress.phase { SendToMacOutbox.remove(progress.id) }
        }
        .onChange(of:pairingApproval.prompt?.id) { id in
            guard id != nil else { showPairingApproval = false;return }
            showSessionControls = false
            model.receiver.hidePhoneKeyboard();model.receiver.resetInputs()
            if showSettings { showSettings = false }
            else if showOnboarding { showOnboarding = false }
            else if showMacWindows { showMacWindows = false }
            else { showPairingApproval = true }
        }
        // Below the force floor → blocking gate. Setter is a no-op: the user
        // cannot dismiss it, only update.
        .fullScreenCover(item: Binding(get: { requiredUpdate }, set: { _ in })) { update in
            UpdateRequiredView(update: update)
        }
        // At/above the floor but behind the recommended version → soft nag.
        .alert("Update available",
               isPresented: Binding(get: { recommendedUpdate != nil },
                                    set: { if !$0 { nagDismissed = true } })) {
            Button("Update") {
                if let update = recommendedUpdate { UIApplication.shared.open(update.url) }
            }
            Button("Later", role: .cancel) { nagDismissed = true }
        } message: {
            if let update = recommendedUpdate { Text(update.message) }
        }
        .task(id: scenePhase) {
            guard !model.isOfflineUIPreview else { return }
            if scenePhase == .active { remoteClient.startCableAvailability() }
            else { remoteClient.stopCableAvailability() }
        }
        .task(id: quickConnectRequests.pending) {
            guard let request = quickConnectRequests.pending else { return }
            if !request.isCurrent || model.receiver.connected || remoteEntry != nil || remoteClient.isPairing {
                _ = quickConnectRequests.take(request)
            } else if showSettings {
                showSettings = false
            }
        }
        .onOpenURL { url in
            guard url.scheme == MacHomeWidgetState.urlScheme, url.host == "snapshot", widgetSnapshotURL == nil else { return }
            widgetSnapshotURL = url
        }
        .task(id: widgetSnapshotURL) {
            guard let url = widgetSnapshotURL else { return }
            let message = await model.refreshWidgetPreview(from: url)
            guard !Task.isCancelled else { return }
            widgetSnapshotMessage = message
            widgetSnapshotURL = nil
        }
        .alert("Widget preview", isPresented: Binding(get: { widgetSnapshotMessage != nil },
                                                       set: { if !$0 { widgetSnapshotMessage = nil } })) {
            Button("OK", role: .cancel) { widgetSnapshotMessage = nil }
        } message: {
            Text(widgetSnapshotMessage ?? "")
        }
        // The widgets' screen picture: shortly after the stream starts, then
        // at most once a minute while the session runs.
        .task(id: widgetPreviewMac) {
            guard widgetPreviewMac != nil else { return }
            var delay: UInt64 = 5_000_000_000
            while true {
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                model.captureWidgetPreview()
                delay = 60_000_000_000
            }
        }
        .onChange(of: widgetPreviewMac) { mac in
            // The session just ended and its last frame is still on screen.
            if mac == nil, let ended = widgetPreviewSession { model.captureWidgetPreview(endedSession: ended) }
            widgetPreviewSession = mac
        }
        .onReceive(TrustedConnections.shared.$rememberedPeers) { peers in
            guard !model.isOfflineUIPreview else { return }
            MacWidgetStore.shared.keep(onlyMacs: Set(peers.map(\.id)))
        }
        .task {
            if ReceiverOrientation.load() != .automatic { ReceiverOrientationController.shared.apply() }
            guard !model.isOfflineUIPreview else { return }
            await versionGate.check()
        }
        .onChange(of: savedOrientation) { _ in ReceiverOrientationController.shared.apply() }
        .task(id: readyRemoteAttempt) {
            guard let attempt = readyRemoteAttempt, revealedRemoteAttempt != attempt else { return }
            defer {
                if previewedRemoteAttempt == attempt { previewedRemoteAttempt = nil }
                if revealingRemoteAttempt == attempt { revealingRemoteAttempt = nil }
                if remoteConnectedBadge == attempt { remoteConnectedBadge = nil }
            }
            if reduceMotion || showsControlDeck {
                revealedRemoteAttempt = attempt
            } else {
                previewedRemoteAttempt = attempt
                revealingRemoteAttempt = attempt
                do { try await Task.sleep(nanoseconds: 90_000_000) } catch { return }
                withAnimation(.easeOut(duration: 0.32)) { revealedRemoteAttempt = attempt }
                do { try await Task.sleep(nanoseconds: 320_000_000) } catch { return }
                revealingRemoteAttempt = nil
            }
            remoteConnectedBadge = attempt
            do { try await Task.sleep(nanoseconds: 1_200_000_000) } catch { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { remoteConnectedBadge = nil }
        }
        // Merge the connected Mac's compatibility signal into the same gate.
        .onReceive(model.receiver.$peerSignal) { versionGate.applyPeer($0) }
        .onReceive(NotificationCenter.default.publisher(for: .deviceDidShake)) { _ in
            showSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.modeDidChangeNotification)) { notification in
            if let screen = notification.object as? UIScreen { model.displayModeDidChange(screen) }
        }
        .onChange(of: showSettings) { shown in
            if shown && pairingApproval.prompt != nil { showSettings = false;return }
            if shown { showSessionControls = false; model.receiver.hidePhoneKeyboard(); model.receiver.resetInputs() }
        }
        .onChange(of: scenePhase) { phase in
            SessionAccess.shared.foreground(phase == .active)
            Log.info("scenePhase -> \(String(describing: phase))")
            switch phase {
            case .active:
                model.sceneDidActivate()
                presentSharedFiles()
                // The user may have renamed the device in Settings meanwhile.
                model.refreshAnnouncedName()
                guard !model.isOfflineUIPreview else { return }
                PairingDiscovery.shared.recover()
                TrustedConnections.shared.browse(receiver: model.receiver)
                TrustedConnections.shared.recoverAfterEnvironmentChange()
            case .background:
                widgetSnapshotURL = nil
                model.receiver.hidePhoneKeyboard(); model.receiver.resetInputs(); model.sceneDidBackground()
            case .inactive: model.receiver.hidePhoneKeyboard(); model.receiver.resetInputs()
            @unknown default: break
            }
        }
        // The deliberate "screen off" signal: locking the device makes
        // protected data unavailable (a plain app switch doesn't). This is
        // what separates "put the iPhone to sleep — end the session now"
        // from "peeked at a message — keep the session alive".
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            Log.info("protected data will become unavailable (device locking)")
            model.deviceWillLock()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            Log.info("protected data available again (device unlocked)")
            model.deviceDidUnlock()
        }
        // Swiping the app away in the switcher (while we're still running)
        // grants a ~5s notice — enough for a clean goodbye so the Mac ends
        // the session at once. A kill without notice is covered Mac-side:
        // dead apps stop accepting redials, so the silence grace fires.
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.willTerminateNotification)) { _ in
            model.appWillTerminate()
        }
        .onChange(of: model.receiver.connected) { isConnected in
            // The first valid connection retires the onboarding hint for good.
            if isConnected {
                hasConnectedBefore = true
                showOnboarding = false
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            SessionAccess.shared.foreground(scenePhase == .active)
            model.start()
            // Show the first-run hint unless the device has connected before
            // or the user already dismissed it.
            if !hasConnectedBefore && !onboardingDismissed {
                showOnboarding = true
            }
            presentSharedFiles()
        }
    }
}

// MARK: - Transport switch overlay

/// "Switching to Wi-Fi · wireless mode" / "Switching to USB mode": the stream's
/// last frame stays visible underneath, dimmed to about 40% black.
struct TransportSwitchOverlay: View {
    /// How much black goes over the last frame (0.35 to 0.45 reads as
    /// "still there, paused", not "gone").
    static let dim = 0.4

    var body: some View {
        Color.black.opacity(Self.dim).ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

/// Sidecar-style status feedback: one small centered capsule that morphs in
/// place (never stacks) and fades. VoiceOver hears each new notice once.
struct ConnectionNoticeView: View {
    let notice: TransitionNotice?

    var body: some View {
        ZStack {
            if let notice {
                VStack(spacing: 6) {
                    HStack(spacing: 10) {
                        if notice.kind == .progress {
                            ProgressView().progressViewStyle(.circular).tint(.white)
                        }
                        Image(systemName: notice.symbol)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(notice.kind == .failure ? .orange : .white)
                        Text(notice.title)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    if let detail = notice.detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .frame(maxWidth: 360)
                // Opaque enough to read over the idle screen's cards as well
                // as over video; the hairline separates it from dark UI.
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(white: 0.09))
                    .shadow(color: .black.opacity(0.35), radius: 16, y: 6))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                .padding(24)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(notice.accessibilityLabel)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.25), value: notice)
        .allowsHitTesting(false)
        .onChange(of: notice) { notice in
            guard let notice else { return }
            UIAccessibility.post(notification: .announcement, argument: notice.accessibilityLabel)
        }
    }
}

// MARK: - Idle view (no Mac connected) — regular iOS look, follows light/dark

struct IdleView: View {
    @ObservedObject var receiver: StreamReceiver
    let refreshScreenPreview: (String) async -> MacPreviewRefreshResult
    let acceptsQuickConnect: Bool
    @Binding var pairingEntryMode: PairingEntryMode?
    let openSettings: () -> Void
    @ObservedObject private var pairingDiscovery = PairingDiscovery.shared
    @ObservedObject private var trusted = TrustedConnections.shared
    @ObservedObject private var remote = RemoteAccessClient.shared
    @State private var showSupport = false
    @State private var selectedOption: String?
    @State private var retryPeer: String?
    @State private var nearbyLookup: Task<Void, Never>?
    @State private var actionMessage: String?

    private var previewScene: String? {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "DuoUIPreviewHome")
        #else
        return nil
        #endif
    }

    var body: some View {
        PhoneDevicesSection(receiver: receiver, refreshScreenPreview: refreshScreenPreview, localBusy: localBusy, previewScene: previewScene,
                            localAlerts: connectionFailure.map { [PhoneErrorCopy.summary($0)] } ?? [],
                            acceptsQuickConnect: acceptsQuickConnect,
                            pairingEntryMode: $pairingEntryMode, openSettings: openSettings,
                            openSupport: { showSupport = true }, startSecondDisplay: startSecondDisplay) {
            localFeedback
            nearbyMacs
        }
        .sheet(isPresented: $showSupport) {
            PhoneSupportView(receiver: receiver, canRefresh: !connectionBusy, refreshMacs: refreshMacs)
        }
        .tint(DuoPhoneTheme.accent)
        .preferredColorScheme(.dark)
        .onAppear {
            guard previewScene == nil else { return }
            trusted.browse(receiver: receiver)
            pairingDiscovery.browse()
        }
        .onDisappear(perform: cancelLookup)
    }

    @ViewBuilder private var localFeedback: some View {
        if localBusy {
            PhoneHomeCard {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(pairingDiscovery.isPairing ? pairingDiscovery.status : "Connecting to your Mac…")
                        .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Cancel") {
                        if nearbyLookup != nil { cancelLookup() }
                        else if pairingDiscovery.isPairing { pairingDiscovery.cancelPairing() }
                        else { trusted.cancel() }
                    }.frame(minHeight: 44)
                }.accessibilityElement(children: .contain)
            }
        } else if !remote.isConnecting, let failure = connectionFailure {
            PhoneHomeCard {
                VStack(alignment: .leading, spacing: 4) {
                    Label(PhoneErrorCopy.summary(failure), systemImage: "exclamationmark.circle")
                        .font(.subheadline).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Try again", action: retryConnection).frame(minHeight: 44)
                }
            }
        } else if let actionMessage {
            PhoneHomeCard {
                Text(actionMessage).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Unpaired Macs found nearby. Pairing another Mac by QR and the
    /// connection help live in the home rows.
    @ViewBuilder private var nearbyMacs: some View {
        // Preview scenes show fixture Macs that aren't saved pairings; only the
        // empty scene stands for a phone with nothing paired.
        if connectionOptions.isEmpty && trusted.rememberedPeers.isEmpty && !receiver.connected && !localBusy
            && (previewScene == nil || previewScene == "empty") {
            searchingForMacs
        } else if !connectionOptions.isEmpty {
            PhoneHomeCard {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Nearby Macs").font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button(action: refreshMacs) {
                            Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                        }.accessibilityLabel("Refresh Macs").disabled(connectionBusy)
                    }
                    ForEach(connectionOptions) { option in
                        PhoneMacChoiceRow(name: option.name, detail: option.detail,
                            actionTitle: localBusy && selectedOption == option.id ? "Pairing…" : "Pair",
                            enabled: option.enabled(busy: connectionBusy, connected: receiver.connected),
                            busy: localBusy && selectedOption == option.id) { pair(option) }
                    }
                }
            }
        }
    }

    /// Live discovery continues while the list is empty.
    private var searchingForMacs: some View {
        PhoneHomeCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Nearby Macs").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(action: refreshMacs) {
                        Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Refresh Macs")
                    .disabled(connectionBusy)
                    .accessibilityIdentifier("home-refresh-macs")
                }
                Text("No Macs found yet").font(.subheadline.weight(.semibold))
                Text("Keep SideExtend open on your Mac and use the same local network. If Devices has a “Visible to new devices on Wi-Fi” switch, turn it on.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                } label: {
                    Text("Check Local Network access").frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityHint("Opens SideExtend in Settings so you can check Local Network access")
            }
        }
    }

    private var localBusy: Bool {
        previewScene == "connecting" || nearbyLookup != nil || pairingDiscovery.isPairing ||
            trusted.connecting || trusted.awaitingPairedMac != nil
    }

    private var connectionBusy: Bool { localBusy || remote.isConnecting || remote.isPairing }

    private var connectionOptions: [MacConnectionOption] {
        let verifiedNearby = Set(trusted.rememberedPeers.compactMap { isNearby($0.id) ? $0.id : nil })
        return MacConnectionOption.make(remembered: trusted.rememberedPeers, available: verifiedNearby,
            nearby: pairingDiscovery.macs.compactMap { result in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return .init(token: String(describing: result.endpoint), name: name)
            }).filter { if case .pair = $0.action { return true }; return false }
    }

    private func startSecondDisplay(_ mac: TrustedPeerRegistry.Record) {
        guard previewScene == nil, !connectionBusy, !receiver.connected else { return }
        clearConnectionMessages()
        retryPeer = mac.id
        let hasRelay = remote.remoteMacIDs.contains(mac.id)
        if SecondDisplayRoute.preferred(nearby: isNearby(mac.id), hasRelay: hasRelay) == .nearby {
            startNearbySecondDisplay(mac, hasRelay: hasRelay)
            return
        }
        // Give the signed Bonjour list a short head start after opening the app
        // or changing networks, without restarting discovery or the receiver.
        nearbyLookup = Task { @MainActor in
            for _ in 0..<10 {
                if isNearby(mac.id) { break }
                do { try await Task.sleep(nanoseconds: 125_000_000) } catch { return }
            }
            guard !Task.isCancelled else { return }
            nearbyLookup = nil
            guard !receiver.connected, !connectionBusy else { return }
            if isNearby(mac.id) {
                startNearbySecondDisplay(mac, hasRelay: true)
            } else {
                remote.connect(macID: mac.id, name: mac.name, receiver: receiver, mode: .secondDisplay)
            }
        }
    }

    private func isNearby(_ peer: String) -> Bool {
        trusted.result(for: peer) != nil || remote.localAvailability[peer] == .local
    }

    private func startNearbySecondDisplay(_ mac: TrustedPeerRegistry.Record, hasRelay: Bool) {
        _ = trusted.connectPeer(mac.id, onNearbyUnavailable: hasRelay ? {
            guard !receiver.connected, !remote.isConnecting, !remote.isPairing else { return }
            remote.connect(macID: mac.id, name: mac.name, receiver: receiver, mode: .secondDisplay)
        } : nil)
    }

    private func cancelLookup() {
        nearbyLookup?.cancel()
        nearbyLookup = nil
    }

    private func pair(_ option: MacConnectionOption) {
        guard previewScene == nil, !connectionBusy, !receiver.connected,
              case .pair(let token) = option.action else { return }
        clearConnectionMessages()
        retryPeer = nil
        selectedOption = option.id
        guard let mac = pairingDiscovery.macs.first(where: { String(describing: $0.endpoint) == token }) else {
            refreshMacs()
            actionMessage = "Mac is no longer nearby. Keep SideExtend open and try again."
            return
        }
        _ = pairingDiscovery.pair(with: mac, name: PhoneName.current().name, onPaired: { peer, host in
            retryPeer = peer
            if let host { trusted.rememberDirectHosts([host], for: peer) }
            trusted.connectAfterPairing(peer, receiver: receiver)
        })
    }

    private func clearConnectionMessages() {
        actionMessage = nil
        trusted.clearFailure()
        pairingDiscovery.clearFailure()
        remote.clearFailure()
    }

    private func refreshMacs() {
        guard previewScene == nil, !connectionBusy else { return }
        clearConnectionMessages()
        pairingDiscovery.browse()
        trusted.retryBrowse(receiver: receiver)
        receiver.retryDiscovery()
        remote.refreshAvailability()
    }

    private func retryConnection() {
        guard !connectionBusy else { return }
        if pairingDiscovery.lastFailure != nil, pairingDiscovery.retryPairing() { return }
        if let mac = trusted.rememberedPeers.first(where: { $0.id == retryPeer }) { startSecondDisplay(mac) }
        else { refreshMacs() }
    }

    private var connectionFailure: String? {
        if previewScene == "error" { return "Connection timed out" }
        return trusted.lastFailure ?? pairingDiscovery.lastFailure ?? (trusted.rememberedPeers.isEmpty ? pairingDiscovery.discoveryFailure : nil)
    }
}

private enum DuoPhoneTheme {
    static let accent = Color(uiColor: .systemBlue)
}

/// Connection help and Diagnostics, one tap from the home screen and from
/// the session panel (which has no Macs to refresh).
struct PhoneSupportView: View {
    @ObservedObject var receiver: StreamReceiver
    var canRefresh = false
    var refreshMacs: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveNavigation {
            Form {
                Section {
                    Text("Wi-Fi / LAN opens your Mac’s desktop when both devices are on the same local network. Wired / USB uses a USB data cable.")
                    Text("Use Remote Access to reach your Mac from a different network. Set it up in Remote Control on your Mac.")
                    Text("Second Display extends your desktop. Use a USB data cable or the same Wi-Fi when nearby. Away from Home requires a compatible version of SideExtend on your Mac.")
                    if let guidance = receiver.networkGuidance { Text(guidance.action) }
                    if let refreshMacs {
                        Button("Refresh Macs", action: refreshMacs).frame(minHeight: 44).disabled(!canRefresh)
                    }
                } header: { Text("Connection help") }
                Section {
                    NavigationLink("Diagnostics") { PhoneDiagnosticsView(receiver: receiver) }
                    NavigationLink("Privacy Policy") { PrivacyPolicyView() }
                }
            }
            .font(.subheadline)
            .navigationTitle("Support & Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
private struct DuoConnectionOption: View {
    let symbol: String
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title3.weight(.medium))
                .foregroundStyle(.blue).frame(width: 28, height: 30)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct DuoSettingsCard<Content: View>: View {
    let title: String
    let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.headline)
            content
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
    }
}

// MARK: - First-run onboarding (the Mac app is required to connect)

private let supportURL = URL(string: "https://sideextend.com/support")!

/// The three ways a first-run device reaches its Mac. The selected route
/// names the primary button, the way a plan names a purchase button.
private enum WelcomeRoute: CaseIterable, Identifiable {
    case nearby, scan, code
    var id: Self { self }
    var title: String {
        switch self {
        case .nearby: "Same Wi-Fi"
        case .scan: "Scan pairing QR code"
        case .code: "Enter pairing code"
        }
    }
    var detail: String {
        switch self {
        case .nearby: "Open SideExtend on your Mac and allow Local Network access."
        case .scan: "On your Mac, open Devices → Pairing code, or Remote Control for away from home."
        case .code: "Type the code your Mac shows instead of scanning it."
        }
    }
    var action: String {
        switch self {
        case .nearby: "Find My Mac"
        case .scan: "Scan QR Code"
        case .code: "Enter Code"
        }
    }
}

private let welcomeFeatures: [(icon: String, title: String)] = [
    ("macwindow", "Live Mac screen"),
    ("rectangle.on.rectangle", "Second display"),
    ("keyboard", "Trackpad and Mac keys"),
    ("mic", "Speak to type"),
    ("speaker.wave.2", "Mac sound on phone"),
    ("globe", "Away from home"),
]

/// Shown on first launch / while the device has never connected: SideExtend
/// is two apps, and the iOS side is useless without the Mac app running.
struct OnboardingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var route = WelcomeRoute.nearby
    @State private var showingPrivacy = false
    let onClose: () -> Void
    let onPair: (PairingEntryMode) -> Void

    private func finish() { onClose(); dismiss() }
    private func go() {
        switch route {
        case .nearby: break
        case .scan: onPair(.scan)
        case .code: onPair(.code)
        }
        finish()
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                WelcomeHero().frame(height: 300).accessibilityHidden(true)
                Text("Use your Mac from your phone")
                    .font(.largeTitle.bold()).multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, -24)
                features
                VStack(spacing: 12) { ForEach(WelcomeRoute.allCases) { routeCard($0) } }
                Text("On your Mac, open Devices and turn on Visible to new devices on Wi-Fi. Compare the six digits and approve on both devices. Away from Home requires a relay configured on the Mac.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                DisclosureGroup("Optional Tailscale setup") {
                    VStack(alignment: .leading, spacing: 12) { TailscaleSetupOptions() }
                        .padding(.top, 8)
                }
                .multilineTextAlignment(.leading)
                Text("Using USB? Connect a data cable and unlock your device.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Privacy Policy") { showingPrivacy = true }.frame(minHeight: 44)
            }
            .padding(.horizontal, 24).padding(.bottom, 16)
            .frame(maxWidth: 560).frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) { footer }
        .fullScreenCover(isPresented: $showingPrivacy) {
            VStack(spacing: 0) {
                HStack {
                    Text("Privacy Policy").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Done") { showingPrivacy = false }.frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal)
                Divider()
                PrivacyPolicyView()
            }
            .foregroundStyle(.primary)
            .tint(Color.accentColor)
            .background(Color(uiColor: .systemBackground).ignoresSafeArea())
            .preferredColorScheme(.dark)
        }
        .overlay(alignment: .topTrailing) {
            Button(action: finish) {
                Image(systemName: "xmark").font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44).background(.white.opacity(0.14), in: Circle())
            }
            .accessibilityLabel("Close").padding(.trailing, 20).padding(.top, 8)
        }
        .foregroundStyle(.white).tint(.white)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
    }

    private var features: some View {
        let columns = textSize.isAccessibilitySize ? 1 : 2
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: columns),
                         alignment: .leading, spacing: 18) {
            ForEach(welcomeFeatures, id: \.title) { feature in
                Label {
                    Text(feature.title).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: feature.icon).frame(width: 26)
                }
                .font(.callout)
                .accessibilityElement(children: .ignore).accessibilityLabel(feature.title)
            }
        }
    }

    private func routeCard(_ option: WelcomeRoute) -> some View {
        let selected = option == route
        return Button { route = option } label: {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title2).symbolRenderingMode(.palette)
                    .foregroundStyle(selected ? Color.black : Color.white.opacity(0.35),
                                     selected ? Color.white : Color.clear)
                VStack(alignment: .leading, spacing: 4) {
                    Text(option.title).font(.headline)
                    Text(option.detail).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading)
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.white.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(selected ? 0 : 0.22)))
            .contentShape(RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var footer: some View {
        VStack(spacing: 14) {
            Button(action: go) {
                Text(route.action).font(.headline).foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(.white, in: Capsule())
            }
            .buttonStyle(.plain)
            HStack(spacing: 28) {
                Link("Get the Mac app", destination: macAppURL)
                Link("Help", destination: supportURL)
            }
            .font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 8)
        .frame(maxWidth: 560).frame(maxWidth: .infinity)
        .background(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom)
                .frame(height: 24).offset(y: -24)
        }
        .background(Color.black.ignoresSafeArea())
    }
}

/// A drawn Mac screen, tilted toward the viewer, fading into the black page.
/// No real screen content: it reads as "your Mac" without showing anyone's.
private struct WelcomeHero: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width * 0.86, 480)
            ZStack {
                Ellipse().fill(Color(red: 0.25, green: 0.4, blue: 1).opacity(0.35))
                    .frame(width: width, height: width * 0.4).blur(radius: 60)
                TimelineView(.animation(paused: reduceMotion)) { context in
                    screen(width: width, time: context.date.timeIntervalSinceReferenceDate)
                }
                .rotation3DEffect(.degrees(20), axis: (x: 1, y: -0.35, z: 0.05), perspective: 0.6)
                .offset(y: 24)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .overlay {
                LinearGradient(stops: [.init(color: .clear, location: 0.45), .init(color: .black, location: 0.97)],
                               startPoint: .top, endPoint: .bottom)
            }
            .clipped()
        }
        .ignoresSafeArea(edges: .top)
    }

    private func screen(width: CGFloat, time: TimeInterval) -> some View {
        let height = width * 0.64
        let pointer = CGPoint(x: width * (0.55 + 0.18 * sin(time * 0.6)), y: height * (0.42 + 0.14 * sin(time * 0.9 + 1)))
        return ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.18, green: 0.3, blue: 0.75), Color(red: 0.42, green: 0.32, blue: 0.86),
                                    Color(red: 0.93, green: 0.5, blue: 0.7)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Rectangle().fill(.black.opacity(0.35)).frame(height: height * 0.045)
            window(width: width * 0.46, height: height * 0.42).offset(x: width * 0.08, y: height * 0.14)
            window(width: width * 0.4, height: height * 0.38).offset(x: width * 0.46, y: height * 0.34)
            HStack(spacing: width * 0.012) {
                ForEach([Color.blue, .green, .yellow, .red, .purple, .teal, .gray], id: \.self) {
                    RoundedRectangle(cornerRadius: width * 0.008).fill($0).frame(width: width * 0.04, height: width * 0.04)
                }
            }
            .padding(width * 0.01)
            .background(.white.opacity(0.3), in: RoundedRectangle(cornerRadius: width * 0.015))
            .frame(width: width, height: height * 0.97, alignment: .bottom)
            Image(systemName: "cursorarrow").font(.system(size: width * 0.045)).foregroundStyle(.white)
                .shadow(radius: 2).position(pointer)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: width * 0.02))
        .padding(width * 0.018)
        .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: width * 0.035))
        .overlay(RoundedRectangle(cornerRadius: width * 0.035).strokeBorder(.white.opacity(0.15)))
    }

    private func window(width: CGFloat, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: height * 0.08) {
            HStack(spacing: width * 0.025) {
                ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0).frame(width: width * 0.04) }
            }
            Capsule().fill(Color.blue.opacity(0.7)).frame(width: width * 0.55, height: height * 0.06)
            Capsule().fill(.gray.opacity(0.35)).frame(width: width * 0.8, height: height * 0.05)
            Capsule().fill(.gray.opacity(0.35)).frame(width: width * 0.65, height: height * 0.05)
            RoundedRectangle(cornerRadius: width * 0.03).fill(Color.cyan.opacity(0.18))
        }
        .padding(width * 0.05)
        .frame(width: width, height: height, alignment: .topLeading)
        .background(.white, in: RoundedRectangle(cornerRadius: width * 0.04))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
    }
}

// MARK: - Settings / help sheet

struct SettingsView: View {
    @AppStorage("remoteFillsScreen") private var matchMacResolution = true
    @ObservedObject private var trusted = TrustedConnections.shared
    @ObservedObject var receiver: StreamReceiver
    var openKeyboard: () -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("showAnalytics") private var showAnalytics = false
    @AppStorage("showLatencyHUD") private var showLatencyHUD = false
    @AppStorage(TouchRipple.defaultsKey) private var touchRipple = true
    @AppStorage(PhoneInputMode.defaultsKey) private var inputMode = PhoneInputMode.touch.rawValue
    @AppStorage(PhoneHapticLevel.defaultsKey) private var hapticLevel = PhoneHapticLevel.standard.rawValue
    @AppStorage(MacHomeWidgetState.showScreenKey) private var showScreenInWidgets = false
    @AppStorage(PhoneHomeLayout.defaultsKey) private var storedHomeLayout = ""
    @AppStorage(ControlDeckPresence.enabledKey) private var controlDeckEnabled = ControlDeckPresence.enabledByDefault
    @AppStorage(ControlDeckAppearance.storageKey) private var controlDeckAppearance = ControlDeckAppearance.defaultAppearance
    @AppStorage(ClassicMacFinish.storageKey) private var classicMacFinish = ClassicMacFinish.defaultFinish

    // Preserve existing preferences, but expose one mutually exclusive choice.
    private var statsMode: Binding<Int> {
        Binding(get: { showAnalytics ? 2 : (showLatencyHUD ? 1 : 0) }, set: { mode in
            showAnalytics = mode == 2
            showLatencyHUD = mode == 1
        })
    }
    private var statsDescription: String {
        if showAnalytics {
            return "A detailed diagnostic panel with latency, FPS, bitrate, frame timing and graphs. Useful for troubleshooting."
        }
        if showLatencyHUD {
            return "A small corner readout of latency and FPS, with a trend graph. Tap the readout to hide it."
        }
        return "Keep your second screen clear. Latency and FPS are still available in the Mac app’s menu bar."
    }
    private var version: String {
        let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "local"
        return "\(version) (\(build))"
    }

    @State private var confirmingDisconnect = false
    @State private var disconnecting = false
    @State private var showingSharedFiles = false
    @FocusState private var editingDeviceName:Bool
    var body:some View {
        AdaptiveNavigation {
            // One native scrolling surface in every size class. Two Forms
            // side by side created independently sized/scrolling panels.
            Form {
                Section { PlanSettingsButton() }
                sessionSection
                inputSection
                HardwareInputSettingsSection(receiver: receiver)
                keyboardSection
                displaySection
                homeSection
                shortcutsSection
                widgetsSection
                helpSection
            }
            .navigationTitle(receiver.connected ? "Session controls" : "Settings")
            .navigationBarTitleDisplayMode(.inline).tint(DuoPhoneTheme.accent)
            .modifier(PhoneSettingsChrome())
            .modifier(SessionSideRail(done:{dismiss()},disconnect:{confirmingDisconnect = true},canDisconnect:!editingDeviceName && (receiver.connected || receiver.link.phase.isInTransition),disconnecting:disconnecting))
            .modifier(PadSettingsWidth())
            .toolbar {
                ToolbarItemGroup(placement:.keyboard) {
                    Spacer()
                    Button("Hide keyboard") { editingDeviceName = false }
                }
            }
            .confirmationDialog("Disconnect from your Mac?",isPresented:$confirmingDisconnect,titleVisibility:.visible) {
                Button("Disconnect",role:.destructive) {
                    disconnecting = true
                    receiver.disconnectFromSessionControls { disconnecting = false; dismiss() }
                }
                Button("Keep connected",role:.cancel) {}
            } message: { Text("Your paired Macs and preferences will stay saved.") }
            .sheet(isPresented: $showingSharedFiles, onDismiss: { receiver.clearFileTransfer() }) {
                SendToMacSheet(receiver: receiver)
            }
            .onAppear { if showAnalytics && showLatencyHUD { showLatencyHUD = false } }
        }.sessionStatusBarHidden(receiver.connected)
    }
    private var sessionSection:some View {
        Section {
            if receiver.connected,let scope = receiver.gestureProfileID,
               let peer = trusted.rememberedPeers.first(where:{scope.split(separator:":").map(String.init).contains($0.id)}) {
                Text(peer.name).font(.headline).fixedSize(horizontal:false,vertical:true)
            }
            VStack(alignment:.leading,spacing:5) {
                Label(receiver.connected ? receiver.link.phase.settingsTitle : "Not connected",systemImage:receiver.link.phase.settingsSymbol).font(.headline)
                if receiver.connected { Text(receiver.link.phase.fullLabel).font(.subheadline).foregroundStyle(.secondary) }
            }.accessibilityElement(children:.combine).accessibilityLabel(receiver.link.phase.accessibilityLabel)
            Button { showingSharedFiles = true } label: {
                Label("Send to Mac", systemImage: "square.and.arrow.up")
            }
            HStack {
                Text("This \(deviceKind)")
                DeviceNameField(focus:$editingDeviceName) { name in
                    let announced = PhoneName.current(appName:name)
                    receiver.setServiceName(announced.name,source:announced.source.rawValue)
                }.multilineTextAlignment(.trailing).accessibilityLabel("This \(deviceKind)’s device name")
            }
        } header: { Text("Session") }
    }
    private var inputSection:some View {
        Section {
            Picker("Input mode",selection:Binding(get:{receiver.macSupportsTrackpad ? inputMode : PhoneInputMode.touch.rawValue},set:{inputMode = $0})) {
                Text("Touch").tag(PhoneInputMode.touch.rawValue)
                Text("Trackpad").tag(PhoneInputMode.trackpad.rawValue).disabled(!receiver.macSupportsTrackpad)
            }.pickerStyle(.segmented).disabled(!receiver.connected)
                .onChange(of:inputMode) { _ in receiver.resetInputs() }
            if inputMode == PhoneInputMode.trackpad.rawValue && receiver.macSupportsTrackpad {
                TrackpadSpeedControl()
                NavigationLink { TrackpadGestureSettings(receiver:receiver) } label: { Label("Trackpad gestures",systemImage:"hand.draw") }
            }
        } header: { Text("Input") } footer: {
            Text(!receiver.connected ? "Connect to choose how you control your Mac." : inputMode == PhoneInputMode.trackpad.rawValue ? "Move the pointer from where it is. Tap to click; hold, then move to drag." : "Touch the desktop exactly where you want to interact.")
            if receiver.macSupportsPrivacyScreen {
                Toggle(isOn:Binding(get:{receiver.privacyScreenOn},set:{receiver.setPrivacyScreen($0)})) {
                    VStack(alignment:.leading,spacing:2) {
                        Text("Privacy Screen")
                        Text(receiver.privacyMessage ?? "Black out the Mac’s screens while you keep seeing them here. Not a lock: anyone at the Mac can turn it off.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(minHeight:44)
            }
        }
    }
    private var keyboardSection:some View {
        Section {
            HStack {
                Button {
                    controlDeckEnabled.toggle()
                } label: {
                    Text("Custom Mac keyboard & trackpad")
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
                Toggle("Custom Mac keyboard & trackpad", isOn: $controlDeckEnabled)
                    .labelsHidden()
                    .accessibilityIdentifier("custom-mac-keyboard-enabled")
            }
            Picker("Layout", selection: $controlDeckAppearance) {
                ForEach(ControlDeckAppearance.allCases, id: \.self) { style in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(style.title)
                        Text(style.summary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("desk-style-\(style.rawValue)")
                    .tag(style)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .accessibilityIdentifier("desk-style-picker")
            if controlDeckAppearance == .classicMac {
                Picker("Classic Mac finish", selection: $classicMacFinish) {
                    ForEach(ClassicMacFinish.allCases, id: \.self) { finish in
                        Text(finish.title).tag(finish)
                    }
                }
                .accessibilityIdentifier("classic-mac-finish-picker")
            }
            Button(action:openKeyboard) { Label("Show system keyboard",systemImage:"keyboard") }
                .frame(minHeight:44)
                .disabled(!receiver.connected || !receiver.macSupportsKeyboard || receiver.keyboardPresentation.focus?.allowsTyping != true)
                .accessibilityHint("Close controls and type in the focused Mac field")
            Picker("Haptics",selection:$hapticLevel) {
                ForEach(PhoneHapticLevel.allCases,id:\.rawValue) { level in Text(level.rawValue.capitalized).tag(level.rawValue) }
            }.accessibilityHint("Click and hold feedback in Touch and Trackpad")
        } header: { Text("Keyboard & Trackpad") } footer: {
            if controlDeckEnabled { Text("Open Keyboard & Trackpad from your session controls.") }
            Text(receiver.keyboardPresentation.focus?.kind == .secure ? "Secure input is protected. Use your Mac keyboard." : "The system keyboard opens when you select a supported Mac text field.")
        }
    }
    private var displaySection:some View {
        Section {
            if receiver.remoteSession && !receiver.remoteSecondDisplay {
                Toggle("Fit desktop to this device", isOn: $matchMacResolution)
                    .accessibilityHint("Use a temporary desktop that matches this screen and darken the Mac display.")
            }
            NavigationLink { PhoneArrangementView(receiver:receiver) } label: { Label("Arrange displays",systemImage:"rectangle.3.group") }
                .disabled(!receiver.connected || !receiver.macSupportsArrangement)
            ReceiverOrientationPicker()
            Toggle(isOn:$touchRipple) { Label("Show touch points",systemImage:"hand.tap") }
        } header: { Text("Display") } footer: {
            if receiver.remoteSession && !receiver.remoteSecondDisplay {
                Text("On a compatible Mac, SideExtend resizes the desktop and turns on Privacy Screen. You can turn it off from either device. If the desktop can’t resize, pinch to zoom in on the full view.")
            } else {
                Text("The picture fills the screen. If the screen shapes differ, some desktop edges are cropped.")
            }
        }
    }
    /// Changes only how Home is drawn: pairing, preferences and any session stay as they are.
    private var homeSection: some View {
        let layout = Binding(get: { PhoneHomeLayout(stored: storedHomeLayout) }, set: { storedHomeLayout = $0.rawValue })
        return Section {
            Picker(selection: layout) {
                ForEach(PhoneHomeLayout.allCases) { option in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.title)
                        Text(option.summary).font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .tag(option)
                    .accessibilityIdentifier("home-layout-\(option.rawValue)")
                }
            } label: {
                Text("Home layout")
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } header: { Text("Home layout") }
    }
    @ViewBuilder private var shortcutsSection: some View {
        if #available(iOS 16.0, *) {
            Section("Shortcuts") {
                NavigationLink {
                    QuickConnectShortcutSettings()
                } label: {
                    Label("Quick Connect", systemImage: "bolt")
                }
            }
        }
    }

    private var widgetsSection:some View {
        Section {
            Toggle(isOn:$showScreenInWidgets) { Label("Show Mac screen previews",systemImage:"photo.on.rectangle") }
                .onChange(of:showScreenInWidgets) { MacWidgetStore.shared.setScreenPreviews($0) }
        } header: { Text("Screen previews") } footer: {
            Text("Home and widgets can show a still of your desktop. Turn this off or forget the Mac to delete the saved image. Between sessions, enable Allow widget snapshots in Remote Control on your unlocked Mac. Refresh over Wi-Fi / LAN or Remote Access.")
        }
    }
    private var helpSection:some View {
        Section {
            NavigationLink("Diagnostics") { PhoneDiagnosticsView(receiver:receiver) }
            NavigationLink("Advanced settings") {
                AdvancedStreamingSettings(receiver: receiver, statsMode: statsMode, statsDescription: statsDescription)
            }
            Link(destination:macAppURL) { Label("Get the Mac app",systemImage:"arrow.down.circle") }
            NavigationLink("Privacy Policy") { PrivacyPolicyView() }
            NavigationLink("About SideExtend") {
                Form {
                    LabeledRow("Version",value:version)
                    Link("sideextend.com",destination:URL(string:"https://sideextend.com/")!)
                    Link("Source & licenses",destination:URL(string:"https://github.com/matthewjgl/duo-display")!)
                    if AppStore.isPubliclyAvailable { Link("Rate SideExtend",destination:AppStore.reviewURL) }
                }.navigationTitle("About SideExtend")
            }
        } header: { Text("Help & more") }
    }
}

private struct SessionSideRail:ViewModifier {
    var done:()->Void
    var disconnect:()->Void
    var canDisconnect:Bool
    var disconnecting:Bool
    func body(content:Content)->some View {
        content.safeAreaInset(edge:.trailing,spacing:0) {
            VStack(spacing:16) {
                Button(action:done) {
                    Image(systemName:"checkmark").font(.title3.weight(.semibold)).frame(width:48,height:48)
                        .foregroundStyle(.white).background(Color.accentColor,in:Circle())
                }.buttonStyle(.plain)
                    .accessibilityLabel("Done").accessibilityHint("Return to your display")
                if canDisconnect {
                    Button(role:.destructive,action:disconnect) {
                        Image(systemName:"xmark").font(.title3.weight(.semibold)).frame(width:48,height:48)
                            .foregroundStyle(.red).background(Color.red.opacity(0.14),in:Circle())
                    }.buttonStyle(.plain).disabled(disconnecting)
                        .accessibilityLabel("Disconnect").accessibilityHint("Ask to end this display session")
                }
            }.padding(.horizontal,UIDevice.current.userInterfaceIdiom == .pad ? 24 : 12).frame(maxHeight:.infinity)
        }.trailingRailSafeArea()
    }
}

/// A full-screen iPad Form keeps a readable column instead of spanning the glass.
private struct PadSettingsWidth:ViewModifier {
    @ViewBuilder func body(content:Content)->some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            content.frame(maxWidth:816).frame(maxWidth:.infinity)
                .background(Color(uiColor:.systemGroupedBackground).ignoresSafeArea())
        } else { content }
    }
}

// Extend only into Duo's reserved vertical rail. Ordinary iPhones keep
// their notch/home-indicator safe areas, including in landscape.
@available(iOS 27.1,*)
private struct TrailingRailSafeArea:ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var edge
    func body(content:Content)->some View {
        content.ignoresSafeArea(.container,edges:edge == .trailing ? .trailing : [])
    }
}
private extension View {
    @ViewBuilder func trailingRailSafeArea()->some View {
        if #available(iOS 27.1,*) { modifier(TrailingRailSafeArea()) }
        else { self }
    }
}

private struct PhoneSettingsChrome:ViewModifier {
    @ViewBuilder func body(content:Content) -> some View {
        if #available(iOS 16,*) {
            content.toolbar(.visible,for:.navigationBar)
                .toolbarBackground(.visible,for:.navigationBar)
        } else { content.navigationBarHidden(false) }
    }
}

struct PhoneDiagnosticsView:View {
    @ObservedObject var receiver:StreamReceiver
    var body:some View {
        Form {
            Section("Connection") { PhoneDiagnosticsContent(receiver:receiver) }
            if receiver.videoSize != .zero {
                Section("Stream") {
                    LabeledRow("Resolution",value:"\(Int(receiver.videoSize.width)) × \(Int(receiver.videoSize.height))")
                    LabeledRow("Frame rate",value:"\(receiver.fps) FPS")
                    Text(receiver.trackpadTimingSummary).font(.caption)
                }
            }
            Section { TrustedMacManagement() }
        }.navigationTitle("Diagnostics")
    }
}
private struct PhoneDiagnosticsContent:View {
    @ObservedObject var receiver:StreamReceiver
    @ObservedObject private var trusted = TrustedConnections.shared
    @ObservedObject private var pairing = PairingDiscovery.shared
    @ObservedObject private var remote = RemoteAccessClient.shared
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Text(receiver.status)
            Text(trusted.status)
            Text(pairing.status)
            Text(receiver.discoveryDiagnostic)
            Text(trusted.browserDiagnostic)
            Text(remote.wifiDiagnostic)
            Text(pairing.diagnostics)
            Text("No devices found does not by itself mean permission was denied.")
            Button("Open Local Network settings") {
                if let url = URL(string:UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }.frame(minHeight:44)
            NavigationLink("Connection log") { DiagnosticsLogView() }
        }.font(.caption).textSelection(.enabled).padding(.vertical,8)
    }
}
private struct TrustedMacManagement:View {
    @ObservedObject private var trusted = TrustedConnections.shared
    @State private var pending:TrustedPeerRegistry.Record?
    var body:some View {
        DisclosureGroup("Paired Macs") {
            ForEach(trusted.rememberedPeers) { peer in
                HStack { Text(peer.name);Spacer();Button("Forget",role:.destructive) { pending = peer }.frame(minHeight:44) }
            }
            Text("Forgetting a Mac removes its pairing key. You will need to approve matching codes again.").font(.footnote)
        }
        .confirmationDialog("Forget this Mac?",isPresented:Binding(get:{pending != nil},set:{if !$0 { pending = nil }}),titleVisibility:.visible) {
            Button("Forget Mac",role:.destructive) { if let peer = pending { trusted.revoke(peer.id) };pending = nil }
            Button("Cancel",role:.cancel) { pending = nil }
        }
    }
}


struct DuoRenderingSettings: View {
    @AppStorage("metalRenderer") private var metalRenderer = StreamReceiver.metalRendererDefault
    @AppStorage(MetalVideoRenderer.drawableCountKey) private var metalDrawables = 2

    private var renderer: Binding<Int> {
        Binding(get: { metalRenderer ? 0 : 1 }, set: { metalRenderer = $0 == 0 })
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Start with the default settings. Change these only if the picture needs a little help.")
                    .font(.subheadline).foregroundStyle(.secondary)
                DuoSettingsCard("Video renderer") {
                    Picker("Video renderer", selection: renderer) {
                        Text("Metal").tag(0)
                        Text("iOS player").tag(1)
                    }.pickerStyle(.segmented)
                    if metalRenderer {
                        Text("Metal draws decoded video frames directly. This is SideExtend’s default renderer.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("The iOS player lets the system present the video. Try it if Metal shows a blank picture or unstable playback.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if metalRenderer {
                    DuoSettingsCard("Frame buffering") {
                        Picker("Frame buffering", selection: $metalDrawables) {
                            Text("2 buffers").tag(2)
                            Text("3 buffers").tag(3)
                        }.pickerStyle(.segmented)
                        Text("2 buffers keep a smaller pool of frames available for drawing. This is the current default.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text("3 buffers give the renderer an extra frame to work with. This may smooth uneven playback, but can add delay.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text("The best choice depends on your device. Changing either setting restarts the video view.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(20).frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Advanced video")
        .navigationBarTitleDisplayMode(.inline)
    }
}


extension View {
    @ViewBuilder
    fileprivate func hideReceiverNavigation(immersive: Bool) -> some View {
        if #available(iOS 16, *) {
            toolbar(.hidden, for: .navigationBar)
                .sessionStatusBarHidden(immersive)
                .systemOverlaysHidden(immersive)
        } else {
            navigationBarHidden(true).sessionStatusBarHidden(immersive)
        }
    }

    @ViewBuilder
    fileprivate func sessionStatusBarHidden(_ hidden: Bool) -> some View {
        if #available(iOS 27, *) {
            toolbarVisibility(hidden ? .hidden : .automatic, for: .statusBar)
        } else {
            statusBarHidden(hidden)
        }
    }
}

/// `NavigationStack` where it exists (iOS 16), a single-column
/// `NavigationView` on the iOS 15 floor. Both sheets here are one level deep,
/// so the two behave the same; this keeps the modern API where it is available.
struct AdaptiveNavigation<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        if #available(iOS 16, *) {
            NavigationStack { content() }
        } else {
            NavigationView { content() }
                .navigationViewStyle(.stack)
        }
    }
}

/// `LabeledContent` where it exists (iOS 16, with its VoiceOver pairing of
/// label and value); the equivalent HStack on the iOS 15 floor.
struct LabeledRow: View {
    let title: String
    let value: String
    init(_ title: String, value: String) { self.title = title; self.value = value }
    var body: some View {
        if #available(iOS 16, *) {
            LabeledContent(title, value: value)
        } else {
            HStack {
                Text(title)
                Spacer()
                Text(value)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

extension View {
    /// Hide the home indicator while streaming. `persistentSystemOverlays`
    /// is iOS 16; on iOS 15 the indicator simply stays, which is what the
    /// app did before it existed.
    @ViewBuilder
    func systemOverlaysHidden(_ hidden: Bool) -> some View {
        if #available(iOS 16, *) {
            persistentSystemOverlays(hidden ? .hidden : .automatic)
        } else {
            self
        }
    }
}

/// The device-name editor, deliberately kept out of any high-frequency
/// @ObservedObject so streaming updates can't rebuild it and steal focus.
private struct DeviceNameField: View {
    @AppStorage("deviceName") private var deviceName = ""
    let focus:FocusState<Bool>.Binding
    let onChange: (String) -> Void

    var body: some View {
        TextField("Device name", text: $deviceName,
                  prompt: Text(PhoneName.personalizedSystemName ?? "Automatic"))
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
            .focused(focus)
            .onChange(of: deviceName) { name in onChange(name) }
    }
}

// MARK: - Model

@MainActor
final class ReceiverModel: ObservableObject {
    let remoteViewport = RemoteViewportState()
    let streamBridge = SessionStreamBridge()
    let receiver: StreamReceiver
    private let decodesHEVC: Bool
    private var started = false
    private var cancellables = Set<AnyCancellable>()

    init() {
        // Offer HEVC wherever the hardware decodes it (A9 and later; the A8/A8X
        // iPads stay on H.264). Panels here fit H.264's raster anyway, so HEVC
        // buys quality per bit, which matters most over WiFi.
        var decodesHEVC = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        #if DEBUG
        // The simulator has no hardware decoder; -forceHEVCOffer YES exercises
        // the HEVC receive path there with software decode.
        if UserDefaults.standard.bool(forKey: "forceHEVCOffer") { decodesHEVC = true }
        #endif
        self.decodesHEVC = decodesHEVC
        receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(),
                                  deviceKind: deviceKind,
                                  fallbackServiceName: UIDevice.current.name)
        receiver.setRemoteDisplayMatching(UserDefaults.standard.object(forKey: "remoteFillsScreen") as? Bool ?? true)
        // Seed with the whole screen in landscape; the view replaces it with
        // its window size on first layout, before any Mac connects.
        let native = UIScreen.main.nativeBounds.size   // portrait pixels
        applyPanel(pixelsWide: Int(max(native.width, native.height)),
                   pixelsHigh: Int(min(native.width, native.height)),
                   scale: Double(UIScreen.main.nativeScale),
                   displayMaxFrameRate: UIScreen.main.maximumFramesPerSecond)
        if let budget = DecodeBudget.maxPixelsPerSecond(model: DecodeBudget.currentModel) {
            receiver.setDecodeBudget(maxPixelsPerSecond: budget)
        }
        let announced = PhoneName.current()
        receiver.setInitialName(announced.name, source: announced.source.rawValue)
        #if DEBUG
        // Simulator UI harness: offline before anything can start a listener.
        if UserDefaults.standard.string(forKey: "DuoPreviewLink") != nil { receiver.debugGoOffline() }
        #endif
        receiver.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        bindSessionAccess()
    }

    private func bindSessionAccess() {
        let access = SessionAccess.shared
        receiver.requestSessionAccess = { access.requestSession() }
        access.$status.map(\.allowsSession).removeDuplicates().sink { [weak receiver] allowed in
            guard let receiver else { return }
            receiver.setSessionsAllowed(allowed)
            guard !allowed else { return }
            let trusted = TrustedConnections.shared
            let pending = trusted.connecting || trusted.awaitingPairedMac != nil
            guard pending || receiver.connected || receiver.link.phase.isInTransition
                    || RemoteAccessClient.shared.ownsSession else { return }
            if pending { trusted.cancel() }
            receiver.disconnectFromSessionControls {}
            access.showPlans.send()
        }.store(in: &cancellables)

        // Video needs a first frame, Trackpad needs a negotiated input session.
        // Keep accounting independent of which view or sheet is on the screen.
        Publishers.CombineLatest4(receiver.$connected, receiver.$link, receiver.$videoSize, receiver.$trackpadOnlySessionID)
            .map { connected, link, size, trackpadID in
                connected && (trackpadID != nil || (link.phase.isStreaming && size != .zero))
            }
            .removeDuplicates()
            .sink { access.session($0) }
            .store(in: &cancellables)
        if !isOfflineUIPreview { access.start() }
    }

    #if DEBUG
    /// `-DuoPreviewLink usb|wifi|unplug|plugin|nowifi|usbfail` (optionally
    /// `-DuoPreviewSteps N`) runs the simulator UI harness instead of
    /// listening. DEBUG builds only.
    func runPreviewScenarioIfRequested() -> Bool {
        guard let name = UserDefaults.standard.string(forKey: "DuoPreviewLink") else { return false }
        // Launch arguments arrive as strings; integer(forKey:) parses them.
        let rawSteps = UserDefaults.standard.integer(forKey: "DuoPreviewSteps")
        let steps: Int? = rawSteps > 0 ? rawSteps : nil
        let native = UIScreen.main.bounds.size
        receiver.debugRunLinkScenario(name, steps: steps, panel: native)
        return true
    }
    #endif

    /// Re-announce the name if the Settings name became available or changed.
    func refreshAnnouncedName() {
        let announced = PhoneName.current()
        receiver.setServiceName(announced.name, source: announced.source.rawValue)
    }

    /// The window this app renders into, kept to re-read on activation.
    private weak var panelWindow: UIWindow?
    /// The Control Deck's video area in points, announced instead of the
    /// window while the deck shows, so the Mac matches what is on screen.
    private var deckVideoArea: CGSize?

    func setDeckVideoArea(_ size: CGSize?) {
        let area = size.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        guard area != deckVideoArea else { return }
        deckVideoArea = area
        if let panelWindow { updatePanel(window: panelWindow) }
    }

    /// Announce the window this app renders into. A rotation, a fold or
    /// unfold (iPhone Duo) and a multitasking resize all land here, so the
    /// Mac always builds its virtual display for what is on screen.
    func updatePanel(window: UIWindow) {
        panelWindow = window
        // The window's own screen: an iPhone Duo's outer and inner screens
        // differ in size, and may in refresh rate. nativeScale, not scale:
        // the Plus phones render at 3x and downsample, and the Mac should
        // size for the pixels the panel actually has.
        // A background scene is laid out for the app switcher's snapshot,
        // possibly in another orientation; nobody sees it, so the Mac keeps
        // its desktop. sceneDidActivate re-reads the window on return.
        guard let scene = window.windowScene,
              scene.activationState != .background,
              scene.activationState != .unattached else { return }
        let screen = scene.screen
        let windowSize: CGSize
        if #available(iOS 26.0, *) {
            let sceneSize = scene.effectiveGeometry.coordinateSpace.bounds.size
            windowSize = sceneSize.width > 0 && sceneSize.height > 0 ? sceneSize : window.bounds.size
        } else {
            windowSize = window.bounds.size
        }
        guard let panel = ReceiverPanelGeometry(window: deckVideoArea ?? windowSize,
                                                screen: screen.bounds.size,
                                                nativePixels: screen.nativeBounds.size,
                                                nativeScale: screen.nativeScale)
        else { return }
        applyPanel(pixelsWide: panel.pixelsWide, pixelsHigh: panel.pixelsHigh,
                   scale: panel.scale, displayMaxFrameRate: screen.maximumFramesPerSecond)
    }

    func displayModeDidChange(_ screen: UIScreen) {
        guard let panelWindow, panelWindow.windowScene?.screen === screen else { return }
        updatePanel(window: panelWindow)
    }

    private func applyPanel(pixelsWide w: Int, pixelsHigh h: Int, scale: Double,
                            displayMaxFrameRate: Int) {
        // HEVC is bounded by the window in either orientation, so a large
        // mirrored Mac display is scaled to what this window can show
        // instead of sent in full.
        let longSide = max(w, h)
        let limitsChanged = receiver.setDecodeLimits(
            maxEncodeWide: nil, maxEncodeHigh: nil,
            hevc: decodesHEVC
                ? VideoCapability(codec: "hevc", maxWidth: longSide, maxHeight: longSide,
                                  maxFrameRate: 60)
                : nil)
        receiver.setPanel(pixelsWide: w, pixelsHigh: h, scale: scale,
                          displayMaxFrameRate: displayMaxFrameRate,
                          limitsChanged: limitsChanged)
        #if DEBUG
        // `-DuoUIPreviewMatchMac YES`: the offline fixture behaves like a Mac
        // that matched its resolution to the announced panel.
        if receiver.debugOffline, UserDefaults.standard.bool(forKey: "DuoUIPreviewMatchMac") {
            receiver.videoSize = CGSize(width: w, height: h)
        }
        #endif
    }

    var isOfflineUIPreview: Bool {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "DuoUIPreviewHome") != nil ||
            UserDefaults.standard.bool(forKey: "DuoUIPreviewConnected")
        #else
        return false
        #endif
    }

    func start() {
        #if DEBUG
        if isOfflineUIPreview {
            receiver.debugGoOffline()
            if UserDefaults.standard.bool(forKey: "DuoUIPreviewConnected") {
                receiver.debugConfigureUIControls()
                if ControlDeckPreviewFixture.enabled { receiver.debugSetMacApps(ControlDeckPreviewFixture.apps()) }
                receiver.live.fps = 60
                receiver.live.latencyMs = 24
                receiver.perf.fps = 60
                receiver.perf.photonP50 = 24
                receiver.perf.mbps = 18.6
            }
            return
        }
        #endif
        guard !started else { return }
        started = true
        #if DEBUG
        if runPreviewScenarioIfRequested() { return }   // harness: no listener
        #endif
        receiver.start(port: 9000)
    }

    // MARK: - Lock vs app switch vs app quit

    // A plain app switch keeps the session (and the Mac's virtual display,
    // and therefore the user's window arrangement) alive INDEFINITELY. The
    // assertion buys ~30s of live pings; after iOS suspends us the kernel
    // still accepts the Mac's redials, so the session survives untouched
    // until we return. Only a device lock (deliberate "screen off") or the
    // app being quit ends the session. Known hole: a lock that happens
    // after we're already suspended is undetectable — no code runs and the
    // kernel behaves identically — so the display stays up until the user
    // returns or the app dies.
    private var backgroundToken: UIBackgroundTaskIdentifier = .invalid

    /// The Mac of a live Control Desktop session, not Second Display or Trackpad.
    var desktopSessionMac: String? {
        let remote = RemoteAccessClient.shared
        guard remote.activeMode == .desktop, case .connected = remote.phase, receiver.remoteSession,
              !receiver.remoteSecondDisplay, receiver.trackpadOnlySessionID == nil, receiver.videoSize != .zero else { return nil }
        return remote.activeMacID
    }

    /// Hands the frame on screen to the widgets. No pixel is read unless the
    /// person opted in and this Control Desktop session is with the Mac the
    /// widgets show. `endedSession` is the Mac of a session that just ended.
    func captureWidgetPreview(endedSession: String? = nil) {
        let store = MacWidgetStore.shared
        guard let job = store.begin(sessionMac: endedSession ?? self.desktopSessionMac),
              let frame = streamBridge.captureFrame() else { return }
        store.submit(frame, for: job)
    }

    /// A widget's Refresh link: the same request as Home's refresh button,
    /// for the Mac the link names, told back in the widget's words.
    func refreshWidgetPreview(from url: URL) async -> String? {
        guard !isOfflineUIPreview, let state = MacWidgetStore.shared.stored,
              state.action(for: url, selectedPeer: state.peerID) == .refreshSnapshot else { return nil }
        switch await refreshScreenPreview(for: state.peerID) {
        case .updated: return "Your Home Screen widget has a new preview."
        case .current: return "The widget already has a recent preview."
        case .busy, .cancelled: return nil
        case .failed(let failure): return failure.message
        }
    }

    /// Logs where each refresh ended, never the picture: neither side kept any
    /// record of Refresh, so a failed one could not be diagnosed.
    func refreshScreenPreview(for peer: String) async -> MacPreviewRefreshResult {
        let started = ProcessInfo.processInfo.systemUptime
        Log.info("preview refresh: started (\(desktopSessionMac == peer ? "frame from this desktop session" : "ask the Mac for a capture"))")
        let result = await performScreenPreviewRefresh(for: peer)
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        switch result {
        case .failed(let failure): Log.info("preview refresh: failed after \(ms) ms — \(failure.kind.headline): \(failure.message)")
        default: Log.info("preview refresh: \(result) after \(ms) ms")
        }
        return result
    }

    private func performScreenPreviewRefresh(for peer: String) async -> MacPreviewRefreshResult {
        let store = MacWidgetStore.shared
        let trusted = TrustedConnections.shared
        guard !isOfflineUIPreview, UIApplication.shared.isProtectedDataAvailable,
              !TrustedPeerRegistry.isRevoked(peer) else { return .cancelled }
        func stillSelected() -> Bool {
            let selection = UserDefaults.standard.string(forKey: "duo.selectedPairedMac")
            let peers = trusted.rememberedPeers
            return (peers.first { $0.id == selection } ?? peers.first)?.id == peer && store.stored?.peerID == peer
        }
        guard stillSelected(), let state = store.stored else {
            return .failed(.init("Select the paired Mac in SideExtend, then try refreshing again.", kind: .notSelected))
        }
        let job: MacWidgetStore.Job
        switch store.beginRefresh(for: peer, token: state.token) {
        case .cached: return .current
        case .busy: return .busy
        case .unavailable:
            return .failed(.init("Turn on Show Mac screen previews in SideExtend Settings.", kind: .previewsOff))
        case .ready(let started): job = started
        }
        defer { store.finishRefresh(job) }

        do {
            let snapshot: MacWidgetSnapshot
            if desktopSessionMac == peer {
                guard !receiver.privacyScreenOn, let frame = streamBridge.captureFrame() else {
                    return .failed(.init("There isn’t a shareable frame in this desktop session. Turn off Privacy Screen if it’s on and try again once video is visible.",
                                         kind: .privacyScreen))
                }
                let capturedAt = Date()
                let jpeg = await withCheckedContinuation { continuation in
                    MacWidgetStore.backgroundEncoder(frame) { continuation.resume(returning: $0) }
                }
                guard desktopSessionMac == peer, !receiver.privacyScreenOn,
                      let jpeg, let current = MacWidgetSnapshot(jpeg: jpeg, capturedAt: capturedAt) else {
                    return .failed(.init("The desktop preview changed. Try refreshing again.", kind: .changed))
                }
                snapshot = current
            } else {
                snapshot = try await RemoteAccessClient.shared.requestScreenSnapshot(for: peer)
            }
            guard !Task.isCancelled, UIApplication.shared.isProtectedDataAvailable, stillSelected(),
                  !TrustedPeerRegistry.isRevoked(peer) else { return .cancelled }
            return store.finishRefresh(job, snapshot: snapshot)
                ? .updated : .failed(.init("The preview changed while refreshing. Try again.", kind: .changed))
        } catch let failure as MacWidgetSnapshot.Failure {
            return .failed(failure)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(.init("Couldn’t refresh the screen preview. Keep SideExtend open on your Mac and try again.",
                                 kind: .failed))
        }
    }

    func sceneDidBackground() {
        captureWidgetPreview()
        // Known limitation: lock detection rides the protected-data signal,
        // which only fires when a passcode is set AND "Require Passcode" is
        // Immediately (the Face ID default). Other configurations make a
        // lock indistinguishable from an app switch, so those keep the
        // session like a backgrounded app would.
        if !UIApplication.shared.isProtectedDataAvailable {
            // Backgrounded because the device locked, not an app switch.
            Log.info("backgrounded by device lock — sleeping now")
            goToSleep()
            return
        }
        Log.info("app switched away — keeping the session, rendering paused")
        beginBackgroundAssertion()
        receiver.setRenderingPaused(true)
    }

    func sceneDidActivate() {
        endBackgroundAssertion()
        receiver.setRenderingPaused(false)
        // A fold while the app was in the background: announce the screen it
        // came back on before a redialing Mac rebuilds for the old one.
        if let panelWindow { updatePanel(window: panelWindow) }
        receiver.ensureListening()
    }

    func deviceWillLock() {
        Log.info("device locking — sleeping now")
        captureWidgetPreview()
        RemoteAccessClient.shared.endForSleep()
        goToSleep()
    }

    /// Unlock arrives via the protected-data notification, which also fires
    /// when the user unlocks into ANOTHER app while we sit in the background
    /// — don't re-arm the listener or unpause rendering off-screen there;
    /// the real return still comes through scenePhase.
    func deviceDidUnlock() {
        guard UIApplication.shared.applicationState == .active else {
            Log.info("unlocked while backgrounded — staying dormant")
            return
        }
        sceneDidActivate()
    }

    /// User swiped the app away (or iOS terminates us while still running):
    /// ~5s of runtime remain, plenty for the "closing" goodbye that lets the
    /// Mac end the session immediately instead of after its silence grace.
    func appWillTerminate() {
        Log.info("app terminating — closing session")
        captureWidgetPreview()
        RemoteAccessClient.shared.endForSleep()
        receiver.shutDown()
    }

    private func goToSleep() {
        receiver.enterSleep { [weak self] in
            DispatchQueue.main.async { self?.endBackgroundAssertion() }
        }
    }

    private func beginBackgroundAssertion() {
        guard backgroundToken == .invalid else { return }
        backgroundToken = UIApplication.shared.beginBackgroundTask { [weak self] in
            // Suspension takes us now; the session stays up by design (the
            // kernel keeps accepting for us) — just release the assertion.
            self?.endBackgroundAssertion()
        }
    }

    private func endBackgroundAssertion() {
        guard backgroundToken != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundToken)
        backgroundToken = .invalid
    }
}

// MARK: - Touch sampling

extension UIEvent {
    /// Every position UIKit recorded for `touch` in this update, oldest first.
    ///
    /// The panel samples faster than UIKit delivers, so a single `touchesMoved`
    /// stands for several real positions. This batch is that whole history and
    /// its *last* entry is `touch` itself, so forward the list as it comes:
    /// sending `touch` alongside it puts the newest sample ahead of its own
    /// history and emits it twice, which reads as backtracking on fast strokes.
    /// Falls back to the touch alone when UIKit coalesced nothing.
    func samples(for touch: UITouch) -> [UITouch] {
        let batch = coalescedTouches(for: touch) ?? []
        return batch.isEmpty ? [touch] : batch
    }
}

// MARK: - Window size

/// Reports the window it sits in when attached and on every layout. It
/// fills the root view, so a rotation, a fold or a multitasking resize lays
/// it out; reports of an unchanged window cost nothing (setPanel ignores
/// them).
private struct WindowObserver: UIViewRepresentable {
    let onLayout: (UIWindow) -> Void

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.isUserInteractionEnabled = false
        view.onLayout = onLayout
        return view
    }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.onLayout = onLayout
    }

    final class ObserverView: UIView {
        var onLayout: ((UIWindow) -> Void)?
        private weak var observedScene: UIWindowScene?
        private var geometryObservation: NSKeyValueObservation?
        private var reportScheduled = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observeScene()
            scheduleReport()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            observeScene()
            scheduleReport()
        }

        private func observeScene() {
            let scene = window?.windowScene
            guard observedScene !== scene else { return }
            geometryObservation = nil
            observedScene = scene
            if #available(iOS 26.0, *), let scene {
                geometryObservation = scene.observe(\.effectiveGeometry) { [weak self] _, _ in
                    DispatchQueue.main.async { self?.scheduleReport() }
                }
            }
        }

        private func scheduleReport() {
            guard !reportScheduled else { return }
            reportScheduled = true
            // Read the settled geometry after UIKit has resized the window.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reportScheduled = false
                if let window = self.window { self.onLayout?(window) }
            }
        }
    }
}

// MARK: - Video layer host view

/// UIView whose backing layer is the AVSampleBufferDisplayLayer.
/// Forwards touches as normalized video-space coordinates (touchscreen mode).
struct VideoLayerView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer
    let receiver: StreamReceiver
    let useMetal: Bool
    let inputMode: PhoneInputMode
    let inputEnabled: Bool
    /// The Control Deck keeps the desktop above its own keyboard: never zoom for a
    /// software keyboard there (it would shrink/zoom the picture twice).
    var keyboardZoom = true
    var remoteViewport = RemoteViewportState()
    var stream: SessionStreamBridge?

    func makeUIView(context: Context) -> VideoView {
        let view = VideoView()
        stream?.view = view
        view.backgroundColor = .black
        view.clipsToBounds = true   // a held frame can be larger than a folded screen
        view.isMultipleTouchEnabled = true
        view.receiver = receiver
        view.remoteViewport = remoteViewport

        Log.info("video view: metal=\(useMetal)")
        if useMetal, let renderer = MetalVideoRenderer() {
            Log.info("metal renderer active")
            view.metalRenderer = renderer
            view.layer.addSublayer(renderer.metalLayer)
            receiver.onDecodedFrame = { [weak renderer] pixelBuffer, captureMs in
                renderer?.render(pixelBuffer, captureMs: captureMs)
            }
            renderer.onPresented = { [weak receiver] presentedTime, captureMs in
                receiver?.recordPresented(presentedTime: presentedTime, captureMs: captureMs)
            }
        } else {
            receiver.onDecodedFrame = nil   // route frames back to AVSBDL
            // The previous raster can still be on screen when the format updates.
            displayLayer.videoGravity = .resizeAspectFill
            displayLayer.frame = view.bounds
            view.layer.addSublayer(displayLayer)
        }

        view.inputEngine.normalize = { [weak view] point in view?.normalized(point) }
        view.inputEngine.onPencil = { [weak receiver] phase, x, y, pressure, azimuth, altitude in
            receiver?.sendPencil(phase: phase, x: x, y: y,
                                 pressure: pressure, azimuth: azimuth,
                                 altitude: altitude)
        }
        view.inputEngine.onProximity = { [weak receiver] entering, x, y in
            receiver?.sendProximity(entering: entering, x: x, y: y)
        }
        view.inputEngine.install(on: view)

        let pan = UIPanGestureRecognizer(target: view, action: #selector(VideoView.didTwoFingerPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = view
        view.addGestureRecognizer(pan)
        view.directPan = pan
        let secondary = UITapGestureRecognizer(target:view,action:#selector(VideoView.didSecondaryTap(_:)))
        secondary.numberOfTouchesRequired = 2;secondary.require(toFail:pan)
        view.addGestureRecognizer(secondary);view.directSecondary = secondary
        view.installKeyboardViewportGestures()
        view.keyboardZoomAllowed = keyboardZoom
        view.configureInput(mode: inputMode, enabled: inputEnabled)

        // Local cursor echo: position updates ride the ~2ms control path
        // instead of the ~30ms video path, so the pointer feels native.
        receiver.onCursor = { [weak view] x, y, visible, localTrackpadMove in
            view?.moveCursor(x: x, y: y, visible: visible, localTrackpadMove: localTrackpadMove)
        }
        receiver.onCursorImage = { [weak view] image, anchor, normSize in
            view?.setCursorSprite(image, anchor: anchor, normSize: normSize)
        }
        // Replay the sprite/position that arrived before this view existed
        // (first frames land after the connect-time sprite) or that the
        // previous view held (metal-renderer toggle rebuilds the view tree).
        if let sprite = receiver.cursorSprite {
            view.setCursorSprite(sprite.image, anchor: sprite.anchor, normSize: sprite.normSize)
        }
        let state = receiver.cursorState
        view.moveCursor(x: state.x, y: state.y, visible: state.visible)
        return view
    }

    func updateUIView(_ uiView: VideoView, context: Context) {
        // videoSize arrives after the format description — re-fit the layers.
        uiView.keyboardZoomAllowed = keyboardZoom
        uiView.configureInput(mode: inputMode, enabled: inputEnabled)
        uiView.refreshKeyboardViewport()
        uiView.setNeedsLayout()
    }
    static func dismantleUIView(_ view: VideoView, coordinator: ()) { view.cancelActiveInput() }

    final class VideoView: UIView, UIGestureRecognizerDelegate {
        weak var receiver: StreamReceiver?
        var metalRenderer: MetalVideoRenderer?
        let inputEngine = InputCaptureEngine()
        var directPan: UIPanGestureRecognizer?
        var directSecondary:UITapGestureRecognizer?
        private var keyboardZoom = KeyboardZoomViewport()
        var remoteViewport = RemoteViewportState()
        private let localViewport = RemoteViewportState()
        private var viewportSessionID: Data?
        private var desktopViewport: RemoteViewportState { viewportSessionID == nil ? localViewport : remoteViewport }
        private var lastPinchCenter: CGPoint?
        private var zoomingForKeyboard = false
        var keyboardZoomAllowed = true
        private var softwareKeyboardVisible = false
        private var zoomFocusToken:String?
        private var keyboardObserver:NSObjectProtocol?
        private var keyboardTransitionUntil:Double = 0
        private var zoomPinch:UIPinchGestureRecognizer?
        private var zoomPan:UIPanGestureRecognizer?
        private var localViewportTouches = false
        private var twoFingerIntent = TwoFingerIntent()
        private var canPanDesktopViewport: Bool {
            guard let video = receiver?.videoSize else { return false }
            return desktopViewport.canPan(video: video, content: videoPicture, in: bounds)
        }
        func installKeyboardViewportGestures() {
            let pinch = UIPinchGestureRecognizer(target:self,action:#selector(pinchViewport(_:)))
            pinch.cancelsTouchesInView = false
            let pan = UIPanGestureRecognizer(target:self,action:#selector(panViewport(_:)))
            pan.minimumNumberOfTouches = 2;pan.maximumNumberOfTouches = 2
            pan.cancelsTouchesInView = false
            for recognizer in [pinch,pan] { recognizer.delegate = self;recognizer.isEnabled = false;addGestureRecognizer(recognizer) }
            zoomPinch = pinch;zoomPan = pan
            keyboardObserver = NotificationCenter.default.addObserver(forName:UIResponder.keyboardWillChangeFrameNotification,object:nil,queue:.main) { [weak self] notification in
                guard let self,let window = self.window,let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                let frame = window.convert(end,from:window.screen.coordinateSpace)
                self.keyboardTransitionUntil = ProcessInfo.processInfo.systemUptime+0.7
                self.softwareKeyboardVisible = window.bounds.intersection(frame).height > 100
                self.refreshKeyboardViewport()
            }
        }
        deinit { if let keyboardObserver { NotificationCenter.default.removeObserver(keyboardObserver) } }
        func refreshKeyboardViewport() {
            let active = keyboardZoomAllowed && softwareKeyboardVisible && receiver?.keyboardPresentation.presented == true
            let remoteID = receiver?.remoteSessionID
            if remoteID != viewportSessionID {
                viewportSessionID = remoteID
                lastPinchCenter = nil
                localViewportTouches = false
            }
            remoteViewport.prepare(session: remoteID, fitDesktop: receiver?.remoteSecondDisplay == false)
            let token = receiver?.keyboardPresentation.focus?.token
            if active != zoomingForKeyboard || (active && token != zoomFocusToken && receiver?.keyboardPresentation.pointerHeld != true) {
                cancelForViewportChange()
                if active {
                    keyboardZoom.focus(receiver?.keyboardPresentation.focus?.region, fallback: cursorNorm, content: videoPicture)
                }
                zoomingForKeyboard = active;zoomFocusToken = active ? token : nil
                // Keyboard resizing is local, not a display topology change.
                settledBounds = .zero;releaseHold()
            }
            zoomPinch?.isEnabled = acceptsInput
            zoomPan?.isEnabled = acceptsInput
            directPan?.cancelsTouchesInView = false
            directPan?.isEnabled = !active && mode == .touch && acceptsInput
            directSecondary?.isEnabled = !active && mode == .touch && acceptsInput
            setNeedsLayout()
        }
        func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,shouldRecognizeSimultaneouslyWith other:UIGestureRecognizer)->Bool {
            if gestureRecognizer === zoomPinch { return other === zoomPan || other === directPan }
            if other === zoomPinch { return gestureRecognizer === zoomPan || gestureRecognizer === directPan }
            return false
        }
        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === zoomPan { return zoomingForKeyboard || (mode == .touch && canPanDesktopViewport) }
            if gestureRecognizer === directPan { return !canPanDesktopViewport && !localViewportTouches }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        @objc private func pinchViewport(_ recognizer:UIPinchGestureRecognizer) {
            guard let video = receiver?.videoSize else { return }
            let center = recognizer.location(in: self)
            if zoomingForKeyboard {
                let picture = KeyboardZoomViewport.pictureSize(video: video, content: videoPicture)
                keyboardZoom.pinch(recognizer.scale, at: center, video: picture, in: bounds)
            } else {
                switch recognizer.state {
                case .began, .changed:
                    // A scroll's spread wobble begins this recognizer too. Its scale
                    // keeps accumulating until the contact is decided as a zoom.
                    guard twoFingerIntent.kind == .zoom else { return }
                    if lastPinchCenter == nil {
                        if !localViewportTouches { cancelActiveInput() }
                        localViewportTouches = true
                    }
                    desktopViewport.pinch(recognizer.scale, from: lastPinchCenter ?? center, to: center,
                                          video: video, content: videoPicture, in: bounds)
                    lastPinchCenter = center
                default: lastPinchCenter = nil
                }
            }
            recognizer.scale = 1;setNeedsLayout()
        }
        @objc private func panViewport(_ recognizer:UIPanGestureRecognizer) {
            let delta = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            guard let video = receiver?.videoSize else { return }
            switch recognizer.state {
            case .began, .changed:
                if zoomingForKeyboard {
                    let picture = KeyboardZoomViewport.pictureSize(video: video, content: videoPicture)
                    keyboardZoom.pan(delta, video: picture, in: bounds)
                } else if canPanDesktopViewport, lastPinchCenter == nil {
                    if !localViewportTouches { cancelActiveInput(); localViewportTouches = true }
                    desktopViewport.pan(delta, video: video, content: videoPicture, in: bounds)
                }
                setNeedsLayout()
            default: break
            }
        }
        private var mode: PhoneInputMode = .touch
        private var acceptsInput = true
        private var trackpad = TrackpadGestureState()
        private var trackpadTouches: [ObjectIdentifier: UITouch] = [:]
        private var trackpadHold: DispatchWorkItem?
        private var contactGate = PointerContactGate()
        private var blockedUntilLift: Bool { contactGate.waitingForLift }
        private var hasActiveInput: Bool {
            trackpad.contactCount > 0 || downSent || pendingDown != nil || twoFingerActive || inputEngine.hasActivePen
        }
        private func cancelForViewportChange() {
            // On a folded device the video can resize independently of the Desk pad.
            if hasActiveInput { cancelActiveInput(waitForLift: true) }
        }
        private var inputBounds = CGRect.zero
        private var framedVideo: CGRect?
        private var framedPicture = DisplayViewMapping.unit
        // The streamed desktop is not a UIKit text editor. Opt this surface
        // out of the public three-finger editing HUD in Trackpad mode; actual
        // keyboard editors and system edge/home gestures keep their behavior.
        override var editingInteractionConfiguration:UIEditingInteractionConfiguration {
            mode == .trackpad ? .none : .default
        }

        func configureInput(mode: PhoneInputMode, enabled: Bool) {
            guard self.mode != mode || acceptsInput != enabled else { return }
            cancelActiveInput(waitForLift: true)
            self.mode = mode; acceptsInput = enabled
            directPan?.isEnabled = mode == .touch && enabled
            directSecondary?.isEnabled = mode == .touch && enabled
            refreshKeyboardViewport()
        }
        func cancelActiveInput(waitForLift: Bool = false) {
            if waitForLift {
                contactGate.cancel(contactsAreDown: hasActiveInput)
            }
            trackpadHold?.cancel(); trackpadHold = nil
            for command in trackpad.cancel() { receiver?.sendTrackpad(command) }
            trackpadTouches.removeAll(); discardPendingDown(); twoFingerActive = false
            inputEngine.cancel()
            receiver?.resetInputs()
        }
        private func trackpadTouchesChanged(_ phase: String, _ touches: Set<UITouch>, _ event: UIEvent?) {
            for touch in touches {
                if phase == "ended" || phase == "cancelled" { trackpadTouches.removeValue(forKey: ObjectIdentifier(touch)) }
                else if phase == "began" { trackpadTouches[ObjectIdentifier(touch)] = touch }
            }
            if phase == "cancelled" { cancelActiveInput(); return }
            let commands = trackpad.update(points: trackpadTouches.values.map { $0.location(in: self) },
                                            time: event?.timestamp ?? ProcessInfo.processInfo.systemUptime)
            for command in commands { receiver?.sendTrackpad(command) }
            guard let deadline = trackpad.holdDeadline else {
                trackpadHold?.cancel()
                trackpadHold = nil
                return
            }
            guard trackpadHold == nil else { return }
            let hold = DispatchWorkItem { [weak self] in
                guard let self, self.acceptsInput, self.mode == .trackpad else { return }
                self.trackpadHold = nil
                for command in self.trackpad.advance(time: ProcessInfo.processInfo.systemUptime) { self.receiver?.sendTrackpad(command) }
            }
            trackpadHold = hold
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime), execute: hold)
        }

        private let cursorLayer: CALayer = {
            let layer = CALayer()
            layer.isHidden = true
            layer.zPosition = 10
            // Position updates arrive at 120Hz — implicit animations would
            // smear the cursor behind every move.
            layer.actions = ["position": NSNull(), "contents": NSNull(),
                             "bounds": NSNull(), "hidden": NSNull()]
            return layer
        }()
        private var cursorNormSize = CGSize.zero
        private var cursorNorm = CGPoint(x: 0.5, y: 0.5)
        private var cursorVisible = false

        #if DEBUG
        private var deckPreviewSize = CGSize.zero
        private lazy var viewportPreview:CALayer = {
            let preview = CALayer();preview.zPosition = 1
            preview.actions = ["bounds":NSNull(),"position":NSNull()]
            preview.contents = UIGraphicsImageRenderer(size:CGSize(width:900,height:1440)).image { context in
                UIColor.systemIndigo.setFill();context.fill(CGRect(x:0,y:0,width:900,height:1440))
                for y in stride(from:0,to:1440,by:120) {
                    ("Desktop row \(y/120)" as NSString).draw(at:CGPoint(x:30,y:y),withAttributes:[.font:UIFont.systemFont(ofSize:30),.foregroundColor:UIColor.white])
                }
                UIColor.secondarySystemBackground.setFill();context.fill(CGRect(x:180,y:1080,width:585,height:86))
                ("Message · sample field" as NSString).draw(at:CGPoint(x:200,y:1100),withAttributes:[.font:UIFont.systemFont(ofSize:28),.foregroundColor:UIColor.label])
            }.cgImage
            return preview
        }()
        #endif

        private var lastLoggedLayout = ""

        // Between a resize (rotation, fold, Split View) and the first frame of
        // the desktop the Mac rebuilds for it, the last frame is scaled to
        // cover the new shape and blurred; once the new desktop arrives it
        // swaps in under the blur, which then clears to reveal it.
        private var lastVideoSize = CGSize.zero
        private var settledBounds = CGRect.zero   // the bounds the current video was sized for
        private var holdingStaleFrame = false
        private var holdRelease: DispatchWorkItem?
        private var holdArmedFor = CGRect.zero   // the bounds the fallback reveal was armed for
        private let blurView: UIVisualEffectView = {
            let view = UIVisualEffectView(effect: nil)
            view.isUserInteractionEnabled = false
            view.layer.zPosition = 20   // above the video and the cursor
            return view
        }()

        /// Soften stale video while the Mac resizes, independently of its framing.
        private func updateHold() {
            let video = receiver?.videoSize ?? .zero
            if zoomingForKeyboard || ProcessInfo.processInfo.systemUptime < keyboardTransitionUntil { lastVideoSize = video;settledBounds = bounds;releaseHold();return }
            if video != lastVideoSize || video == .zero || settledBounds == .zero
                || bounds == settledBounds {
                lastVideoSize = video
                settledBounds = bounds
                releaseHold()
                return
            }
            let began = !holdingStaleFrame
            holdingStaleFrame = true
            // A Mac that never sends a new desktop (an older sender, mirror
            // mode, a fixed Display size, or the size settled back on one it
            // already streams) must not leave the picture blurred: reveal
            // what there is. Armed per window shape, not per layout pass:
            // every receiver publish relayouts, and re-arming there would
            // push the reveal out forever.
            if began || bounds != holdArmedFor {
                holdArmedFor = bounds
                holdRelease?.cancel()
                let release = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.settledBounds = self.bounds
                    self.releaseHold()
                    self.setNeedsLayout()
                }
                holdRelease = release
                DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: release)
            }
            if began {
                UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState]) {
                    self.blurView.effect = UIBlurEffect(style: .dark)
                }
            }
        }

        private func releaseHold() {
            holdRelease?.cancel()
            holdRelease = nil
            guard holdingStaleFrame else { return }
            holdingStaleFrame = false
            // A beat for the first new frame to decode under the blur.
            UIView.animate(withDuration: 0.4, delay: 0.08,
                           options: [.beginFromCurrentState, .curveEaseOut]) {
                self.blurView.effect = nil
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if let window {
                // SwiftUI owns keyboard avoidance on the hosting view, not on
                // UIWindow's keyboardLayoutGuide (which can stay empty).
                // Re-measure the real remaining viewport after every rotation.
                let visible = ReceiverViewport.hasSoftwareKeyboard(window:window.bounds,viewport:convert(bounds,to:window))
                if visible != softwareKeyboardVisible {
                    softwareKeyboardVisible = visible
                    refreshKeyboardViewport()
                }
            }
            if !softwareKeyboardVisible && ProcessInfo.processInfo.systemUptime >= keyboardTransitionUntil {
                desktopViewport.updatePanel(size: bounds.size)
            }
            if inputBounds != .zero && inputBounds.size != bounds.size {
                cancelForViewportChange()
            }
            inputBounds = bounds
            updateHold()
            if blurView.superview == nil { addSubview(blurView) }
            blurView.frame = bounds
            CATransaction.begin()
            // Install the new crop immediately. An interpolated layer frame can
            // expose the background and diverge from touch mapping during a resize.
            CATransaction.setDisableActions(true)
            // Both renderers use the same proportional rectangle as input.
            framedPicture = videoPicture
            framedVideo = videoRect(content: framedPicture)
            let layerFrame = framedVideo ?? bounds
            if let renderer = metalRenderer {
                renderer.metalLayer.frame = layerFrame
            } else if let displayLayer = receiver?.displayLayer, displayLayer.superlayer === layer {
                displayLayer.frame = layerFrame
            }
            #if DEBUG
            if UserDefaults.standard.bool(forKey:"DuoUIPreviewKeyboardZoom") {
                if viewportPreview.superlayer == nil { layer.addSublayer(viewportPreview) }
                viewportPreview.frame = layerFrame
            } else if ControlDeckPreviewFixture.enabled, let size = receiver?.videoSize, size != .zero {
                if viewportPreview.superlayer == nil { layer.addSublayer(viewportPreview) }
                if deckPreviewSize != size {
                    deckPreviewSize = size
                    viewportPreview.contents = ControlDeckPreviewFixture.desktop(size: size)
                }
                viewportPreview.frame = layerFrame
            }
            #endif
            CATransaction.commit()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if cursorLayer.superlayer == nil { layer.addSublayer(cursorLayer) }
            updateCursorLayout()
            CATransaction.commit()
            // Rotation diagnostics — one line per layout change.
            let video = receiver?.videoSize ?? .zero
            let line = "layout: bounds=\(Int(bounds.width))x\(Int(bounds.height))"
                + " video=\(Int(video.width))x\(Int(video.height))"
                + " layer=\(Int(layer.sublayers?.first?.frame.width ?? -1))x\(Int(layer.sublayers?.first?.frame.height ?? -1))"
            #if DEBUG
            if UserDefaults.standard.bool(forKey:"DuoUIPreviewKeyboardZoom") {
                accessibilityIdentifier = "keyboard-viewport-preview"
                accessibilityLabel = "Keyboard viewport preview"
                accessibilityValue = "active=\(zoomingForKeyboard),software=\(softwareKeyboardVisible),presentation=\(receiver?.keyboardPresentation.presented == true),bounds=\(bounds),window=\(window?.bounds ?? .zero)"
                isAccessibilityElement = true
            }
            #endif
            if line != lastLoggedLayout {
                lastLoggedLayout = line
                Log.info(line)
            }
        }

        /// Frame in view coordinates, shared by rendering and input.
        private func videoRect(content: CGRect) -> CGRect? {
            guard let video = receiver?.videoSize, video != .zero,
                  bounds.width > 0, bounds.height > 0 else { return nil }
            if zoomingForKeyboard {
                return keyboardZoom.videoRect(video: video, content: content, in: bounds)
            }
            return desktopViewport.videoRect(video: video, content: content, in: bounds)
        }

        private var videoPicture: CGRect { RemoteViewportState.pictureRect(receiver?.displayViewState?.content) }

        var desktopZoom: CGFloat { desktopViewport.zoom.zoom }

        /// The session panel's zoom: the next fixed step, keeping the pointer
        /// where it is on screen.
        func stepDesktopZoom() -> CGFloat {
            let current = desktopZoom
            guard let video = receiver?.videoSize, video != .zero, let frame = framedVideo else { return current }
            let pointer = CGPoint(x: min(bounds.maxX, max(bounds.minX, frame.minX + cursorNorm.x * frame.width)),
                                  y: min(bounds.maxY, max(bounds.minY, frame.minY + cursorNorm.y * frame.height)))
            desktopViewport.pinch(SessionZoom.next(after: current) / current, from: pointer, to: pointer,
                                  video: video, content: videoPicture, in: bounds)
            setNeedsLayout()
            return desktopZoom
        }

        var canCaptureFrames: Bool {
            if metalRenderer != nil { return true }
            if #available(iOS 17.4, *) { return true }
            return false
        }

        /// The decoded picture now on screen, at stream resolution: no
        /// cursor sprite, overlay or panel.
        func currentFrame() -> CGImage? {
            var buffer: CVPixelBuffer?
            if let metalRenderer {
                buffer = metalRenderer.latestFrame
            } else if #available(iOS 17.4, *) {
                buffer = receiver?.displayLayer.sampleBufferRenderer.displayedPixelBuffer()
            }
            return buffer.flatMap { SessionFrameImage.make($0, picture: videoPicture) }
        }

        func moveCursor(x: Double, y: Double, visible: Bool, localTrackpadMove: Bool = false) {
            cursorNorm = CGPoint(x: x, y: y)
            cursorVisible = visible
            if localTrackpadMove, visible, !zoomingForKeyboard,
               !localViewportTouches, let video = receiver?.videoSize,
               desktopViewport.reveal(pointer: cursorNorm, video: video, content: videoPicture, in: bounds, followingManualZoom: true) {
                setNeedsLayout()
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.isHidden = !visible || cursorLayer.contents == nil
            updateCursorLayout()
            CATransaction.commit()
        }

        func setCursorSprite(_ image: CGImage, anchor: CGPoint, normSize: CGSize) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.contents = image
            cursorLayer.anchorPoint = anchor
            cursorNormSize = normSize
            cursorLayer.isHidden = !cursorVisible
            updateCursorLayout()
            CATransaction.commit()
        }

        private func updateCursorLayout() {
            guard let rect = framedVideo, cursorNormSize != .zero else { return }
            cursorLayer.bounds = CGRect(x: 0, y: 0,
                                        width: cursorNormSize.width * rect.width,
                                        height: cursorNormSize.height * rect.height)
            cursorLayer.position = CGPoint(x: rect.minX + cursorNorm.x * rect.width,
                                           y: rect.minY + cursorNorm.y * rect.height)
        }

        // Map view coordinates into the displayed video rect.
        fileprivate func normalized(_ point: CGPoint, requirePicture: Bool = false) -> (x: Double, y: Double)? {
            guard let rect = framedVideo,
                  let target = ReceiverViewport.normalized(point, in: rect, inside: requirePicture ? framedPicture : nil) else { return nil }
            return (target.x, target.y)
        }

        private func isFinger(_ touch: UITouch) -> Bool {
            switch touch.type {
            case .direct: return true
            // A captured mouse already clicks on the Mac (HardwareInputBridge).
            case .indirectPointer: return !HardwareInputBridge.shared.capturesMouse
            default: return false
            }
        }

        private func isPencil(_ touch: UITouch) -> Bool {
            touch.type == .pencil
        }

        private var twoFingerActive = false
        private var lastPan = CGPoint.zero
        private var lastNorm: (x: Double, y: Double) = (0.5, 0.5)

        @objc func didTwoFingerPan(_ recognizer: UIPanGestureRecognizer) {
            if localViewportTouches || blockedUntilLift { twoFingerActive = false; return }
            guard let video = receiver?.videoSize, video != .zero else { return }
            switch recognizer.state {
            case .began:
                let location = recognizer.location(in: self)
                let delta = recognizer.translation(in: self)
                guard let n = normalized(CGPoint(x: location.x - delta.x, y: location.y - delta.y), requirePicture: true) else { return }
                twoFingerActive = true
                lastPan = .zero
                // macOS delivers scroll to whatever sits under the cursor, and
                // the cursor no longer follows the fingers now that a press is
                // withheld until it commits. Put it on the gesture once, up
                // front, so the scroll lands on the window being touched. Once
                // only: a real trackpad does not drag the cursor while
                // scrolling, and moving it mid-gesture would change the target.
                lastNorm = n
                receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
            case .changed:
                guard twoFingerActive else { return }
                let t = recognizer.translation(in: self)
                let scale = (framedVideo?.width ?? bounds.width) / video.width
                // Deltas in video pixels, natural-scrolling direction.
                receiver?.sendScroll(dx: (t.x - lastPan.x) / scale,
                                     dy: (t.y - lastPan.y) / scale)
                lastPan = t
            default:
                twoFingerActive = false
            }
        }
        @objc func didSecondaryTap(_ recognizer:UITapGestureRecognizer) {
            guard mode == .touch,acceptsInput,!blockedUntilLift,!localViewportTouches,recognizer.state == .ended,
                  let n = normalized(recognizer.location(in:self), requirePicture: true) else { return }
            cancelActiveInput()
            receiver?.sendTouch(phase:"moved",x:n.x,y:n.y)
            // Checked at the touched point (where the Mac pointer now is), not
            // at the phone-rendered trackpad pointer.
            receiver?.sendTrackpad(.secondaryClick,atVideo:(n.x,n.y))
        }

        // A press is only a click once we know a second finger is not coming.
        // Sending `began` on contact posted a mouse-down we then had to take
        // back, and taking it back only works when UIKit happens to deliver
        // `cancelled`; when the pan recognizer misses and we get a plain
        // `ended` instead, that down/up pair *is* a click, which is why every
        // other two-finger scroll opened whatever sat under the first finger.
        // So hold the down until the gesture commits to being one.
        private var pendingDown: (x: Double, y: Double)?
        private var downSent = false
        private var holdTimer: DispatchWorkItem?

        /// Movement (in points) that turns a held press into a drag.
        private let dragSlop: CGFloat = 10
        /// A press this long with no second finger is a deliberate hold, so
        /// commit it: press-and-hold menus and drag handles need the button.
        private let holdDelay: TimeInterval = 0.12
        private var pendingDownPoint: CGPoint = .zero
        private var directTyping = PointerTypingIntent()
        private var directHoldFeedback:DispatchWorkItem?
        private var directFeedback = DirectTouchFeedbackState()
        private func confirmDirectHold() {
            guard downSent,acceptsInput,receiver?.connected == true,
                  let feedback = directFeedback.engage(accepted:true) else { return }
            // Dismissing the keyboard here resizes the viewport and cancels the held input.
            receiver?.inputFeedback?(feedback)
        }

        /// Emit the withheld `began`, at the point the finger first landed so a
        /// drag starts where the user touched rather than where slop was crossed.
        private func commitPendingDown() {
            guard let p = pendingDown, !downSent else { return }
            downSent = true
            holdTimer?.cancel()
            holdTimer = nil
            downSent = receiver?.sendTouch(phase: "began", x: p.x, y: p.y) == true
        }

        /// Drop the press without a trace. Nothing reached the Mac, so there is
        /// no button to release and no click to suppress.
        private func discardPendingDown() {
            directHoldFeedback?.cancel();directHoldFeedback = nil;directFeedback.cancel();directTyping.cancel()
            pendingDown = nil
            downSent = false
            holdTimer?.cancel()
            holdTimer = nil
        }

        private func send(_ phase: String, _ touches: Set<UITouch>, _ event: UIEvent?) {
            let fingers = touches.filter { isFinger($0) }
            guard !fingers.isEmpty else { return }
            // Ignore single-finger events while a two-finger gesture runs,
            // and end the click if a second finger joins mid-press.
            if twoFingerActive || (event?.allTouches?.filter { isFinger($0) }.count ?? 1) > 1 {
                if downSent {
                    receiver?.sendTouch(phase: "cancelled", x: lastNorm.x, y: lastNorm.y)
                }
                discardPendingDown()
                return
            }
            guard let touch = fingers.first, phase == "began" || pendingDown != nil || downSent else { return }
            let location = touch.location(in: self)
            guard let norm = normalized(location, requirePicture: phase == "began") else {
                if phase == "ended" || phase == "cancelled" {
                    if downSent { receiver?.sendTouch(phase: "cancelled", x: lastNorm.x, y: lastNorm.y) }
                    discardPendingDown()
                }
                return
            }
            lastNorm = norm

            switch phase {
            case "began":
                pendingDown = norm
                pendingDownPoint = location
                downSent = false
                directFeedback.cancel()
                directTyping.begin(location,time:ProcessInfo.processInfo.systemUptime)
                let feedback = DispatchWorkItem { [weak self] in self?.confirmDirectHold() }
                directHoldFeedback = feedback
                DispatchQueue.main.asyncAfter(deadline:.now()+0.4,execute:feedback)
                let work = DispatchWorkItem { [weak self] in self?.commitPendingDown() }
                holdTimer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
                return
            case "ended":
                let tap = directTyping.end(touch.location(in:self),time:ProcessInfo.processInfo.systemUptime)
                // A tap: nothing was posted yet, so post the whole click now.
                if pendingDown != nil, !downSent { commitPendingDown() }
                // No down means the press was already discarded (a second
                // finger took it), so there is nothing to release.
                let accepted = downSent && receiver?.sendTouch(phase: "ended", x: norm.x, y: norm.y,typingIntent:tap) == true
                if let feedback = directFeedback.complete(tap:tap,accepted:accepted) { receiver?.inputFeedback?(feedback) }
                discardPendingDown()
                return
            case "cancelled":
                if downSent {
                    receiver?.sendTouch(phase: "cancelled", x: norm.x, y: norm.y)
                }
                discardPendingDown()
                return
            case "moved":
                directTyping.move(touch.location(in:self))
                if hypot(touch.location(in:self).x-pendingDownPoint.x,touch.location(in:self).y-pendingDownPoint.y) > dragSlop {
                    if pendingDown != nil,!downSent { commitPendingDown() }
                    confirmDirectHold()
                }
                if pendingDown != nil, !downSent {
                    let moved = hypot(touch.location(in: self).x - pendingDownPoint.x,
                                      touch.location(in: self).y - pendingDownPoint.y)
                    // Below slop the finger is still deciding: track the cursor
                    // (the Mac turns a move without a down into mouseMoved) but
                    // keep the button up so a second finger can still cancel.
                    if moved > dragSlop { commitPendingDown() }
                }
            default:
                break
            }

            if phase == "moved", let event {
                // Forward every coalesced sample so the Mac gets the full-rate
                // drag, then UIKit's predicted touch so the cursor leads toward
                // where the finger will be (~1 frame of perceived latency back;
                // corrected by the next real sample).
                for t in event.samples(for: touch) {
                    if let n = normalized(t.location(in: self)) {
                        lastNorm = n
                        receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
                    }
                }
                if let predicted = event.predictedTouches(for: touch)?.last,
                   let n = normalized(predicted.location(in: self)) {
                    receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
                }
                return
            }
            receiver?.sendTouch(phase: phase, x: norm.x, y: norm.y)
        }

        private func sendPencilAsTouch(_ phase: String, _ touches: Set<UITouch>, _ event: UIEvent?) {
            guard let touch = touches.first,
                  let norm = normalized(touch.location(in: self)) else { return }
            lastNorm = norm
            if phase == "moved", let event {
                for t in event.samples(for: touch) {
                    if let n = normalized(t.location(in: self)) {
                        lastNorm = n
                        receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
                    }
                }
                if let predicted = event.predictedTouches(for: touch)?.last,
                   let n = normalized(predicted.location(in: self)) {
                    receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
                }
                return
            }
            receiver?.sendTouch(phase: phase, x: norm.x, y: norm.y)
        }

        private func routeTouches(_ phase: String, _ touches: Set<UITouch>, _ event: UIEvent?, ended: Bool) {
            let contacts = event?.allTouches?.filter { isFinger($0) && $0.phase != .ended && $0.phase != .cancelled } ?? []
            _ = twoFingerIntent.update(points: contacts.map { $0.location(in: self) })
            if !acceptsInput || blockedUntilLift {
                if ended, event?.allTouches?.allSatisfy({ $0.phase == .ended || $0.phase == .cancelled }) != false {
                    contactGate.observeLift(contactsAreDown: false)
                    localViewportTouches = false
                }
                return
            }
            // Trackpad mode scrolls with two fingers even when manually zoomed.
            if zoomingForKeyboard || (mode == .touch && canPanDesktopViewport) || localViewportTouches {
                if contacts.count >= 2 || localViewportTouches {
                    if !localViewportTouches { cancelActiveInput();localViewportTouches = true }
                    if ended && contacts.isEmpty { localViewportTouches = false }
                    return
                }
            }
            let pencil = touches.filter { isPencil($0) }
            let finger = touches.filter { isFinger($0) }
            let usePencilWire = receiver?.macSupportsPencilWire ?? false

            if !pencil.isEmpty {
                if usePencilWire {
                    inputEngine.handle(pencil, event: event, ended: ended)
                } else {
                    sendPencilAsTouch(phase, pencil, event)
                }
            }
            // Palm rejection: ignore resting fingers while the pen is down.
            if !finger.isEmpty && !inputEngine.hasActivePen {
                if mode == .trackpad, receiver?.macSupportsTrackpad == true { trackpadTouchesChanged(phase, finger, event) }
                else if mode == .touch { send(phase, finger, event) }
            }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            if mode == .touch && acceptsInput && TouchRipple.isEnabled {
                for touch in touches where touch.type == .direct {
                    TouchRipple.show(in: layer, at: touch.location(in: self))
                }
            }
            routeTouches("began", touches, event, ended: false)
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            routeTouches("moved", touches, event, ended: false)
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            routeTouches("ended", touches, event, ended: true)
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            routeTouches("cancelled", touches, event, ended: true)
        }
    }
}

// MARK: - Session panel bridge

/// The session panel's handle on the stream view: its desktop zoom and its
/// current frame. The view registers itself when it is made. Main thread.
final class SessionStreamBridge: ObservableObject {
    @Published private(set) var zoom: CGFloat = 1
    fileprivate weak var view: VideoLayerView.VideoView?

    var canCaptureFrames: Bool { view?.canCaptureFrames ?? false }

    /// Re-read the zoom, which a pinch changes without telling the panel.
    func refresh() { zoom = view?.desktopZoom ?? 1 }

    func stepZoom() {
        guard let view else { return }
        zoom = view.stepDesktopZoom()
    }

    func captureFrame() -> CGImage? { view?.currentFrame() }
}

/// A decoded frame as an image, cropped to the Mac's picture when the
/// stream carries padding around it.
enum SessionFrameImage {
    private static let context = CIContext()

    static func make(_ buffer: CVPixelBuffer, picture: CGRect) -> CGImage? {
        let width = CGFloat(CVPixelBufferGetWidth(buffer)), height = CGFloat(CVPixelBufferGetHeight(buffer))
        // Core Image's origin is bottom-left; the picture rect's is top-left.
        let crop = CGRect(x: picture.minX * width, y: (1 - picture.maxY) * height,
                          width: picture.width * width, height: picture.height * height).integral
        return context.createCGImage(CIImage(cvPixelBuffer: buffer), from: crop)
    }
}

// MARK: - Touch ripple

/// A brief soft ring where a finger lands. Local and cosmetic: nothing is sent
/// to the Mac, and it never touches hit-testing or the touch path.
enum TouchRipple {
    static let defaultsKey = "touchRipple"

    /// On unless the user switched it off.
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) == nil
            || UserDefaults.standard.bool(forKey: defaultsKey)
    }

    static func show(in host: CALayer, at point: CGPoint) {
        let diameter: CGFloat = 56
        let ring = CAShapeLayer()
        ring.path = UIBezierPath(ovalIn: CGRect(x: -diameter / 2, y: -diameter / 2,
                                                width: diameter, height: diameter)).cgPath
        ring.position = point
        ring.fillColor = UIColor.white.withAlphaComponent(0.14).cgColor
        ring.strokeColor = UIColor.white.withAlphaComponent(0.38).cgColor
        ring.lineWidth = 1.5
        ring.opacity = 0
        ring.zPosition = 15   // above the video and cursor, below the resize blur
        host.addSublayer(ring)

        let duration = 0.45
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.45
        scale.toValue = 1.0
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.18, 1.0]
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        ring.add(group, forKey: "ripple")
        CATransaction.commit()
    }
}

// MARK: - Apple Pencil capture

/// Captures Apple Pencil hover and stroke on a host view.
/// Finger touches stay on VideoView's existing `touch` wire path.
///
/// TODO: Capture Apple Pencil Pro barrel roll (UIKit rollAngle, iOS 17.5+) once
/// hardware is available for testing.
final class InputCaptureEngine: NSObject {
    var onPencil: ((_ phase: String, _ x: Double, _ y: Double,
                    _ pressure: Double, _ azimuth: Double, _ altitude: Double) -> Void)?
    var onProximity: ((_ entering: Bool, _ x: Double, _ y: Double) -> Void)?

    /// True while at least one pen contact is on the glass (palm rejection).
    var hasActivePen: Bool { !activePens.isEmpty }

    /// Map a point in the host view to normalized video coordinates.
    var normalize: ((CGPoint) -> (x: Double, y: Double)?)?

    private weak var hostView: UIView?
    private var activePens: Set<UInt64> = []
    private var proximityActive = false

    func install(on view: UIView) {
        hostView = view
        view.isMultipleTouchEnabled = true

        // Hover tilt/azimuth on the recognizer is iOS 16.4. Pencil hover needs
        // an M2 iPad Pro or newer, which never runs anything older, so
        // skipping the recognizer below 16.4 loses nothing on those devices.
        if #available(iOS 16.4, *) {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(hoverChanged(_:)))
            hover.allowedTouchTypes = [UITouch.TouchType.pencil.rawValue as NSNumber]
            view.addGestureRecognizer(hover)
        }
    }

    @objc private func hoverChanged(_ gr: UIHoverGestureRecognizer) {
        guard #available(iOS 16.4, *) else { return }
        guard activePens.isEmpty, let view = hostView else { return }
        guard let n = normalize?(gr.location(in: view)) else { return }
        switch gr.state {
        case .began:
            openProximity(x: n.x, y: n.y)
            fallthrough
        case .changed:
            let azimuth = Double(gr.azimuthAngle(in: view))
            let altitude = Double(gr.altitudeAngle)
            onPencil?("hover", n.x, n.y, 0, azimuth, altitude)
        case .ended, .cancelled, .failed:
            guard activePens.isEmpty else { return }
            closeProximity(x: n.x, y: n.y)
        default:
            break
        }
    }

    func cancel() {
        activePens.removeAll()
        if proximityActive { proximityActive = false; onProximity?(false, 0, 0) }
    }
    func handle(_ touches: Set<UITouch>, event: UIEvent?, ended: Bool) {
        guard hostView != nil else { return }
        for touch in touches where touch.type == .pencil {
            emitPen(touch, event: event, ended: ended)
        }
    }

    private func openProximity(x: Double, y: Double) {
        guard !proximityActive else { return }
        proximityActive = true
        onProximity?(true, x, y)
    }

    private func closeProximity(x: Double, y: Double) {
        guard proximityActive else { return }
        proximityActive = false
        onProximity?(false, x, y)
    }

    private func emitPen(_ touch: UITouch, event: UIEvent?, ended: Bool) {
        guard let view = hostView else { return }
        let id = UInt64(bitPattern: Int64(ObjectIdentifier(touch).hashValue))
        let loc = touch.location(in: view)
        guard let n = normalize?(loc) else { return }
        let (nx, ny) = (n.x, n.y)

        let pressure = min(Double(touch.force), 1.0)
        let azimuth = Double(touch.azimuthAngle(in: view))
        let altitude = Double(touch.altitudeAngle)

        if !ended && !activePens.contains(id) {
            activePens.insert(id)
            openProximity(x: nx, y: ny)
            emitPencil("down", x: nx, y: ny, pressure: pressure,
                       azimuth: azimuth, altitude: altitude)
            return
        }

        if !ended {
            for c in event?.samples(for: touch) ?? [touch] {
                guard let cn = normalize?(c.location(in: view)) else { continue }
                emitPencil("move", x: cn.x, y: cn.y,
                           pressure: min(Double(c.force), 1.0),
                           azimuth: Double(c.azimuthAngle(in: view)),
                           altitude: Double(c.altitudeAngle))
            }
            return
        }

        defer { activePens.remove(id) }
        emitPencil("up", x: nx, y: ny, pressure: 0,
                   azimuth: azimuth, altitude: altitude)
        closeProximity(x: nx, y: ny)
    }

    private func emitPencil(_ phase: String, x: Double, y: Double,
                            pressure: Double, azimuth: Double, altitude: Double) {
        onPencil?(phase, x, y, pressure, azimuth, altitude)
    }
}
