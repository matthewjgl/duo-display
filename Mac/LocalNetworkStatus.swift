import AppKit
import Combine
import Network
import SwiftUI

/// Evidence about a Bonjour operation, not a query of the System Settings toggle.
/// macOS has no supported general Local Network authorization-status API.
enum LocalNetworkStatus: Equatable {
    case unknown
    case checking
    /// A successful browse was saved. A new check is needed for current network conditions.
    case previouslyAllowed
    /// Bonjour browsing ran without a policy denial, which macOS reports when Local Network is off.
    case allowed
    case available
    case connected
    case denied
    case unavailable(String)

    var title: String {
        switch self {
        case .unknown: return "Not yet verified"
        case .checking: return "Checking local discovery…"
        case .previouslyAllowed, .allowed: return "Ready to browse"
        case .available: return "Local discovery working"
        case .connected: return "Local connection working"
        case .denied: return "Local discovery blocked by macOS"
        case .unavailable: return "Local discovery unavailable"
        }
    }
    var detail: String {
        switch self {
        case .unknown:
            return "No nearby device responded to this check. This does not mean permission was denied. To test Wi-Fi connectivity, open SideExtend on a phone on the same network."
        case .checking:
            return "Checking Bonjour without interrupting your display session."
        case .previouslyAllowed:
            return "SideExtend verified local discovery before. It rechecks in the background when you open Permissions."
        case .allowed:
            return "Bonjour started. No nearby device has responded to this check yet. Open SideExtend on a phone on the same local network."
        case .available:
            return "A device was discovered on a network interface. This verifies discovery, not pairing or a display connection."
        case .connected:
            return "A local display session is receiving fresh device reports. This verifies connectivity without restarting the session."
        case .denied:
            return "macOS reported a Bonjour policy denial. Check SideExtend in Privacy & Security → Local Network, then recheck."
        case .unavailable(let message):
            return "\(message) This is not evidence of permission denial. Check the network connection and retry."
        }
    }
}

