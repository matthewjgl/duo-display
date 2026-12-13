import AppKit
import Network
import CryptoKit
import Security
import CoreImage
import CoreImage.CIFilterBuiltins
import ScreenCaptureKit

/// Mac side of Remote Control.
///
/// Off by default. When on, the Mac keeps one outbound mailbox per trusted,
/// remote-enabled phone on the configured rendezvous service. A sealed,
/// fresh, non-replayed `connect` signal from that phone starts ONE session:
/// MacSender in `.remote` mode dials a
/// local loopback port whose bytes are spliced to the phone — directly when a
/// candidate answers, else through the opaque relay. The phone's TLS listener
/// still authenticates the pair key with the forward-secret remote suite; the
/// service never authorizes anything.
@available(macOS 14.0, *)
@MainActor
final class RemoteAccessHost: ObservableObject {
    static let shared = RemoteAccessHost()

    struct ActiveSession: Equatable { let peer: String; let name: String; var path: String; var started: Date }
    struct Invitation: Equatable { let url: URL; let expires: Date; let image: NSImage
        static func == (a: Invitation, b: Invitation) -> Bool { a.url == b.url } }

    @Published private(set) var enabled: Bool
    @Published private(set) var serverText: String
    @Published private(set) var status = "Remote Control is off."
    @Published private(set) var active: ActiveSession?
    @Published private(set) var invitation: Invitation?
    @Published private(set) var invitationStatus: String?
    @Published private(set) var checkingRelayForInvitation = false
    @Published private(set) var disabledPeers: Set<String>
    @Published private(set) var widgetSnapshotsEnabled: Bool
    @Published private(set) var mailboxStates: [String: String] = [:]
    let curtain = PrivacyCurtain()
    private var phoneDesktopPrivacy = PhoneDesktopPrivacy.ready

