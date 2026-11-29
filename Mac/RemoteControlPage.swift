import SwiftUI
import AppKit
import ServiceManagement

/// Mac "Remote Control" page: on/off, relay service, account-free QR pairing,
/// per-device access, the live session and the Privacy Screen.
@available(macOS 14.0, *)
struct RemoteControlPage: View {
    let needsPermissions: Bool
    let openPermissions: () -> Void
    @ObservedObject private var host = RemoteAccessHost.shared
    @State private var serverDraft = RemoteAccessHost.shared.serverText
    @State private var serverError: String?
    @State private var showRelaySettings = false
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var offerOpenAtLogin = false
    @AppStorage("duo.remote.dismissedLoginOffer") private var dismissedLoginOffer = false
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            DuoMacCard("Remote Control", symbol: "globe") {
                Toggle(isOn: Binding(get: { host.enabled }, set: setRemoteControl)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow Remote Control").font(.headline)
                        Text("Allow paired phones to control your desktop or connect as a second display from other networks.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                Toggle(isOn: Binding(get: { host.widgetSnapshotsEnabled }, set: host.setWidgetSnapshotsEnabled)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow widget snapshots").font(.headline)
                        Text("Let paired phones refresh a Home Screen preview of this Mac on the same network while it’s awake and unlocked.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .disabled(!host.enabled)
                Label(host.status, systemImage: host.active != nil ? "dot.radiowaves.left.and.right" : "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityLabel("Status: \(host.status)")
                if needsPermissions {
                    Button("Review Screen Recording and input permissions", action: openPermissions)
                }
                #if !DEBUG
                Toggle("Open SideExtend at login", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval }, set: setOpenAtLogin))
                if loginStatus == .requiresApproval {
                    Text("macOS approval is needed before SideExtend can open at login.")
                        .font(.caption).foregroundStyle(.orange)
                    Button("Review Login Items in System Settings") { SMAppService.openSystemSettingsLoginItems() }
                }
                Text(loginStatus == .enabled
                     ? "After a restart, paired phones can connect once you sign in and the Mac is awake and unlocked."
                     : "Turn on Open SideExtend at login so paired phones can connect after you sign in again.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.orange) }
                #endif
                if host.server == nil {
                    Label("Away from Home isn’t available in this build yet. Use Wi-Fi or USB when your iPhone is nearby.", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                DisclosureGroup("Relay settings", isExpanded: $showRelaySettings) {
                    HStack {
                        TextField("wss://relay.example.com/v1/relay", text: $serverDraft)
                            .textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                            .onSubmit(saveServer)
                            .accessibilityLabel("Relay service address")
                        Button("Save", action: saveServer).disabled(serverDraft == host.serverText)
                    }
                    let hint = host.bundledRelay == nil
                        ? "The relay forwards encrypted traffic when a direct connection is unavailable."
                        : "Leave the field empty to use the SideExtend relay."
                    Text(serverError ?? hint)
                        .font(.caption).foregroundStyle(serverError == nil ? Color.secondary : Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            DuoMacCard("Pair a phone with a QR code", symbol: "qrcode") {
                Text(pairingInstructions)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let invitation = host.invitation {
                    HStack(alignment: .top, spacing: 20) {
                        Image(nsImage: invitation.image).interpolation(.none).resizable()
                            .frame(width: 200, height: 200)
                            .padding(8).background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityLabel("Pairing QR code")
                        VStack(alignment: .leading, spacing: 10) {
                            let remaining = max(0, Int(invitation.expires.timeIntervalSince(now)))
                            Text("Expires in \(remaining / 60):\(String(format: "%02d", remaining % 60))")
                                .font(.headline.monospacedDigit())
                            Text("Anyone who can see this code can ask to pair, so you still approve the phone by name and code.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Button("Cancel", role: .cancel) { host.cancelInvitation() }
                        }
                    }
                } else if host.checkingRelayForInvitation {
                    HStack {
                        ProgressView().controlSize(.small)
                        Button("Cancel", role: .cancel) { host.cancelInvitation() }
                    }
                } else {
                    Button {
                        host.createInvitation(name: Host.current().localizedName ?? "Mac")
                    } label: { Label("Show pairing QR code", systemImage: "qrcode") }
                    .buttonStyle(.macPrimary)
                    .disabled(!host.enabled || host.server == nil)
                }
                if let text = host.invitationStatus {
                    Text(text).font(.caption).foregroundStyle(.secondary)
                }
            }

            DuoMacCard("Devices", symbol: "iphone") {
                if host.trustedPeers.isEmpty {
                    Text("No paired phones yet.").font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(host.trustedPeers) { peer in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(peer.name).lineLimit(1).truncationMode(.middle)
                                Text(host.mailboxStates[peer.id] ?? (host.disabledPeers.contains(peer.id) ? "Remote Control off" : "Not connected to the relay"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("Remote Control", isOn: Binding(get: { !host.disabledPeers.contains(peer.id) },
                                                                   set: { host.setPeer(peer.id, allowed: $0) }))
                                .toggleStyle(.switch).labelsHidden()
                                .accessibilityLabel("Allow Remote Control for \(peer.name)")
                        }
                        .padding(.vertical, 2)
                    }
                    Text("To remove a phone completely, use Forget in Displays → paired devices. Revoked phones can never reconnect without pairing again.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            if let active = host.active {
                DuoMacCard("Active session", symbol: "dot.radiowaves.left.and.right") {
                    Text("\(active.name) · \(active.path == "relay" ? "via relay (end-to-end encrypted)" : active.path == "direct" ? "direct connection" : "connecting…")")
                    HStack {
                        Button(host.curtain.engaged ? "Turn Off Privacy Screen" : "Turn On Privacy Screen") {
                            host.setPrivacy(!host.curtain.engaged)
                        }
                        Button("End Session", role: .destructive) { host.endSession("Ended on the Mac.") }
                    }
                    Text("Privacy Screen blacks out this Mac’s displays while the phone still sees them. It is not a lock: anyone here can turn it off.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onReceive(tick) { now = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
        .alert("Open SideExtend at login?", isPresented: $offerOpenAtLogin) {
            Button("Open at Login") { setOpenAtLogin(true) }
            Button("Later", role: .cancel) { dismissedLoginOffer = true }
        } message: {
            Text("Your paired phones can connect after you sign in without opening SideExtend yourself.")
        }
    }

    private var pairingInstructions: String {
        guard host.enabled else { return "Turn on Allow Remote Control above to show a pairing code." }
        guard host.server != nil else { return "Add a relay address above to show a pairing code." }
        return "Scan the code in SideExtend on your phone. Check the matching six-digit code and approve on both devices for a new pairing."
    }

    private func setRemoteControl(_ enabled: Bool) {
        host.setEnabled(enabled)
        #if !DEBUG
        loginStatus = SMAppService.mainApp.status
        offerOpenAtLogin = enabled && loginStatus == .notRegistered && !dismissedLoginOffer
        #endif
    }

    private func setOpenAtLogin(_ enabled: Bool) {
        loginError = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = "Couldn’t change Open at Login. Check SideExtend under Login Items in System Settings."
        }
        loginStatus = SMAppService.mainApp.status
    }

    private func saveServer() {
        serverError = host.setServer(serverDraft) ? nil : "Use a secure relay URL ending in /v1/relay, or enter its host and port."
    }
}

/// Always-visible exit while the Privacy Screen is on (the menu bar stays above it).
@available(macOS 14.0, *)
struct PrivacyScreenBanner: View {
    @ObservedObject private var host = RemoteAccessHost.shared
    var body: some View {
        if host.curtain.engaged {
            HStack {
                Label("Privacy Screen is on", systemImage: "eye.slash.fill").font(.headline)
                Spacer()
                Button("Turn Off Privacy Screen") { host.curtain.disengage(reason: "Turned off at the Mac") ; host.objectWillChange.send() }
                    .buttonStyle(.macPrimary).keyboardShortcut(.escape, modifiers: [])
            }
            .padding(12).background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
