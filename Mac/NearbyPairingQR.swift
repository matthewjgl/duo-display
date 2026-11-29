import SwiftUI

/// A QR code an iPhone can scan to pair over this Wi-Fi when it can't find
/// the Mac automatically. Both screens still show a code to compare and approve.
struct NearbyPairingQRSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var discovery = PairingDiscovery.shared

    private var invite: LocalPairingInvite? {
        guard let port = discovery.listenerPort else { return nil }
        let hosts = LocalPairingInvite.hosts(fromCandidates: RemoteAccessClient.localCandidates(port: 0))
        return LocalPairingInvite(name: Host.current().localizedName ?? "Mac", port: port, hosts: hosts)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pair an iPhone on this network").font(.title2.bold())
            if let invite, let image = RemoteAccessHost.qrImage(invite.text) {
                HStack(alignment: .top, spacing: 20) {
                    Image(nsImage: image).interpolation(.none).resizable()
                        .frame(width: 200, height: 200)
                        .padding(8).background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel("Nearby pairing QR code")
                    VStack(alignment: .leading, spacing: 10) {
                        Text("1. On the iPhone, open SideExtend and tap **Scan pairing QR code**.")
                        Text("2. Scan this code.")
                        Text("3. Check that the code on both screens matches, then approve on both.")
                        Text("The iPhone must be on the same Wi-Fi as this Mac. Away from Home uses a separate code in Remote Control.")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("This Mac's network address: \(invite.hosts.first ?? "unknown"). The iPhone's address in Settings → Wi-Fi → (i) should start with the same first three numbers.")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("If the iPhone says it can't reach this Mac, open System Settings → Network → Firewall → Options and make sure SideExtend is allowed and Block all incoming connections is off.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Label(discovery.registrationBlocked
                      ? "Turn on SideExtend in System Settings → Privacy & Security → Local Network, then reopen SideExtend."
                      : "This Mac isn't connected to a local network yet. Join the same Wi-Fi as the iPhone.",
                      systemImage: "wifi.exclamationmark")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 560)
    }
}
