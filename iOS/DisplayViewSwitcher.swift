import SwiftUI
import UIKit
import Vision

/// The only persistent session control. It is layered above the receiver so
/// dragging or tapping it never forwards a gesture to the Mac. A tap opens
/// the session panel; the bubble stays above it, and a second tap closes it.
struct SessionControlOverlay: View {
    @ObservedObject var receiver: StreamReceiver
    @Binding var isOpen: Bool
    @Binding var inputMode: String
    var deskMode: Binding<Bool>?
    var desktopRoute: DesktopConnectionRoute?
    @Binding var viewOnly: Bool
    var stream: SessionStreamBridge
    /// The Control Deck has its own gear button; the floating handle would
    /// cover its toolbar.
    var showsHandle = true
    var openSettings: () -> Void

    @AppStorage("sessionControlX") private var x = 1.0
    @AppStorage("sessionControlY") private var y = 0.68
    @GestureState private var drag: CGSize?
    @State private var bubbleFrame: CGRect?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let hitDiameter: CGFloat = 48
    /// iPad's rounded glass meets the screen edge; keep the bubble clear of it.
    private var glassMargin: CGFloat { UIDevice.current.userInterfaceIdiom == .pad ? 16 : 0 }
    private var position: SessionControlPosition { .init(x: x, y: y) }

    var body: some View {
        ZStack {
            if isOpen {
                SessionPanelHost(receiver: receiver, live: receiver.live, stream: stream, inputMode: $inputMode,
                                 deskMode: deskMode, desktopRoute: desktopRoute, viewOnly: $viewOnly,
                                 avoiding: bubbleFrame, dismiss: { isOpen = false }, openSettings: {
                    isOpen = false
                    openSettings()
                })
                .transition(.opacity)
            }
            if showsHandle { bubble }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isOpen)
        .onPreferenceChange(SessionBubbleFrame.self) { bubbleFrame = $0 }
    }

    @ViewBuilder private var bubble: some View {
        if #available(iOS 27.1, *) {
            controls.ignoresSafeArea(.container, edges: .horizontal)
        } else {
            controls
        }
    }

    private var controls: some View {
        GeometryReader { geometry in
            let safe = geometry.safeAreaInsets
            let horizontal = horizontalInsets(in: safe)
            let area = CGRect(x: horizontal.leading, y: safe.top,
                              width: max(0, geometry.size.width - horizontal.leading - horizontal.trailing),
                              height: max(0, geometry.size.height - safe.top - safe.bottom))
                .insetBy(dx: glassMargin, dy: glassMargin)
            let occlusions = touchOcclusions(in: geometry)
            ZStack(alignment: .topLeading) {
                handle(in: area, occlusions: occlusions)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .coordinateSpace(name: "session-control-space")
        }
    }

    private func horizontalInsets(in safe: EdgeInsets) -> (leading: CGFloat, trailing: CGFloat) {
        if #available(iOS 27.1, *) { return (0, 0) }
        return (safe.leading, safe.trailing)
    }

    private func touchOcclusions(in geometry: GeometryProxy) -> [CGRect] {
        if #available(iOS 27.1, *) {
            return geometry.reservedRegions(kind: .occlusion).filter(\.isActive).map(\.frame)
        }
        return []
    }

    private func handle(in area: CGRect, occlusions: [CGRect]) -> some View {
        let inset = hitDiameter / 2
        let travel = SessionControlPosition.travelBounds(in: area, inset: inset)
        let intended = position.center(in: area, inset: inset)
        let start = SessionControlPosition.dock(intended, in: area, inset: inset, occlusions: occlusions)
        let center = SessionControlPosition.dragged(from: start, by: drag ?? .zero, in: travel)
        let gap = inset - SessionControlBubble.diameter / 2
        // Align the visible circle with the edge while its full tap area stays reachable.
        func rimOffset(_ coordinate: CGFloat, in axis: ClosedRange<CGFloat>) -> CGFloat {
            guard axis.lowerBound < axis.upperBound else { return 0 }
            if coordinate == axis.lowerBound { return -gap }
            if coordinate == axis.upperBound { return gap }
            return 0
        }
        // Keep the initial offset while held so the bubble stays under the grab point.
        let offset = CGSize(width: rimOffset(start.x, in: travel.minX...travel.maxX),
                            height: rimOffset(start.y, in: travel.minY...travel.maxY))
        let gesture = DragGesture(minimumDistance: 8, coordinateSpace: .named("session-control-space"))
            .updating($drag) { value, translation, transaction in
                transaction.animation = nil
                translation = value.translation
            }
            .exclusively(before: TapGesture())
            .onEnded { result in
                switch result {
                case .first(let value):
                    let end = SessionControlPosition.dragged(from: start, by: value.translation, in: travel)
                    let dropped = SessionControlPosition.dock(end, in: area, inset: inset, occlusions: occlusions)
                    let saved = position.moved(by: CGSize(width: dropped.x - intended.x, height: dropped.y - intended.y),
                                               in: area, inset: inset)
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        x = saved.x
                        y = saved.y
                    }
                case .second:
                    isOpen.toggle()
                }
            }
        return SessionControlBubble()
            .offset(offset)
            .frame(width: hitDiameter, height: hitDiameter)
            .contentShape(Rectangle())
            .gesture(gesture)
            // The open panel keeps its content clear of this tap area.
            .background(GeometryReader { proxy in
                Color.clear.preference(key: SessionBubbleFrame.self, value: proxy.frame(in: .global))
            })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Session controls")
            .accessibilityHint("Open the controls, or drag and release to move this button to an edge.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { isOpen = true }
            .accessibilityIdentifier("session-controls-handle")
            // The open panel has its own close button and escape action.
            .accessibilityHidden(isOpen)
            .position(center)
    }
}

