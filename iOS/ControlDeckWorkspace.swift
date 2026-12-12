import SwiftUI
import UIKit

extension GeometryProxy {
    var horizontalDeskFold: CGRect? {
        guard #available(iOS 27.1, *) else { return nil }
        return reservedRegions(kind: .division).first {
            $0.isActive && ReceiverViewport.isSidewaysDeskFold($0.frame, in: size)
        }?.frame
    }
}

/// The Mac screen with either a switchable input panel or the Classic Mac keyboard and trackpad.
struct ControlDeckWorkspace<Video: View>: View {
    @ObservedObject var receiver: StreamReceiver
    let inputEnabled: Bool
    let folded: Bool
    let openSessionControls: () -> Void
    /// The space the Mac screen gets, in points; nil when the deck goes away.
    let reportVideoArea: (CGSize?) -> Void
    let video: Video

    @StateObject private var keyboard = DeskKeyboardController()
    @StateObject private var dictation = DeckDictation()
    @StateObject private var status = DeckStatus()
    @AppStorage(ControlDeckPanel.storageKey) private var storedPanel = ControlDeckPanel.keyboard.rawValue
    @AppStorage(ControlDeckAppearance.storageKey) private var appearance = ControlDeckAppearance.defaultAppearance
    @AppStorage(ClassicMacFinish.storageKey) private var classicMacFinish = ClassicMacFinish.defaultFinish
    @State private var foldedPanel = ControlDeckPanel.trackpad
    @State private var collapsed = false
    @AppStorage(PhoneStreamingOptions.key) private var storedOptions = PhoneStreamingOptions().encoded
    @State private var showDisplays = false
    /// The window's safe area. The streaming view ignores the safe area, so
    /// the GeometryReader below reports none.
    @State private var windowInsets = EdgeInsets()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(receiver: StreamReceiver, inputEnabled: Bool, folded: Bool, openSessionControls: @escaping () -> Void,
         reportVideoArea: @escaping (CGSize?) -> Void, @ViewBuilder video: () -> Video) {
        self.receiver = receiver; self.inputEnabled = inputEnabled; self.folded = folded
        self.openSessionControls = openSessionControls
        self.reportVideoArea = reportVideoArea; self.video = video()
    }

    private var options: PhoneStreamingOptions { PhoneStreamingOptions.decode(storedOptions) ?? .init() }

    private var classicFinish: ClassicMacFinish? { appearance == .classicMac ? classicMacFinish : nil }

    private var content: ControlDeckContent {
        let preferred = folded ? foldedPanel : ControlDeckPanel(rawValue: storedPanel) ?? .keyboard
        return .shown(appearance: appearance, preferred: preferred,
                      keyboard: receiver.macSupportsKeyboard, trackpad: receiver.macSupportsTrackpad)
    }

    private var facts: ControlDeckFacts {
        var facts = ControlDeckFacts()
        facts.keyboard = receiver.macSupportsKeyboard
        facts.physicalKeys = receiver.macSupportsKeyboardKeys
        facts.trackpad = receiver.macSupportsTrackpad
        if let state = receiver.displayViewState, state.hasAlternatives || receiver.remoteSession { facts.displays = true }
        facts.apps = receiver.macApps
        if receiver.sessionAudio && !receiver.macAudioUnavailable { facts.macAudio = options.playAudio }
        if receiver.macSupportsPrivacyScreen { facts.privacyScreen = receiver.privacyScreenOn }
        if receiver.macSupportsKeyboard && DeckDictation.isSupported { facts.dictation = dictation.isListening }
        return facts
    }

