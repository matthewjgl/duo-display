import Foundation
import Network
import Combine
import OSLog

/// Advertises or browses for first-time pairing. PairingExchange requires
/// matching-code approval on both devices before either trusts the other.
@MainActor
final class PairingDiscovery: ObservableObject {
    static let shared = PairingDiscovery()
    nonisolated static let service = "_duopair._tcp"
    nonisolated static let domain = "local."
    @Published private(set) var macs: [NWBrowser.Result] = []
    @Published private(set) var status = ""
    @Published private(set) var browserState = "Not searching"
    enum Advertisement: Equatable {
        case off, starting, registered, qrOnly, denied, unavailable
    }
    @Published private(set) var advertisement: Advertisement = .off
    @Published private(set) var advertiserState = "Pairing is closed"
    var isAdvertising: Bool { advertisement == .registered }
    var registrationBlocked: Bool { advertisement == .denied }
    private var browser: BonjourBrowser?
    private var listener: NWListener?
    private var advertisedName: String?
    private var persistent = false
    private var path: NWPathMonitor?
    private var recovery: Task<Void, Never>?
    private var recoveryAttempt = 0
    /// The pairing listener's port once it is ready, for the nearby pairing QR code.
    @Published private(set) var listenerPort: UInt16?
    @Published private(set) var nearbyInvite: LocalPairingInvite?
    private var registeredEndpoints: Set<NWEndpoint> = []
    private var readinessDeadline: Task<Void, Never>?
    private let log = Logger(subsystem: "com.matthewjgl.duodisplay", category: "NearbyPairing")

    @Published private(set) var lastFailure: String?
    @Published private(set) var discoveryFailure: String?
    @Published private(set) var isPairing = false
    private var exchange: PairingExchange?
    private var retryAction: (() -> Bool)?
    private var window: Task<Void, Never>?
    private var emptyHint: Task<Void, Never>?
    private let hintDelay: TimeInterval
    private let pairingWindow: TimeInterval
    private let readinessTimeout: TimeInterval
    private let exchangeTimeout: TimeInterval
    private let publishService: (NWListener, NWListener.Service) -> Void
    private let inviteHosts: () -> [String]
    private let pairingID: () -> String
    private let makeExchange: (NWConnection, String, Bool) -> PairingExchange

    private let watchesPath: Bool
    /// `watchesPath: false` is for tests that must not depend on the host network.
    init(hintDelay: TimeInterval = 8, pairingWindow: TimeInterval = 60, watchesPath: Bool = true,
         readinessTimeout: TimeInterval = 10, exchangeTimeout: TimeInterval = 60,
         publishService: @escaping (NWListener, NWListener.Service) -> Void = { $0.service = $1 },
         inviteHosts: @escaping () -> [String] = {
             LocalPairingInvite.hosts(fromCandidates: RemoteAccessClient.localCandidates(port: 0, scope: .nearbyPairing))
         },
         pairingID: @escaping () -> String = { PairingApprovalCoordinator.localID },
         makeExchange: ((NWConnection, String, Bool) -> PairingExchange)? = nil) {
        self.hintDelay = max(0.01, hintDelay)
        self.pairingWindow = max(0.01, min(60, pairingWindow))
        self.watchesPath = watchesPath
        self.readinessTimeout = max(0.01, readinessTimeout)
        self.exchangeTimeout = exchangeTimeout
        self.publishService = publishService
        self.inviteHosts = inviteHosts
        self.pairingID = pairingID
        self.makeExchange = makeExchange ?? { connection, name, initiator in
            PairingExchange(connection: connection, coordinator: .shared,
                            ownID: pairingID(), name: name, initiator: initiator)
        }
    }

    var diagnostics: String {
        "App: \(DiscoveryGuidance.localVersion())\nBonjour: \(Self.service) / \(Self.domain)\nBrowser: \(browserState)\nAdvertiser: \(advertiserState)\nPairable Macs: \(macs.count)\n\(browser?.diagnostic ?? "No local pairing browser")\nRoles: phone browses; Mac advertises. These are this app’s states, not the other device’s."
    }

    /// A deliberate retry replaces even a failed browser. It never resets keys
    /// or interrupts an in-progress pairing exchange or display session.
    func clearFailure() { lastFailure = nil; retryAction = nil }