private struct SessionBubbleFrame: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = nextValue() ?? value }
}

private struct SessionControlBubble: View {
    static let diameter: CGFloat = 38
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private let ink = Color(red: 0.08, green: 0.16, blue: 0.23)
    private let light = Color(red: 0.68, green: 0.91, blue: 1)
    private var opaque: Bool { reduceTransparency || contrast == .increased }

    var body: some View {
        ZStack {
            Circle().fill(RadialGradient(
                colors: [light.opacity(opaque ? 0.19 : 0.30),
                         ink.opacity(opaque ? 0.48 : 0.08),
                         ink.opacity(opaque ? 0.86 : 0.27)],
                center: UnitPoint(x: 0.28, y: 0.21), startRadius: 0, endRadius: 37))
            Circle().strokeBorder(LinearGradient(
                colors: [light.opacity(0.92), light.opacity(0.28), light.opacity(0.62)],
                startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            Capsule()
                .fill(.white.opacity(0.73))
                .frame(width: 7, height: 3)
                .rotationEffect(.degrees(-39))
                .offset(x: -10, y: -11)
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.85), radius: 1.5)
        }
        .frame(width: Self.diameter, height: Self.diameter)
        .background { surface }
        .shadow(color: .black.opacity(0.36), radius: 4, y: 2)
    }

    @ViewBuilder private var surface: some View {
        if opaque {
            Circle().fill(ink)
        } else if #available(iOS 26.0, *) {
            Color.clear.glassEffect(.clear, in: Circle())
        } else {
            Circle().fill(.ultraThinMaterial)
        }
    }
}

/// The live adapter for `SessionControlPanel`: it reads the session into
/// `SessionPanelFacts` and carries out what the panel reports.
private struct SessionPanelHost: View {
    @ObservedObject var receiver: StreamReceiver
    @ObservedObject var live: LiveLatency
    @ObservedObject var stream: SessionStreamBridge
    @Binding var inputMode: String
    var deskMode: Binding<Bool>?
    var desktopRoute: DesktopConnectionRoute?
    @Binding var viewOnly: Bool
    var avoiding: CGRect?
    var dismiss: () -> Void
    var openSettings: () -> Void

    @ObservedObject private var trusted = TrustedConnections.shared
    @ObservedObject private var remote = RemoteAccessClient.shared
    @AppStorage("showAnalytics") private var showAnalytics = false
    @AppStorage("showLatencyHUD") private var showLatencyHUD = false
    @AppStorage("remoteFillsScreen") private var matchMacResolution = true
    @AppStorage(PhoneStreamingOptions.key) private var storedOptions = PhoneStreamingOptions().encoded
    @AppStorage(PhoneStreamingOptions.volumeKey) private var volume = 1.0
    @AppStorage(SessionPanelArrangement.storageKey) private var arrangement = SessionPanelArrangement.standard
    @State private var sheet: SessionPanelSheet?
    @State private var alert: SessionPanelAlert?
    @State private var disconnecting = false