    private let defaults: UserDefaults
    let bundledRelay = RemoteAccess.Server.bundledRelay()
    private var coordinator: RemoteHostCoordinator!
    /// The MacSender serving the current attempt (privacy requests go to it).
    private weak var sender: MacSender?
    private var inviteSession: RemoteQRPairingSession?
    private var inviteExpiry: Task<Void, Never>?
    private var invitationProbe: RemoteRelayProbe?
    static let disabledPeersKey = "duo.remote.disabledPeers.v1"
    private static let widgetSnapshotsKey = "sideextend.mac.allowWidgetSnapshots"
    private var widgetSnapshotGeneration = 0
    private var capturingWidgetSnapshot = false
    private var lastWidgetCapture = -Double.infinity

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: RemoteAccess.macEnabledKey)
        serverText = defaults.string(forKey: RemoteAccess.serverDefaultsKey) ?? ""
        disabledPeers = Set(defaults.stringArray(forKey: Self.disabledPeersKey) ?? [])
        widgetSnapshotsEnabled = defaults.bool(forKey: Self.widgetSnapshotsKey)
        curtain.onDisengaged = { [weak self] reason in
            self?.phoneDesktopPrivacy.curtainDismissed()
            self?.objectWillChange.send()
            self?.sender?.sendPrivacyState(on: false, message: reason)
        }
        coordinator = RemoteHostCoordinator(.init(
            ownID: PairingApprovalCoordinator.localID,
            server: { [weak self] in self?.server },
            peers: { [weak self] in (self?.trustedPeers ?? []).map { .init(id: $0.id, name: $0.name) } },
            key: { peer in
                do { return try SecurePairingKeyStore.load(peerID: peer) }
                catch let SecurePairingKeyStore.StoreError.keychain(status)
                        where status == errSecInteractionNotAllowed || status == errSecNotAvailable {
                    throw SecurePairingKeyStore.StoreError.keychain(status)
                } catch { return nil }
            },
            allowed: { [weak self] peer in
                guard let self else { return false }
                return !self.disabledPeers.contains(peer) && !TrustedPeerRegistry.isRevoked(peer, defaults: self.defaults)
            },
            availability: Self.availability,
            isSessionLocked: Self.isSessionLocked,
            startStream: { [weak self] request, events in self?.startSender(request, events) ?? .init(stop: {}) },
            trackpadAvailability: Self.trackpadAvailability,
            previewPort: { TrustedConnections.shared.listeningPort(for: $0) },
            lanAddresses: { RemoteAccessClient.localLANAddresses() }))
        coordinator.onChange = { [weak self] in self?.syncFromCoordinator() }
        coordinator.setEnabled(enabled)
    }

    var server: RemoteAccess.Server? { RemoteAccess.Server(serverText) ?? bundledRelay }
    private var localID: String { PairingApprovalCoordinator.localID }
    var trustedPeers: [TrustedPeerRegistry.Record] {
        let ids = (defaults.stringArray(forKey: "duo.securePeers.v1") ?? []).filter { !TrustedPeerRegistry.isRevoked($0, defaults: defaults) }
        return TrustedPeerRegistry.records(peers: ids, defaults: defaults)
    }

    /// Public, read-only checks. A locked Mac stays locked: the phone is told why.
    static func isSessionLocked() -> Bool {
        MacSessionLockState.current().locked
    }

    private static func sessionAvailability() -> String? {
        let state = MacSessionLockState.current()
        if state.locked { return RemoteAccess.macLockedReason }
        if !state.onConsole { return "The Mac’s user session isn’t active. Log in at the Mac, then try again." }
        return nil
    }

    static func availability() -> String? {
        if let reason = sessionAvailability() { return reason }
        guard CGPreflightScreenCaptureAccess() else { return "On the Mac, allow Screen Recording for SideExtend, then try again." }
        return inputAvailability()
    }

    private static func trackpadAvailability() -> String? {
        sessionAvailability() ?? inputAvailability()
    }

    private static func inputAvailability() -> String? {
        guard InputInjector.hasInputControlPermission else { return "On the Mac, allow input control for SideExtend, then try again." }
        return nil
    }

    private func startSender(_ request: RemoteHostCoordinator.StreamRequest,
                             _ events: RemoteHostCoordinator.StreamEvents) -> RemoteHostCoordinator.Handle {
        let sender = MacSender(transport: .tcp(request.endpoint), name: request.peer.name,
                               mode: request.mode == .secondDisplay ? .extend : .remote, quality: .remote(for: nil),
                               displaySerial: SenderController.displaySerial(for: "remote-extend:" + request.peer.id),
                               remoteWireMode: request.mode, localDesktop: request.localDesktop)
        sender.requiredPairedPeer = (request.peer.id, TrustedConnections.identity(localID, request.peer.id))
        sender.remoteSessionNonce = request.nonce
        sender.pairedWiFiEndpoint = request.endpoint
        let attempt = request.attempt
        // Asynchronous MainActor callbacks: bind each to THIS sender and attempt.
        let current: (MacSender?) -> Bool = { [weak self] s in
            guard let self, let s else { return false }
            return RemoteHostCoordinator.acceptsControl(fromCurrentStream: self.sender === s, requestAttempt: attempt,
                                                        activeAttempt: self.coordinator.active?.attempt)
        }
        phoneDesktopPrivacy = .ready
        sender.onPhoneDesktopChange = { [weak self, weak sender] active in
            guard let self, current(sender),
                  let on = self.phoneDesktopPrivacy.desktopChanged(active: active) else { return }
            self.applyPrivacy(on)
        }
        sender.onPrivacyRequest = { [weak self, weak sender] on in
            guard let self, current(sender) else { Log.info("stale privacy request ignored"); return }
            self.setPrivacy(on)
        }
        sender.onRemoteStreamEstablished = events.established
        sender.onDisconnected = { events.ended("The phone stayed disconnected.") }
        sender.onPeerClosed = { _ in events.ended("The phone closed the session.") }
        if request.mode == .trackpad {
            sender.onPeerSleeping = { events.ended("The phone was locked.") }
        }
        // System "Stop Sharing" is the user withdrawing consent: end the session AND
        // turn Remote Control off, so no phone request silently restarts capture.
        sender.onCaptureStoppedByUser = { [weak self, weak sender] in
            events.ended("Screen sharing was stopped on the Mac.")      // attempt-bound by the coordinator
            guard let self, current(sender) else { return }             // a stale stream never flips global state
            self.setEnabled(false)
            self.status = "Screen sharing was stopped on the Mac, so Remote Control was turned off."
        }
        sender.onRemoteCaptureEnded = { reason in events.ended(reason) }
        self.sender = sender
        let task = Task {
            do { try await sender.start() }
            catch is CancellationError {}
            catch {
                Log.info("remote sender failed to start: \(error)")
                events.ended(request.mode == .trackpad ? "The Mac couldn’t start Trackpad." : "The Mac couldn’t start screen capture.")
            }
        }
        return .init(stop: { [weak self] in
            task.cancel(); sender.stop()
            if self?.curtain.engaged == true { self?.curtain.disengage(reason: "Session ended") }
        }, lock: {
            sender.handleMacSessionLocked()
        })
    }

    private func syncFromCoordinator() {
        mailboxStates = coordinator.mailboxStates
        if let a = coordinator.active {
            let name = a.peer.name
            active = ActiveSession(peer: a.peer.id, name: name, path: a.path.rawValue, started: a.started)
            sender?.sendRemotePath(a.path)
        } else { active = nil }
        updateStatus()
    }

    // MARK: Settings

    func setEnabled(_ on: Bool) {
        widgetSnapshotGeneration += 1
        enabled = on; defaults.set(on, forKey: RemoteAccess.macEnabledKey)
        if !on { cancelInvitation() }
        coordinator.setEnabled(on)
    }
    func setServer(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.isEmpty || RemoteAccess.Server(trimmed) != nil else { return false }
        guard trimmed != serverText else { return true }
        cancelInvitation()
        serverText = trimmed
        trimmed.isEmpty ? defaults.removeObject(forKey: RemoteAccess.serverDefaultsKey)
                        : defaults.set(trimmed, forKey: RemoteAccess.serverDefaultsKey)
        coordinator.shutdown(reason: "Relay service changed."); coordinator.setEnabled(enabled)
        return true
    }
    func setPeer(_ peer: String, allowed: Bool) {
        widgetSnapshotGeneration += 1
        if allowed { disabledPeers.remove(peer) } else { disabledPeers.insert(peer) }
        defaults.set(Array(disabledPeers).sorted(), forKey: Self.disabledPeersKey)
        refresh()
    }
    func refresh() { coordinator.refresh() }
    func handleSessionLocked() { coordinator.notifySessionLocked() }
    func announceSleep() { sender?.announceRemoteHostSleep() }
    func recoverRelayReachability() { coordinator.recoverRelayReachability() }
    func requestFromTrustedLAN(_ peer: String, request: TrustedConnections.RemoteRequest) -> TrustedConnections.RemoteReply {
        var reply = coordinator.handleLocal(peer, request: request)
        if request.desktop == nil { reply.status = MacStatusProbe.current(interface: request.interface) }
        return reply
    }

    func setWidgetSnapshotsEnabled(_ on: Bool) {
        widgetSnapshotGeneration += 1
        widgetSnapshotsEnabled = on
        defaults.set(on, forKey: Self.widgetSnapshotsKey)
    }

    private func widgetSnapshotUnavailable(for peer: String) -> MacWidgetSnapshot.Failure? {
        if !enabled || !widgetSnapshotsEnabled {
            return .init("On your Mac, turn on Remote Control and Allow widget snapshots in SideExtend.")
        }
        if disabledPeers.contains(peer) || !trustedPeers.contains(where: { $0.id == peer }) {
            return .init("This phone is not allowed to refresh snapshots on the Mac.")
        }
        if curtain.engaged || (active.map { $0.peer != peer } ?? false) {
            return .init("The Mac’s active session is keeping widget snapshots private.")
        }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session[kCGSessionLoginDoneKey as String] as? Bool == true,
              Self.sessionAvailability() == nil else {
            return .init("Wake and unlock your Mac before refreshing the widget preview.")
        }
        guard CGPreflightScreenCaptureAccess() else {
            return .init("On your Mac, allow Screen Recording for SideExtend.")
        }
        return nil
    }

    /// An authorized single-frame request. It never creates or changes a desktop session.
    func captureWidgetSnapshot(for peer: String) async -> Result<MacWidgetSnapshot, MacWidgetSnapshot.Failure> {
        if let failure = widgetSnapshotUnavailable(for: peer) { return .failure(failure) }
        let started = ProcessInfo.processInfo.systemUptime
        guard !capturingWidgetSnapshot, started - lastWidgetCapture >= 10 else {
            return .failure(.init("A widget preview was just requested. Try again in a moment."))
        }
        capturingWidgetSnapshot = true
        lastWidgetCapture = started
        defer { capturingWidgetSnapshot = false }
        let generation = widgetSnapshotGeneration
        func stillAllowed() -> Bool {
            !Task.isCancelled && ProcessInfo.processInfo.systemUptime - started < 7 &&
                widgetSnapshotGeneration == generation && widgetSnapshotUnavailable(for: peer) == nil
        }
        func awakePhysicalDisplay(_ display: SCDisplay) -> Bool {
            let id = display.displayID
            return CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0 && CGDisplayVendorNumber(id) != 0x5043
        }
        do {
            let policy = await RemoteCapture.policy()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard stillAllowed() else { return .failure(.init("Snapshot access changed on the Mac. Try again.")) }
            let displays = content.displays.filter(awakePhysicalDisplay)
            guard let display = displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? displays.first,
                  display.width > 0, display.height > 0 else {
                return .failure(.init("Wake the Mac’s display and try again."))
            }
            let scale = min(1, Double(MacScreenPreview.maxPixels) / Double(max(display.width, display.height)))
            let config = SCStreamConfiguration()
            config.width = max(1, Int((Double(display.width) * scale).rounded()))
            config.height = max(1, Int((Double(display.height) * scale).rounded()))
            config.showsCursor = false
            RemoteCapture.excludeChildWindows(config)
            let filter = try RemoteCapture.displayFilter(display, content: content, policy: policy)
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let timestamp = Date()
            guard stillAllowed(), awakePhysicalDisplay(display) else {
                return .failure(.init("Snapshot access changed on the Mac. Try again."))
            }
            let jpeg = await withCheckedContinuation { continuation in
                MacWidgetStore.backgroundEncoder(image) { continuation.resume(returning: $0) }
            }
            guard stillAllowed(), awakePhysicalDisplay(display), let jpeg,
                  let snapshot = MacWidgetSnapshot(jpeg: jpeg, capturedAt: timestamp) else {
                return .failure(.init("Couldn’t refresh the widget preview. Try again."))
            }
            return .success(snapshot)
        } catch {
            return .failure(.init("Couldn’t capture your Mac’s screen. Check Screen Recording permission and try again."))
        }
    }
    private static let cableQueue = DispatchQueue(label: "SideExtend.remote-usb-control")
    private var cableOwner: (udid: String, peer: String, nonce: Data)?

    func ownsCable(_ udid: String) -> Bool {
        guard let cableOwner, cableOwner.udid == udid else { return false }
        return coordinator.ownsCable(peer: cableOwner.peer, nonce: cableOwner.nonce)
    }

    /// A read-only status poll until the phone echoes our fresh proof with an
    /// explicit stream intent. The caller supplies a physical usbmux device.
    func pollCable(_ device: UsbmuxDevice) async {
        guard !trustedPeers.isEmpty, !Task.isCancelled else { return }
        do {
            let connection = try await Usbmux.connect(deviceID: device.deviceID, port: RemoteCableControl.port.rawValue,
                                                      queue: Self.cableQueue, deadline: 2)
            let deadline = Task {
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                connection.cancel()
            }
            defer { deadline.cancel(); connection.cancel() }
            let intent = try await RemoteCableControl.poll(on: connection, mac: localID, key: { peer in
                guard self.trustedPeers.contains(where: { $0.id == peer }) else { return nil }
                return try? SecurePairingKeyStore.load(peerID: peer)
            }, availability: { self.coordinator.cableAvailability(for: $0) })
            guard let intent else { return }
            coordinator.handleCable(intent.peer, nonce: intent.nonce) {
                let devices = try await Usbmux.listDevices(queue: Self.cableQueue)
                guard let attached = devices.first(where: { $0.udid == device.udid }) else { throw Usbmux.Failure.noDevice }
                return try await Usbmux.connect(deviceID: attached.deviceID, port: intent.port, queue: Self.cableQueue, deadline: 3)
            }
            if coordinator.ownsCable(peer: intent.peer, nonce: intent.nonce) {
                cableOwner = (device.udid, intent.peer, intent.nonce)
            }
        } catch { /* No listener, detach, or stale probe. No session is reserved. */ }
    }
    func endTrustedLANSession() { coordinator.endLocalSession() }
    func endSession(_ reason: String) { coordinator.endSession(reason) }
    func shutdown(reason: String) { coordinator.shutdown(reason: reason); cancelInvitation(); status = reason }

    private func updateStatus() {
        guard enabled else { status = "Remote Control is off."; return }
        if let active { status = "Remote Control session with \(active.name) (\(active.path))."; return }
        guard server != nil else { status = "Remote Control is available on Wi-Fi. Add a relay for away-from-home access."; return }
        if mailboxStates.isEmpty, coordinator.waitingForPairingKeys { status = "Waiting for the Mac’s Keychain…"; return }
        if mailboxStates.isEmpty { status = trustedPeers.isEmpty ? "Pair a phone with the QR code to use Remote Control." : "No device is allowed to use Remote Control."; return }
        let ready = mailboxStates.values.filter { $0 == "Reachable" }.count
        if ready > 0, let reason = Self.availability() { status = reason; return }
        status = ready > 0 ? "Ready for Remote Control from \(ready) device\(ready == 1 ? "" : "s")." : "Connecting to the relay service…"
    }

    // MARK: Privacy Screen

    func setPrivacy(_ on: Bool) {
        phoneDesktopPrivacy = .manual
        applyPrivacy(on)
    }

    private func applyPrivacy(_ on: Bool) {
        objectWillChange.send()
        guard active != nil, sender?.isRemote == true else { sender?.sendPrivacyState(on: false, message: "Privacy Screen needs an active Remote Control session."); return }
        if on {
            widgetSnapshotGeneration += 1
            let result = curtain.engage()
            sender?.sendPrivacyState(on: curtain.engaged, message: result)
        } else {
            curtain.disengage(reason: "Privacy Screen is off.")
        }
    }

    // MARK: QR invitation (account-free first pairing)

    func createInvitation(name: String) {
        cancelInvitation()
        guard enabled else { invitationStatus = "Turn on Allow Remote Control to show a pairing code."; return }
        guard let server else { invitationStatus = "Add a relay service address first."; return }
        let probe = RemoteRelayProbe(server: server)
        invitationProbe = probe
        checkingRelayForInvitation = true
        invitationStatus = "Checking the relay service…"
        probe.start { [weak self, weak probe] reachable in
            guard let self, let probe, self.invitationProbe === probe else { return }
            self.invitationProbe = nil
            self.checkingRelayForInvitation = false
            guard reachable else {
                self.invitationStatus = "Couldn’t reach a SideExtend relay. Check the address and port, and make sure the relay is running."
                return
            }
            self.showInvitation(name: name, server: server)
        }
    }

    private func showInvitation(name: String, server: RemoteAccess.Server) {
        do {
            let prepared = try PairingExchange.PreparedOpening(ownID: localID, name: name, initiator: false)
            let secret = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
            let expires = Date().addingTimeInterval(RemoteInvitation.lifetime)
            let invite = RemoteInvitation(macID: localID, macName: PairingV2.displayName(name), server: server,
                                          invitation: secret, commitment: prepared.commitment,
                                          expires: expires.timeIntervalSince1970)
            guard let image = Self.qrImage(invite.url.absoluteString) else { invitationStatus = "Could not draw the QR code."; return }
            invitation = Invitation(url: invite.url, expires: expires, image: image)
            invitationStatus = "Scan with SideExtend on the phone. Expires in 5 minutes."
            // The strict exchange starts only when a phone actually joins (see RemoteQRPairingSession).
            let session = RemoteQRPairingSession(.init(server: server, tag: invite.relayTag, role: .mac(prepared),
                                                       ownID: localID, name: name, coordinator: .shared,
                                                       canRearm: { Date() < expires }))
            session.onComplete = { [weak self] peer in
                guard let self else { return }
                self.setPeer(peer, allowed: true)
                self.cancelInvitation()
                self.invitationStatus = self.enabled ? "Paired. This phone can now use Remote Control."
                    : "Paired. Turn on Allow Remote Control before connecting from the phone."
            }
            session.onFailure = { [weak self] message in
                guard let self else { return }
                self.cancelInvitation(); self.invitationStatus = message + " Create a new QR code to try again."
            }
            inviteSession = session
            session.start()
            inviteExpiry = Task { [weak self, weak session] in
                try? await Task.sleep(nanoseconds: UInt64(RemoteInvitation.lifetime * 1_000_000_000))
                guard !Task.isCancelled, let self, let session, self.inviteSession === session,
                      !session.exchangeStarted else { return }
                self.cancelInvitation(); self.invitationStatus = "The QR code expired. Create a new one."
            }
        } catch { invitationStatus = "Could not prepare pairing." }
    }

    func cancelInvitation() {
        invitationProbe?.cancel(); invitationProbe = nil
        checkingRelayForInvitation = false
        inviteExpiry?.cancel(); inviteExpiry = nil
        inviteSession?.cancel(); inviteSession = nil
        invitation = nil
        invitationStatus = nil
    }

    static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8); filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size); image.addRepresentation(rep)
        return image
    }
}
