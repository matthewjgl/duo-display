import SwiftUI

#if os(macOS)
import AppKit
import Combine
import OSLog

/// A pairing request belongs to the app, even when no workspace is open.
@MainActor
final class PairingApprovalWindow {
    static let identifier = NSUserInterfaceItemIdentifier("SideExtend.pairingApproval")
    private var panel: NSPanel?
    private var observation: AnyCancellable?
    private let log = Logger(subsystem: "com.matthewjgl.duodisplay", category: "NearbyPairing")

    init(pairing: PairingApprovalCoordinator) {
        observation = pairing.$prompt.combineLatest(pairing.$showsApprovalInPairingSheet)
            .sink { [weak self, weak pairing] prompt, inSheet in
                guard let self, let pairing else { return }
                if prompt != nil && !inSheet { self.show(pairing) }
                else { self.panel?.orderOut(nil) }
            }
    }

    private func show(_ pairing: PairingApprovalCoordinator) {
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 416, height: 266),
                                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = "SideExtend Pairing"
            panel.identifier = Self.identifier
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            panel.contentView = NSHostingView(rootView: PairingApprovalContent(pairing: pairing))
            self.panel = panel
        }
        panel?.center()
        panel?.orderFrontRegardless()
        log.notice("Ordered the standalone pairing approval panel to the front")
    }
}

struct PairingApprovalContent: View {
    @ObservedObject var pairing: PairingApprovalCoordinator

    var body: some View {
        if let prompt = pairing.prompt {
            VStack(spacing: 18) {
                Label("Pair with \(prompt.name)", systemImage: "lock.shield")
                    .font(.title2.bold())
                    .lineLimit(2)
                Text("Approve only if your other device shows this same code now.")
                    .multilineTextAlignment(.center)
                Text(prompt.code).font(.system(size: 36, weight: .semibold, design: .monospaced))
                    .accessibilityLabel("Pairing code " + prompt.code.map(String.init).joined(separator: " "))
                Text(pairing.localApproved ? "Approve on your other device to continue." : "Approve once on each device.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Cancel", role: .cancel) { pairing.cancel() }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(pairing.localApproved ? "Approved" : "Approve") { pairing.approve() }
                        .buttonStyle(.borderedProminent).disabled(pairing.localApproved)
                }
            }
            .padding(24)
            .frame(width: 416)
        }
    }
}
#endif