    /// Repeat the pairing the user just attempted, including a directly dialed QR invite.
    @discardableResult
    func retryPairing() -> Bool {
        guard exchange == nil, lastFailure != nil, let retryAction else { return false }
        return retryAction()
    }
    func browse() {
        guard exchange == nil else { return }
        browser?.cancel(); emptyHint?.cancel(); macs = []
        let browse = BonjourBrowser(type: Self.service, txt: false, peerToPeer: true, watchesPath: watchesPath)
        browser = browse
        browserState = "Starting"
        status = DiscoveryGuidance.searching
        browse.onResults = { [weak self, weak browse] results in
            Task { @MainActor in
                guard let self, let browse, self.browser === browse else { return }
                self.macs = results.sorted { String(describing: $0.endpoint) < String(describing: $1.endpoint) }
                guard !self.isPairing, self.lastFailure == nil else { return }
                if !results.isEmpty {
                    self.status = "Mac available for pairing. Select it and compare the code on both screens."
                } else if self.browserState == "Ready" { self.status = DiscoveryGuidance.noPairableMac }
            }
        }
        browse.onState = { [weak self, weak browse] state in
            Task { @MainActor in
                guard let self, let browse, self.browser === browse else { return }
                switch state {
                case .setup: self.browserState = "Starting (10-second readiness timeout)"
                case .ready:
                    self.discoveryFailure = nil
                    self.browserState = "Ready"
                    self.emptyHint?.cancel()
                    self.emptyHint = Task { [weak self, weak browse] in
                        guard let self else { return }
                        try? await Task.sleep(nanoseconds: UInt64(self.hintDelay * 1_000_000_000))
                        guard !Task.isCancelled, self.browser === browse, self.macs.isEmpty,
                              !self.isPairing, self.lastFailure == nil else { return }
                        self.status = DiscoveryGuidance.noPairableMac
                    }
                case .failed(let error), .waiting(let error):
                    self.emptyHint?.cancel()
                    self.browserState = "Unavailable (\(error))"
                    let failure = DiscoveryGuidance.failure(error, on: .phone)
                    self.discoveryFailure = failure
                    if !self.isPairing, self.lastFailure == nil { self.status = failure }
                case .cancelled: self.browserState = "Stopped"
                default: break
                }
            }
        }
        browse.start()
    }

    private static let visibilityKey = "duo.nearbyPairingVisible"

    func restoreNearbyVisibility(name: String, defaults: UserDefaults = .standard) {
        if defaults.object(forKey: Self.visibilityKey) as? Bool ?? true {
            if advertisedName != name || !persistent { advertise(name: name, persistent: true) }
        } else if advertisedName != nil {
            stop()
        }
    }