    private var options: PhoneStreamingOptions { PhoneStreamingOptions.decode(storedOptions) ?? .init() }

    var body: some View {
        SessionControlPanel(snapshot: SessionPanelSnapshot(facts), arrangement: $arrangement, avoiding: avoiding,
                            perform: perform, close: dismiss)
            .onAppear { stream.refresh() }
            .sheet(item: $sheet) { sheet in
                switch sheet {
                case .displays: SessionDisplays(receiver: receiver)
                case .diagnostics: SessionDiagnostics(receiver: receiver)
                case .help: PhoneSupportView(receiver: receiver)
                case .share(let image): SessionShareSheet(image: image) { self.sheet = nil }
                case .text(let image): RecognizedTextSheet(image: image)
                }
            }
            .alert(alert?.title ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } }),
                   presenting: alert) { alert in
                switch alert {
                case .disconnect:
                    Button("Keep connected", role: .cancel) {}
                    Button("Disconnect", role: .destructive) {
                        disconnecting = true
                        receiver.disconnectFromSessionControls { dismiss() }
                    }
                case .lock:
                    Button("Cancel", role: .cancel) {}
                    Button("Lock Mac", role: .destructive) {
                        receiver.performMacAction(.lock)
                        dismiss()
                    }
                case .noPicture:
                    Button("OK", role: .cancel) {}
                }
            } message: { alert in
                if let message = alert.message { Text(message) }
            }
    }

    private var keyboardVisible: Bool {
        receiver.keyboardPresentation.presented
            && (deskMode?.wrappedValue != true || receiver.keyboardPresentation.presentedManually)
    }

    private var macName: String {
        if receiver.remoteSession, case .connected(let name) = remote.phase { return name }
        if let scope = receiver.gestureProfileID,
           let peer = trusted.rememberedPeers.first(where: { scope.split(separator: ":").map(String.init).contains($0.id) }) {
            return peer.name
        }
        return "Your Mac"
    }

    private var facts: SessionPanelFacts {
        var facts = SessionPanelFacts()
        facts.macName = macName
        facts.applyMetrics(perf: receiver.perf, liveLatencyMs: live.latencyMs, liveFps: live.fps,
                           liveActive: showLatencyHUD)
        facts.route = SessionRouteLabel(phase: receiver.link.phase, desktopRoute: desktopRoute,
                                        path: receiver.remoteConnectionPath)
        facts.notice = receiver.privacyMessage
        if receiver.macSupportsKeyboard {
            facts.keyboard = .init(visible: keyboardVisible,
                                   canShow: receiver.keyboardPresentation.focus?.allowsTyping == true)
        }
        facts.trackpadSupported = receiver.macSupportsTrackpad
        facts.inputMode = PhoneInputMode(rawValue: inputMode) ?? .touch
        facts.deskMode = deskMode?.wrappedValue
        facts.viewOnly = viewOnly
        if let state = receiver.displayViewState, state.hasAlternatives || receiver.remoteSession {
            facts.displays = .init(follow: state.follow)
        }
        facts.zoom = stream.zoom
        if receiver.remoteSession && !receiver.remoteSecondDisplay { facts.matchMacResolution = matchMacResolution }
        if receiver.macSupportsPrivacyScreen { facts.privacyScreen = receiver.privacyScreenOn }
        facts.stats = showAnalytics || showLatencyHUD
        facts.clipboardSync = options.autoClipboard
        if receiver.sessionAudio && !receiver.macAudioUnavailable { facts.audioLevel = options.playAudio ? volume : 0 }
        facts.frameCapture = stream.canCaptureFrames
        facts.macActions = receiver.macActions
        facts.disconnecting = disconnecting
        return facts
    }

    private func perform(_ control: SessionControl, _ input: SessionControlInput) {
        switch control {
        case .disconnect: alert = .disconnect
        case .keyboard:
            let visible = keyboardVisible
            dismiss()
            if visible { receiver.hidePhoneKeyboard() } else { receiver.showPhoneKeyboard() }
        case .inputMode:
            if case .mode(let mode) = input { inputMode = mode.rawValue }
        case .deskMode:
            deskMode?.wrappedValue.toggle()
            dismiss()
        case .viewOnly: viewOnly.toggle()
        case .displays: sheet = .displays
        case .followMouse: receiver.setFollowMouse(receiver.displayViewState?.follow != true)
        case .zoom: stream.stepZoom()
        case .fitMode: matchMacResolution.toggle()
        case .privacyScreen: receiver.setPrivacyScreen(!receiver.privacyScreenOn)
        case .stats:
            // The panel switches the overlay on as the compact readout; the
            // detailed panel stays a Settings choice.
            let on = showAnalytics || showLatencyHUD
            showAnalytics = false
            showLatencyHUD = !on
        case .clipboard:
            var updated = options
            updated.autoClipboard.toggle()
            storedOptions = updated.encoded
        case .screenshot:
            if let frame = stream.captureFrame() { sheet = .share(UIImage(cgImage: frame)) } else { alert = .noPicture }
        case .copyText:
            if let frame = stream.captureFrame() { sheet = .text(frame) } else { alert = .noPicture }
        case .volume:
            guard case .level(let level) = input else { return }
            volume = level
            receiver.setPhoneAudioVolume(level)
            if level > 0 && !options.playAudio {
                var updated = options
                updated.playAudio = true
                storedOptions = updated.encoded
                receiver.setPhoneAudioPlayback(true)
            }
        case .missionControl:
            receiver.performMacAction(.missionControl)
            dismiss()
        case .lockMac: alert = .lock
        case .diagnostics: sheet = .diagnostics
        case .help: sheet = .help
        case .settings: openSettings()
        }
    }
}

