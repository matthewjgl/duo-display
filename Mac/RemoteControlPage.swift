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
    @State private var showRelaySettings = RemoteAccessHost.shared.server == nil
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var offerOpenAtLogin = false
    @AppStorage("duo.remote.dismissedLoginOffer") private var dismissedLoginOffer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            DuoMacCard("Remote Control", symbol: "globe") {
                Toggle(isOn: Binding(get: { host.enabled }, set: setRemoteControl)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow Remote Control").font(.headline)
                        Text("Let paired phones control your desktop on this local network. Set up a relay to connect from other networks.")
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
                    Label("Away from Home needs a relay address. Wi-Fi / LAN works on the same network.", systemImage: "info.circle")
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

            DuoMacCard("Pair for Away from Home", symbol: "qrcode") {
                Text(pairingInstructions)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(host.server == nil
                     ? "Tailscale is optional once a relay address is configured. Same-network Wi-Fi / LAN and Second Display don’t need a relay."
                     : "Pair in SideExtend on both devices. Tailscale is optional.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if host.checkingRelayForInvitation {
                    HStack {
                        ProgressView().controlSize(.small)
                        Button("Cancel", role: .cancel) { host.cancelInvitation() }
                    }
                } else {
                    HStack(spacing: 10) {
                        Button {
                            host.createInvitation(name: Host.current().localizedName ?? "Mac")
                        } label: { Label("Show pairing QR code", systemImage: "qrcode") }
                        .buttonStyle(.macPrimary)
                        .disabled(!host.enabled || host.server == nil || host.invitation != nil)
                        if host.server == nil {
                            Button("Open Relay settings") { showRelaySettings = true }
                        }
                    }
                }
                if let text = host.invitationStatus {
                    Text(text).font(.caption).foregroundStyle(.secondary)
                }
            }

            TailscaleSetupCard(relayConfigured: host.server != nil)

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
        .sheet(isPresented: Binding(
            get: { host.invitation != nil },
            set: { if !$0, host.invitation != nil { host.cancelInvitation() } }
        )) {
            PairingSheetContent {
                if let invitation = host.invitation {
                    invitationView(invitation)
                }
            }
        }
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

    private func invitationView(_ invitation: RemoteAccessHost.Invitation) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pair for Away from Home").font(.title2.bold())
            HStack(alignment: .top, spacing: 20) {
                Image(nsImage: invitation.image).interpolation(.none).resizable()
                    .frame(width: 200, height: 200)
                    .padding(8).background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("Pairing QR code")
                VStack(alignment: .leading, spacing: 10) {
                    Text(pairingInstructions)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = max(0, Int(invitation.expires.timeIntervalSince(context.date)))
                        Text("Expires in \(remaining / 60):\(String(format: "%02d", remaining % 60))")
                            .font(.headline.monospacedDigit())
                    }
                    Text("Anyone who can see this code can ask to pair. Only approve a phone you trust.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { host.cancelInvitation() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
    }

    private var pairingInstructions: String {
        guard host.enabled else { return "Turn on Allow Remote Control above to show a pairing code." }
        guard host.server != nil else { return "No public relay is bundled in this build. Enter a SideExtend relay URL (wss://…/v1/relay) in Relay settings above to enable QR pairing." }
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

@available(macOS 14.0, *)
private struct TailscaleSetupCard: View {
    let relayConfigured: Bool
    @State private var installed = TailscaleInstallations()
    @Environment(\.openURL) private var openURL

    private static let installer = URL(string: "https://pkgs.tailscale.com/stable/Tailscale-latest-macos.pkg")!
    private static let appStore = URL(string: "https://apps.apple.com/app/tailscale/id1475387142")!
    private static let setupGuide = URL(string: "https://tailscale.com/docs/install/mac")!
    private static let updateGuide = URL(string: "https://tailscale.com/docs/features/client/update")!
    private static let variantsGuide = URL(string: "https://tailscale.com/docs/concepts/macos-variants")!

    var body: some View {
        DuoMacCard("Tailscale for Away from Home", symbol: "lock.shield") {
            Text(relayConfigured
                 ? "Wi-Fi / LAN and the standard Away from Home connection work without Tailscale."
                 : "Wi-Fi / LAN works on the same network without Tailscale. Away from Home requires a SideExtend relay address in Relay settings above; Tailscale is optional.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Set up Tailscale") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("For Tailscale’s post-quantum protection, install version \(RemoteAccess.tailscalePostQuantumMinimumVersion) or later on both devices.")
                    installation
                    Text("Sign in to the same Tailscale network on both devices and approve the VPN prompts. On your phone, turn on Require Tailscale for Away from Home in SideExtend’s Advanced settings.")
                    if !relayConfigured {
                        Text("Add a SideExtend relay address in Relay settings above before you pair.")
                    }
                    Text("SideExtend uses the configured relay for encrypted pairing and connection setup. It can’t verify the other device’s Tailscale version or the handshake.")
                    Link("Tailscale setup guide", destination: Self.setupGuide)
                }
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    @ViewBuilder
    private var installation: some View {
        switch (installed.appStore, installed.standalone) {
        case (.some(let store), .some(let standalone)):
            installationSummary(store)
            installationSummary(standalone)
            Text("Both versions are installed. Follow Tailscale’s instructions to keep just one.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Link("Choose a Tailscale version", destination: Self.variantsGuide)
        case (.some(let store), nil):
            installationSummary(store)
            Link("Check for Updates in the Mac App Store", destination: Self.appStore)
        case (nil, .some(let standalone)):
            installationSummary(standalone)
            if standalone.needsUpdate {
                installerButton("Download Tailscale Update")
            }
            Text("To update, open Tailscale in the menu bar and check for updates.")
                .font(.caption).foregroundStyle(.secondary)
            Link("Tailscale update instructions", destination: Self.updateGuide)
        case (nil, nil):
            installerButton("Download Tailscale for Mac")
        }
    }

    private func installerButton(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                refresh()
                if installed.appStore == nil { openURL(Self.installer) }
            } label: {
                Label(title, systemImage: "arrow.down.circle")
            }
            .buttonStyle(.macPrimary)
            Text("Open the downloaded installer and approve it when macOS asks.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func installationSummary(_ app: TailscaleInstallations.App) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Tailscale \(app.version ?? "version unavailable") · \(app.variant.rawValue)").font(.callout.weight(.medium))
            if app.needsUpdate {
                Text("Update Tailscale for post-quantum protection.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func refresh() { installed = TailscaleInstallations.detect() }
}

private struct TailscaleInstallations {
    enum Variant: String {
        case appStore = "Mac App Store"
        case standalone = "Standalone"

        var bundleIdentifier: String {
            switch self {
            case .appStore: "io.tailscale.ipn.macos"
            case .standalone: "io.tailscale.ipn.macsys"
            }
        }
    }

    struct App {
        let variant: Variant
        let version: String?

        var needsUpdate: Bool {
            version?.compare(RemoteAccess.tailscalePostQuantumMinimumVersion, options: .numeric) == .orderedAscending
        }
    }

    var appStore: App?
    var standalone: App?

    @MainActor
    static func detect() -> Self {
        let applicationFolders = FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        let standardURLs = applicationFolders.map { $0.appendingPathComponent("Tailscale.app", isDirectory: true) }
        func bundleInfo(at url: URL) -> [String: Any]? {
            CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any]
        }
        func installedApp(_ variant: Variant) -> App? {
            let id = variant.bundleIdentifier
            // Prefer a running copy's version when Launch Services knows more than one copy.
            let runningURLs = NSRunningApplication.runningApplications(withBundleIdentifier: id).compactMap(\.bundleURL)
            let knownURLs = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
            let infos = (runningURLs + knownURLs + standardURLs).lazy.compactMap { bundleInfo(at: $0) }
            guard let info = infos.first(where: { $0["CFBundleIdentifier"] as? String == id }) else { return nil }
            return App(variant: variant, version: info["CFBundleShortVersionString"] as? String)
        }
        return Self(appStore: installedApp(.appStore), standalone: installedApp(.standalone))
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