    func setNearbyVisibility(_ enabled: Bool, name: String, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Self.visibilityKey)
        restoreNearbyVisibility(name: name, defaults: defaults)
    }

    func advertise(name: String, persistent: Bool = false) {
        stop()
        self.persistent = persistent; advertisedName = name
        if watchesPath {
            let monitor = NWPathMonitor(); path = monitor
            let filter = PathChangeFilter()
            monitor.pathUpdateHandler = { [weak self] update in
                guard filter.changed(update) else { return }
                Task { @MainActor in self?.recover(afterNetworkChange: true) }
            }
            monitor.start(queue: DispatchQueue(label: "DuoDisplay.pairing-path"))
        }
        if !persistent {
            window = Task { [weak self] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: UInt64(self.pairingWindow * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self.stop()
                self.status = "Pairing window closed. Choose Pair a phone to open it again."
            }
        }
        openListener(name: name)
    }

    func recover(afterNetworkChange: Bool = false) {
        browser?.recover()
        guard advertisedName != nil else { return }
        if afterNetworkChange, isAdvertising, let listener {
            registeredEndpoints.removeAll()
            advertisement = .qrOnly
            advertiserState = "Listening for QR pairing. Renewing Bonjour after a network change."
            status = "Renewing discovery on this network…"
            listener.service = nil
        }
        if afterNetworkChange { refreshInvite() }
        guard advertisement != .registered, advertisement != .starting else { return }
        scheduleRecovery()
    }

    private func scheduleRecovery() {
        guard recovery == nil, let name = advertisedName else { return }
        recoveryAttempt = min(recoveryAttempt + 1, 5)
        recovery = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(1 << (self?.recoveryAttempt ?? 1)) * 1_000_000_000)
            guard !Task.isCancelled, let self, self.advertisedName != nil else { return }
            self.recovery = nil
            if let listener = self.listener, self.listenerPort != nil {
                self.registerService(on: listener, name: name)
            } else {
                self.openListener(name: name)
            }
        }
    }

    private func retireListener() {
        readinessDeadline?.cancel(); readinessDeadline = nil
        let old = listener
        listener = nil; listenerPort = nil; nearbyInvite = nil; registeredEndpoints.removeAll()
        old?.service = nil; old?.cancel()
    }

    private func refreshInvite() {
        guard let port = listenerPort, let name = advertisedName else { return }
        let serviceName = registeredEndpoints.compactMap { endpoint -> String? in
            guard case .service(let service, _, _, _) = endpoint else { return nil }
            return service
        }.sorted().first
        let service = serviceName.flatMap { LocalPairingInvite.NearbyService(name: $0, macID: pairingID()) }
        let updated = LocalPairingInvite(name: name, port: port, hosts: inviteHosts(), nearbyService: service)
        if updated != nearbyInvite { nearbyInvite = updated }
    }

    /// Renew Bonjour separately from TCP so a code on screen stays usable
    /// across a registration outage or when the Mac regains focus.
    private func registerService(on listen: NWListener, name: String) {
        publishService(listen, .init(name: DeviceNameText.truncated(name, maxBytes: 60),
                                     type: Self.service, domain: Self.domain))
        advertiserState = "Listening for QR pairing. Registering Bonjour."
        armReadinessDeadline(for: listen)
    }

    private func armReadinessDeadline(for listen: NWListener) {
        readinessDeadline?.cancel()
        readinessDeadline = Task { [weak self, weak listen] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.readinessTimeout * 1_000_000_000))
            guard !Task.isCancelled, let listen, self.listener === listen, !self.isAdvertising else { return }
            if self.listenerPort != nil {
                self.advertisement = .qrOnly
                self.advertiserState = "Listening for QR pairing. Bonjour registration did not complete."
                self.status = "Automatic discovery is unavailable. Use the pairing QR code while SideExtend retries."
                listen.service = nil
            } else {
                self.retireListener()
                self.advertisement = .unavailable
                self.advertiserState = "Pairing listener did not become ready"
                self.status = "The local pairing listener did not open. SideExtend will retry."
            }
            self.scheduleRecovery()
        }
    }

    private func openListener(name: String) {
        retireListener()
        advertisement = .starting
        do {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let listen = try NWListener(using: parameters)
            listener = listen
            advertiserState = "Starting listener"
            status = "Opening pairing on the local network…"
            listen.stateUpdateHandler = { [weak self, weak listen] state in
                Task { @MainActor in
                    guard let self, let listen, self.listener === listen else { return }
                    switch state {
                    case .ready:
                        self.listenerPort = listen.port?.rawValue
                        self.refreshInvite()
                        self.registerService(on: listen, name: name)
                    case .waiting(let error), .failed(let error):
                        self.retireListener()
                        self.advertisement = DiscoveryGuidance.isPolicyDenied(error) ? .denied : .unavailable
                        self.advertiserState = "Unavailable (\(error))"
                        self.status = DiscoveryGuidance.failure(error, on: .mac)
                        if self.registrationBlocked {
                            self.recovery?.cancel(); self.recovery = nil
                        } else {
                            self.scheduleRecovery()
                        }
                    case .cancelled:
                        self.retireListener()
                        self.advertisement = .unavailable
                        self.advertiserState = "Pairing listener stopped"
                        self.status = "The local pairing listener stopped. SideExtend will retry."
                        self.scheduleRecovery()
                    default: break
                    }
                }
            }
            listen.serviceRegistrationUpdateHandler = { [weak self, weak listen] change in
                Task { @MainActor in
                    guard let self, let listen, self.listener === listen else { return }
                    switch change {
                    case .add(let endpoint):
                        guard listen.service != nil else { return }
                        self.registeredEndpoints.insert(endpoint)
                        self.refreshInvite()
                        self.readinessDeadline?.cancel()
                        self.advertisement = .registered
                        self.advertiserState = "Bonjour registered"
                        self.recoveryAttempt = 0; self.recovery?.cancel(); self.recovery = nil
                        self.status = self.persistent
                            ? "Ready for pairing. Select this Mac on the iPhone, then approve matching codes on both screens."
                            : "Ready for pairing for 60 seconds. On the iPhone, tap Find Macs, then compare the code on both screens."
                    case .remove(let endpoint):
                        guard self.registeredEndpoints.remove(endpoint) != nil,
                              self.registeredEndpoints.isEmpty else { return }
                        self.advertisement = .qrOnly
                        self.refreshInvite()
                        self.advertiserState = "Listening for QR pairing. Bonjour registration removed."
                        self.status = "Pairing advertisement lost. Restoring discovery…"
                        listen.service = nil
                        self.scheduleRecovery()
                    @unknown default: break
                    }
                }
            }
            listen.newConnectionHandler = { [weak self, weak listen] connection in
                Task { @MainActor in
                    guard let self, let listen, self.listener === listen, self.exchange == nil else { connection.cancel(); return }
                    self.log.notice("Incoming nearby pairing connection accepted")
                    self.start(connection, name: name, initiator: false)
                }
            }
            listen.start(queue: .main)
            armReadinessDeadline(for: listen)
        } catch {
            advertisement = .unavailable
            advertiserState = "Listener creation failed"
            status = "Could not open local pairing. The cause is not confirmed; retrying."
            scheduleRecovery()
        }
    }

    private var pairedAction: ((String, String?) -> Void)?
    /// Further routes from this QR, tried in turn before a pairing exchange begins.
    private var fallbackEndpoints: [NWEndpoint] = []
    /// Set when an address of the current QR attempt refused the pairing port.
    private var refusedPairingPort = false
    private var failedAddressAttempts = 0

    private func resetAddressAttempts() { refusedPairingPort = false; failedAddressAttempts = 0 }

    @discardableResult
    func pair(with mac: NWBrowser.Result, name: String, onPaired: ((String, String?) -> Void)? = nil) -> Bool {
        guard exchange == nil else { return false }
        guard macs.contains(mac) else {
            retryAction = nil
            lastFailure = "This pairing advertisement expired. Refresh Macs and try again."; status = lastFailure!; return false
        }
        lastFailure = nil
        retryAction = { [weak self] in self?.pair(with: mac, name: name, onPaired: onPaired) ?? false }
        pairedAction = onPaired
        fallbackEndpoints = []; resetAddressAttempts()
        emptyHint?.cancel()
        startNearby(mac.endpoint, name: name)
        return true
    }

    /// Use the Mac's live Bonjour port when available, including peer-to-peer Wi-Fi.
    /// Numeric addresses let previous QR codes and QR-only networks keep working.
    @discardableResult
    func pair(invite: LocalPairingInvite, name: String, localAddresses: [String],
              onPaired: ((String, String?) -> Void)? = nil) -> Bool {
        guard exchange == nil, let port = NWEndpoint.Port(rawValue: invite.port) else { return false }
        lastFailure = nil
        retryAction = { [weak self] in
            self?.pair(invite: invite, name: name, localAddresses: localAddresses, onPaired: onPaired) ?? false
        }
        pairedAction = onPaired
        emptyHint?.cancel()
        let first = invite.preferredHost(localAddresses: localAddresses)
        let direct = ([first] + invite.hosts.filter { $0 != first }).map {
            NWEndpoint.hostPort(host: .init($0), port: port)
        }
        if let service = invite.nearbyService {
            fallbackEndpoints = direct
            resetAddressAttempts()
            startNearby(.service(name: service.name, type: Self.service, domain: Self.domain, interface: nil),
                        name: name, expectedPeerID: service.macID)
        } else {
            fallbackEndpoints = Array(direct.dropFirst())
            resetAddressAttempts()
            startNearby(direct[0], name: name)
        }
        return true
    }

    private func startNearby(_ endpoint: NWEndpoint, name: String, expectedPeerID: String? = nil) {
        let parameters = NWParameters.tcp
        if case .service = endpoint { parameters.includePeerToPeer = true }
        start(NWConnection(to: endpoint, using: parameters), name: name, initiator: true, expectedPeerID: expectedPeerID)
    }

    private func start(_ connection: NWConnection, name: String, initiator: Bool, expectedPeerID: String? = nil) {
        let exchange = makeExchange(connection, name, initiator)
        self.exchange = exchange; isPairing = true
        var contactedHost: String?
        exchange.onPrompt = { [weak self] in
            contactedHost = Self.numericHost(connection.currentPath?.remoteEndpoint) ?? Self.numericHost(connection.endpoint)
            self?.status = "Compare the code and approve on both devices."
            self?.log.notice("Nearby pairing is pending explicit approval")
        }
        status = initiator ? "Contacting your Mac…" : "Checking the iPhone’s pairing request…"
        exchange.onComplete = { [weak self, weak exchange] peer, _ in
            guard let self, let exchange, self.exchange === exchange else { return }
            self.fallbackEndpoints = []; self.resetAddressAttempts()
            let action = self.pairedAction; self.pairedAction = nil
            self.retryAction = nil
            self.status = "Paired securely."
            self.exchange = nil; self.isPairing = false; exchange.cancel()
            if self.persistent { self.recover() }
            action?(peer, contactedHost)
        }
        exchange.onFailure = { [weak self, weak exchange] error in
            guard let self, let exchange, self.exchange === exchange else { return }
            let cause = error as? PairingExchange.ExchangeError
            let beforeConnecting = !exchange.reachedPeer && cause != .localNetworkDenied
            if !exchange.reachedPeer {
                self.failedAddressAttempts += 1
                if cause == .pairingPortClosed { self.refusedPairingPort = true }
                self.log.notice("Nearby pairing address attempt \(self.failedAddressAttempts, privacy: .public) failed before connecting: \(cause.map { "\($0)" } ?? "network", privacy: .public)")
            }
            if beforeConnecting, !self.fallbackEndpoints.isEmpty {
                let endpoint = self.fallbackEndpoints.removeFirst()
                self.exchange = nil
                self.startNearby(endpoint, name: name, expectedPeerID: expectedPeerID)
                return
            }
            // A refused port is the actionable result when no other address connected.
            let reported = beforeConnecting && self.refusedPairingPort ? PairingExchange.ExchangeError.pairingPortClosed : error
            self.fallbackEndpoints = []; self.resetAddressAttempts()
            self.status = reported.localizedDescription
            self.lastFailure = self.status
            self.exchange = nil; self.pairedAction = nil; self.isPairing = false
            if self.persistent { self.recover() }
        }
        let connectionTimeout: TimeInterval = fallbackEndpoints.isEmpty ? 10 : 4
        exchange.start(timeout: exchangeTimeout, nearby: initiator, expectedNearbyPeerID: expectedPeerID,
                       connectionTimeout: connectionTimeout)
    }

    private static func numericHost(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return address.debugDescription
        case .ipv6(let address): return address.debugDescription
        case .name(let name, _) where IPv4Address(name) != nil || IPv6Address(name) != nil: return name
        default: return nil
        }
    }

    /// LAN addresses of the visible pairing advertisement whose name matches
    /// a paired Mac. Only mDNS records are read; the pairing port is never
    /// contacted. The caller must authenticate any address before trusting it.
    func addressHints(forMacNamed name: String, before deadline: TimeInterval) async -> [String] {
        let timeout = min(1.5, deadline - ProcessInfo.processInfo.systemUptime)
        guard timeout > 0.05, let visible = Self.visibleServiceName(forMacNamed: name, in: macs.map(\.endpoint)) else { return [] }
        // mDNS folds ASCII case but not apostrophes, so the Mac's own spelling
        // can resolve when a relayed copy of the name does not.
        let advertised = DeviceNameText.truncated(name, maxBytes: 60)
        let spellings = visible == advertised ? [advertised] : [advertised, visible]
        for (index, spelling) in spellings.enumerated() {
            let remaining = min(timeout, deadline - ProcessInfo.processInfo.systemUptime) / Double(spellings.count - index)
            guard remaining > 0.05 else { break }
            let hints = await PairingServiceResolver(name: spelling).resolve(timeout: remaining)
            if !hints.isEmpty { return hints }
        }
        return []
    }

    /// The Mac advertises its name cut to fit a Bonjour label. mDNS names are
    /// case-insensitive, and a router that relays Bonjour can lowercase them or
    /// swap a curly apostrophe for a straight one, so compare a folded form.
    nonisolated static func visibleServiceName(forMacNamed name: String, in endpoints: [NWEndpoint]) -> String? {
        let advertised = bonjourFolded(DeviceNameText.truncated(name, maxBytes: 60))
        for case .service(let service, let type, let domain, _) in endpoints
            where bonjourFolded(service) == advertised && type == Self.service && (domain == Self.domain || domain == "local") {
            return service
        }
        return nil
    }

    private nonisolated static func bonjourFolded(_ name: String) -> String {
        name.replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()
    }

    /// Private IPv4 and unique-local IPv6 only, capped like a QR invite.
    nonisolated static func addressHints(from addresses: [String]) -> [String] {
        var seen = Set<String>()
        return Array(addresses.filter { isLANAddress($0) && seen.insert($0).inserted }.prefix(LocalPairingInvite.maxHosts))
    }

    nonisolated static func isLANAddress(_ address: String) -> Bool {
        guard !address.contains("%"), !RemoteAccess.isTailscaleAddress(address) else { return false }
        if let v4 = IPv4Address(address) {
            let b = v4.rawValue
            return b[0] == 10 || (b[0] == 172 && b[1] & 0xf0 == 16) || (b[0] == 192 && b[1] == 168)
        }
        guard let first = IPv6Address(address)?.rawValue.first else { return false }
        return first & 0xfe == 0xfc
    }

    func cancelPairing() {
        fallbackEndpoints = []; resetAddressAttempts(); pairedAction = nil; exchange?.cancel(); exchange = nil; isPairing = false
        status = "Pairing cancelled."; clearFailure()
    }

    func stop() {
        isPairing = false; pairedAction = nil
        advertisedName = nil; persistent = false
        recovery?.cancel(); recovery = nil; recoveryAttempt = 0
        path?.cancel(); path = nil
        window?.cancel(); window = nil
        emptyHint?.cancel(); emptyHint = nil
        retireListener()
        advertisement = .off
        advertiserState = "Pairing is closed"
        browser?.cancel(); browser = nil; macs = []; browserState = "Not searching"
        fallbackEndpoints = []; resetAddressAttempts()
        exchange?.onFailure = nil; exchange?.onComplete = nil
        exchange?.cancel(); exchange = nil
        clearFailure(); status = "Pairing is closed."
    }
}

