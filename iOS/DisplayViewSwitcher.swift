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
    var openSettings: () -> Void

    @AppStorage("sessionControlX") private var x = 1.0
    @AppStorage("sessionControlY") private var y = 0.68
    @GestureState private var drag: CGSize?
    @State private var bubbleFrame: CGRect?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let hitDiameter: CGFloat = 48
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
            bubble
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
    @State private var sheet: SessionPanelSheet?
    @State private var alert: SessionPanelAlert?
    @State private var disconnecting = false

    private var options: PhoneStreamingOptions { PhoneStreamingOptions.decode(storedOptions) ?? .init() }

    var body: some View {
        SessionControlPanel(snapshot: SessionPanelSnapshot(facts), avoiding: avoiding, perform: perform, close: dismiss)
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
        facts.latencyMs = live.latencyMs.isFinite && live.latencyMs > 0 ? live.latencyMs : nil
        facts.fps = live.fps > 0 ? live.fps : nil
        facts.mbps = receiver.perf.mbps > 0 ? receiver.perf.mbps : nil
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
        case .deskMode: deskMode?.wrappedValue.toggle()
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
        // Retire Away from Home first so it cannot reconnect after a user disconnect.
        let remote = RemoteAccessClient.shared
        if remote.ownsSession { remote.userDisconnect(completion: completion) }
        else { disconnectForUser(completion: completion) }
    }
}

/// Which Mac display the stream shows, as a sheet from the session panel.
private struct SessionDisplays: View {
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
