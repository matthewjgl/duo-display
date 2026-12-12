import SwiftUI

/// Files shared to SideExtend wait here until the person picks one and sends
/// it over the connected Mac session. Nothing is sent without a tap.
struct SendToMacSheet: View {
    @ObservedObject var receiver: StreamReceiver
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SendToMacOutbox.Item] = []

    private var progress: FileTransferSender.Progress? { receiver.fileTransfer }
    private var sending: Bool { progress?.isActive == true }
    private var canSend: Bool { receiver.connected && receiver.macSupportsFileTransfer && !sending }

    var body: some View {
        NavigationView {
            List {
                Section {
                    Label(statusText, systemImage: canSend || sending ? "desktopcomputer" : "exclamationmark.circle")
                        .foregroundColor(canSend || sending ? .primary : .secondary)
                } footer: {
                    Text("Files are saved to Downloads on the Mac, up to 100 MB each. They travel over your paired connection, on the same Wi-Fi or Away from Home.")
                }
                if let progress { progressSection(progress) }
                Section("Waiting to send") {
                    if items.isEmpty {
                        Text("Nothing waiting. Share a file to SideExtend from another app.")
                            .foregroundColor(.secondary)
                    }
                    ForEach(items) { item in row(item) }
                }
            }
            .navigationTitle("Send to Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: receiver.fileTransfer) { _ in reload() }
    }

    private var statusText: String {
        if !receiver.connected { return "Connect to your Mac to send files." }
        if !receiver.macSupportsFileTransfer {
            return "Enable Receive files from paired phones in SideExtend on your Mac, then reconnect."
        }
        return "Ready to send to the connected Mac."
    }

    @ViewBuilder private func progressSection(_ progress: FileTransferSender.Progress) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(progress.name).font(.headline).lineLimit(2)
                switch progress.phase {
                case .offering, .sending:
                    ProgressView(value: progress.fraction)
                    Text(progress.phase == .offering ? "Waiting for the Mac…" : sizeText(progress.acknowledged, of: progress.size))
                        .font(.footnote).foregroundColor(.secondary)
                case .finishing:
                    ProgressView("Saving on the Mac…")
                case .saved(let name):
                    Label("Saved to Downloads as \(name)", systemImage: "checkmark.circle.fill").foregroundColor(.green)
                case .failed(let reason):
                    Label(reason, systemImage: "xmark.octagon").foregroundColor(.red)
                case .cancelled:
                    Label("Sending canceled", systemImage: "xmark.circle").foregroundColor(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if progress.canCancel {
                Button("Cancel Sending", role: .destructive) { receiver.cancelFileTransfer() }
            }
        }
    }

    private func row(_ item: SendToMacOutbox.Item) -> some View {
        HStack {
            Image(systemName: "doc").foregroundColor(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading) {
                Text(item.name).lineLimit(2)
                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    .font(.footnote).foregroundColor(.secondary)
            }
            Spacer()
            Button("Send") { receiver.sendFile(at: item.url, name: item.name, id: item.id) }
                .buttonStyle(.borderedProminent)
                .disabled(!canSend)
                .accessibilityHint("Sends \(item.name) to the connected Mac")
        }
        .swipeActions {
            Button("Remove", role: .destructive) { remove(item) }
                .disabled(progress?.id == item.id && sending)
        }
        .contextMenu {
            if !(progress?.id == item.id && sending) {
                Button("Remove", role: .destructive) { remove(item) }
            }
        }
    }

    private func sizeText(_ sent: Int64, of total: Int64) -> String {
        "\(ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
    }

    private func remove(_ item: SendToMacOutbox.Item) {
        SendToMacOutbox.remove(item.id)
        reload()
    }

    private func reload() { items = SendToMacOutbox.items() }
}
