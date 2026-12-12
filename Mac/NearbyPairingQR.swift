import SwiftUI

struct NearbyPairingVisibilityCard: View {
    @ObservedObject var discovery: PairingDiscovery
    let showCode: () -> Void

    var body: some View {
        DuoMacCard("Wi-Fi pairing", symbol: "wifi") {
            Toggle("Visible to new devices on Wi-Fi", isOn: Binding(
                get: { discovery.advertisement != .off },
                set: { discovery.setNearbyVisibility($0, name: Host.current().localizedName ?? "Mac") }
            ))
            Text(detail).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if discovery.listenerPort != nil {
                Button(action: showCode) { Label("Pairing code", systemImage: "qrcode") }
            }
            if discovery.registrationBlocked {
                Button("Open Local Network Settings") { PermissionMonitor.openPrivacyPane("Privacy_LocalNetwork") }
            }
            if [.denied, .unavailable, .qrOnly].contains(discovery.advertisement) {
                Button("Retry discovery") { discovery.recover() }
            }
        }
    }

    private var detail: String {
        switch discovery.advertisement {
        case .off: return "New pairing is off. Paired devices can still connect."
        case .starting: return "Starting nearby discovery…"
        case .registered: return "Advertising on this network. On your iPhone, open SideExtend and select this Mac under Nearby Macs."
        case .qrOnly: return "Automatic discovery is unavailable. Open Pairing code to pair on the same network."
        case .denied: return "macOS blocked local network access. Allow SideExtend in Local Network settings, then retry discovery."
        case .unavailable: return "The local pairing listener is unavailable. SideExtend will retry automatically."
        }
    }
}

/// Both pairing codes and the subsequent approval belong in a separate
/// sheet so they stay outside the remotely visible workspace.
struct PairingSheetContent<Invitation: View>: View {
    @ObservedObject private var approval = PairingApprovalCoordinator.shared
    @ViewBuilder var invitation: () -> Invitation

    var body: some View {
        Group {
            if approval.prompt != nil {
                PairingApprovalContent(pairing: approval)
            } else {
                invitation()
            }
        }
        .frame(width: 560)
        .onAppear { approval.showsApprovalInPairingSheet = NSApp.isActive }
        .onDisappear { approval.showsApprovalInPairingSheet = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            approval.showsApprovalInPairingSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            approval.showsApprovalInPairingSheet = false
        }
    }
}

struct NearbyPairingQRSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var discovery: PairingDiscovery = .shared
    @State private var copiedLink: String?

    var body: some View {
        PairingSheetContent { inviteContent }
    }

    private var inviteContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pair an iPhone on this network").font(.title2.bold())
            if let invite = discovery.nearbyInvite {
                HStack(alignment: .top, spacing: 20) {
                    if let image = RemoteAccessHost.qrImage(invite.text) {
                        Image(nsImage: image).interpolation(.none).resizable()
                            .frame(width: 200, height: 200)
                            .padding(8).background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityLabel("Nearby pairing QR code")
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("On your iPhone, scan the QR code or tap **Enter pairing code** and type:")
                        Text(invite.manualCode)
                            .font(.system(.title3, design: .monospaced).weight(.semibold))
                            .textSelection(.enabled)
                            .accessibilityIdentifier("nearby-manual-pairing-code")
                        Text("Then compare the six-digit verification code and approve on both devices.")
                        if discovery.isPairing {
                            ProgressView("Checking the iPhone’s request…")
                                .controlSize(.small)
                        }
                        Button {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            if pasteboard.setString(invite.text, forType: .string) { copiedLink = invite.text }
                        } label: {
                            let copied = copiedLink == invite.text
                            Label(copied ? "Copied" : "Copy pairing link", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .help("Use this link in SideExtend on the iPhone if you can't scan the code.")
                        Text("Use the same local network. For Away from Home, open Remote Control.")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("If your iPhone can’t reach this Mac, check that the network allows devices to communicate and the Mac firewall allows SideExtend.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Label(unavailableDetail, systemImage: "wifi.exclamationmark")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
    }

    private var unavailableDetail: String {
        switch discovery.advertisement {
        case .off: return "Turn on Visible to new devices on Wi-Fi in Devices to show a pairing code."
        case .denied: return "Allow SideExtend in System Settings → Privacy & Security → Local Network, then retry discovery."
        case .starting: return "Waiting for the local pairing listener…"
        case .unavailable: return "The local pairing listener is unavailable. Close this window and retry discovery."
        case .qrOnly, .registered: return "The Mac needs a local network address to create a pairing code. Connect it to the same network as the iPhone."
        }
    }
}
