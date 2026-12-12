import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The SideExtend share sheet entry. An extension cannot open the app or
/// reach the Mac, so it only copies the one shared file into the app group;
/// SideExtend offers it the next time it comes forward.
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let model = ShareModel(context: extensionContext)
        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

@MainActor
final class ShareModel: ObservableObject {
    enum State: Equatable {
        case ready(String)
        case copying
        case queued(String)
        case failed(String)
    }

    @Published private(set) var state: State
    private weak var context: NSExtensionContext?
    private let provider: NSItemProvider?
    private let type: String?

    init(context: NSExtensionContext?) {
        self.context = context
        let providers = (context?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        var chosen: (NSItemProvider, String)?
        for candidate in providers {
            if let type = candidate.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) {
                chosen = (candidate, type)
                break
            }
        }
        provider = chosen?.0
        type = chosen?.1
        if providers.count > 1 {
            state = .failed("Share one file at a time with SideExtend.")
        } else if let provider {
            state = .ready(provider.suggestedName ?? "Shared file")
        } else {
            state = .failed("SideExtend can only send files, photos and videos.")
        }
    }

    func add() {
        guard case .ready(let suggested) = state, let provider, let type else { return }
        state = .copying
        let fallbackExtension = UTType(type)?.preferredFilenameExtension
        provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
            // The file at `url` exists only until this closure returns: copy it now.
            let result: Result<SendToMacOutbox.Item, Error> = Result {
                guard let url else { throw error ?? SendToMacOutbox.Failure.copyFailed }
                var name = url.lastPathComponent
                if name.isEmpty || name.hasPrefix(".") {
                    name = fallbackExtension.map { "\(suggested).\($0)" } ?? suggested
                }
                return try SendToMacOutbox.stage(url, name: name)
            }
            Task { @MainActor in
                switch result {
                case .success(let item): self.state = .queued(item.name)
                case .failure(let error): self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    func finish() { context?.completeRequest(returningItems: nil) }
    func cancel() { context?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)) }
}

struct ShareView: View {
    @ObservedObject var model: ShareModel

    var body: some View {
        NavigationView {
            VStack(spacing: 18) {
                Image(systemName: icon)
                    .font(.system(size: 44, weight: .regular))
                    .foregroundColor(iconColor)
                    .accessibilityHidden(true)
                Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                Text(detail).font(.body).foregroundColor(.secondary).multilineTextAlignment(.center)
                Spacer(minLength: 0)
                switch model.state {
                case .ready:
                    Button(action: model.add) {
                        Text("Add to SideExtend").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                case .copying:
                    ProgressView("Copying…")
                case .queued, .failed:
                    Button(action: model.finish) { Text("Done").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
            .padding(24)
            .navigationTitle("Send to Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .ready = model.state { Button("Cancel", action: model.cancel) }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var icon: String {
        switch model.state {
        case .ready, .copying: return "desktopcomputer"
        case .queued: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch model.state {
        case .queued: return .green
        case .failed: return .orange
        default: return .accentColor
        }
    }

    private var title: String {
        switch model.state {
        case .ready(let name): return name
        case .copying: return "Adding to SideExtend"
        case .queued(let name): return "\(name) is ready to send"
        case .failed: return "Can’t send this"
        }
    }

    private var detail: String {
        switch model.state {
        case .ready:
            return "SideExtend keeps a copy of this file. Open SideExtend, connect to your Mac, and tap Send. Up to 100 MB."
        case .copying:
            return "Keeping a copy for SideExtend."
        case .queued:
            return "Open SideExtend to choose it and send it to your connected Mac. It’s saved to Downloads there."
        case .failed(let reason):
            return reason
        }
    }
}
