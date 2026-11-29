import SwiftUI
import Sparkle

/// "Check for Updates…" button wired to Sparkle. Follows Sparkle 2's
/// documented SwiftUI pattern: a small view model publishes the updater's
/// `canCheckForUpdates` so the button disables itself while a check is
/// already running (or the updater isn't ready). Shared by the sender and
/// the receiver app.
final class CheckForUpdatesViewModel: ObservableObject {
    @Published var canCheckForUpdates = false

    init(updater: SPUUpdater) {
        updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }
}

struct CheckForUpdatesView: View {
    @ObservedObject private var viewModel: CheckForUpdatesViewModel
    private let updater: SPUUpdater

    init(updater: SPUStandardUpdaterController) {
        self.updater = updater.updater
        self.viewModel = CheckForUpdatesViewModel(updater: updater.updater)
    }

    var body: some View {
        Button("Check for Updates…") { updater.checkForUpdates() }
            .controlSize(.small)
            .disabled(!viewModel.canCheckForUpdates)
    }
}

/// One connected device: live status, throughput, reconnect + disconnect.

/// Compact navigation keeps the device list separate from persistent preferences.
enum DuoMacPage: String, CaseIterable, Identifiable {
    case devices = "Displays", picture = "Streaming", remote = "Remote Control", app = "Preferences", permissions = "Permissions"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .devices: return "rectangle.on.rectangle"
        case .picture: return "display"
        case .remote: return "globe"
        case .app: return "slider.horizontal.3"
        case .permissions: return "lock.shield"
        }
    }
    var subtitle: String {
        switch self {
        case .devices: return "Connect a device. Make room for what’s next."
        case .picture: return "Fine-tune your connected displays."
        case .remote: return "Use this Mac’s screens from your phone, away from home."
        case .app: return "Make SideExtend fit your workflow."
        case .permissions: return "Allow capture and control, with clear access status."
        }
    }
}