private enum SessionPanelSheet: Identifiable {
    case displays, diagnostics, help
    case share(UIImage)
    case text(CGImage)

    var id: String {
        switch self {
        case .displays: return "displays"
        case .diagnostics: return "diagnostics"
        case .help: return "help"
        case .share: return "share"
        case .text: return "text"
        }
    }
}

private enum SessionPanelAlert {
    case disconnect, lock, noPicture

    var title: String {
        switch self {
        case .disconnect: return "Disconnect from your Mac?"
        case .lock: return "Lock your Mac?"
        case .noPicture: return "The picture isn’t ready yet"
        }
    }

    var message: String? {
        switch self {
        case .disconnect: return nil
        case .lock: return "The session will end and you will not be able to unlock it from this \(deviceKind)."
        case .noPicture: return "Wait for your Mac’s screen to appear, then try again."
        }
    }
}

/// Shown on the stream while View Only is on, so the state is never hidden.
/// Tapping it turns View Only off.
struct ViewOnlyPill: View {
    let turnOff: () -> Void

    var body: some View {
        VStack {
            Button(action: turnOff) {
                HStack(spacing: 7) {
                    Image(systemName: "hand.raised.slash").font(.footnote.weight(.semibold))
                    Text("View Only").font(.subheadline.weight(.semibold))
                    Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundColor(PhoneHomeStyle.secondary)
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 34)
                .background(Capsule().fill(PhoneHomeStyle.card.opacity(0.94)))
                .overlay(Capsule().strokeBorder(PhoneHomeStyle.buttonBorder, lineWidth: 1))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("View Only is on")
            .accessibilityHint("Turns View Only off so your touches reach your Mac again.")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("view-only-pill")
            Spacer(minLength: 0)
        }
        .padding(.top, 6)
    }
}

private struct SessionDiagnostics: View {
    @ObservedObject var receiver: StreamReceiver
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveNavigation {
            PhoneDiagnosticsView(receiver: receiver)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct SessionShareSheet: UIViewControllerRepresentable {
    let image: UIImage
    let done: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in done() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Text found on the Mac's screen by on-device Vision recognition.
private struct RecognizedTextSheet: View {
    let image: CGImage
    @State private var text: String?
    @State private var copied = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveNavigation {
            Group {
                if let text, !text.isEmpty {
                    ScrollView {
                        Text(text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                } else if text != nil {
                    VStack(spacing: 8) {
                        Image(systemName: "text.viewfinder").font(.largeTitle).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("No text found").font(.headline)
                        Text("Nothing readable was on the Mac’s screen.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding()
                } else {
                    ProgressView("Reading text…")
                }
            }
            .navigationTitle("Text on Screen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copied ? "Copied" : "Copy All") {
                        UIPasteboard.general.string = text
                        copied = true
                    }
                    .disabled(text?.isEmpty != false)
                }
            }
        }
        .task { text = await ScreenText.recognize(image) }
    }
}

/// On-device text recognition (Vision). Nothing leaves the device.
enum ScreenText {
    /// Lines top to bottom, then left to right.
    static func recognize(_ image: CGImage) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                func row(_ observation: VNRecognizedTextObservation) -> Int {
                    Int(((1 - observation.boundingBox.midY) * 100).rounded())
                }
                let lines = (request.results ?? [])
                    .sorted { row($0) != row($1) ? row($0) < row($1) : $0.boundingBox.minX < $1.boundingBox.minX }
                    .compactMap { $0.topCandidates(1).first?.string }
                continuation.resume(returning: lines.joined(separator: "\n"))
            }
        }
    }
}

extension StreamReceiver {
    @MainActor
    func disconnectFromSessionControls(completion: @escaping () -> Void) {
        // A Disconnect the user chose also keeps the cable from reconnecting.
        holdCable()
        // Retire Away from Home first so it cannot reconnect after a user disconnect.
        let remote = RemoteAccessClient.shared
        if remote.ownsSession { remote.userDisconnect(completion: completion) }
        else { disconnectForUser(completion: completion) }
    }
}

/// Which Mac display the stream shows, as a sheet from the session panel
/// or the Control Deck's display button.
struct SessionDisplays: View {
    @ObservedObject var receiver: StreamReceiver
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdaptiveNavigation {
            Form {
                if let state = receiver.displayViewState {
                    Section {
                        DisplayArrangementMiniMap(state: state, onSelect: select)
                            .frame(height: 96)
                            .padding(.vertical, 6)
                            .accessibilityHidden(true)
                        ForEach(state.displays) { display in
                            Button { select(display.id) } label: {
                                HStack {
                                    Text(display.kind == .own ? "This \(deviceKind)" : display.name)
                                    Spacer(minLength: 8)
                                    if display.id == state.viewing {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                    }
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(display.id == state.viewing ? .isSelected : [])
                        }
                    } header: {
                        HStack {
                            Text("Show")
                            if state.switching { ProgressView().controlSize(.small) }
                        }
                    } footer: {
                        if let notice = state.notice { Text(notice) }
                    }
                    if receiver.macSupportsWindowViews { SessionWindowPicker(receiver: receiver, state: state) }
                    Section {
                        Toggle(isOn: Binding(get: { state.follow }, set: { receiver.setFollowMouse($0) })) {
                            Label("Follow Mouse", systemImage: "cursorarrow.motionlines")
                        }
                        .frame(minHeight: 44)
                    } footer: {
                        Text("Shows whichever display has the pointer.")
                    }
                } else {
                    Text("Display choices aren’t available right now.")
                }
            }
            .navigationTitle("Displays")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func select(_ id: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        receiver.selectDisplayView(id)
    }
}

/// One Mac window instead of a whole display (Remote Control desktop).
/// The list is fetched when shown and on Refresh; picking a display above
/// returns to the whole screen.
struct SessionWindowPicker: View {
    @ObservedObject var receiver: StreamReceiver
    let state: DisplayViewState

    var body: some View {
        Section {
            if let windows = receiver.macWindows?.windows {
                if windows.isEmpty {
                    Text("No windows are open on the Mac.").foregroundStyle(.secondary)
                }
                ForEach(windows) { window in
                    let viewing = window.id == state.viewing
                    Button { select(window.id) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(window.app.isEmpty ? "Window" : window.app)
                                if !window.title.isEmpty, window.title != window.app {
                                    Text(window.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 8)
                            if viewing { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(viewing ? .isSelected : [])
                }
            } else {
                HStack { ProgressView(); Text("Loading windows…").foregroundStyle(.secondary) }
            }
        } header: {
            HStack {
                Text("Window")
                Spacer()
                Button("Refresh") { receiver.requestWindowList() }.font(.footnote)
            }
        } footer: {
            if let window = state.window, state.viewing == window.id {
                Text("Showing only \(window.app.isEmpty ? "one window" : window.app). Touches reach that window only; pick a display to see everything again.")
            } else {
                Text("Show and control a single Mac window.")
            }
        }
        .onAppear { receiver.requestWindowList() }
    }

    private func select(_ id: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        receiver.selectWindowView(id)
    }
}

/// A quick route to the remote window chooser without opening session settings.
struct MacWindowsButton: View {
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Label("Windows", systemImage: "rectangle.on.rectangle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .frame(minHeight: 36)
                .background(PhoneHomeStyle.card.opacity(0.94), in: Capsule())
                .overlay(Capsule().strokeBorder(PhoneHomeStyle.buttonBorder, lineWidth: 1))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Choose a Mac window or display.")
        .accessibilityIdentifier("session-windows")
    }
}

struct MacWindowsPanel: View {
    private enum SectionChoice: String, CaseIterable, Identifiable {
        case windows = "Windows"
        case apps = "Dock apps"
        var id: Self { self }
    }

    private enum WindowListProgress: Equatable { case waiting, ready, timedOut }

    @ObservedObject var receiver: StreamReceiver
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var section: SectionChoice = .windows
    @State private var progress: WindowListProgress = .waiting
    @State private var refreshAttempt = 0
    @State private var search = ""
    @State private var launchMessage: String?

    var body: some View {
        AdaptiveNavigation {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !receiver.macApps.isEmpty || section == .apps {
                        Picker("Show", selection: $section) {
                            ForEach(SectionChoice.allCases) { choice in
                                Text(choice.rawValue).tag(choice)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    switch section {
                    case .windows: windowChoices
                    case .apps: appChoices
                    }
                }
                .padding(16)
                .frame(maxWidth: 960)
                .frame(maxWidth: .infinity)
            }
            .background(PhoneHomeStyle.background.ignoresSafeArea())
            .navigationTitle("Mac Windows")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .task(id: refreshAttempt) {
            progress = .waiting
            receiver.requestWindowList(includePreviews: true)
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            if progress == .waiting { progress = .timedOut }
        }
        .onChange(of: receiver.macWindows?.seq) { sequence in
            if sequence != nil { progress = .ready }
        }
        .onDisappear { receiver.discardWindowPreviews() }
    }

    @ViewBuilder private var windowChoices: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Open windows").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if let state = receiver.displayViewState, !state.displays.isEmpty {
                    displayChoices(state)
                }
                if progress == .waiting {
                    ProgressView().controlSize(.small).accessibilityLabel("Refreshing windows")
                }
                Button {
                    refreshAttempt += 1
                } label: {
                    Label("Refresh windows", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(progress == .waiting)
            }

            if let windows = receiver.macWindows?.windows, !windows.isEmpty {
                let grid = GridItem(textSize.isAccessibilitySize ? .flexible() : .adaptive(minimum: 144, maximum: 264),
                                    spacing: 12, alignment: .top)
                LazyVGrid(columns: [grid], alignment: .leading, spacing: 12) {
                    ForEach(windows) { window in
                        windowTile(window, showing: receiver.displayViewState?.viewing == window.id)
                    }
                }
                if progress == .timedOut { status("Couldn’t refresh. Showing the last window list.") }
            } else if progress == .waiting {
                status("Looking for windows on your Mac…")
            } else if progress == .timedOut {
                status("Couldn’t load windows. Try Refresh.")
            } else {
                status("No Mac windows are available to show.")
            }
        }
    }

    private func displayChoices(_ state: DisplayViewState) -> some View {
        Menu {
            ForEach(state.displays) { display in
                Button {
                    receiver.selectDisplayView(display.id)
                    dismiss()
                } label: {
                    Label(display.name.isEmpty ? "Mac display" : display.name,
                          systemImage: state.viewing == display.id ? "checkmark" : "display")
                }
            }
        } label: {
            Label("Whole displays", systemImage: "display")
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(state.switching)
    }

    private func windowTile(_ window: WindowViewDescriptor, showing: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let name = window.title.isEmpty ? (window.app.isEmpty ? "Mac window" : window.app) : window.title
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            receiver.selectWindowView(window.id)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                ZStack {
                    Rectangle().fill(PhoneHomeStyle.background)
                    if let data = receiver.macWindowPreviews[window.id], let preview = UIImage(data: data) {
                        Image(uiImage: preview).resizable().scaledToFit()
                    } else {
                        Image(systemName: "macwindow")
                            .font(.title2.weight(.light))
                            .foregroundStyle(PhoneHomeStyle.idleIcon)
                    }
                }
                .aspectRatio(16.0 / 10, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

                HStack(alignment: .top, spacing: 5) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                        if !window.app.isEmpty && window.app != name {
                            Text(window.app).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 2)
                    if showing { selectionMark }
                }
            }
            .padding(9)
            .background(PhoneHomeStyle.card, in: shape)
            .overlay(shape.strokeBorder(showing ? PhoneHomeStyle.primaryBorder : PhoneHomeStyle.border,
                                        lineWidth: showing ? 2 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(showing ? .isSelected : [])
        .disabled(receiver.displayViewState?.switching == true)
    }

    private var appChoices: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let apps = receiver.macApps.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        return VStack(alignment: .leading, spacing: 9) {
            TextField("Search Dock apps", text: $search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(PhoneHomeStyle.card, in: RoundedRectangle(cornerRadius: 12))

            if let launchMessage { status(launchMessage) }

            if apps.isEmpty {
                status(query.isEmpty ? "No Dock apps were offered by your Mac." : "No Dock apps match your search.")
            }

            ForEach(apps) { app in
                Button {
                    receiver.launchMacApp(app.id)
                    launchMessage = "Requested to open \(app.name) on your Mac. Refresh Windows to find its window."
                } label: {
                    HStack(spacing: 12) {
                        if let icon = app.icon, let image = UIImage(data: icon) {
                            Image(uiImage: image).resizable().scaledToFit().frame(width: 28, height: 28)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: "app").frame(width: 28).accessibilityHidden(true)
                        }
                        Text(app.name)
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(PhoneHomeStyle.card, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHint("Open on your Mac.")
            }
        }
    }

    private var selectionMark: some View {
        Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(PhoneHomeStyle.accent)
            .accessibilityHidden(true)
    }

    private func status(_ message: String) -> some View {
        Text(message).font(.subheadline).foregroundStyle(.secondary)
    }
}

/// The Mac's display arrangement in miniature: the shown display is filled,
/// the phone's own display is outlined in the accent colour. Tappable; the
/// rows below carry the accessible equivalent.
struct DisplayArrangementMiniMap: View {
    let state: DisplayViewState
    let onSelect: (String) -> Void

    var body: some View {
        GeometryReader { geometry in
            let frames = state.displays.map(\.frame)
            let union = frames.dropFirst().reduce(frames.first ?? .zero) { $0.union($1) }
            let scale = union.width > 0 && union.height > 0
                ? min(geometry.size.width / union.width, geometry.size.height / union.height) : 0
            let offset = CGPoint(x: (geometry.size.width - union.width * scale) / 2,
                                 y: (geometry.size.height - union.height * scale) / 2)
            ZStack(alignment: .topLeading) {
                ForEach(state.displays) { display in
                    let rect = CGRect(x: offset.x + (display.frame.minX - union.minX) * scale,
                                      y: offset.y + (display.frame.minY - union.minY) * scale,
                                      width: max(display.frame.width * scale, 10),
                                      height: max(display.frame.height * scale, 8))
                    let viewing = display.id == state.viewing
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(viewing ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.12))
                        .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(display.kind == .own ? Color.accentColor : Color.primary.opacity(0.35),
                                          lineWidth: display.kind == .own ? 2 : 1))
                        .overlay(alignment: .top) {
                            if display.main {
                                Rectangle().fill(Color.primary.opacity(0.45)).frame(height: 2).padding(.horizontal, 3).padding(.top, 2)
                            }
                        }
                        .frame(width: max(rect.width - 2, 8), height: max(rect.height - 2, 6))
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect(display.id) }
                        .offset(x: rect.minX + 1, y: rect.minY + 1)
                }
            }
        }
    }
}