    var body: some View {
        GeometryReader { geometry in
            let own = geometry.safeAreaInsets
            let insets = EdgeInsets(top: max(own.top, windowInsets.top), leading: max(own.leading, windowInsets.leading),
                                    bottom: max(own.bottom, windowInsets.bottom), trailing: max(own.trailing, windowInsets.trailing))
            let content = content
            let layout = ControlDeckLayout.make(size: geometry.size, insets: insets, video: receiver.videoSize,
                                                panel: content.layoutPanel, collapsed: collapsed, fold: geometry.horizontalDeskFold)
            ZStack(alignment: .topLeading) {
                ControlDeckStyle.background
                video.frame(width: layout.video.width, height: layout.video.height)
                    .offset(x: layout.video.minX, y: layout.video.minY)
                ControlDeckPanelBackground(classicFinish: classicFinish).place(layout.panel)
                if layout.grabber != .zero {
                    ControlDeckGrabber(collapsed: layout.collapsed, setCollapsed: setCollapsed).place(layout.grabber)
                }
                ControlDeckToolbarView(entries: ControlDeckToolbar.entries(panel: content.layoutPanel, facts: facts,
                                                                           appearance: appearance),
                                       perform: perform, foreground: classicFinish?.toolbarColor ?? .white)
                    .place(layout.toolbar)
                if !layout.collapsed { deckBody(layout, content: content) }
                if let line = statusLine {
                    ControlDeckStatusLine(text: line, listening: dictation.isListening)
                        .frame(maxWidth: max(0, layout.panel.width - 24))
                        .position(x: layout.panel.midX, y: max(layout.video.minY + 20, layout.panel.minY - layout.grabber.height - 20))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: layout.collapsed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: content)
            .onAppear { reportVideoArea(layout.videoArea.size) }
            .onChange(of: layout.videoArea.size) { reportVideoArea($0) }
            .onChange(of: geometry.size) { _ in keyboard.reset() }
        }
        .background(WindowSafeAreaReader { windowInsets = $0 }.allowsHitTesting(false).accessibilityHidden(true))
        // The system keyboard (globe) overlays the deck; it must not resize
        // the desktop a second time.
        .ignoresSafeArea(.keyboard)
        .environment(\.colorScheme, .dark)
        .sheet(isPresented: $showDisplays) { SessionDisplays(receiver: receiver).environment(\.colorScheme, .dark) }
        .alert(item: $dictation.problem) { problem in
            if problem.opensSettings {
                return Alert(title: Text(problem.title), message: Text(problem.message),
                             primaryButton: .default(Text("Open Settings")) { DeckDictation.openSettings() },
                             secondaryButton: .cancel())
            }
            return Alert(title: Text(problem.title), message: Text(problem.message), dismissButton: .default(Text("OK")))
        }
        .onAppear { configure() }
        .onDisappear { keyboard.reset(); dictation.cancel(); reportVideoArea(nil) }
        .onChange(of: scenePhase) { phase in if phase != .active { keyboard.reset(); dictation.cancel() } }
        .onChange(of: inputEnabled) { enabled in if !enabled { keyboard.reset(); dictation.cancel() } }
        .onChange(of: folded) { _ in
            foldedPanel = .trackpad
            keyboard.reset()
            dictation.cancel()
            receiver.hidePhoneKeyboard()
            receiver.resetInputs()
        }
        .onChange(of: receiver.connected) { _ in keyboard.reset(); dictation.cancel(); sync() }
        .onChange(of: receiver.macSupportsKeyboardKeys) { _ in sync() }
        .onChange(of: receiver.macSupportsSystemKeys) { _ in sync() }
        .onChange(of: receiver.keyboardPresentation) { _ in sync() }
        .onChange(of: receiver.keyboardPresentation.focus?.token) { token in keyboard.focusChanged(to: token); dictation.cancel() }
    }

    @ViewBuilder private func deckBody(_ layout: ControlDeckLayout, content: ControlDeckContent) -> some View {
        switch content {
        case .single(.keyboard):
            keyboard(in: layout.body, keyHeight: layout.keyHeight, functionKeyHeight: layout.functionKeyHeight)
        case .single(.trackpad):
            trackpad(in: layout.body)
        case .keyboardAndTrackpad:
            let classic = ClassicMacInputLayout(body: layout.body)
            keyboard(in: classic.keyboard, keyHeight: classic.keyHeight, functionKeyHeight: classic.functionKeyHeight)
            trackpad(in: classic.trackpad)
        }
    }

    private func keyboard(in frame: CGRect, keyHeight: CGFloat, functionKeyHeight: CGFloat) -> some View {
        ZStack {
            ControlDeckKeyboardTray(appearance: appearance)
            DeskKeyboardView(controller: keyboard, keyHeight: keyHeight, functionKeyHeight: functionKeyHeight,
                             appearance: appearance)
                .padding(ControlDeckLayout.trayPadding)
        }
        .frame(width: frame.width, height: frame.height)
        .clipped()
        .offset(x: frame.minX, y: frame.minY)
        .allowsHitTesting(inputEnabled)
    }

    private func trackpad(in frame: CGRect) -> some View {
        TrackpadPad(receiver: receiver, inputEnabled: inputEnabled, cornerRadius: 18, classicFinish: classicFinish)
            .place(frame)
            .accessibilityElement()
            .accessibilityLabel("Trackpad")
            .accessibilityHint("Move the Mac pointer. Tap to click, hold then move to drag, two fingers to scroll.")
            .accessibilityIdentifier("deck-trackpad")
    }

    private var statusLine: String? {
        if let transcript = dictation.transcript { return transcript.isEmpty ? "Listening…" : transcript }
        return status.text
    }

    private func setCollapsed(_ value: Bool) {
        guard value != collapsed else { return }
        keyboard.reset()
        collapsed = value
    }

    /// Keys give their own feedback when the Mac accepts them; the rest here.
    private func perform(_ action: ControlDeckAction) {
        guard inputEnabled || !action.sendsInput else { return }
        switch action {
        case .escape, .tab, .returnKey, .interrupt, .dictation: break
        default: PhoneHaptics.key()
        }
        switch action {
        case .nativeKeyboard:
            guard keyboard.typingAvailable else { return status.show(typingStatus) }
            keyboard.reset()
            receiver.showPhoneKeyboard()
        case .sessionControls: openSessionControls()
        case .displays: showDisplays = true
        case .app(let id): receiver.launchMacApp(id)
        case .macAudio:
            var updated = options
            updated.playAudio.toggle()
            storedOptions = updated.encoded
            if !dictation.isListening { receiver.setPhoneAudioPlayback(updated.playAudio) }
        case .privacyScreen: receiver.setPrivacyScreen(!receiver.privacyScreenOn)
        case .escape: keyboard.deliver(.key("escape", []))
        case .tab: keyboard.deliver(.key("tab", []))
        case .returnKey: keyboard.deliver(.enter)
        case .interrupt: keyboard.deliver(.key("c", ["control"]))
        case .dictation: keyboard.deliver(.dictation)
        case .switchPanel:
            guard case .single(let panel) = content else { return }
            keyboard.reset()
            dictation.cancel()
            receiver.hidePhoneKeyboard()
            if folded { foldedPanel = panel.other }
            else { storedPanel = panel.other.rawValue }
        }
    }

    private var typingStatus: String {
        DeskKeyboardStatus.text(macSupportsKeyboard: receiver.macSupportsKeyboard,
                                physicalKeys: receiver.macSupportsKeyboardKeys,
                                focus: receiver.keyboardPresentation.focus) ?? "Click a text field on your Mac to type."
    }

    private func sync() {
        keyboard.physicalKeysSupported = receiver.macSupportsKeyboardKeys
        keyboard.systemKeysSupported = receiver.macSupportsSystemKeys
        keyboard.typingAvailable = DeskKeyboardStatus.typingAvailable(macSupportsKeyboard: receiver.macSupportsKeyboard,
                                                                      focus: receiver.keyboardPresentation.focus)
    }

    private func configure() {
        keyboard.focusChanged(to: receiver.keyboardPresentation.focus?.token)
        sync()
        // The user's Input haptics setting (Off/Light/Standard/Strong), read per key.
        keyboard.feedback = { PhoneHaptics.key() }
        let receiver = self.receiver, status = self.status
        keyboard.onRejected = { [weak keyboard] output in
            guard let keyboard else { return }
            if output.needsTyping && !keyboard.typingAvailable {
                status.show(DeskKeyboardStatus.text(macSupportsKeyboard: receiver.macSupportsKeyboard,
                                                    physicalKeys: receiver.macSupportsKeyboardKeys,
                                                    focus: receiver.keyboardPresentation.focus) ?? "Click a text field on your Mac to type.")
            } else {
                status.show("This key needs the latest SideExtend on your Mac.")
            }
        }
        keyboard.send = { [weak receiver, weak dictation] output in
            guard let receiver else { return false }
            switch output {
            case .text(let text): return receiver.sendDeskKeyboard(.text, text: text)
            case .backspace: return receiver.sendDeskKeyboard(.backspace)
            case .enter: return receiver.sendDeskKeyboard(.enter)
            case .key(let name, let modifiers): return receiver.sendDeskKeyboard(.key, key: name, modifiers: modifiers)
            case .system(let key): return receiver.sendSystemKey(key)
            case .missionControl:
                guard receiver.macActions.contains(.missionControl) else { return false }
                receiver.performMacAction(.missionControl)
                return true
            case .dictation:
                guard let dictation else { return false }
                dictation.toggle()
                return true
            }
        }
        dictation.deliver = { [weak receiver] text in
            guard let receiver else { return }
            for chunk in KeyboardText.chunks(text, maxUnits: 1024) {
                guard receiver.sendDeskKeyboard(.text, text: String(decoding: chunk, as: UTF16.self)) else { return }
            }
        }
        dictation.pauseMacAudio = { [weak receiver] pause in
            guard let receiver else { return }
            receiver.setPhoneAudioPlayback(pause ? false : PhoneStreamingOptions.load().playAudio)
        }
    }
}

/// Reports the window's safe area insets (Dynamic Island, home indicator).
private struct WindowSafeAreaReader: UIViewRepresentable {
    let changed: (EdgeInsets) -> Void

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.isUserInteractionEnabled = false
        view.changed = changed
        return view
    }
    func updateUIView(_ view: ReaderView, context: Context) { view.changed = changed }