/// Resolves one pairing advertisement to numeric LAN addresses, ending at the
/// first usable answer, the timeout, or task cancellation.
@MainActor
private final class PairingServiceResolver: NSObject, NetServiceDelegate {
    private let service: NetService
    private var continuation: CheckedContinuation<[String], Never>?
    private var deadline: Task<Void, Never>?

    init(name: String) {
        service = NetService(domain: PairingDiscovery.domain, type: PairingDiscovery.service + ".", name: name)
    }

    func resolve(timeout: TimeInterval) async -> [String] {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: []); return }
                self.continuation = continuation
                service.delegate = self
                service.schedule(in: .main, forMode: .common)
                service.resolve(withTimeout: timeout)
                deadline = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    self?.finish([])
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish([]) }
        }
    }

    private func finish(_ hints: [String]) {
        guard let continuation else { return }
        self.continuation = nil
        deadline?.cancel(); deadline = nil
        service.delegate = nil
        service.stop()
        continuation.resume(returning: hints)
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let hints = PairingDiscovery.addressHints(from: (sender.addresses ?? []).compactMap(Self.numericHost))
        guard !hints.isEmpty else { return }
        MainActor.assumeIsolated { finish(hints) }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated { finish([]) }
    }

    nonisolated private static func numericHost(_ address: Data) -> String? {
        address.withUnsafeBytes { raw -> String? in
            guard let socket = raw.bindMemory(to: sockaddr.self).baseAddress else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socket, socklen_t(raw.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            return String(cString: host)
        }
    }
}
