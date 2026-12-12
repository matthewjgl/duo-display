#if DEBUG
import SwiftUI
import AVFoundation
import CryptoKit

/// Isolated simulator fixture. This host never starts listeners, connects to a
/// Mac, posts input, changes display arrangements, or persists a pairing key.
struct PhoneUIPreviewHost:View {
    let scene:String
    @StateObject private var receiver = StreamReceiver(displayLayer:AVSampleBufferDisplayLayer(),deviceKind:"iPhone",fallbackServiceName:"UI Preview")
    @StateObject private var pairing = PairingApprovalCoordinator(ownID:"preview-phone",alreadyTrusted:{ _ in false },save:{_,_ in throw SecurePairingKeyStore.StoreError.invalidPeer})
    @State private var showing = true
    var body:some View {
        if scene == "waiting-for-mac" {
            if showing {
                RemoteConnectionStage(name: "Studio Mac", mode: .desktop, route: .wifi,
                                      progress: .waitingForMacWake, compact: false) { showing = false }
            } else {
                Text("Reconnect canceled")
            }
        } else if scene == "session-panel" {
            SessionPanelPreview()
        } else {
            standardPreview
        }
    }

    private var standardPreview: some View {
        Color(.systemGroupedBackground).ignoresSafeArea()
            .overlay { Text("SideExtend UI preview\nNo live connection").multilineTextAlignment(.center).foregroundStyle(.secondary) }
            .sheet(isPresented:Binding(get:{showing && scene != "settings" && scene != "welcome"},set:{showing = $0})) {
                if scene == "pairing" { PhonePairingSheet(pairing:pairing) }
                else if scene == "arrangement" { AdaptiveNavigation { PhoneArrangementView(receiver:receiver) } }
                else { SettingsView(receiver:receiver,openKeyboard:{showing = false}) }
            }
            .fullScreenCover(isPresented:Binding(get:{showing && (scene == "settings" || scene == "welcome")},set:{showing = $0})) {
                if scene == "welcome" { OnboardingView(onClose: { showing = false }, onPair: { _ in }) }
                else { SettingsView(receiver:receiver,openKeyboard:{showing = false}) }
            }
            .onAppear {
                receiver.debugGoOffline();receiver.debugConfigureUIControls()
                if scene == "pairing" {
                    try? pairing.begin(peerID:"preview-mac",name:"Matthew’s MacBook Pro",material:.init(key:SymmetricKey(data:Data(repeating:1,count:32)),verificationCode:"417829"))
                }
            }
    }
}

/// The in-session panel with every control offered, a saved arrangement and
/// no connection. Toggles and levels change in place so a tap is visible.
/// `-DuoUIPreviewResetArrangement YES` starts from the standard order.
private struct SessionPanelPreview: View {
    @AppStorage(SessionPanelArrangement.storageKey) private var arrangement = SessionPanelArrangement.standard
    @State private var facts = SessionPanelPreview.everything
    @State private var open = true

    private static var everything: SessionPanelFacts {
        var facts = SessionPanelFacts()
        facts.macName = "Studio MacBook Pro"
        facts.latencyMs = 18
        facts.fps = 60
        facts.mbps = 22.4
        facts.route = SessionRouteLabel(phase: .streaming(.wifi), desktopRoute: nil, path: nil)
        facts.keyboard = .init(visible: false, canShow: true)
        facts.trackpadSupported = true
        facts.inputMode = .trackpad
        facts.deskMode = false
        facts.displays = .init(follow: true)
        facts.matchMacResolution = true
        facts.privacyScreen = false
        facts.audioLevel = 0.6
        facts.frameCapture = true
        facts.macActions = Set(MacAction.allCases)
        return facts
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.16, green: 0.30, blue: 0.52), Color(red: 0.42, green: 0.25, blue: 0.48)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
            if open {
                SessionControlPanel(snapshot: SessionPanelSnapshot(facts), arrangement: $arrangement,
                                    perform: perform, close: { open = false })
            } else {
                Button("Open session controls") { open = true }
                    .accessibilityIdentifier("session-panel-open")
            }
        }
        .onAppear {
            if UserDefaults.standard.bool(forKey: "DuoUIPreviewResetArrangement") { arrangement = .standard }
        }
    }

    private func perform(_ control: SessionControl, _ input: SessionControlInput) {
        switch (control, input) {
        case (.keyboard, _): facts.keyboard?.visible.toggle()
        case (.stats, _): facts.stats.toggle()
        case (.viewOnly, _): facts.viewOnly.toggle()
        case (.clipboard, _): facts.clipboardSync.toggle()
        case (.privacyScreen, _): facts.privacyScreen?.toggle()
        case (.fitMode, _): facts.matchMacResolution?.toggle()
        case (.followMouse, _): facts.displays?.follow.toggle()
        case (.zoom, _): facts.zoom = SessionZoom.next(after: facts.zoom)
        case (.inputMode, .mode(let mode)): facts.inputMode = mode
        case (.volume, .level(let level)): facts.audioLevel = level
        default: break
        }
    }
}
#endif