    final class ReaderView: UIView {
        var changed: ((EdgeInsets) -> Void)?
        private var last: UIEdgeInsets?
        override func didMoveToWindow() { super.didMoveToWindow(); report() }
        override func layoutSubviews() { super.layoutSubviews(); report() }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); report() }
        private func report() {
            guard let insets = window?.safeAreaInsets, insets != last else { return }
            last = insets
            let edges = EdgeInsets(top: insets.top, leading: insets.left, bottom: insets.bottom, trailing: insets.right)
            DispatchQueue.main.async { [weak self] in self?.changed?(edges) }
        }
    }
}

/// A short status line that clears itself.
@MainActor
final class DeckStatus: ObservableObject {
    @Published private(set) var text: String?
    private var token = 0

    func show(_ message: String) {
        token += 1
        let current = token
        text = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.token == current else { return }
            self.text = nil
        }
    }
}

private extension View {
    /// Size and place a view at a layout rect inside a top-leading ZStack.
    func place(_ rect: CGRect) -> some View {
        frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
    }
}

#if DEBUG
/// `-DuoUIPreviewControlDesktop YES`: placeholder Dock apps and desktop
/// picture for the simulator, drawn locally. DEBUG builds only.
enum ControlDeckPreviewFixture {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "DuoUIPreviewControlDesktop") }

    static func apps() -> [MacAppShortcut] {
        [("com.example.preview.messages", "Messages", "message.fill", UIColor.systemGreen),
         ("com.example.preview.browser", "Browser", "globe", UIColor.systemBlue),
         ("com.example.preview.terminal", "Terminal", "terminal.fill", UIColor.darkGray),
         ("com.example.preview.notes", "Notes", "note.text", UIColor.systemOrange)].map { id, name, symbol, color in
            MacAppShortcut(id: id, name: name, icon: icon(symbol: symbol, color: color))
        }
    }

    private static func icon(symbol: String, color: UIColor) -> Data? {
        let size = CGSize(width: 64, height: 64)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 4)
            color.setFill(); UIBezierPath(roundedRect: rect, cornerRadius: 13).fill()
            let glyph = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            glyph?.draw(in: CGRect(x: 32 - 15, y: 32 - 13, width: 30, height: 26))
        }.pngData()
    }

    /// A Mac-shaped desktop: menu bar, a window and the Dock.
    static func desktop(size: CGSize) -> CGImage? {
        UIGraphicsImageRenderer(size: size).image { context in
            let cg = context.cgContext
            let colors = [UIColor(red: 0.18, green: 0.25, blue: 0.42, alpha: 1).cgColor, UIColor(red: 0.05, green: 0.07, blue: 0.14, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            UIColor.black.withAlphaComponent(0.35).setFill()
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height * 0.028))
            let window = CGRect(x: size.width * 0.12, y: size.height * 0.12, width: size.width * 0.62, height: size.height * 0.58)
            UIColor(white: 0.16, alpha: 1).setFill(); UIBezierPath(roundedRect: window, cornerRadius: 14).fill()
            ("Mac desktop (UI preview)" as NSString).draw(at: CGPoint(x: window.minX + 28, y: window.minY + 40),
                                                          withAttributes: [.font: UIFont.systemFont(ofSize: size.height * 0.035, weight: .semibold), .foregroundColor: UIColor.white])
            let count = 10, tile = min(size.height * 0.07, size.width / (CGFloat(count) * 1.2 + 1.5))
            let dock = CGRect(x: (size.width - CGFloat(count) * tile * 1.2) / 2 - tile * 0.2, y: size.height - tile * 1.35,
                              width: CGFloat(count) * tile * 1.2 + tile * 0.2, height: tile * 1.25)
            UIColor.white.withAlphaComponent(0.22).setFill(); UIBezierPath(roundedRect: dock, cornerRadius: tile * 0.35).fill()
            let hues: [CGFloat] = [0.58, 0.33, 0.08, 0.0, 0.75, 0.5, 0.12, 0.9, 0.42, 0.66]
            for i in 0..<count {
                UIColor(hue: hues[i], saturation: 0.6, brightness: 0.9, alpha: 1).setFill()
                let rect = CGRect(x: dock.minX + tile * 0.2 + CGFloat(i) * tile * 1.2, y: dock.minY + tile * 0.12, width: tile, height: tile)
                UIBezierPath(roundedRect: rect, cornerRadius: tile * 0.23).fill()
            }
        }.cgImage
    }
}
#endif