struct LocalNetworkPermissionRow: View {
    let status: LocalNetworkStatus
    let openSettings: () -> Void
    private var symbol: String {
        switch status {
        case .previouslyAllowed, .allowed, .available, .connected: return "checkmark.circle.fill"
        case .denied: return "xmark.circle.fill"
        case .unavailable: return "exclamationmark.triangle.fill"
        default: return "questionmark.circle"
        }
    }
    private var color: Color {
        switch status {
        case .previouslyAllowed, .allowed, .available, .connected: return MacTheme.green
        case .denied: return .red
        case .unavailable: return .orange
        case .checking: return MacTheme.accent
        case .unknown: return MacTheme.secondary
        }
    }
    var body: some View {
        MacRow {
            MacIconWell(symbol: symbol, tint: color).accessibilityHidden(true)
        } content: {
            VStack(alignment: .leading, spacing: 3) {
                Text("Local Network")
                Text(status.title).font(.callout).foregroundStyle(color)
                Text(status.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } trailing: {
            Button("Open Settings", action: openSettings).controlSize(.small)
        }
        .accessibilityElement(children: .contain)
    }
}

@MainActor
protocol LocalNetworkChecking: AnyObject {
    func start(state: @escaping (NWBrowser.State) -> Void, foundDevice: @escaping () -> Void)
    func cancel()
}

/// A separate browse-only operation. Never resets production browsers, listeners,
/// pairing, capture or streams. No helper process, advertiser or test connection.
@MainActor
private final class LocalNetworkBrowserCheck: LocalNetworkChecking {
    private var browser: NWBrowser?
    func start(state: @escaping (NWBrowser.State) -> Void, foundDevice: @escaping () -> Void) {
        let b = NWBrowser(for: .bonjour(type: "_opensidecar._tcp", domain: "local."), using: .tcp)
        browser = b
        b.stateUpdateHandler = { value in
            Task { @MainActor in state(value) }
        }
        b.browseResultsChangedHandler = { results, _ in
            // Loopback-only results cannot establish LAN discovery.
            let observed = results.contains { result in
                result.interfaces.contains { $0.type != .loopback }
            }
            if observed { Task { @MainActor in foundDevice() } }
        }
        b.start(queue: .main)
    }
    func cancel() {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel(); browser = nil
    }
    deinit { browser?.cancel() }
}

@MainActor
final class LocalNetworkPermissionMonitor: ObservableObject {
    private static let verifiedBrowseKey = "sideextend.localNetwork.lastBrowseAllowed.v1"
    @Published private(set) var status: LocalNetworkStatus
    private var probe: LocalNetworkChecking?
    private var deadline: Task<Void, Never>?
    private var generation = 0
    private var browserReady = false
    private var active = false
    private var connectionEvidence: () -> Bool = { false }
    private var observations = Set<AnyCancellable>()
    private let timeout: TimeInterval
    private let defaults: UserDefaults
    private let makeProbe: @MainActor () -> LocalNetworkChecking

    init(timeout: TimeInterval = 5, observeActivation: Bool = true, defaults: UserDefaults = .standard,
         makeProbe: @escaping @MainActor () -> LocalNetworkChecking = { LocalNetworkBrowserCheck() }) {
        self.timeout = max(0.01, timeout)
        self.defaults = defaults
        self.makeProbe = makeProbe
        self.status = defaults.bool(forKey: Self.verifiedBrowseKey) ? .previouslyAllowed : .unknown
        if observeActivation {
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in
                    // Only check while the Permissions surface is visible. Returning
                    // from Settings starts a fresh check for changes to permission.
                    guard let self, self.active else { return }
                    self.recheck()
                }.store(in: &observations)
        }
    }

    func recheck(connectionEvidence: (() -> Bool)? = nil) {
        if let connectionEvidence { self.connectionEvidence = connectionEvidence }
        stopProbe(); active = true
        browserReady = false
        // Fresh receiver reports on an actual LAN stream are stronger evidence
        // than an idle browser. The caller excludes USB, remote relay and stale
        // or pending sessions. Re-evaluated on every check, never a saved grant.
        if self.connectionEvidence() { finish(.connected); return }
        status = defaults.bool(forKey: Self.verifiedBrowseKey) ? .previouslyAllowed : .checking
        let token = generation
        let probe = makeProbe(); self.probe = probe
        probe.start(state: { [weak self] state in
            guard let self, self.generation == token, self.probe != nil else { return }
            switch state {
            case .ready: self.browserReady = true
            case .failed(let error), .waiting(let error):
                self.finish(DiscoveryGuidance.isPolicyDenied(error) ? .denied : .unavailable("Bonjour reported: \(error.localizedDescription)"))
            default: break
            }
        }, foundDevice: { [weak self] in
            guard let self, self.generation == token, self.probe != nil else { return }
            self.finish(.available)
        })
        // A fake or fast driver may complete synchronously during start.
        guard self.probe != nil, generation == token else { return }
        let seconds = timeout
        deadline = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.generation == token, self.probe != nil else { return }
            // macOS fails a denied browse with a policy error, so a browse that stays
            // ready without one means Local Network access is allowed.
            self.finish(self.browserReady ? .allowed : .unavailable("Bonjour did not become ready before the check timed out."))
        }
    }

    func stop() { active = false; stopProbe() }

    private func finish(_ value: LocalNetworkStatus) {
        stopProbe()
        switch value {
        case .allowed, .available: defaults.set(true, forKey: Self.verifiedBrowseKey)
        case .denied: defaults.removeObject(forKey: Self.verifiedBrowseKey)
        default: break
        }
        status = value
        Log.info("Local Network check: \(value.title) bundle=\(Bundle.main.bundleIdentifier ?? "unknown") path=\(Bundle.main.bundlePath)")
    }
    private func stopProbe() {
        generation += 1
        deadline?.cancel(); deadline = nil
        let old = probe; probe = nil; old?.cancel()
    }
    deinit { deadline?.cancel() }
}
