import dnssd
// StreamReceiver — the listening half of SideExtend: receive video over
// TCP and display it. Compiled into BOTH targets (see project.yml): it is
// the iOS app's core, and the Mac app's receiver mode (issue #82) reuses it
// unchanged to turn a spare Mac into a display.
//
// Pipeline:  TCP socket -> deframe -> Annex B parse -> CMSampleBuffer
//            -> AVSampleBufferDisplayLayer (decodes + renders)
//
// The receiver LISTENS; the sending Mac connects (required for usbmux/USB).
// Wire protocol: [4-byte big-endian length][Annex B payload].
//
// Keep this file UIKit/AppKit-free — platform specifics (device kind,
// default names, cursor drawing, orientation) are injected by the app layer.

import Foundation
import Network
import AVFoundation
import CoreMedia
import VideoToolbox
import QuartzCore
import ImageIO
import CryptoKit

/// One-second window of pipeline health, plus per-frame timing samples for
/// the performance overlay graph.
struct PerfStats: Equatable {
    var fps = 0
    var mbps = 0.0
    var avgFrameMs = 0.0
    var maxFrameMs = 0.0
    var stalls = 0               // frames that arrived >50ms late (this window)
    var decodeFlushes = 0        // display layer failures since connect
    var samples: [Double] = []   // last ~120 inter-frame intervals, ms
    // True end-to-end latency (Mac capture → phone display handoff), using
    // the clock offset estimated from timestamped ping/pong.
    var e2eP50 = 0.0
    var e2eP95 = 0.0
    var encodeP50 = 0.0          // Mac-side capture→socket (encode + queue)
    var rttMs = 0.0              // control-channel round trip
    var e2eSamples: [Double] = []  // last ~120 per-frame e2e latencies, ms
    var transport = "—"          // USB (loopback via usbmux), Cable (direct link) or WiFi
    var codec = ""               // "H.264" or "HEVC" once a stream is known
    var hitches = 0              // gaps over 1.5x the median interval (last ~120 frames)
    var cursorPerSec = 0         // cursor position updates applied (this window)
    var cursorLost = 0           // UDP cursor datagrams missing or reordered (this window)
    var macDrops = 0             // enc + net drops (legacy total)
    var macEncDrops = 0          // Mac skipped capture: encoder busy
    var macNetDrops = 0          // Mac skipped capture: TCP queue full
    var macPending = 0           // Mac send queue depth right now
    var inputP50 = 0.0           // touch sent → CGEvent injected on the Mac, ms
    var inputP95 = 0.0
    var capFps = 0               // frames ScreenCaptureKit delivered on the Mac
    // Metal renderer path only:
    var decodeP50 = 0.0          // VTDecompressionSession decode, ms
    var photonP50 = 0.0          // Mac capture → frame actually on glass, ms
    var photonP95 = 0.0
}

/// Fast-updating readout for the corner latency HUD. Separate from
/// `perf` (1 Hz, observed by the whole screen) so only the tiny HUD view
/// re-renders at its ~4 Hz rate.
final class LiveLatency: ObservableObject {
    @Published var latencyMs = 0.0          // median over the last tick
    @Published var p50 = 0.0                // rolling ~10 s
    @Published var p95 = 0.0
    @Published var fps = 0                  // frames received per second (last tick)
    @Published var trend: [Double] = []     // last ~60 tick latencies, ms
    /// "glass" = measured at the Metal drawable's presented handler (true
    /// capture-to-screen); "handoff" = measured when the frame was given to the
    /// system video layer (AVSBDL path, excludes the last vsync hop);
    /// "" = no clock sync / no samples yet.
    @Published var kind = ""
}

/// Rolling 1-second count of frames actually delivered (presented on glass on
/// the Metal path, or enqueued on the display layer otherwise). Replaces the
/// raw 250 ms packet-arrival counter that could swing between 4 and 120 FPS on
/// bursty TCP delivery or overwritten latest-wins frames.
struct DeliveredFrameRate: Equatable {
    static let window: TimeInterval = 1.0
    private var timestamps: [TimeInterval] = []
    private var startedAt: TimeInterval?

    mutating func record(at now: TimeInterval) {
        guard now.isFinite, now > 0 else { return }
        if startedAt == nil { startedAt = now }
        timestamps.append(now)
        prune(now: now)
    }

    mutating func rate(at now: TimeInterval) -> Int {
        guard now.isFinite, now > 0 else { return 0 }
        prune(now: now)
        guard !timestamps.isEmpty, let startedAt else { return 0 }
        let span = min(Self.window, max(0.25, now - startedAt))
        return Int((Double(timestamps.count) / span).rounded())
    }

    mutating func reset() {
        timestamps.removeAll(keepingCapacity: true)
        startedAt = nil
    }

    private mutating func prune(now: TimeInterval) {
        let cutoff = now - Self.window
        if let firstValid = timestamps.firstIndex(where: { $0 > cutoff }) {
            if firstValid > 0 { timestamps.removeFirst(firstValid) }
        } else {
            timestamps.removeAll(keepingCapacity: true)
        }
    }
}

// MARK: - Peer-driven update signals (issue #132)

/// What the connected (sending) Mac tells us about compatibility. The iOS app
/// feeds this into its VersionGate; the Mac receiver panel shows it inline.
enum PeerUpdateSignal: Equatable {
    case updateReceiver(message: String, storeURL: URL)  // Mac sent `updateRequired`
    case updateMac(message: String)                      // sender's pv is below our floor
}

final class StreamReceiver: ObservableObject {
    @Published private(set) var remoteConnectionPath: RemoteHostCoordinator.Path?
    @Published private(set) var macAudioUnavailable = false
    private var advancedOptions = PhoneStreamingOptions()
    #if os(iOS)
    private let phoneAudio = PhoneAudioPlayback()
    private var phoneClipboardConsent: Bool?  // receive queue, scoped to the current socket
    private var clipboardCount: Int?           // main queue
    private var clipboardConnection: ObjectIdentifier?
    #endif

    @Published var status = "Starting…"
    @Published private(set) var networkGuidance: ConnectionGuidance?
    @Published var fps = 0
    @Published var connected = false
    @Published var videoSize = CGSize.zero   // for touch coordinate mapping
    @Published var perf = PerfStats()
    /// ~4 Hz capture-to-screen latency + FPS for the corner HUD.
    let live = LiveLatency()
    private var liveSamples: [Double] = []        // ms since last tick
    private var liveGlass = false
    private var liveFrames = 0
    private var liveTickStart = Date()
    private var liveTrend: [Double] = []
    private var liveRolling: [Double] = []         // ~10 s of per-frame latencies
    // Latency samples for the 1 Hz `live` report to the Mac. Independent of the
    // HUD toggle (the HUD is off by default; the Mac menu bar always wants this).
    private var reportSamples: [Double] = []
    // Compatibility signal from the connected Mac (issue #132). Nil = no signal.
    // Merged into the update gate by ReceiverScreen.
    @Published var peerSignal: PeerUpdateSignal?
    /// Mac protocol version from the most recent `welcome` message.
    @Published private(set) var macProtocolVersion = WireProtocol.assumedWhenAbsent

    /// Non-nil while the session is moving between USB and Wi-Fi: the screen
    /// keeps its last frame, dims it and says "Switching to …" (see
    /// `TransportSwitchTracker`). Main thread.
    @Published private(set) var transportSwitch: TransportSwitchTracker.Target?
    /// The active connection as every surface shows it (stats, Settings, the
    /// centered notice). Driven by the socket actually streaming. Main thread.
    @Published private(set) var link = ConnectionStatus()

    /// True when the connected Mac understands pencil/proximity wire messages.
    @Published private(set) var macSupportsTrackpad = false
    @Published private(set) var macSupportsShortcutGestures = false
    @Published private(set) var gestureProfileID:String?
    @Published private(set) var gestureStatus:String?
    @Published private(set) var trackpadTimingSummary = "No input timing samples yet"
    var inputFeedback:((PhoneInputFeedback)->Void)?
    private var feedbackState = PhoneInputFeedbackState()
    private var gestureSequence = 0
    private var pendingGestureID:String?
    private var probeSequence = 0
    private var probeStart:(id:Int,time:Double)?
    private var timingSamples:[Double] = []
    private var lastProbe = 0.0
    @Published private(set) var macSupportsArrangement = false
    /// Send to Mac (Shared/FileTransfer.swift): the Mac offered it on this
    /// trusted session, and the transfer in progress or last finished. Main thread.
    @Published private(set) var macSupportsFileTransfer = false
    @Published private(set) var fileTransfer: FileTransferSender.Progress?
    private let fileQueue = DispatchQueue(label: "receiver.file", qos: .utility)
    private let fileSender = FileTransferSender()       // fileQueue
    private weak var fileConnection: NWConnection?     // fileQueue
    private var fileItemID: String?                     // fileQueue
    private var fileStall: DispatchWorkItem?            // fileQueue
    private var fileTransferOffered = false             // queue, per connection
    /// A Mac that has not answered a transfer message for this long is gone.
    static let fileReplyTimeout: TimeInterval = 20
    /// Display viewing (Shared/DisplayViewing.swift): which Mac display is shown.
    @Published private(set) var macSupportsDisplayViews = false
    @Published private(set) var displayViewState: DisplayViewState?
    /// The Mac lists and shows single windows (Remote Control desktop only).
    @Published private(set) var macSupportsWindowViews = false
    /// The Mac's latest window list, fetched when the picker asks.
    @Published private(set) var macWindows: WindowViewList?
    @Published private(set) var macWindowPreviews: [String: Data] = [:]
    private var acceptsWindowPreviews = false
    private var displayViewRestored = false
    @Published private(set) var phoneArrangement: PhoneArrangementReport?
    @Published private(set) var arrangementPending = false
    @Published private(set) var arrangementError: String?
    private var arrangementRequestID: String?
    private var arrangementWatchID: String?
    @Published private(set) var macSupportsKeyboard = false
    /// The Mac admits Desk Mode physical keys (Esc, Tab, arrows, F-keys, shortcuts).
    @Published private(set) var macSupportsKeyboardKeys = false
    /// The Mac posts media and brightness keys (`welcome.systemKeys`, PROTOCOL.md 6.12).
    @Published private(set) var macSupportsSystemKeys = false
    /// The Mac takes this phone's own keyboard and mouse as real key and
    /// button events (`welcome.hardwareInput`, PROTOCOL.md 6.14).
    @Published private(set) var macSupportsHardwareInput = false
    /// Apps pinned in the Mac's Dock, offered as shortcuts (PROTOCOL.md 6.13). Main thread.
    @Published private(set) var macApps: [MacAppShortcut] = []
    @Published private(set) var keyboardPresentation = KeyboardPresentationState()
    @Published private(set) var keyboardError: String?
    private var keyboardNotice = ExpiringNotice()
    /// Main thread. Shown briefly over the desktop, then cleared (tap clears too).
    func showKeyboardError(_ message: String?) {
        let token = keyboardNotice.show(message); keyboardError = keyboardNotice.text
        guard let token else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + ExpiringNotice.lifetime) { [weak self] in
            guard let self else { return }
            self.keyboardNotice.expire(token); self.keyboardError = self.keyboardNotice.text
        }
    }
    private var keyboardSequence = 0
    private var keyboardInteraction = 0
    private var keyboardDelivery = KeyboardDeliveryLedger()
    var keyboardPendingCount: Int { keyboardDelivery.count }
    var macSupportsPencilWire: Bool { macProtocolVersion >= WireProtocol.pencilWireVersion }

    // Transport-switch overlay state. The tracker is main-thread only; the
    // receive queue reads `switchHolding` (under the lock) to decide whether a
    // new connection may keep the last frame on screen, and counts frames per
    // connection to know a link had really been streaming.
    private var indicator = ConnectionIndicator()
    private var switchWake: DispatchWorkItem?
    private let switchLock = NSLock()
    private var switchHoldingFlag = false
    private var switchHolding: Bool {
        switchLock.lock(); defer { switchLock.unlock() }
        return switchHoldingFlag
    }
    private var framesOnConnection = 0   // receive queue

    private var listener: NWListener?
    private var retiringListener: NWListener?
    private var listenerClosed: [() -> Void] = []
    private var pairedListener: NWListener?
    /// Purpose of the current paired listener (queue). Remote sessions announce
    /// `session: remote` in hello; the Mac refuses any mismatch.
    private var pairedRemote = false
    private var exclusiveRemote = false
    private var pairedRemoteMode: RemoteAccess.Mode = .desktop
    /// Attempt nonce of the current remote listener (queue).
    private var pairedRemoteSessionID: Data?
    /// Main-thread: attempt nonce of the remote session actually ADOPTED (TLS done
    /// on that attempt's listener). Clients must match it, never just `connected`.
    @Published private(set) var remoteSessionID: Data?
    private var remoteHostSleepingFor: Data?
    private var remoteHostLockedFor: Data?
    @MainActor var onRemoteHostLocked: (@MainActor (Data) -> Void)?
    @MainActor func consumeRemoteHostSleep(for session: Data) -> Bool {
        guard remoteHostSleepingFor == session else { return false }
        remoteHostSleepingFor = nil
        return true
    }
    @MainActor func consumeRemoteHostLocked(for session: Data) -> Bool {
        guard remoteHostLockedFor == session else { return false }
        remoteHostLockedFor = nil
        return true
    }
    @Published private(set) var trackpadOnlySessionID: Data?
    /// Main-thread mirror for the UI: the live session is Remote Control.
    @Published private(set) var remoteSession = false
    @Published private(set) var remoteSecondDisplay = false
    /// Remote Control Privacy Screen (Mac-confirmed state, never assumed).
    @Published private(set) var macSupportsPrivacyScreen = false
    /// Mac system actions this session offers (`welcome.macActions`). Main thread.
    @Published private(set) var macActions: Set<MacAction> = []
    /// This session carries Mac audio: it was requested and the link may carry it. Main thread.
    @Published private(set) var sessionAudio = false
    @Published private(set) var privacyScreenOn = false
    @Published private(set) var privacyMessage: String?
    private var pairedIdentity: String?
    private var pairedKeyFingerprint: Data?
    private var pairedTailnetHost: String?
    private var pairedLANRequired = false
    private var pairedConnection: NWConnection?
    @Published private(set) var pairedSession = false
    private var pendingPairedConnections: [NWConnection] = []
    /// Set while the device is locked (enterSleep): the paired TLS listener
    /// stays registered for wake, but must not adopt a redialing Mac and
    /// rebuild its display on a screen nobody can see. Receive queue.
    private var pairedAdmissionSuspended = false

    /// The phone checks an explicit Connect action before dialing. The receive
    /// queue also guards Mac-initiated connections and handoffs. Discovery and
    /// pairing have independent listeners and stay available.
    @MainActor var requestSessionAccess: () -> Bool = { true }
    private var sessionsAllowed = true

    func setSessionsAllowed(_ allowed: Bool) {
        queue.async { self.sessionsAllowed = allowed }
    }

    /// Local integration entry point; the pairing UI must call this only for
    /// a verified Keychain peer. Separate TLS port preserves usbmux on 9000.
    func startPairedStream(peerID: String, identity: String) throws {
        guard let key = try SecurePairingKeyStore.load(peerID: peerID) else {
            throw SecurePairingKeyStore.StoreError.invalidPeer
        }
        try startPairedStream(key: key, identity: identity, onReady: nil, authorize: {
            guard let current = try? SecurePairingKeyStore.load(peerID: peerID) else { return false }
            return TrustedConnections.sameKey(current, key)
        })
    }

    /// Injecting a key is internal-only for the local receiver integration test.
    func startPairedStream(key: SymmetricKey, identity: String,
                           onReady: ((NWEndpoint.Port) -> Void)?, authorize: @escaping () -> Bool = { true },
                           remote: Bool = false, remoteSession: Data? = nil, preferredPort: UInt16? = nil, remoteMode: RemoteAccess.Mode = .desktop,
                           requiredInterface: NWInterface.InterfaceType? = nil,
                           exclusiveRemote: Bool = false,
                           advertisePeerToPeer: Bool = false,
                           tailnetHost: String? = nil,
                           onFailure: ((NWError) -> Void)? = nil) throws {
        // Remote Control: a different TLS suite (ECDHE-PSK only) and key purpose,
        // with a Bonjour rendezvous only for explicit Wi-Fi sessions. A LAN
        // key/suite cannot reach this listener and vice versa.
        if remote { guard remoteSession?.count == 16 else { throw RemoteAccess.Failure.missingSession } }
        let parameters = remote ? RemoteAccess.transportParameters(pairingKey: key, identity: identity, session: remoteSession!, mode: remoteMode)
                                : PairedTransport.parameters(key: key, identity: identity)
        if let requiredInterface { parameters.requiredInterfaceType = requiredInterface }
        let port = preferredPort.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
        let secure: NWListener
        if let tailnetHost {
            guard remote, RemoteAccess.isTailscaleAddress(tailnetHost) else { throw NWError.posix(.EINVAL) }
            parameters.includePeerToPeer = false
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(tailnetHost), port: port)
            secure = try NWListener(using: parameters)
        } else {
            secure = try NWListener(using: parameters, on: port)
        }
        if !remote {
            secure.service = NWListener.Service(name: PairedTransport.streamService(identity), type: PairedTransport.serviceType)
        } else if tailnetHost == nil, advertisePeerToPeer, let remoteSession {
            secure.service = NWListener.Service(name: RemoteAccess.localStreamServiceName(session: remoteSession),
                                                type: PairedTransport.serviceType, domain: "local.")
        }
        // The remote attempt nonce is part of the fingerprint: a new attempt never
        // reuses the previous attempt's listener (or its key).
        let fingerprint = key.withUnsafeBytes { Data(SHA256.hash(data: Data($0) + (remoteSession ?? Data()) + Data(remoteMode.rawValue.utf8))) }
        queue.async {
            if self.pairedIdentity == identity, self.pairedKeyFingerprint == fingerprint, self.pairedRemote == remote,
               self.pairedTailnetHost == tailnetHost,
               let existing = self.pairedListener, case .ready = existing.state, let port = existing.port {
                secure.cancel()
                onReady?(port)
                return
            }
            self.pairedKeyFingerprint = fingerprint
            self.pairedListener?.cancel()
            self.pendingPairedConnections.forEach { $0.cancel() }
            self.pendingPairedConnections.removeAll()
            // Replacing the listener for another purpose/attempt/peer retires the
            // session adopted from the old one: it can never stand in for the new attempt.
            let previousIdentity = self.pairedIdentity
            self.pairedIdentity = identity
            if let adopted = self.pairedConnection, self.connection === adopted,
               self.pairedRemote != remote || self.pairedRemoteSessionID != remoteSession || self.pairedRemoteMode != remoteMode
                   || self.pairedTailnetHost != tailnetHost || previousIdentity != identity {
                Log.info("paired listener replaced — retiring the session from the previous listener")
                self.closeSession(announcing: WireMessage.closing, status: "Switching connection", completion: nil)
            }
            self.pairedListener = secure
            self.pairedRemote = remote
            self.pairedTailnetHost = tailnetHost
            self.exclusiveRemote = remote && exclusiveRemote
            if self.exclusiveRemote {
                self.pendingConnections.forEach { $0.cancel() }; self.pendingConnections.removeAll()
            }
            self.pairedRemoteMode = remoteMode
            self.pairedRemoteSessionID = remote ? remoteSession : nil
            self.pairedLANRequired = true
            secure.newConnectionHandler = { [weak self, weak secure] candidate in
                guard let self, let secure, self.pairedListener === secure else { candidate.cancel(); return }
                if tailnetHost != nil {
                    guard case .hostPort(let host, _) = candidate.endpoint,
                          RemoteAccess.isTailscaleAddress("\(host)") else { candidate.cancel(); return }
                }
                guard self.sessionsAllowed, !self.pairedAdmissionSuspended else { candidate.cancel(); return }
                guard self.pendingPairedConnections.count < 8 else { candidate.cancel(); return }
                self.pendingPairedConnections.append(candidate)
                // NWConnection.ready is reached only after the TLS PSK handshake.
                candidate.stateUpdateHandler = { [weak self, weak secure] state in
                    guard let self else { candidate.cancel(); return }
                    self.onVideoQueue {
                    guard let secure, self.pairedListener === secure else { candidate.cancel(); return }
                    if case .ready = state {
                        guard authorize(), !self.pairedAdmissionSuspended,
                              requiredInterface.map({ candidate.currentPath?.usesInterfaceType($0) == true }) ?? true else {
                            candidate.cancel(); self.pendingPairedConnections.removeAll { $0 === candidate }; return
                        }
                        guard self.pendingPairedConnections.contains(where: { $0 === candidate }) else {
                            candidate.cancel(); return
                        }
                        self.pendingPairedConnections.removeAll { $0 === candidate }
                        self.cursorListener?.cancel()
                        self.cursorListener = nil
                        self.cursorListenerReady = false
                        self.adopt(candidate, authenticated: true)
                    }
                    }
                }
                candidate.start(queue: self.inputIOQueue)
                self.queue.asyncAfter(deadline: .now() + 15) {
                    self.pendingPairedConnections.removeAll { $0 === candidate }
                    if candidate !== self.connection { candidate.cancel() }
                }
            }
            secure.stateUpdateHandler = { [weak self, weak secure] state in
                guard let self, let secure, self.pairedListener === secure else { return }
                if case .ready = state, let port = secure.port { onReady?(port) }
                if case .failed(let error) = state { onFailure?(error) }
            }
            secure.start(queue: self.queue)
        }
    }
    /// Close the REMOTE paired listener (if that is what is listening) without
    /// touching whatever session is currently adopted (e.g. a USB takeover).
    func stopRemoteListener() {
        queue.async {
            guard self.pairedRemote else { return }
            self.pairedListener?.cancel(); self.pairedListener = nil
            self.pendingPairedConnections.forEach { $0.cancel() }; self.pendingPairedConnections.removeAll()
            self.pairedRemote = false; self.pairedRemoteSessionID = nil
            if let c = self.pairedConnection, c !== self.connection { c.cancel() }
        }
    }
    /// Test/diagnostic view of the paired listener (queue-synchronous).
    func pairedListenerState() -> (exists: Bool, remote: Bool, session: Data?) {
        queue.sync { (pairedListener != nil, pairedRemote, pairedRemoteSessionID) }
    }
    func disconnectPairedStream(stopListening: Bool = false) {
        queue.async {
            if stopListening { self.pairedListener?.cancel(); self.pairedListener = nil }
            self.pendingPairedConnections.forEach { $0.cancel() }; self.pendingPairedConnections = []
            if let connection = self.connection, connection === self.pairedConnection {
                self.closeSession(announcing: WireMessage.closing, status: "Disconnected", completion: nil)
            }
            DispatchQueue.main.async { self.pairedSession = false; self.remoteSession = false; self.remoteSessionID = nil; self.remoteSecondDisplay = false }
        }
    }
    /// The user disconnected: keep Mac-dialed USB away until `releaseCable`.
    func holdCable() { queue.async { self.cableHeld = true } }
    /// The user chose the cable route again.
    func releaseCable() { queue.async { self.cableHeld = false } }
    /// Test/diagnostic view of the cable hold (queue-synchronous).
    func isCableHeld() -> Bool { queue.sync { cableHeld } }

    /// Explicit UI disconnect applies to both paired Wi-Fi and cable sessions.
    /// Retain pairing/settings and re-arm discovery after retiring this socket.
    func disconnectForUser(completion:(()->Void)? = nil) {
        resetPhoneKeyboardSession();resignPhoneKeyboard?();resetInputs()
        queue.async {
            self.pendingPairedConnections.forEach { $0.cancel() };self.pendingPairedConnections.removeAll()
            self.pairedListener?.cancel();self.pairedListener = nil
            self.closeSession(announcing:WireMessage.closing,status:"Disconnected",completion:{
                self.pairedConnection = nil
                DispatchQueue.main.async {
                    self.pairedSession = false; self.remoteSession = false; self.remoteSessionID = nil; self.remoteSecondDisplay = false
                    self.ensureListening()
                    completion?()
                }
            })
        }
    }

    private var listenerHealthy = false
    private var discoveryActive = false
    private var closingSession = false
    private var resumeDiscoveryAfterClose = false
    private var discoveryPath: NWPathMonitor?
    private var discoveryRetry: DispatchWorkItem?
    private var discoveryRetryCount = 0
    private var discoveryPolicyDenied = false
    @Published private(set) var discoveryDiagnostic = "Not listening"
    private var advertisementRegistered = false

    // `connection`, the clock offset and the hello inputs are read by app-thread
    // senders (touch, panel changes) while the receive queue replaces them.
    private let stateLock = NSLock()
    private func locked<T>(_ body: () -> T) -> T { stateLock.lock(); defer { stateLock.unlock() }; return body() }
    private var connectionStorage: NWConnection?
    private var connection: NWConnection? {
        get { locked { connectionStorage } }
        set { locked { connectionStorage = newValue } }
    }
    // Cursor side channel: UDP on port+1. Cursor positions ride TCP behind
    // multi-hundred-KB video frames, so over WiFi one late frame stalls the
    // cursor with it (head-of-line blocking). UDP datagrams skip that queue.
    // Optional end to end: advertised in hello only once the listener is
    // ready, and the sender keeps using TCP when it is absent.
    private var cursorListener: NWListener?
    private var cursorListenerReady = false
    private var cursorConnection: NWConnection?
    private var cursorPortAnnounced = false
    // Newcomer connections still proving themselves against a live session
    // (see the listener). Tracked so stop() and adoption can cancel them —
    // an untracked silent socket would sit parked forever and could even
    // adopt into a receiver that was stopped in the meantime.
    private var pendingConnections: [NWConnection] = []
    /// Set by the user's own Disconnect and cleared only when the user picks
    /// the cable route again (or the app restarts). While set, a USB
    /// connection the Mac dials on its own (plug-in auto-connect, or moving a
    /// Wi-Fi session onto the cable) is turned away, so an intentional
    /// disconnect is never undone by the cable. Unexpected drops never set
    /// it. Queue-confined.
    private var cableHeld = false
    // What the last hello advertised, to notice a cable appearing
    // mid-session: plugging one creates new interfaces, and a sender can
    // only probe addresses it has been told about.
    private var lastAdvertisedAddrs: [String] = []
    private var addrWatchTimer: DispatchSourceTimer?
    // The cable upgrade (PROTOCOL.md 6.4) is Mac-to-Mac: only Mac
    // receivers put addrs in their hello — see sendHello for why phones
    // must not.
    private var advertisesAddresses: Bool { deviceKind == "Mac" }
    /// Power actions this platform can carry out (PROTOCOL.md 6.6); empty
    /// on platforms that cannot power off (iOS). Set before start(). Offered
    /// in hello, and obeyed, only on a direct-cable session until pairing
    /// exists: anything on the LAN can reach the listener, the cable cannot
    /// be faked from the far end.
    var powerActions: [PowerAction] = []
    /// Called on the main thread once a power action passed the gate.
    var onPowerAction: ((PowerAction) -> Void)?
    private var lastCursorSeq: UInt64 = 0
    // Cursor channel health for the HUD/stats: how many positions landed and
    // how many datagrams never did (sequence gaps + reordered drops). A
    // stuttering pointer with a healthy count means the drawing side; a low
    // count or high loss means the network.
    private var cursorUpdatesThisWindow = 0
    private var cursorLostThisWindow = 0
    private var cursorPort: UInt16 { port &+ 1 }
    private let queue = DispatchQueue(label: "receiver.video")
    private let queueKey = DispatchSpecificKey<Bool>()
    // Input shares its admitted socket, not the video work queue.
    // NWConnection invokes write completions on its start queue: running those
    // behind decode/format setup stalls the serial input outbox and batches
    // pointer movement even when the network is healthy.
    private let inputIOQueue = DispatchQueue(label: "receiver.input-io", qos: .userInteractive)
    private func onVideoQueue(_ work: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true { work() }
        else { queue.async(execute: work) }
    }
    private let controlOutboxLock = NSLock()
    private var controlOutboxes: [ObjectIdentifier: (connection: NWConnection, writer: InputControlOutbox)] = [:]

    private var buffer = Data()
    private var formatDesc: CMVideoFormatDescription?
    #if DEBUG
    private let idleFrameDumper = IdleFrameDumper.makeIfEnabled()
    #endif
    private var streamCodec = "h264"
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?

    // Liveness: the Mac streams video and pings every 2s; if nothing arrives
    // for 5s the connection is half-open (Mac killed, tunnel died) — drop it
    // so the listener can accept a fresh one.
    private var lastDataReceived = Date()
    private var port: UInt16 = 9000
    // Liveness monitors: cancel-and-replace timers (not self-rescheduling
    // asyncAfter chains) so stop() can actually silence them — see #75.
    private var pingTimer: DispatchSourceTimer?
    private var watchdogTimer: DispatchSourceTimer?

    private var framesThisWindow = 0
    private var fpsWindowStart = Date()
    private var deliveredFPS = DeliveredFrameRate()
    private var bytesThisWindow = 0
    private var stallsThisWindow = 0
    private var decodeFlushes = 0
    private var lastFrameAt: Date?
    private var frameIntervals: [Double] = []   // ring buffer, ms
    private let maxSamples = 120

    // Clock sync (NTP-style): offset = macClock − phoneClock, taken from the
    // ping/pong sample with the lowest RTT (least asymmetric).
    private var offsetSamples: [(rtt: Double, offset: Double)] = []
    private var clockOffsetStorage: Double?
    private var clockOffsetMs: Double? {
        get { locked { clockOffsetStorage } }
        set { locked { clockOffsetStorage = newValue } }
    }
    private var lastRttMs = 0.0
    private var e2eWindow: [Double] = []        // capture→display, ms
    private var encodeWindow: [Double] = []     // capture→socket on the Mac, ms
    private var e2eRing: [Double] = []          // per-frame, for the overlay graph
    private var statsReportCounter = 0
    private var transport = "—"
    private var macDrops = 0
    private var macEncDrops = 0
    private var macNetDrops = 0
    private var macPending = 0
    private var macInputP50 = 0.0
    private var macInputP95 = 0.0
    private var macCapFps = 0

    private var nowMs: Double { Date().timeIntervalSince1970 * 1000 }

    // Local cursor echo (both called on the main thread): position is
    // normalized [0,1] in video space; the sprite arrives as a PNG with its
    // hotspot anchor and size normalized against the Mac display. The anchor
    // and normalized coordinates use a TOP-LEFT origin (video space).
    var onCursor: ((_ x: Double, _ y: Double, _ visible: Bool, _ localTrackpadMove: Bool) -> Void)?
    var onCursorImage: ((_ image: CGImage, _ anchor: CGPoint, _ normSize: CGSize) -> Void)?
    // The video view attaches only once frames are on screen — usually AFTER
    // the connect-time sprite already arrived (the sender re-sends it only
    // when the cursor changes shape, so a plain arrow would stay invisible
    // forever). Keep the latest of each so a late-attaching view replays
    // them. Main-thread, like the callbacks.
    private(set) var cursorState: (x: Double, y: Double, visible: Bool) = (0.5, 0.5, false)

    // Phone-rendered pointer (Shared/LocalPointer.swift). The Mac advertises
    // `pointerAck` in welcome; on an authenticated connection (paired TLS or
    // the OS-trusted USB link) the phone opens a session with a fresh nonce.
    // Ownership: `pointerNonce`/`pointerConnection` live on the receive queue
    // and gate every incoming geometry/state message; the model lives on the
    // main thread with the touch handlers and the cursor callbacks, so an
    // accepted move reaches the cursor layer in the same run-loop turn.
    // Legacy `cursor` positions (TCP or the unauthenticated UDP side channel)
    // never move or rebase the model; while a session exists they are ignored.
    @Published private(set) var macSupportsPointerAck = false
    private var pointerNonce: String?                 // receive queue
    private var pointerConnection: ObjectIdentifier?  // receive queue
    private(set) var pointerModel = LocalPointerModel()   // main
    /// Checked presses awaiting the Mac's answer (main). Press feedback (click
    /// tick, drag hold) fires only for presses the Mac confirms it posted.
    private var pointerPresses: [Int: TrackpadCommand] = [:]
    private var pointerPressID = 0
    private(set) var cursorSprite: (image: CGImage, anchor: CGPoint, normSize: CGSize)?

    // Metal renderer path (experimental, "metalRenderer" setting): we decode
    // explicitly and hand BGRA buffers out; called on the receiver queue.
    var onDecodedFrame: ((_ pixelBuffer: CVPixelBuffer, _ captureMs: Double?) -> Void)?
    private var decompressionSession: VTDecompressionSession?
    private var decodeWindow: [Double] = []
    private var photonWindow: [Double] = []
    private var loggedDisplayPath = false
    private var decodeErrorCount = 0
    // SideExtend: Metal is the DEFAULT display path (key absent = on); the
    // user can switch back to AVSampleBufferDisplayLayer in Settings. Upstream
    // measured the system video layer reaching glass faster on its devices
    // (dedicated compositor plane), so this must be A/B'd with the latency HUD.
    // Platforms with no onDecodedFrame sink (Mac receiver) always use AVSBDL.
    static let metalRendererDefault = true
    private var useMetalPath: Bool {
        (UserDefaults.standard.object(forKey: "metalRenderer") as? Bool) ?? Self.metalRendererDefault
    }

    /// Called by the renderer's presented handler: maps the CACurrentMediaTime-
    /// based glass timestamp into wall-clock ms and computes true photon e2e.
    func recordPresented(presentedTime: CFTimeInterval, captureMs: Double?) {
        guard presentedTime > 0 else { return }
        let presentedWallMs = nowMs - (CACurrentMediaTime() - presentedTime) * 1000
        queue.async {
            self.deliveredFPS.record(at: presentedTime)
            guard let captureMs, let offset = self.clockOffsetMs else { return }
            let photon = (presentedWallMs + offset) - captureMs
            if photon > -50, photon < 5000 {
                self.photonWindow.append(max(photon, 0))
                self.liveGlass = true
                self.liveSamples.append(max(photon, 0))
                self.reportSamples.append(max(photon, 0))
            }
        }
    }

    let displayLayer: AVSampleBufferDisplayLayer

    /// Panel size in pixels + scale, announced to the Mac in a "hello"
    /// message so it can size the virtual display. Follows the window: a
    /// rotation, a fold or a multitasking resize re-announces it and the Mac
    /// rebuilds the virtual display to match.
    /// Everything `hello` announces about this receiver, updated atomically.
    private struct HelloInputs {
        var pixelsWide = 0, pixelsHigh = 0
        var scale: Double = 2
        var panel: PanelAnnouncement?
        var displayMaxFrameRate = 60
        var hevc: VideoCapability?
        var maxEncodeWide: Int?, maxEncodeHigh: Int?
        var maxPixelsPerSecond: Int?
        var remoteMatchesDisplay = false
    }
    private var helloInputs = HelloInputs()
    private var inputsSnapshot: HelloInputs { locked { helloInputs } }
    var devicePixelsWide: Int { inputsSnapshot.pixelsWide }
    var devicePixelsHigh: Int { inputsSnapshot.pixelsHigh }
    var deviceScale: Double { inputsSnapshot.scale }
    /// `hello.panel` (PROTOCOL.md 6.7): physical pixels, real scale and, on a
    /// Mac, its own desktop size, in the current orientation. nil derives it
    /// from the legacy fields above, which are the panel's facts on iOS.
    // Name advertised over Bonjour for the Mac's WiFi picker. iOS 16+ returns
    // a generic "iPhone" from UIDevice.current.name (the user-assigned name
    // needs an entitlement Apple gates behind approval and personal teams
    // can't get), so this is user-editable in Settings. The USB picker gets
    // the real name host-side via lockdownd regardless.
    var serviceName = "SideExtend" {
        didSet {
            let fitted = DeviceNameText.truncated(serviceName, maxBytes: DeviceNameText.maxServiceNameBytes)
            if fitted != serviceName { serviceName = fitted }
        }
    }
    /// Where `serviceName` came from (`DeviceNameSource`), announced as
    /// `hello.nameSource` and TXT `ns` (PROTOCOL.md 6.9). nil announces no
    /// name at all, which is what an older receiver looks like.
    var nameSource: String?
    /// The full name before Bonjour's 63-byte cap.
    private var announcedName: String?

    // Platform identity, injected at init so this file stays UI-framework-free.
    /// "iPhone" / "iPad" / "Mac" — announced in the hello (the sender names
    /// the virtual display after it) and used in peer-update copy.
    private let deviceKind: String
    // Decode ceiling advertised in hello (PROTOCOL.md 6.5): the largest
    // stream this machine can actually sustain, which a big panel says
    // nothing about. nil = advertise nothing (sender streams full size).
    /// HEVC decode offer (PROTOCOL.md 6.6); nil advertises H.264 only. The
    /// platform app decides, from its hardware decoder and tested limits.
    /// In the current orientation (PROTOCOL.md 6.5): a rotating receiver
    /// swaps them through `setDecodeLimits`.
    private var hevcCapability: VideoCapability? { inputsSnapshot.hevc }
    /// Decoder throughput ceiling advertised in `hello.videoCaps`
    /// (PROTOCOL.md 6.5). The sender keeps the raster and lowers the frame
    /// rate to stay under it. nil = advertise none.
    /// What to advertise when the user-set service name is empty.
    private let fallbackServiceName: String

    // Stable per-install identity, advertised in the Bonjour TXT record and
    // sent in every hello. The Mac uses it to recognize "same device, other
    // transport" — the service name can't serve that role since it's
    // user-editable, and iOS offers no public API for the hardware UDID
    // that usbmuxd reports.
    static let installID: String = {
        if let existing = UserDefaults.standard.string(forKey: "installID") {
            return existing
        }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: "installID")
        return fresh
    }()

    private var advertisedService: NWListener.Service {
        var txt = NWTXTRecord()
        if deviceKind != "Mac" { txt["auth"] = "paired2" }
        txt["id"] = Self.installID
        txt["pv"] = String(WireProtocol.version)   // issue #132
        if let nameSource {
            txt["n"] = DeviceNameText.truncated(announcedName ?? serviceName,
                                                maxBytes: DeviceNameText.maxTXTBytes)
            txt["ns"] = nameSource
        }
        return NWListener.Service(name: serviceName, type: "_opensidecar._tcp",
                                  domain: nil, txtRecord: txt)
    }

    /// Update the advertised name and re-publish if already listening.
    /// Set the announced name before `start()`.
    func setInitialName(_ name: String, source: String?) {
        let resolved = DeviceNameText.clean(name) ?? fallbackServiceName
        announcedName = resolved
        nameSource = source
        serviceName = resolved
    }

    /// `source` (a `DeviceNameSource` raw value) is announced alongside it;
    /// nil keeps the current one. A name change rides the TXT record only: a
    /// re-sent hello would make the sender re-plan the display mid-stream.
    func setServiceName(_ name: String, source: String? = nil) {
        let resolved = DeviceNameText.clean(name) ?? fallbackServiceName
        queue.async {
            let newSource = source ?? self.nameSource
            guard resolved != (self.announcedName ?? self.serviceName)
                    || newSource != self.nameSource else { return }
            self.announcedName = resolved
            self.nameSource = newSource
            self.serviceName = resolved
            if self.listener != nil {
                self.listener?.service = self.advertisedService
                Log.info("re-advertising as \"\(resolved)\"")
            }
        }
    }

    /// Announce the panel this receiver renders onto. Called before start()
    /// and again whenever it changes (iOS window resizes, macOS
    /// display-mode changes) — a live connection re-sends hello so the sender
    /// rebuilds the virtual display for the new dimensions.
    /// `panel` is announced as `hello.panel` when the legacy fields are not
    /// the panel's facts (a Mac receiver); a change of any value re-sends.
    /// `limitsChanged` re-sends even when the panel did not change (see
    /// `setDecodeLimits`). `displayMaxFrameRate` rides in the same hello, so
    /// moving to a screen with another refresh rate (an iPhone Duo fold)
    /// does not make the sender rebuild twice.
    func setPanel(pixelsWide w: Int, pixelsHigh h: Int, scale: Double,
                  panel: PanelAnnouncement? = nil, displayMaxFrameRate rate: Int? = nil,
                  limitsChanged: Bool = false) {
        let changed: Int? = locked {
            let rate = rate.map { max(1, $0) } ?? helloInputs.displayMaxFrameRate
            let i = helloInputs
            guard w > 0, h > 0,
                  w != i.pixelsWide || h != i.pixelsHigh || scale != i.scale
                    || panel != i.panel || rate != i.displayMaxFrameRate || limitsChanged
            else { return nil }
            helloInputs.pixelsWide = w; helloInputs.pixelsHigh = h; helloInputs.scale = scale
            helloInputs.panel = panel; helloInputs.displayMaxFrameRate = rate
            return rate
        }
        guard let rate = changed else { return }
        Log.info("panel changed -> \(w)x\(h) @\(scale)x \(rate) fps"
            + (panel.map { " (panel \($0))" } ?? ""))
        resendHello()
    }

    /// hello also touches queue-confined session state (cursor port, addrs).
    private func resendHello() {
        queue.async { if let connection = self.connection { self.sendHello(on: connection) } }
    }

    func setRemoteDisplayMatching(_ enabled: Bool) {
        let changed = locked {
            guard helloInputs.remoteMatchesDisplay != enabled else { return false }
            helloInputs.remoteMatchesDisplay = enabled
            return true
        }
        if changed {
            queue.async {
                guard self.pairedRemote, let connection = self.connection,
                      connection === self.pairedConnection else { return }
                self.sendHello(on: connection)
            }
        }
    }

    /// Decode limits in the current orientation (PROTOCOL.md 6.5). Does not
    /// send: a rotation changes the limits and the panel together, so the
    /// caller passes the result to `setPanel`, which sends one consistent
    /// hello. Returns whether anything changed.
    @discardableResult
    func setDecodeLimits(maxEncodeWide wide: Int?, maxEncodeHigh high: Int?,
                         hevc: VideoCapability?) -> Bool {
        locked {
            guard wide != helloInputs.maxEncodeWide || high != helloInputs.maxEncodeHigh || hevc != helloInputs.hevc
            else { return false }
            helloInputs.maxEncodeWide = wide; helloInputs.maxEncodeHigh = high; helloInputs.hevc = hevc
            return true
        }
    }

    /// Hardware decode budget in encoded pixels per second, for silicon that
    /// cannot sustain its own panel at 60 fps. Re-sends hello if connected.
    func setDecodeBudget(maxPixelsPerSecond pixelsPerSecond: Int?) {
        let value = pixelsPerSecond.map { max(4, $0) }
        let changed: Bool = locked {
            guard value != helloInputs.maxPixelsPerSecond else { return false }
            helloInputs.maxPixelsPerSecond = value; return true
        }
        if changed { resendHello() }
    }

    /// Physical presentation ceiling, separate from decoder capability.
    func setDisplayMaxFrameRate(_ framesPerSecond: Int) {
        let value = max(1, framesPerSecond)
        let changed: Bool = locked {
            guard value != helloInputs.displayMaxFrameRate else { return false }
            helloInputs.displayMaxFrameRate = value; return true
        }
        if changed { resendHello() }
    }

    init(displayLayer: AVSampleBufferDisplayLayer, deviceKind: String,
         fallbackServiceName: String,
         maxEncodeWide: Int? = nil, maxEncodeHigh: Int? = nil,
         hevcCapability: VideoCapability? = nil) {
        self.displayLayer = displayLayer
        queue.setSpecific(key: queueKey, value: true)
        self.deviceKind = deviceKind
        // Phone/tablet LAN sessions ALWAYS require a verified paired TLS peer,
        // including before any pairing exists. OS-forwarded USB remains valid.
        // The legacy Mac receiver has a separate deployment/compatibility path.
        self.pairedLANRequired = deviceKind != "Mac"
        self.fallbackServiceName = fallbackServiceName
        helloInputs.hevc = hevcCapability
        helloInputs.maxEncodeWide = maxEncodeWide
        helloInputs.maxEncodeHigh = maxEncodeHigh
        displayLayer.videoGravity = .resizeAspect
    }

    #if DEBUG
    /// Deterministic integration fixture for a decoder/format-setup stall.
    /// Executes on the actual video/state queue; never ships in Release.
    func debugEnqueueVideoWork(_ work: @escaping () -> Void) { queue.async(execute: work) }

    /// Set by the simulator UI harness: no listener, no Bonjour, so a real
    /// Mac can never connect to a harness run.
    private(set) var debugOffline = false
    @MainActor func debugConfigureUIControls() {
        debugOffline = true
        connected = true;videoSize = CGSize(width:1440,height:900)
        macProtocolVersion = WireProtocol.version;macSupportsTrackpad = true;macSupportsKeyboard = true;macSupportsKeyboardKeys = true;macSupportsArrangement = true;macSupportsShortcutGestures = true
        macSupportsSystemKeys = true; macSupportsHardwareInput = true
        // `-DuoUIPreviewControlDesktop YES`: a Control Desktop session, so the
        // portrait Control Deck shows.
        if UserDefaults.standard.bool(forKey:"DuoUIPreviewControlDesktop") {
            remoteSession = true; macSupportsPrivacyScreen = true
        }
        gestureProfileID = "fixture-mac:fixture-phone";pairedSession = true
        let now = Date();indicator.linkAdopted(nil,now:now);indicator.linkReady(.wifi,now:now);indicator.firstFrame(now:now);publishSwitch(now:now)
        keyboardPresentation.receive(.init(token:"preview-field",kind:.editable,interaction:1,phoneIntent:false,
            region:UserDefaults.standard.bool(forKey:"DuoUIPreviewKeyboardZoom") ? CGRect(x:0.2,y:0.75,width:0.65,height:0.06) : nil))
        if UserDefaults.standard.bool(forKey:"DuoUIPreviewKeyboardZoom") { videoSize = CGSize(width:900,height:1440) }
        // Display-viewing fixture: own + built-in + two external monitors.
        macSupportsDisplayViews = true; displayViewRestored = true
        macActions = Set(MacAction.allCases); sessionAudio = true
        let viewing = UserDefaults.standard.string(forKey:"DuoUIPreviewDisplayViewing") ?? DisplayViewWire.ownToken
        displayViewState = DisplayViewState(displays:[
            .init(id:"fixture-left",name:"LG UltraFine",kind:.external,frame:CGRect(x:-4160,y:-111,width:1600,height:1440),main:false),
            .init(id:"fixture-dell",name:"DELL U2723QE",kind:.external,frame:CGRect(x:-2560,y:-111,width:2560,height:1440),main:false),
            .init(id:"fixture-builtin",name:"Built-in Retina Display",kind:.builtIn,frame:CGRect(x:0,y:0,width:2056,height:1329),main:true),
            .init(id:DisplayViewWire.ownToken,name:"This iPhone",kind:.own,frame:CGRect(x:2056,y:400,width:852,height:393),main:false),
        ],viewing:viewing,follow:UserDefaults.standard.bool(forKey:"DuoUIPreviewDisplayFollow"),switching:false,notice:nil,seq:1)
        if remoteSession {
            macSupportsWindowViews = true
            macWindows = WindowViewList(windows: [
                .init(id: "window-1", title: "Project notes", app: "Notes", frame: CGRect(x: 0, y: 0, width: 960, height: 640)),
                .init(id: "window-2", title: "Downloads", app: "Finder", frame: CGRect(x: 80, y: 80, width: 680, height: 480)),
                .init(id: "window-3", title: "Preview", app: "Preview", frame: CGRect(x: 120, y: 120, width: 520, height: 720))
            ], seq: 1)
        }
    }
    /// Offline fixture only: Dock app shortcuts with locally drawn icons.
    @MainActor func debugSetMacApps(_ apps: [MacAppShortcut]) { macApps = apps }
    /// Offline fixture only: reflect a display-view request locally.
    private func debugApplyDisplayView(_ request:DisplayViewRequest) {
        guard debugOffline,let state = displayViewState else { return }
        let target = request.target ?? state.viewing
        displayViewState = DisplayViewState(displays:state.displays,viewing:target,
                                            follow:request.target != nil ? false : (request.follow ?? state.follow),
                                            switching:false,notice:nil,seq:state.seq+1,
                                            window:macWindows?.windows.first(where: { $0.id == target }))
    }
    func debugGoOffline() { debugOffline = true }
    #endif

    func start(port: UInt16 = 9000) {
        #if DEBUG
        if debugOffline { return }
        #endif
        self.port = port
        queue.async {
            self.discoveryActive = true
            self.watchDiscoveryPath()
            self.startListener()
            if let mac = UserDefaults.standard.string(forKey: "duo.selectedPairedMac"),
               let own = UserDefaults.standard.string(forKey: "duo.securePairing.localID.v1") {
                try? self.startPairedStream(peerID: mac, identity: PairedTransport.identity(mac, own))
            }
            self.armLivenessTimers()
        }
    }

    /// Leave receiver duty for good: announce "closing" to a live sender (so
    /// it ends the session instead of waiting for a wake), drop the
    /// connection and the listener, and silence the liveness timers. The Mac
    /// app calls this when the user leaves receiver mode or quits; the
    /// instance is discarded afterwards (start() re-arms if it isn't).
    func stop(completion: (() -> Void)? = nil) {
        queue.async {
            self.discoveryActive = false
            self.discoveryRetry?.cancel(); self.discoveryRetry = nil
            self.discoveryPath?.cancel(); self.discoveryPath = nil
            self.pingTimer?.cancel(); self.pingTimer = nil
            self.watchdogTimer?.cancel(); self.watchdogTimer = nil
            self.addrWatchTimer?.cancel(); self.addrWatchTimer = nil
            self.pairedListener?.cancel()
            self.pairedListener = nil
            self.pendingPairedConnections.forEach { $0.cancel() }
            self.pendingPairedConnections.removeAll()
            self.pendingConnections.forEach { $0.cancel() }
            self.pendingConnections.removeAll()
        }
        closeSession(announcing: WireMessage.closing, status: "Stopped",
                     completion: completion)
    }

    /// Recreate the listener if it isn't healthy — called when the app
    /// returns to the foreground (iOS may have torn it down while suspended,
    /// or enterSleep deliberately took it down on lock).
    func ensureListening() {
        #if DEBUG
        if debugOffline { return }
        #endif
        queue.async {
            self.pairedAdmissionSuspended = false
            if self.closingSession { self.resumeDiscoveryAfterClose = true; return }
            self.discoveryActive = true
            self.watchDiscoveryPath()
            guard !self.listenerHealthy || !self.advertisementRegistered else { return }
            Log.info("listener not healthy — restarting")
            self.restartListener()
        }
    }

    /// Re-register Bonjour without closing the live stream, virtual display or input.
    func retryDiscovery() {
        queue.async {
            if self.closingSession { self.resumeDiscoveryAfterClose = true; return }
            self.discoveryActive = true
            self.watchDiscoveryPath()
            self.restartListener()
        }
    }

    private func watchDiscoveryPath() {
        guard discoveryPath == nil else { return }
        let monitor = NWPathMonitor(); discoveryPath = monitor
        let filter = PathChangeFilter()
        monitor.pathUpdateHandler = { [weak self] update in
            guard filter.changed(update) else { return }
            guard let self, self.discoveryActive else { return }
            self.discoveryPolicyDenied = false
            self.scheduleDiscoveryRetry(delay: 0.5)
        }
        monitor.start(queue: queue)
    }

    private func scheduleDiscoveryRetry(delay: TimeInterval? = nil) {
        guard discoveryActive, !discoveryPolicyDenied, discoveryRetry == nil else { return }
        discoveryRetryCount = min(discoveryRetryCount + 1, 5)
        let wait = delay ?? min(32, pow(2, Double(discoveryRetryCount)))
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.discoveryActive else { return }
            self.discoveryRetry = nil; self.restartListener()
        }
        discoveryRetry = work
        queue.asyncAfter(deadline: .now() + wait, execute: work)
    }

    // Set while the app lingers in the background with the session alive
    // (brief app switch): decoding is pointless and hardware decode sessions
    // fail off-screen, so frames are dropped before the sample stage.
    private var renderingPaused = false

    /// Pause/resume the video sink around a background linger. Resuming
    /// flushes the layer and asks the Mac for a keyframe so the picture
    /// re-syncs immediately (the Mac replays a static screen as IDR too).
    func setRenderingPaused(_ paused: Bool) {
        queue.async {
            guard paused != self.renderingPaused else { return }
            self.renderingPaused = paused
            #if os(iOS)
            if paused { self.phoneAudio.reset() }
            #endif
            Log.info(paused ? "rendering paused (backgrounded)" : "rendering resumed")
            if !paused {
                self.displayLayer.flush()
                if self.connection?.state == .ready {
                    self.sendControl(["type": "kf"])
                }
            }
        }
    }

    /// The device locked — nobody can see the stream, so tell the Mac and go
    /// silent. Sends "sleeping" (the Mac drops its virtual display so the
    /// cursor isn't stranded on an invisible screen and arms a reconnect),
    /// then closes the connection AND the listener: while asleep we must not
    /// accept connections, or the Mac's wake retries would rebuild the
    /// display before anyone can see it. ensureListening() re-arms
    /// everything when the scene becomes active again.
    func enterSleep(completion: (() -> Void)? = nil) {
        queue.async {
            self.pairedAdmissionSuspended = true
            self.pendingPairedConnections.forEach { $0.cancel() }; self.pendingPairedConnections.removeAll()
        }
        closeSession(announcing: WireMessage.sleeping,
                     status: "Asleep — resumes on wake", completion: completion)
    }

    /// The app is being terminated (user swiped it away). Same close, but
    /// announced as "closing": quitting the app is deliberate, so the Mac
    /// ends the session without waiting around for a wake.
    func shutDown(completion: (() -> Void)? = nil) {
        closeSession(announcing: WireMessage.closing,
                     status: "Closed", completion: completion)
    }

    /// A Mac-dialed USB connection while the cable is held (queue). Moving a
    /// live session onto the cable is refused silently, so the Mac keeps that
    /// session on its current link. A fresh dial is told why: `closing` with
    /// `cableHold` ends it on the Mac and stops the Mac redialing the cable.
    private func declineHeldCable(_ conn: NWConnection) {
        if let live = connection, live.state != .cancelled, !Self.isFailed(live.state) {
            Log.info("declined moving the session onto USB — cable held after Disconnect")
            conn.cancel()
            return
        }
        Log.info("declined a USB connection from the Mac — cable held after Disconnect")
        let retire: () -> Void = { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.controlOutboxLock.lock()
            self.controlOutboxes.removeValue(forKey: ObjectIdentifier(conn))?.writer.invalidate()
            self.controlOutboxLock.unlock()
            conn.cancel()
        }
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendControl(["type": WireMessage.closing, "cableHold": true], on: conn) {
                    self.queue.async(execute: retire)
                }
                self.queue.asyncAfter(deadline: .now() + 1, execute: retire)
            case .failed, .waiting: conn.cancel()
            default: break
            }
        }
        conn.start(queue: queue)
    }

    private func closeSession(announcing type: String, status: String,
                              completion: (() -> Void)?) {
        queue.async {
            self.closingSession = true
            var finished = false
            let finish = { [weak self] in
                guard let self, !finished else { return }
                finished = true
                self.connection?.cancel()
                self.connection = nil
                self.discoveryActive = false
                self.discoveryRetry?.cancel(); self.discoveryRetry = nil
                self.stopCursorListener()
                self.setConnected(false, deliberate: true)
                self.setStatus(status)
                self.retireListener {
                    self.closingSession = false
                    if self.resumeDiscoveryAfterClose {
                        self.resumeDiscoveryAfterClose = false
                        self.discoveryActive = true
                        self.startListener()
                    }
                    completion?()
                }
            }
            guard let conn = self.connection, conn.state == .ready else {
                Log.info("closing session (\(type)) — no live connection")
                finish()
                return
            }
            Log.info("closing session — announcing \(type) to the Mac")
            var message: [String: Any] = ["type": type]
            if type == WireMessage.closing && self.cableHeld { message["cableHold"] = true }
            self.sendControl(message, on: conn) {
                self.queue.async { finish() }
            }
            // The send completion may never fire on a dying link — don't
            // let that keep us accepting connections after going dark.
            self.queue.asyncAfter(deadline: .now() + 1) { finish() }
        }
    }

    private func restartListener() {
        guard discoveryActive else { return }
        discoveryRetry?.cancel(); discoveryRetry = nil
        discoveryPolicyDenied = false
        retireListener { [weak self] in self?.startListener() }
    }

    private func retireListener(then completion: @escaping () -> Void) {
        if retiringListener != nil {
            listenerClosed.append(completion)
            return
        }
        listenerHealthy = false
        advertisementRegistered = false
        guard let retired = listener else { completion(); return }
        listener = nil
        switch retired.state {
        case .cancelled:
            completion()
        default:
            retiringListener = retired
            listenerClosed.append(completion)
            retired.cancel()
        }
    }

    /// The UDP cursor listener follows the TCP listener's lifecycle: created
    /// right after it, torn down with it. Losing it is never fatal; the
    /// sender falls back to TCP when hello carries no cursorPort.
    private func startCursorListener() {
        stopCursorListener()
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true
        params.serviceClass = .responsiveData
        let udp: NWListener
        do {
            udp = try NWListener(using: params, on: NWEndpoint.Port(rawValue: cursorPort)!)
        } catch {
            Log.info("cursor listener failed on udp :\(cursorPort): \(error) (cursor stays on TCP)")
            return
        }
        cursorListener = udp
        udp.newConnectionHandler = { [weak self] conn in
            guard let self, self.cursorListener === udp,
                  Self.allowsPlainChannel(endpoint: conn.endpoint, requiresPairing: self.pairedLANRequired),
                  self.pairedConnection == nil else { conn.cancel(); return }
            // A UDP "connection" is one remote host:port flow. The newest
            // one is the live sender (a rebuilt sender socket gets a fresh
            // ephemeral port) and starts its sequence over.
            self.cursorConnection?.cancel()
            self.cursorConnection = conn
            self.lastCursorSeq = 0
            conn.stateUpdateHandler = { [weak self] state in
                guard let self, self.cursorConnection === conn else { return }
                if case .failed(let error) = state {
                    Log.info("cursor channel failed: \(error)")
                    self.cursorConnection = nil
                }
            }
            conn.start(queue: self.queue)
            self.receiveCursorDatagrams(on: conn)
        }
        udp.stateUpdateHandler = { [weak self] state in
            guard let self, self.cursorListener === udp else { return }
            switch state {
            case .ready:
                self.cursorListenerReady = true
                Log.info("cursor listener ready on udp :\(self.cursorPort)")
                // hello may already be out without the port (the sender
                // connected before UDP bound); re-send so it can switch.
                if let connection, connection.state == .ready, !self.cursorPortAnnounced {
                    self.sendHello(on: connection)
                }
            case .failed(let error):
                Log.info("cursor listener failed: \(error) (cursor stays on TCP)")
                let wasAnnounced = self.cursorPortAnnounced
                self.stopCursorListener()
                // Withdraw the offer: a hello without cursorPort makes the
                // sender close its channel and return to TCP.
                if wasAnnounced, let connection = self.connection, connection.state == .ready {
                    self.sendHello(on: connection)
                }
            case .cancelled:
                self.cursorListenerReady = false
            default: break
            }
        }
        udp.start(queue: queue)
    }

    private func stopCursorListener() {
        cursorConnection?.cancel()
        cursorConnection = nil
        cursorListener?.cancel()
        cursorListener = nil
        cursorListenerReady = false
        cursorPortAnnounced = false
    }

    private func receiveCursorDatagrams(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.cursorConnection === conn else { return }
            if let error {
                Log.info("cursor channel receive error: \(error)")
                return
            }
            if let data, !data.isEmpty { self.handleCursorDatagram(data) }
            self.receiveCursorDatagrams(on: conn)
        }
    }

    /// One datagram = one cursor JSON plus `s`, a per-flow sequence. UDP can
    /// reorder, and a stale position after a fresh one reads as jitter, so
    /// anything at or below the last seen sequence is dropped.
    private func handleCursorDatagram(_ data: Data) {
        guard pointerNonce == nil else { return }   // never authoritative for the local pointer
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["type"] as? String == "cursor",
              let seq = (obj["s"] as? NSNumber)?.uint64Value else { return }
        // Loss accounting only; the floor itself is enforced in applyCursor,
        // shared with TCP. Counts run slightly hot during the brief window
        // where the sender still mirrors to TCP (duplicates read as drops).
        guard seq > lastCursorSeq else { cursorLostThisWindow += 1; return }
        if lastCursorSeq == 0 {
            // First datagram of this flow: tell the sender the channel truly
            // delivers (UDP .ready proves only a local route — a firewalled
            // port would otherwise eat the cursor forever, PROTOCOL.md 6.3).
            Log.info("cursor channel: receiving datagrams")
            sendControl(["type": "cursorAck"])
        } else {
            cursorLostThisWindow += Int(seq - lastCursorSeq - 1)
        }
        applyCursor(obj)
    }

    private func startListener() {
        #if DEBUG
        if debugOffline { return }   // harness: never reachable by a real Mac
        #endif
        guard discoveryActive, listener == nil, retiringListener == nil else { return }
        do {
            // noDelay matters most in THIS direction: touch events are tiny
            // packets, and Nagle would hold each one until the previous is
            // ACKed — batched, late drags read as input lag.
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            params.allowLocalEndpointReuse = true
            params.serviceClass = .interactiveVideo
            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        } catch {
            setStatus("Listener failed: \(error.localizedDescription)")
            scheduleDiscoveryRetry()
            return
        }
        // Advertise on the local network so the Mac can discover us for WiFi
        // mode (USB/usbmux connects straight to the port and ignores this).
        guard let current = listener else { return }
        current.service = advertisedService
        current.serviceRegistrationUpdateHandler = { [weak self, weak current] change in
            guard let self, let current, self.listener === current, self.discoveryActive else { return }
            switch change {
            case .add:
                self.advertisementRegistered = true
                self.discoveryRetryCount = 0
                self.discoveryRetry?.cancel(); self.discoveryRetry = nil
                Log.info("discovery: receiver Bonjour registered (_opensidecar._tcp / local.)")
                DispatchQueue.main.async { self.discoveryDiagnostic = "Receiver Bonjour registered (_opensidecar._tcp / local.)"; self.networkGuidance = nil }
            case .remove:
                self.advertisementRegistered = false
                Log.info("discovery: receiver Bonjour removed; recovering")
                DispatchQueue.main.async { self.discoveryDiagnostic = "Receiver advertisement lost; recovering" }
                self.scheduleDiscoveryRetry()
            @unknown default: break
            }
        }
        current.newConnectionHandler = { [weak self, weak current] conn in
            guard let self, let current, self.listener === current, self.discoveryActive else { conn.cancel(); return }
            guard !(self.pairedRemote && self.exclusiveRemote && self.pairedListener != nil) else { conn.cancel(); return }
            guard Self.allowsPlainChannel(endpoint: conn.endpoint, requiresPairing: self.pairedLANRequired) else {
                conn.cancel()
                Log.info("Rejected unpaired LAN stream; matching-code pairing is required")
                return
            }
            if (self.cableHeld || !self.sessionsAllowed), DirectCable.isLoopback(conn.endpoint) {
                self.declineHeldCable(conn)
                return
            }
            guard self.sessionsAllowed else { conn.cancel(); return }
            Log.info("new connection from \(String(describing: conn.endpoint))")
            // usbmux-forwarded (cable) connections arrive from loopback;
            // anything else came over the network.
            // A Bonjour dial races IPv6 and IPv4 and both handshakes can
            // complete; the sender cancels its loser within milliseconds.
            // Adopting every newcomer at once evicted the winner for a
            // connection that was already dying (seen in the field as a
            // reset-by-peer storm). With a connection in hand, a newcomer
            // has to stay alive for a moment before it replaces it.
            // A closed socket still reads as .ready until a receive hits
            // EOF, so the proof is bytes: greet the newcomer and adopt it
            // the moment it streams something back; a socket that closes
            // or errors first is discarded and the session stays put.
            if let current = self.connection, current.state != .cancelled,
               !Self.isFailed(current.state) {
                self.pendingConnections.append(conn)
                conn.stateUpdateHandler = { [weak self] state in
                    guard let self, case .ready = state else { return }
                    self.onVideoQueue {
                    guard self.pendingConnections.contains(where: { $0 === conn }) else { conn.cancel(); return }
                    // This socket has not won the session yet. Keep cursor UDP
                    // out of its provisional hello: otherwise its flow could
                    // arrive before adopt(), then be indistinguishable from
                    // the old session's flow that adopt must retire.
                    self.sendHello(on: conn, includeCursorPort: false)
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) {
                        [weak self] data, _, isComplete, error in
                        guard let self else { return }
                        self.onVideoQueue {
                        // Only a still-tracked candidate may adopt: adoption
                        // of a rival and stop() both clear the list, so a
                        // late callback can't evict a session or resurrect a
                        // stopped receiver.
                        guard self.pendingConnections.contains(where: { $0 === conn }) else {
                            conn.cancel()
                            return
                        }
                        self.pendingConnections.removeAll { $0 === conn }
                        if let data, !data.isEmpty {
                            self.adopt(conn, greeted: true, initialData: data)
                        } else {
                            Log.info("ignored a twin connection that closed at once"
                                     + (error.map { " (\($0))" } ?? ""))
                            conn.cancel()
                        }
                        _ = isComplete
                        }
                    }
                    }
                }
                conn.start(queue: self.inputIOQueue)
            } else {
                self.adopt(conn)
            }
        }
        current.stateUpdateHandler = { [weak self, weak current] state in
            guard let self, let current else { return }
            if self.retiringListener === current {
                guard case .cancelled = state else { return }
                self.retiringListener = nil
                let completions = self.listenerClosed
                self.listenerClosed.removeAll()
                completions.forEach { $0() }
                return
            }
            guard self.listener === current, self.discoveryActive else { return }
            Log.info("discovery: receiver listener \(state)")
            let registered = self.advertisementRegistered
            DispatchQueue.main.async { self.discoveryDiagnostic = "Receiver listener: \(state); Bonjour registered: \(registered)" }
            switch state {
            case .ready:
                self.listenerHealthy = true
                DispatchQueue.main.async { self.networkGuidance = nil }
                self.setStatus("Ready to connect")
            case .waiting(let error):
                self.listenerHealthy = false
                DispatchQueue.main.async { self.networkGuidance = .discoveryError(error, on: .phone) }
                self.discoveryPolicyDenied = DiscoveryGuidance.isPolicyDenied(error)
                if !self.discoveryPolicyDenied { self.scheduleDiscoveryRetry() }
            case .failed(let error):
                DispatchQueue.main.async { self.networkGuidance = .discoveryError(error, on: .phone) }
                if case .dns(let code) = error, code == kDNSServiceErr_PolicyDenied {
                    self.listenerHealthy = false
                    self.discoveryPolicyDenied = true
                    self.setStatus("Local Network access is needed for Wi-Fi discovery")
                    // Permission changes are retried on foreground or the
                    // explicit retry action, not in a one-second failure loop.
                    return
                }
                Log.info("listener failed: \(error) — retrying with bounded backoff")
                self.listenerHealthy = false
                self.setStatus("Listener failed — restarting…")
                self.scheduleDiscoveryRetry()
            case .cancelled:
                self.listenerHealthy = false
            default: break
            }
        }
        current.start(queue: queue)
        // A ready TCP socket does not prove multicast registration succeeded.
        let registrationCheck = DispatchWorkItem { [weak self, weak current] in
            guard let self, let current, self.listener === current, self.discoveryActive, !self.advertisementRegistered, !self.discoveryPolicyDenied else { return }
            DispatchQueue.main.async { self.discoveryDiagnostic = "Listener available, Bonjour registration pending; recovering. Check Local Network access if this persists." }
            self.scheduleDiscoveryRetry()
        }
        queue.asyncAfter(deadline: .now() + 10, execute: registrationCheck)
        if cursorListener == nil { startCursorListener() }
    }

    /// Make `conn` the session: replace any existing connection and reset
    /// decoder state. `greeted` marks a newcomer that got a provisional hello
    /// without the cursor port while it proved itself (see the listener), with
    /// the bytes it sent back in `initialData`. Once adopted, the full hello
    /// opens a cursor flow that unambiguously belongs to this session.
    static func allowsPlainChannel(endpoint: NWEndpoint, requiresPairing: Bool) -> Bool {
        !requiresPairing || DirectCable.isLoopback(endpoint)
    }

    private func adopt(_ conn: NWConnection, greeted: Bool = false, initialData: Data? = nil,
                       authenticated: Bool = false) {
        guard sessionsAllowed else { conn.cancel(); return }
        guard authenticated || (!(pairedRemote && exclusiveRemote && pairedListener != nil) &&
                Self.allowsPlainChannel(endpoint: conn.endpoint, requiresPairing: pairedLANRequired)) else {
            conn.cancel()
            return
        }
        pairedConnection = authenticated ? conn : nil
        let isRemote = authenticated && pairedRemote
        let sessionID = isRemote ? pairedRemoteSessionID : nil
        let secondDisplay = isRemote && pairedRemoteMode == .secondDisplay
        let trackpadOnly = isRemote && pairedRemoteMode == .trackpad
        DispatchQueue.main.async {
            self.remoteSession = isRemote
            self.remoteSessionID = sessionID
            self.remoteSecondDisplay = secondDisplay
            self.trackpadOnlySessionID = nil
        }
        DispatchQueue.main.async { self.pairedSession = authenticated }
        if greeted { Log.info("newcomer proved itself — adopting it as the session") }
        // A Remote Control session reaches the remote TLS listener through the
        // local relay splice, i.e. FROM LOOPBACK. Address shape must never turn
        // it into the OS-trusted USB cable: it is labelled and handled as remote.
        transport = isRemote ? "Remote" : DirectCable.isLoopback(conn.endpoint) ? "USB" : "WiFi"
        advancedOptions = PhoneStreamingOptions.load()
        #if os(iOS)
        phoneAudio.reset()
        phoneAudio.setMuted(!advancedOptions.playAudio)
        phoneAudio.setVolume(PhoneStreamingOptions.volume())
        phoneClipboardConsent = nil
        #endif
        // A transfer belongs to the socket it started on; the Mac drops its
        // partial file when that socket goes, so this side stops too.
        fileTransferOffered = false
        fileQueue.async { self.endFileTransfer("The connection to the Mac changed. Try again.") }
        // Loopback is certain (usbmuxd). A network socket's interface is only
        // known once it is ready (onReady), so it is not labelled before.
        let adoptedTransport: StreamTransport? = transport == "USB" ? .usb : nil
        connection?.cancel()
        connection = conn
        controlOutboxLock.lock()
        for (id, entry) in controlOutboxes where id != ObjectIdentifier(conn) { entry.writer.invalidate() }
        controlOutboxes = controlOutboxes.filter { $0.key == ObjectIdentifier(conn) }
        controlOutboxLock.unlock()
        let audio = !trackpadOnly && advancedOptions.captureAudio && (authenticated || transport == "USB")
        DispatchQueue.main.async {
            self.resetPhoneKeyboardSession(); self.resetPhoneArrangementSession(); self.resetDisplayViewSession()
            self.sessionAudio = audio
        }
        // The race is decided: rival candidates die here.
        for pending in pendingConnections where pending !== conn { pending.cancel() }
        pendingConnections.removeAll()
        // UDP cursor flows are scoped to the TCP session that negotiated
        // them. Retire the old flow before rewinding the sequence floor so an
        // in-flight datagram from the previous sender cannot establish a high
        // floor on this fresh session. The listener remains up for the new
        // sender to open its own flow after hello.
        cursorConnection?.cancel()
        cursorConnection = nil
        endPointerSession()
        // While a USB/Wi-Fi switch is on screen the previous picture stays
        // under the dim until the new link's first frame replaces it.
        resetStreamState(keepLastImage: switchHolding)
        framesOnConnection = 0
        updateSwitch { indicator, now in indicator.linkAdopted(adoptedTransport, now: now) }
        lastCursorSeq = 0   // the sender restarts its cursor sequence per session
        cursorPortAnnounced = false
        // Hide the previous sender's cursor: replayed into a fresh video view
        // it would ghost over a new sender that never sends one (mirror mode
        // hides no local cursor and streams no sprite).
        DispatchQueue.main.async {
            self.cursorState = (0.5, 0.5, false)
            self.cursorSprite = nil
            self.onCursor?(0.5, 0.5, false, false)
        }
        var readied = false   // video-queue only, including delayed .ready callbacks
        let onReady: () -> Void = { [weak self] in
            guard let self, !readied, self.connection === conn else { return }
            readied = true
            self.lastDataReceived = Date()
            // Non-loopback is WiFi only if the path says so: a Mac receiver on
            // a Thunderbolt Bridge or USB-C peer link is a cable too.
            if self.transport != "USB", self.transport != "Remote", let path = conn.currentPath {
                self.transport = path.usesInterfaceType(.wifi) ? "WiFi" : "Cable"
            }
            let ready = StreamTransport(receiverLabel: self.transport)
            self.updateSwitch { indicator, now in indicator.linkReady(ready, now: now) }
            self.setConnected(true)
            self.sendHello(on: conn)
        }
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.onVideoQueue {
                guard conn === self.connection else { return }   // replaced: stay quiet
                switch state {
                case .ready: onReady()
                case .failed, .cancelled: self.setConnected(false)
                default: break
                }
            }
        }
        if conn.state == .ready {
            onReady()   // already up: the handler will not fire again
        } else {
            conn.start(queue: inputIOQueue)
        }
        if let initialData, !initialData.isEmpty {
            bytesThisWindow += initialData.count
            buffer.append(initialData)
            drainFrames()
        }
        receive(on: conn)
    }

    private static func isFailed(_ state: NWConnection.State) -> Bool {
        if case .failed = state { return true }
        return false
    }

    // MARK: - Liveness (ping + watchdog)

    /// Arm (or re-arm) the ping and watchdog timers on the receiver queue.
    private func armLivenessTimers() {
        pingTimer?.cancel()
        let ping = DispatchSource.makeTimerSource(queue: queue)
        ping.schedule(deadline: .now() + 2.0, repeating: 2.0)
        ping.setEventHandler { [weak self] in
            guard let self, self.connection?.state == .ready else { return }
            self.sendControl(["type": "ping", "t": self.nowMs])
        }
        ping.resume()
        pingTimer = ping

        addrWatchTimer?.cancel()
        if advertisesAddresses {
            let addrWatch = DispatchSource.makeTimerSource(queue: queue)
            addrWatch.schedule(deadline: .now() + 5.0, repeating: 5.0)
            addrWatch.setEventHandler { [weak self] in
                guard let self, let conn = self.connection, conn.state == .ready else { return }
                let now = Self.reachableAddresses()
                guard now != self.lastAdvertisedAddrs else { return }
                // A cable was plugged (or pulled) mid-session: tell the sender,
                // it re-probes on the fresh list (PROTOCOL.md 6.4).
                Log.info("reachable addresses changed — re-sending hello")
                self.sendHello(on: conn)
            }
            addrWatch.resume()
            addrWatchTimer = addrWatch
        }

        watchdogTimer?.cancel()
        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        watchdog.schedule(deadline: .now() + 2.0, repeating: 2.0)
        watchdog.setEventHandler { [weak self] in
            guard let self, let conn = self.connection, conn.state == .ready,
                  Date().timeIntervalSince(self.lastDataReceived) > 5 else { return }
            Log.info("watchdog: nothing from the Mac for >5s — dropping connection")
            conn.cancel()
            self.connection = nil
            self.setConnected(false)
        }
        watchdog.resume()
        watchdogTimer = watchdog
    }

    /// JSON on the video channel (pong, ping liveness) — payloads starting '{'.
    private func handleVideoChannelJSON(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }
        if pairedRemoteMode == .trackpad, connection === pairedConnection {
            switch type {
            case WireMessage.welcome, WireMessage.sessionEnd, WireMessage.updateRequired,
                 WireMessage.hostWillSleep, WireMessage.hostLocked,
                 "ping", "pong", "remotePath", "trackpadTiming", "trackpadGestureResult", "trackpadFeedback": break
            default: return
            }
        }
        switch type {
        case WireMessage.hostWillSleep:
            guard pairedRemote, let conn = connection, conn === pairedConnection,
                  let session = pairedRemoteSessionID else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.remoteSessionID == session else { return }
                self.remoteHostSleepingFor = session
            }
        case WireMessage.hostLocked:
            guard pairedRemote, let conn = connection, conn === pairedConnection,
                  let session = pairedRemoteSessionID else { return }
            displayLayer.flushAndRemoveImage()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.remoteSessionID == session else { return }
                self.remoteHostLockedFor = session
                self.videoSize = .zero
                self.resetInputs()
                self.onRemoteHostLocked?(session)
            }
        case FileTransferWire.accept, FileTransferWire.ack, FileTransferWire.done, FileTransferWire.reject:
            guard let conn = connection, conn === pairedConnection || transport == "USB" else { return }
            fileQueue.async { self.fileReply(obj, on: conn) }
        case "remotePath":
            guard pairedRemote, connection != nil, connection === pairedConnection,
                  let raw = obj["path"] as? String,
                  let path = RemoteHostCoordinator.Path(rawValue: raw), path != .connecting else { return }
            DispatchQueue.main.async { self.remoteConnectionPath = path }
        #if os(iOS)
        case "phoneAudioUnavailable":
            guard connection != nil, connection === pairedConnection || transport == "USB",
                  advancedOptions.captureAudio else { return }
            DispatchQueue.main.async { self.macAudioUnavailable = true }
        case "phoneAudio":
            guard !renderingPaused, connection != nil, connection === pairedConnection || transport == "USB",
                  advancedOptions.captureAudio, let packet = PhoneAudioPacket(obj) else { return }
            phoneAudio.receive(packet, delay: advancedOptions.safeAudioDelay)
        case "phoneClipboardCapability":
            guard let conn = connection, conn === pairedConnection || transport == "USB" else { return }
            let macAllows = obj["enabled"] as? Bool == true
            DispatchQueue.main.async { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.pollPhoneClipboard(on: conn, macAllows: macAllows)
            }
        case "phoneClipboard":
            guard phoneClipboardConsent == true, let conn = connection, conn === pairedConnection || transport == "USB",
                  let item = PhoneClipboardItem(obj) else { return }
            DispatchQueue.main.async { [weak self, weak conn] in
                guard let self, let conn, PhoneClipboardSharing.active,
                      PhoneStreamingOptions.load().autoClipboard,
                      self.queue.sync(execute: { self.connection === conn && self.phoneClipboardConsent == true }) else { return }
                self.clipboardCount = PhoneClipboardSharing.apply(item)
            }
        #endif
        case "pong":
            guard let t1 = obj["t"] as? Double, let mt = obj["mt"] as? Double else { return }
            let t2 = nowMs
            let rtt = t2 - t1
            guard rtt >= 0, rtt < 2000 else { return }
            let offset = mt - (t1 + t2) / 2
            offsetSamples.append((rtt, offset))
            if offsetSamples.count > 15 { offsetSamples.removeFirst() }
            if let best = offsetSamples.min(by: { $0.rtt < $1.rtt }) {
                clockOffsetMs = best.offset
            }
            lastRttMs = rtt
        case "ping":
            // The Mac piggybacks its send-side health on liveness pings.
            if let enc = obj["encDrops"] as? Int {
                macEncDrops = enc
            } else if let drops = obj["drops"] as? Int {
                macEncDrops = drops
            }
            if let net = obj["netDrops"] as? Int {
                macNetDrops = net
            }
            macDrops = macEncDrops + macNetDrops
            macPending = obj["pending"] as? Int ?? macPending
            macInputP50 = obj["inp50"] as? Double ?? macInputP50
            macInputP95 = obj["inp95"] as? Double ?? macInputP95
            macCapFps = obj["capFps"] as? Int ?? macCapFps
        case "cursor":
            applyCursor(obj)
        case "cursorImg":
            guard let b64 = obj["png"] as? String,
                  let png = Data(base64Encoded: b64),
                  let source = CGImageSourceCreateWithData(png as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let nw = obj["nw"] as? Double, let nh = obj["nh"] as? Double else { return }
            let anchor = CGPoint(x: obj["ax"] as? Double ?? 0, y: obj["ay"] as? Double ?? 0)
            let normSize = CGSize(width: nw, height: nh)
            DispatchQueue.main.async {
                self.cursorSprite = (image, anchor, normSize)
                self.onCursorImage?(image, anchor, normSize)
            }
        case MacAppWire.list:
            guard let apps = MacAppWire.parseList(obj) else { return }
            DispatchQueue.main.async { [weak conn = connection] in
                guard let conn, self.connection === conn else { return }
                self.macApps = apps
            }
        case MacAppWire.icon:
            guard let icon = MacAppWire.parseIcon(obj) else { return }
            DispatchQueue.main.async { [weak conn = connection] in
                guard let conn, self.connection === conn, let index = self.macApps.firstIndex(where: { $0.id == icon.id }) else { return }
                self.macApps[index].icon = icon.png
            }
        case "privacyState":
            let on = obj["on"] as? Bool == true, message = obj["message"] as? String
            DispatchQueue.main.async {
                guard self.macSupportsPrivacyScreen else { return }
                self.privacyScreenOn = on; self.privacyMessage = message.map { String($0.prefix(200)) }
            }
        case DisplayViewWire.state:
            guard let data = try? JSONSerialization.data(withJSONObject:obj),
                  let state = try? JSONDecoder().decode(DisplayViewState.self,from:data) else { return }
            DispatchQueue.main.async { self.applyDisplayViewState(state) }
        case WindowViewWire.list:
            guard let data = try? JSONSerialization.data(withJSONObject:obj),
                  let list = try? JSONDecoder().decode(WindowViewList.self,from:data) else { return }
            DispatchQueue.main.async { [weak conn = connection] in
                guard let conn, self.connection === conn, self.macSupportsWindowViews,
                      list.seq > (self.macWindows?.seq ?? 0) else { return }
                self.macWindowPreviews.removeAll()
                self.macWindows = WindowViewList(windows: Array(list.windows.prefix(WindowViewWire.maxWindows)), seq: list.seq)
            }
        case WindowViewWire.previews:
            guard let data = try? JSONSerialization.data(withJSONObject: obj),
                  let batch = try? JSONDecoder().decode(WindowViewPreviews.self, from: data) else { return }
            DispatchQueue.main.async { [weak conn = connection] in
                guard let conn, self.connection === conn, self.macSupportsWindowViews,
                      self.acceptsWindowPreviews, batch.seq == self.macWindows?.seq else { return }
                self.macWindowPreviews = batch.matching(self.macWindows)
            }
        case "phoneArrangementState":
            guard let data = try? JSONSerialization.data(withJSONObject:obj), let report = try? JSONDecoder().decode(PhoneArrangementReport.self,from:data) else { return }
            let response = obj["requestID"] as? String
            DispatchQueue.main.async {
                guard self.macSupportsArrangement else { return }
                self.phoneArrangement = report; self.arrangementError = nil
                if response != nil && response == self.arrangementRequestID {
                    self.arrangementPending = false; self.arrangementRequestID = nil
                }
            }
        case PointerWire.geometry:
            guard let nonce = pointerSessionNonce(obj), let geometry = PointerGeometry(obj) else { return }
            DispatchQueue.main.async {
                guard self.pointerModel.applyGeometry(geometry, session: nonce) else { return }
                self.publishPointer()
            }
        case PointerWire.state:
            guard let nonce = pointerSessionNonce(obj),
                  let s = obj["s"] as? Int, let a = obj["a"] as? Int, let g = obj["g"] as? Int,
                  let x = (obj["x"] as? NSNumber)?.doubleValue, let y = (obj["y"] as? NSNumber)?.doubleValue,
                  let rx = (obj["rx"] as? NSNumber)?.doubleValue, let ry = (obj["ry"] as? NSNumber)?.doubleValue else { return }
            DispatchQueue.main.async {
                guard self.pointerModel.applyState(s: s, a: a, epoch: g, point: CGPoint(x: x, y: y),
                                                   remainder: CGPoint(x: rx, y: ry), session: nonce) else { return }
                self.publishPointer()
            }
        case PointerWire.press:
            guard let nonce = pointerSessionNonce(obj), let action = obj["action"] as? String,
                  let accepted = obj["accepted"] as? Bool else { return }
            let reason = obj["reason"] as? String, pid = obj["pid"] as? Int
            DispatchQueue.main.async { self.pointerPressAnswered(session: nonce, pid: pid, action: action, accepted: accepted, reason: reason) }
        case "trackpadFeedback":
            guard pairedRemoteMode == .trackpad, let conn = connection, conn === pairedConnection,
                  let session = pairedRemoteSessionID, let id = obj["id"] as? Int else { return }
            DispatchQueue.main.async {
                guard self.connection === conn, self.trackpadOnlySessionID == session,
                      let command = self.pointerPresses.removeValue(forKey: id) else { return }
                if let feedback = self.feedbackState.trackpad(command, accepted: obj["accepted"] as? Bool == true) {
                    self.inputFeedback?(feedback)
                }
            }
        case "trackpadGestureResult":
            DispatchQueue.main.async {
                guard let id = obj["id"] as? String,id == self.pendingGestureID else { return }
                self.pendingGestureID = nil
                self.gestureStatus = obj["accepted"] as? Bool == true ? "Shortcut sent. macOS controls whether it takes effect." : "Shortcut blocked. Check input permission, secure input and your mapping."
            }
        case "trackpadTiming":
            DispatchQueue.main.async {
                guard let probe = obj["probe"] as? Int,let pending = self.probeStart,pending.id == probe else { return }
                self.probeStart = nil
                if obj["stale"] as? Bool == true {
                    self.trackpadTimingSummary = "Stale pointer movement was skipped rather than replayed. Check connection and input round-trip timing.";return
                }
                let ms = (ProcessInfo.processInfo.systemUptime-pending.time)*1000
                guard ms >= 0,ms < 3000 else { return }
                self.timingSamples.append(ms);if self.timingSamples.count > 60 { self.timingSamples.removeFirst() }
                let samples = self.timingSamples.sorted()
                let handling = obj["handlingMs"] as? Double ?? 0
                self.trackpadTimingSummary = "Input round trip: median \(Int(samples[samples.count/2])) ms · p95 \(Int(samples[min(samples.count-1,Int(Double(samples.count)*0.95))])) ms (\(samples.count) samples). Last Mac handler \(String(format:"%.1f",handling)) ms. Includes transport, queueing and reply; not video or OS presentation latency."
            }
        case "keyboardFocus":
            guard let data = try? JSONSerialization.data(withJSONObject:obj), let report = try? JSONDecoder().decode(KeyboardFocusReport.self,from:data) else { return }
            DispatchQueue.main.async {
                guard self.macSupportsKeyboard else { return }
                self.keyboardPresentation.receive(report, automaticallyPresent: PhoneStreamingOptions.load().autoKeyboard)
            }
        case "keyboardAck":
            guard let sequence = obj["sequence"] as? Int, let focus = obj["focus"] as? String else { return }
            let accepted = obj["accepted"] as? Bool == true
            DispatchQueue.main.async {
                guard self.keyboardDelivery.complete(sequence,focus:focus) else { return }
                if !accepted {
                    self.showKeyboardError("Keyboard input paused because focus or access changed. Check the Mac field before reopening Keyboard.")
                    self.keyboardPresentation.dismiss()
                }
            }
        case WireMessage.welcome:
            // The Mac identified itself (issue #132). If it speaks a protocol
            // older than we support, it's the Mac that needs updating — and an
            // old Mac can't diagnose that itself, so we surface it here.
            let macPV = obj["pv"] as? Int ?? WireProtocol.assumedWhenAbsent
            // Session mode is negotiated, never inferred: a remote transport must
            // be answered by a Mac that knows it is serving Remote Control.
            let declaredMode = obj["session"] as? String
            let expectedMode = pairedRemote ? pairedRemoteMode.rawValue : nil
            if connection === pairedConnection, declaredMode != expectedMode {
                Log.info("session mode mismatch — closing")
                closeSession(announcing: WireMessage.closing, status: "Session mode mismatch", completion: nil)
                return
            }
            let gestureProfile = connection === pairedConnection ? pairedIdentity : nil
            let pointerAck = macPV >= WireProtocol.trackpadWireVersion && obj["trackpad"] as? Bool == true
                && obj[PointerWire.capability] as? Bool == true
            let trackpadOnlyID = declaredMode == RemoteAccess.Mode.trackpad.rawValue &&
                connection === pairedConnection ? pairedRemoteSessionID : nil
            beginPointerSessionIfTrusted(offered: pointerAck)
            let actions = MacAction.offered(by: obj)
            let files = obj[FileTransferWire.capability] as? Bool == true &&
                connection != nil && (connection === pairedConnection || transport == "USB")
            fileTransferOffered = files
            DispatchQueue.main.async { [weak conn = connection] in
                guard let conn, self.connection === conn else { return }
                self.macActions = actions
                self.macSupportsFileTransfer = files
                self.gestureProfileID = gestureProfile
                self.macProtocolVersion = macPV
                self.macSupportsTrackpad = macPV >= WireProtocol.trackpadWireVersion && obj["trackpad"] as? Bool == true
                self.trackpadOnlySessionID = self.macSupportsTrackpad ? trackpadOnlyID : nil
                self.macSupportsPointerAck = pointerAck
                self.macSupportsShortcutGestures = macPV >= WireProtocol.gestureWireVersion && obj["shortcutGestures"] as? Bool == true
                self.macSupportsKeyboard = macPV >= WireProtocol.keyboardWireVersion && obj["keyboard"] as? Bool == true
                self.macSupportsKeyboardKeys = self.macSupportsKeyboard && obj["keyboardKeys"] as? Bool == true
                self.macSupportsSystemKeys = self.macSupportsKeyboard && MacSystemKey.offered(by: obj)
                self.macSupportsHardwareInput = self.macSupportsKeyboard && obj[HardwareInputEvent.welcomeKey] as? Bool == true
                self.macSupportsArrangement = macPV >= WireProtocol.arrangementWireVersion && obj["displayArrangement"] as? Bool == true
                let views = macPV >= WireProtocol.displayViewWireVersion && obj["displayViews"] as? Bool == true
                if !views { self.displayViewState = nil }
                self.macSupportsDisplayViews = views
                self.macSupportsWindowViews = views && obj[WindowViewWire.capability] as? Bool == true
                if !self.macSupportsWindowViews {
                    self.macWindows = nil
                    self.discardWindowPreviews()
                }
                self.macSupportsPrivacyScreen = declaredMode == RemoteAccess.Mode.desktop.rawValue && obj["privacyScreen"] as? Bool == true
                self.privacyScreenOn = false
            }
            if macPV < WireProtocol.minSupportedPeer {
                let msg = "SideExtend on the connecting computer is too old for this \(deviceKind) app. Update it there to reconnect."
                DispatchQueue.main.async { self.peerSignal = .updateMac(message: msg) }
            }
        case WireMessage.streamConfig:
            // H.264 remains implicit for old senders. New senders announce the
            // codec before the first binary frame.
            let codec = (obj["codec"] as? String)?.lowercased() ?? "h264"
            guard codec == "h264" || (codec == "hevc" && hevcCapability != nil) else {
                Log.info("unsupported stream codec selected: \(codec)")
                return
            }
            if streamCodec != codec {
                streamCodec = codec
                vps = nil
                sps = nil
                pps = nil
                formatDesc = nil
                displayLayer.flushAndRemoveImage()
            }
            let width = obj["width"] as? Int ?? 0
            let height = obj["height"] as? Int ?? 0
            let fps = obj["framesPerSecond"] as? Int ?? 0
            Log.info("stream configuration: \(codec.uppercased()) \(width)x\(height) @\(fps)fps")
        case WireMessage.power:
            let action = (obj["action"] as? String).flatMap(PowerAction.init(rawValue:))
            guard let action, powerActions.contains(action),
                  let conn = connection, acceptsPowerActions(on: conn) else {
                Log.info("ignored power \(obj["action"] ?? "?"): not offered on this session")
                return
            }
            Log.info("power \(action.rawValue) requested by the sender")
            DispatchQueue.main.async { self.onPowerAction?(action) }
        case WireMessage.transportSwitch:
            // The Mac is about to move this session to USB or Wi-Fi (cable
            // plugged in, or it is failing over). Dim the last frame and say
            // so until the new link streams (PROTOCOL.md 6.8).
            if let target = (obj["to"] as? String).flatMap(TransportSwitchTracker.Target.init(rawValue:)) {
                Log.info("Mac is switching this session to \(target.rawValue)")
                updateSwitch { indicator, now in indicator.announced(target, now: now) }
            }
        case WireMessage.sessionEnd:
            // Deliberate end (Disconnect, quit, restart): the close that
            // follows is not an unplug, so no "switching" overlay.
            Log.info("Mac ended the session")
            updateSwitch { indicator, now in indicator.sessionEnded(now: now) }
        case WireMessage.updateRequired:
            // The Mac refuses this pairing until we update from the App Store.
            let message = obj["message"] as? String
                ?? "Update SideExtend from \(AppStore.updateSourceName) to keep using your second display."
            let store = (obj["store"] as? String).flatMap { URL(string: $0) } ?? AppStore.updateURL
            DispatchQueue.main.async { self.peerSignal = .updateReceiver(message: message, storeURL: store) }
        default:
            break
        }
    }

    /// Shared by the TCP control path and the UDP side channel so both feed
    /// the same cursorState buffering and onCursor callback. The sequence
    /// floor lives here so the two paths can't reorder each other: around a
    /// channel switch a TCP frame queued behind video would otherwise land
    /// after (and override) a newer UDP position. Old senders put no `s` on
    /// TCP frames; those apply unconditionally, as before.
    private func applyCursor(_ obj: [String: Any]) {
        guard pointerNonce == nil else { return }
        if let seq = (obj["s"] as? NSNumber)?.uint64Value {
            guard seq > lastCursorSeq else { return }
            lastCursorSeq = seq
        }
        let visible = (obj["v"] as? Int ?? 0) == 1
        let x = obj["x"] as? Double ?? 0
        let y = obj["y"] as? Double ?? 0
        cursorUpdatesThisWindow += 1
        DispatchQueue.main.async {
            self.cursorState = (x, y, visible)
            self.onCursor?(x, y, visible, false)
        }
    }

    private func resetStreamState(keepLastImage: Bool = false) {
        buffer.removeAll(keepingCapacity: true)
        formatDesc = nil
        streamCodec = "h264"
        vps = nil
        sps = nil
        pps = nil
        lastFrameAt = nil
        frameIntervals.removeAll()
        decodeFlushes = 0
        deliveredFPS.reset()
        framesThisWindow = 0
        fpsWindowStart = Date()
        liveFrames = 0
        liveTickStart = Date()
        liveGlass = false
        liveSamples.removeAll()
        reportSamples.removeAll()
        liveRolling.removeAll()
        liveTrend.removeAll()
        // The normal AVSampleBufferDisplayLayer path must never inherit the
        // previous session's last frame. The cursor is a separate channel, so
        // retaining that image can otherwise look like a live desktop even
        // when video setup failed.
        if !keepLastImage { displayLayer.flushAndRemoveImage() }
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        decodeWindow.removeAll(keepingCapacity: true)
        photonWindow.removeAll(keepingCapacity: true)
    }

    // MARK: - Control messages (phone -> Mac)

    private func sendHello(on conn: NWConnection, includeCursorPort: Bool = true) {
        let inputs = inputsSnapshot
        let devicePixelsWide = inputs.pixelsWide, devicePixelsHigh = inputs.pixelsHigh
        let deviceScale = inputs.scale, displayMaxFrameRate = inputs.displayMaxFrameRate
        let panelOverride = inputs.panel, maxEncodeWide = inputs.maxEncodeWide
        let maxEncodeHigh = inputs.maxEncodeHigh, maxPixelsPerSecond = inputs.maxPixelsPerSecond
        let hevcCapability = inputs.hevc
        var hello: [String: Any] = [
            "type": "hello",
            "pixelsWide": devicePixelsWide,
            "pixelsHigh": devicePixelsHigh,
            "scale": deviceScale,
            "device": deviceKind,
            "id": Self.installID,
            "pv": WireProtocol.version,   // issue #132 — absent on old receivers
            "displayMaxFrameRate": displayMaxFrameRate,
        ]
        // Tells the Mac not to move this session onto the cable.
        if cableHeld { hello["cableHold"] = true }
        let panel = panelOverride ?? PanelAnnouncement(
            pixelsWide: devicePixelsWide, pixelsHigh: devicePixelsHigh, scale: deviceScale)
        #if os(iOS)
        if conn === connection && (conn === pairedConnection || transport == "USB") {
            hello[PhoneStreamingOptions.wireKey] = advancedOptions.encoded.base64EncodedString()
            if let cap = advancedOptions.frameRateCap { hello["displayMaxFrameRate"] = min(displayMaxFrameRate, cap) }
        }
        #endif
        hello["panel"] = panel.json
        if let nameSource {   // PROTOCOL.md 6.9
            hello["name"] = announcedName ?? serviceName
            hello["nameSource"] = nameSource
        }
        // Additive joint capability. The legacy rectangle below stays on the
        // wire while independently updated senders remain in the field.
        var h264: [String: Any] = ["codec": "h264", "maxFrameRate": 60]
        if let maxEncodeWide, let maxEncodeHigh {
            h264["maxWidth"] = maxEncodeWide
            h264["maxHeight"] = maxEncodeHigh
        }
        if let maxPixelsPerSecond { h264["maxPixelsPerSecond"] = maxPixelsPerSecond }
        var videoCaps = [h264]
        if let hevc = hevcCapability {
            var entry: [String: Any] = ["codec": "hevc"]
            if let v = hevc.maxWidth { entry["maxWidth"] = v }
            if let v = hevc.maxHeight { entry["maxHeight"] = v }
            if let v = hevc.maxFrameRate { entry["maxFrameRate"] = v }
            // The decode budget describes the device's decoder, not a codec.
            if let v = hevc.maxPixelsPerSecond ?? maxPixelsPerSecond { entry["maxPixelsPerSecond"] = v }
            videoCaps.append(entry)
        }
        hello["videoCaps"] = videoCaps
        // Additive capability: only offered while the UDP listener is bound,
        // so a sender never dials a port nobody answers on.
        let announcesCursorPort = includeCursorPort && cursorListenerReady && conn !== pairedConnection
        if announcesCursorPort { hello["cursorPort"] = Int(cursorPort) }
        if conn === pairedConnection && pairedRemote {
            hello["session"] = pairedRemoteMode.rawValue
            if pairedRemoteMode == .desktop {
                hello["remoteMatchesDisplay"] = inputs.remoteMatchesDisplay
                if inputs.remoteMatchesDisplay { hello["phoneDesktop"] = true }
            }
        }
        // Additive: decode ceiling (PROTOCOL.md 6.5) — ask for the full
        // desktop but a stream no larger than this machine can decode.
        if let maxEncodeWide, let maxEncodeHigh {
            hello["maxEncodeWide"] = maxEncodeWide
            hello["maxEncodeHigh"] = maxEncodeHigh
        }
        // Additive: the addresses this receiver can be reached on, so the
        // sender can probe for a better (cabled) path and migrate a WiFi
        // session onto it — mDNS resolution under an interface-restricted
        // dial stalls, a literal address does not (PROTOCOL.md 6.4).
        // Mac receivers only: a cabled phone reaches the sender over
        // usbmuxd, and advertising a phone's WiFi fe80 would invite a
        // false "upgrade" onto a bridged-LAN path that still crosses the
        // phone's radio — and then have the session classified as a cable
        // whose loss must end it instead of reconnecting.
        if acceptsPowerActions(on: conn) { hello["power"] = powerActions.map(\.rawValue) }
        let addrs = advertisesAddresses ? Self.reachableAddresses() : []
        if !addrs.isEmpty { hello["addrs"] = addrs }
        lastAdvertisedAddrs = addrs
        // A provisional hello goes to a candidate while the old connection is
        // still active; it must not change bookkeeping for that live session.
        if connection === conn { cursorPortAnnounced = announcesCursorPort }
        sendControl(hello, on: conn)
        let power = hello["power"] as? [String] ?? []
        Log.info("hello sent\(announcesCursorPort ? " (cursorPort \(cursorPort))" : "")"
                 + (power.isEmpty ? "" : " power \(power.joined(separator: ","))"))
    }

    /// The power gate (PROTOCOL.md 6.6): the session rides the direct
    /// cable, judged from this side of the connection. A session that falls
    /// back to WiFi is a new connection with a fresh hello, so the offer
    /// follows the live path.
    private func acceptsPowerActions(on conn: NWConnection) -> Bool {
        !powerActions.isEmpty && DirectCable.carries(conn)
    }

    /// Every IP address of an up, non-loopback interface, for hello.addrs.
    /// Link-local IPv6 is sent bare (no scope): the zone id only means
    /// something on the machine holding the interface, so the sender scopes
    /// it to each of its own candidate interfaces when probing. Virtual and
    /// peer-to-peer interfaces (awdl/llw/utun) never carry this traffic and
    /// are skipped.
    private static func reachableAddresses() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let sa = ifa.ifa_addr else { continue }
            let name = String(cString: ifa.ifa_name)
            // anpi* is Apple's internal peripheral/debug interface: TCP
            // handshakes complete over it but it cannot carry the stream —
            // a session migrated onto it stalls within seconds (field log
            // 18:59). The user-facing USB-C host-to-host link is a plain en.
            if name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("utun")
                || name.hasPrefix("pdp_ip") || name.hasPrefix("anpi") { continue }
            let family = sa.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = family == UInt8(AF_INET)
                ? socklen_t(MemoryLayout<sockaddr_in>.size)
                : socklen_t(MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, len, &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            var addr = String(cString: host)
            // getnameinfo appends %scope to link-local IPv6 — strip it, the
            // receiver-side zone id is meaningless to the sender.
            if let percent = addr.firstIndex(of: "%") { addr = String(addr[..<percent]) }
            if !result.contains(addr) { result.append(addr) }
            if result.count >= 12 { break }
        }
        return result
    }

    /// Touch events: x/y normalized [0,1] in video space, origin top-left.
    /// Stamped in *Mac* clock time (our clock + sync offset) so the Mac can
    /// measure touch→injection latency without doing its own clock sync.
    @discardableResult
    func sendTouch(phase: String, x: Double, y: Double,typingIntent:Bool = false) -> Bool {
        var msg: [String: Any] = ["type": "touch", "phase": phase, "x": x, "y": y]
        if phase == "ended",typingIntent,macSupportsKeyboard { msg["keyboardIntent"] = recordKeyboardInteraction() }
        if let offset = clockOffsetMs { msg["t"] = nowMs + offset }
        let accepted = sendControl(msg)
        if phase == "began", accepted { keyboardPresentation.setPointerPress(.touch, down: true) }
        if phase == "ended" || phase == "cancelled", keyboardPresentation.pointerHeld {
            keyboardPresentation.setPointerPress(.touch, down: false)
        }
        return accepted
    }

    /// Per paired Mac (gesture profile = verified pair identity) and per mode.
    /// A cable session without a pair identity has its own single scope.
    private var displayViewScope: String { (gestureProfileID ?? "cable") + (remoteSession && !remoteSecondDisplay ? "|remote" : "|extend") }
    func resetDisplayViewSession() {
        macSupportsDisplayViews = false; displayViewState = nil; displayViewRestored = false
        macSupportsWindowViews = false; macWindows = nil
        discardWindowPreviews()
        macSupportsPrivacyScreen = false; privacyScreenOn = false; privacyMessage = nil
        macActions = []; sessionAudio = false; macApps = []
        remoteConnectionPath = nil
        macAudioUnavailable = false
    }
    /// Main thread. The first report on a connection restores the saved choice
    /// (a remembered monitor that is gone simply leaves the own display shown).
    /// Second Display always starts on the extended display with Follow Mouse off.
    static func initialDisplayViewRequest(for state: DisplayViewState,
                                          secondDisplay: Bool,
                                          preference: DisplayViewPreference) -> DisplayViewRequest? {
        if secondDisplay {
            let target = state.viewing == DisplayViewWire.ownToken ? nil : DisplayViewWire.ownToken
            let follow: Bool? = state.follow ? false : nil
            if target != nil || follow != nil {
                return DisplayViewRequest(target: target, follow: follow, restore: true)
            }
            return nil
        }
        return preference.restoreRequest(for: state)
    }

    private func applyDisplayViewState(_ state: DisplayViewState) {
        guard macSupportsDisplayViews else { return }
        if let current = displayViewState, current.seq > state.seq, current.displays == state.displays { return }
        displayViewState = state
        guard !displayViewRestored else { return }
        displayViewRestored = true
        if let request = Self.initialDisplayViewRequest(for: state, secondDisplay: remoteSecondDisplay,
                                                        preference: DisplayViewPreference.load(scope: displayViewScope)) {
            sendControl(request.object)
        }
    }
    /// Ask the Mac to turn its Privacy Screen on/off. The UI reflects only the
    /// state the Mac reports back.
    func setPrivacyScreen(_ on: Bool) {
        guard connected, macSupportsPrivacyScreen else { return }
        privacyMessage = nil
        #if DEBUG
        if debugOffline { privacyScreenOn = on; return }
        #endif
        sendControl(["type": "privacyScreen", "on": on])
    }

    /// Ask the Mac for an action it offers (PROTOCOL.md 6.11).
    func performMacAction(_ action: MacAction) {
        guard connected, macActions.contains(action) else { return }
        sendControl(action.message)
    }

    /// A media or brightness key, on a Mac that offers them (PROTOCOL.md 6.12).
    @discardableResult
    func sendSystemKey(_ key: MacSystemKey) -> Bool {
        guard connected, macSupportsSystemKeys else { return false }
        sendControl(key.message)
        return true
    }

    /// A key or button of this phone's own keyboard or mouse (PROTOCOL.md 6.14).
    @discardableResult
    func sendHardwareInput(_ event: HardwareInputEvent) -> Bool {
        guard connected, macSupportsHardwareInput else { return false }
        return sendControl(event.message)
    }

    // MARK: - Send to Mac

    /// Sends one file over the trusted session the Mac offered file transfer
    /// on. `id` names the transfer on the wire (the outbox item's id).
    func sendFile(at url: URL, name: String, id: String) {
        queue.async {
            guard let conn = self.connection, self.fileTransferOffered,
                  conn === self.pairedConnection || self.transport == "USB" else {
                self.fileQueue.async { self.publishFileTransferFailure(id: id, name: name, "Connect to your Mac first.") }
                return
            }
            self.fileQueue.async {
                do {
                    let offer = try self.fileSender.start(file: url, name: name, id: UUID().uuidString)
                    self.fileConnection = conn
                    self.fileItemID = id
                    self.sendFileMessage(offer, on: conn)
                    self.armFileStall(on: conn)
                } catch {
                    if self.fileSender.progress?.isActive != true {
                        self.publishFileTransferFailure(id: id, name: name, error.localizedDescription)
                        return
                    }
                }
                self.publishFileTransfer()
            }
        }
    }

    func cancelFileTransfer() {
        fileQueue.async {
            guard let message = self.fileSender.cancel() else { return }
            if let conn = self.fileConnection { self.sendFileMessage(message, on: conn) }
            self.fileStall?.cancel()
            self.publishFileTransfer()
        }
    }

    /// Forget a finished transfer's result (main thread).
    func clearFileTransfer() {
        guard fileTransfer?.isActive != true else { return }
        fileTransfer = nil
    }

    private func fileReply(_ message: [String: Any], on conn: NWConnection) {
        guard conn === fileConnection, let progress = fileSender.progress, progress.isActive,
              message["id"] as? String == progress.id else { return }
        if let next = fileSender.receive(message) { sendFileMessage(next, on: conn) }
        if fileSender.progress?.isActive == true { armFileStall(on: conn) } else { fileStall?.cancel() }
        publishFileTransfer()
    }

    private func armFileStall(on conn: NWConnection) {
        fileStall?.cancel()
        let work = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let message = self.fileSender.fail("The Mac stopped responding. Try again.") else { return }
            if let conn { self.sendFileMessage(message, on: conn) }
            self.publishFileTransfer()
        }
        fileStall = work
        fileQueue.asyncAfter(deadline: .now() + Self.fileReplyTimeout, execute: work)
    }

    private func endFileTransfer(_ reason: String) {
        fileStall?.cancel()
        fileConnection = nil
        guard fileSender.fail(reason) != nil else { return }
        publishFileTransfer()
    }

    private func sendFileMessage(_ message: [String: Any], on conn: NWConnection) {
        queue.async { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn else { return }
            self.sendControl(message, on: conn)
        }
    }

    private func publishFileTransfer() {
        guard let sent = fileSender.progress, let id = fileItemID else { return }
        let progress = FileTransferSender.Progress(id: id, name: sent.name, size: sent.size,
                                                   acknowledged: sent.acknowledged, phase: sent.phase)
        DispatchQueue.main.async { self.fileTransfer = progress }
    }

    private func publishFileTransferFailure(id: String, name: String, _ reason: String) {
        let progress = FileTransferSender.Progress(id: id, name: FileTransferName.safe(name), size: 0, phase: .failed(reason))
        DispatchQueue.main.async { self.fileTransfer = progress }
    }

    /// Open one of the Dock apps the Mac offered on this session (PROTOCOL.md 6.13).
    func launchMacApp(_ id: String) {
        guard connected, macApps.contains(where: { $0.id == id }) else { return }
        sendControl(MacAppWire.launchMessage(id: id))
    }

    #if os(iOS)
    func setPhoneAudioPlayback(_ on: Bool) { phoneAudio.setMuted(!on) }
    func setPhoneAudioVolume(_ level: Double) { phoneAudio.setVolume(level) }

    @MainActor private func pollPhoneClipboard(on conn: NWConnection, macAllows: Bool) {
        let allowed = macAllows && PhoneClipboardSharing.active &&
            PhoneStreamingOptions.load().autoClipboard
        let connectionID = ObjectIdentifier(conn)
        if clipboardConnection != connectionID || !allowed {
            clipboardConnection = connectionID
            clipboardCount = nil
        }
        var item: PhoneClipboardItem?
        if allowed {
            let change = PhoneClipboardSharing.change(since: clipboardCount)
            clipboardCount = change.count
            item = change.item
        }
        let outgoing = item
        queue.async {
            guard self.connection === conn, conn === self.pairedConnection || self.transport == "USB" else { return }
            if self.phoneClipboardConsent != allowed {
                self.phoneClipboardConsent = allowed
                self.sendControl(["type": "phoneClipboardConsent", "enabled": allowed], on: conn)
            }
            if allowed, let outgoing { self.sendControl(outgoing.object, on: conn) }
        }
    }
    #endif
    /// Show a specific Mac display. Turns Follow Mouse off and remembers the choice.
    func selectDisplayView(_ token: String) {
        guard connected, macSupportsDisplayViews else { return }
        DisplayViewPreference(follow: false, selection: token).save(scope: displayViewScope)
        #if DEBUG
        if debugOffline { debugApplyDisplayView(DisplayViewRequest(target: token)); return }
        #endif
        sendControl(DisplayViewRequest(target: token).object)
    }
    /// Ask the Mac for its current windows (the picker refreshes on open).
    func requestWindowList(includePreviews: Bool = false) {
        guard connected, macSupportsWindowViews else { return }
        acceptsWindowPreviews = includePreviews
        #if DEBUG
        if debugOffline {
            if let list = macWindows {
                macWindows = WindowViewList(windows: list.windows, seq: list.seq + 1)
            }
            if includePreviews,
               let image = MacScreenPreview.fixtureImage(width: 160, height: 105),
               let jpeg = MacScreenPreview.jpeg(image) {
                macWindowPreviews = ["window-1": jpeg, "window-2": jpeg]
            }
            return
        }
        #endif
        sendControl(["type": WindowViewWire.listRequest, WindowViewWire.includePreviews: includePreviews])
    }

    func discardWindowPreviews() {
        acceptsWindowPreviews = false
        if !macWindowPreviews.isEmpty { macWindowPreviews.removeAll() }
    }
    /// Show one Mac window. Window IDs don't survive a restart of the app that
    /// owns them, so this is never remembered across connections.
    func selectWindowView(_ token: String) {
        guard connected, macSupportsWindowViews, WindowViewWire.windowID(token) != nil else { return }
        #if DEBUG
        if debugOffline { debugApplyDisplayView(DisplayViewRequest(target: token)); return }
        #endif
        sendControl(DisplayViewRequest(target: token).object)
    }
    /// Follow Mouse on: show whichever display has the pointer. Off: keep the current view.
    func setFollowMouse(_ on: Bool) {
        guard connected, macSupportsDisplayViews else { return }
        let viewing = displayViewState?.viewing
        DisplayViewPreference(follow: on, selection: on ? DisplayViewPreference.load(scope: displayViewScope).selection : viewing).save(scope: displayViewScope)
        #if DEBUG
        if debugOffline { debugApplyDisplayView(DisplayViewRequest(follow: on)); return }
        #endif
        sendControl(DisplayViewRequest(follow: on).object)
    }

    func resetPhoneArrangementSession() {
        macSupportsArrangement = false; phoneArrangement = nil; arrangementPending = false
        arrangementRequestID = nil; arrangementWatchID = nil; arrangementError = nil
    }
    func watchPhoneArrangement(_ enabled:Bool,clearError:Bool = true) {
        guard connected, macSupportsArrangement else { return }
        if clearError { arrangementError = nil }
        let id = UUID().uuidString; arrangementWatchID = enabled ? id : nil
        if enabled { phoneArrangement = nil }
        sendArrangementRequest(.init(action:enabled ? .subscribe : .unsubscribe,requestID:id,revision:nil,placement:nil))
        if enabled {
            DispatchQueue.main.asyncAfter(deadline:.now()+4) { [weak self] in
                guard let self,self.arrangementWatchID == id,self.phoneArrangement == nil else { return }
                self.arrangementError = "The Mac has not reported its layout. Wait for the extended display to finish loading, then refresh."
            }
        }
    }
    func arrangePhone(_ placement:PhoneDisplayPlacement? = nil,undo:Bool = false,revision:String) {
        guard connected, macSupportsArrangement, !arrangementPending, let report = phoneArrangement,
              report.revision == revision, report.unavailable == nil, !report.busy else {
            arrangementError = "The connection or layout changed. Refresh and review the preview again."; return
        }
        resetInputs(); arrangementError = nil
        let id = UUID().uuidString; arrangementRequestID = id; arrangementPending = true
        sendArrangementRequest(.init(action:undo ? .undo : .place,requestID:id,revision:revision,placement:placement))
        DispatchQueue.main.asyncAfter(deadline:.now()+8) { [weak self] in
            guard let self,self.arrangementRequestID == id else { return }
            self.arrangementPending = false; self.arrangementRequestID = nil
            self.arrangementError = "Confirmation did not arrive. Refresh the actual layout before trying again; the request was not resent."
            if self.arrangementWatchID != nil { self.watchPhoneArrangement(true,clearError:false) }
        }
    }
    private func sendArrangementRequest(_ request:PhoneArrangementRequest) {
        guard let data = try? JSONEncoder().encode(request),var object = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return }
        object["type"] = "phoneArrangement"; sendControl(object)
    }
    /// Also used for seamless socket adoption, where connected may stay true.
    func resetPhoneKeyboardSession() {
        macSupportsShortcutGestures = false;pendingGestureID = nil;probeStart = nil;feedbackState.reset()
        let unconfirmed = keyboardDelivery.count > 0
        macSupportsKeyboard = false; macSupportsKeyboardKeys = false; macSupportsSystemKeys = false
        macSupportsHardwareInput = false
        keyboardPresentation.disconnect(); keyboardSequence = 0; keyboardInteraction = 0; keyboardDelivery.reset()
        if unconfirmed { showKeyboardError("Connection changed before keyboard delivery was confirmed. Check the Mac field before retrying.") }
    }
    private func recordKeyboardInteraction() -> Int {
        if keyboardInteraction < Int.max-1 { keyboardInteraction += 1 }
        keyboardPresentation.recordInteraction(keyboardInteraction)
        return keyboardInteraction
    }
    func showPhoneKeyboard() { showKeyboardError(nil); keyboardPresentation.openManually() }
    var resignPhoneKeyboard: (() -> Void)?
    func hidePhoneKeyboard() { resignPhoneKeyboard?(); keyboardPresentation.dismiss() }
    func sendKeyboard(_ action: KeyboardCommand.Action, text: String? = nil) {
        guard keyboardPresentation.acceptsNativeText, action != .key else { return }
        _ = deliverKeyboard(action,text:text,key:nil,modifiers:nil,manual:keyboardPresentation.manual)
    }
    /// Desk Mode's persistent keyboard. Typing on it is explicit intent, like
    /// opening Keyboard manually: the same focus-token/sequence admission
    /// applies, and secure, permission-required or unavailable focus is refused.
    /// Text never leaves this call except inside the authenticated frame.
    @discardableResult
    func sendDeskKeyboard(_ action: KeyboardCommand.Action, text: String? = nil, key: String? = nil, modifiers: [String]? = nil) -> Bool {
        if action == .key { guard macSupportsKeyboardKeys, KeyboardPhysicalKey.valid(key:key,modifiers:modifiers) else { return false } }
        return deliverKeyboard(action,text:text,key:key,modifiers:action == .key ? KeyboardPhysicalKey.canonical(modifiers ?? []) : nil,manual:true)
    }
    private func deliverKeyboard(_ action: KeyboardCommand.Action, text: String?, key: String?, modifiers: [String]?, manual: Bool) -> Bool {
        guard macSupportsKeyboard, let focus = keyboardPresentation.focus, focus.allowsTyping else { return false }
        keyboardSequence += 1
        let command = KeyboardCommand(sequence:keyboardSequence,focus:focus.token,action:action,text:text,manual:manual,key:key,modifiers:modifiers)
        guard let data = try? JSONEncoder().encode(command), var object = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return false }
        guard let conn = connection, keyboardDelivery.register(keyboardSequence,focus:focus.token) else {
            showKeyboardError("Keyboard delivery is delayed. Check the Mac field before retrying."); keyboardPresentation.dismiss(); return false
        }
        let sequence = keyboardSequence, token = focus.token
        if action == .enter { object["keyboardIntent"] = recordKeyboardInteraction() }
        object["type"] = "keyboardInput"; sendControl(object,on:conn)
        DispatchQueue.main.asyncAfter(deadline:.now()+3) { [weak self,weak conn] in
            guard let self, let conn, self.connection === conn, self.keyboardDelivery.complete(sequence,focus:token) else { return }
            self.showKeyboardError("Keyboard delivery was not confirmed. Check the Mac field before retrying; text was not resent.")
            self.keyboardPresentation.dismiss()
        }
        return true
    }
    func resetInputs() {
        feedbackState.reset();pointerModel.resetRemainder();pointerPresses.removeAll()
        sendControl(["type": "inputReset"])
        if keyboardPresentation.pointerHeld { keyboardPresentation.releasePointerPresses() }
    }

    // MARK: - Phone-rendered pointer

    /// Receive queue. Authenticated transports only: the paired TLS session or
    /// the OS-trusted USB (usbmux loopback) link; never a plain LAN channel.
    private func beginPointerSessionIfTrusted(offered: Bool) {
        guard let conn = connection else { return }
        let trusted = conn === pairedConnection || transport == "USB"
        guard offered, trusted else { endPointerSession(); return }
        guard pointerConnection != ObjectIdentifier(conn) else { return }   // welcome repeats on every hello
        let nonce = UUID().uuidString
        pointerNonce = nonce; pointerConnection = ObjectIdentifier(conn)
        // Begin the model and queue the sync on main: every move numbered by
        // this session is queued after the sync, in the same control outbox.
        DispatchQueue.main.async {
            self.pointerModel.begin(session: nonce)
            self.sendControl(["type": PointerWire.sync, "n": nonce], on: conn)
        }
    }
    /// Receive queue.
    private func endPointerSession() {
        guard pointerNonce != nil || pointerConnection != nil else { return }
        pointerNonce = nil; pointerConnection = nil
        DispatchQueue.main.async {
            self.pointerModel.end(); self.pointerPresses.removeAll()
            self.macSupportsPointerAck = false
        }
    }
    /// Receive queue: the message belongs to the live session on its connection.
    private func pointerSessionNonce(_ obj: [String: Any]) -> String? {
        guard let nonce = pointerNonce, let conn = connection, pointerConnection == ObjectIdentifier(conn),
              obj["n"] as? String == nonce else { return nil }
        return nonce
    }
    /// Main thread: draw the predicted pointer on the existing cursor callback.
    private func publishPointer(localTrackpadMove: Bool = false) {
        guard let video = pointerModel.video(now: ProcessInfo.processInfo.systemUptime) else { return }
        cursorState = (video.x, video.y, video.visible)
        onCursor?(video.x, video.y, video.visible, localTrackpadMove)
    }
    /// Main thread: the Mac's answer to a checked press. A late answer for a
    /// press already released/reset/superseded is ignored: no phantom hold.
    private func pointerPressAnswered(session: String, pid: Int?, action: String, accepted: Bool, reason: String?) {
        guard pointerModel.session == session else { return }
        if reason == "releasedElsewhere" { showKeyboardError(PointerNoticeCopy.dragEndedElsewhere); return }
        guard let pid, let command = pointerPresses.removeValue(forKey: pid) else { return }
        if accepted {
            if let feedback = feedbackState.trackpad(command, accepted: true) { inputFeedback?(feedback) }
        } else if reason != "ignored" {
            showKeyboardError(PointerNoticeCopy.refused(action: action, reason: reason ?? "unconfirmed"))
        }
    }
    /// Any queue: the outbox discarded movement that never reached the Mac.
    /// Only for moves of the session still live: an old socket's outbox
    /// failing after reconnect must not touch a new session's sequences.
    func pointerMovesDiscarded(_ object: [String: Any]) {
        guard object["type"] as? String == "trackpad", object["action"] as? String == "move",
              let session = object["n"] as? String, let q = object["q"] as? Int else { return }
        DispatchQueue.main.async {
            guard self.pointerModel.discarded(from: q, through: q, session: session) else { return }
            self.publishPointer()
        }
    }

    var trackpadSpeedLevel: () -> Int = { TrackpadSpeed.load() }
    var gesturePreferences: (() -> TrackpadGesturePreferences)?
    /// `atVideo`: the press targets an absolute video point the caller just
    /// moved the pointer to with `sendTouch(phase:"moved")` (Touch mode's
    /// two-finger tap), not the predicted relative pointer. `hardware`: from a
    /// mouse on this phone, already scaled by its own speed, not the trackpad's.
    func sendTrackpad(_ command: TrackpadCommand, atVideo: (x: Double, y: Double)? = nil, hardware: Bool = false) {
        guard let command = hardware ? command : TrackpadSpeed.apply(command, level: trackpadSpeedLevel()) else { return }
        guard macSupportsTrackpad else { return }
        var msg: [String: Any] = ["type": "trackpad"]
        if macSupportsKeyboard {
            switch command {
            case .click: msg["keyboardIntent"] = recordKeyboardInteraction()
            default: break
            }
        }
        let pointerNow = ProcessInfo.processInfo.systemUptime
        var pointerMove: LocalPointerModel.Pending?
        switch command {
        case .move(let x, let y):
            msg["action"] = "move"
            if pointerModel.session != nil {
                // Whole points only; the sub-point remainder stays on the phone.
                guard let session = pointerModel.session, let move = pointerModel.move(dx: x, dy: y, now: pointerNow) else { return }
                pointerMove = move; msg["dx"] = move.dx; msg["dy"] = move.dy; msg["q"] = move.q; msg["n"] = session
            } else { msg["dx"] = x; msg["dy"] = y }
        case .scroll(let x, let y): msg["action"] = "scroll"; msg["dx"] = x; msg["dy"] = y
        case .click(let n): msg["action"] = "click"; msg["count"] = n
        case .secondaryClick: msg["action"] = "secondaryClick"
        case .dragBegan: msg["action"] = "dragBegan"
        case .dragEnded: msg["action"] = "dragEnded"
        case .swipe(let fingers,let direction): sendShortcutGesture(fingers:fingers,direction:direction);return
        }
        // Presses and the release carry the position the user is looking at;
        // the Mac posts a press only where its real pointer agrees, and answers.
        var checkedPress: Int?
        if trackpadOnlySessionID != nil {
            switch command {
            case .click, .secondaryClick, .dragBegan:
                pointerPressID += 1
                checkedPress = pointerPressID
                msg["feedbackID"] = pointerPressID
            case .dragEnded:
                pointerPresses = pointerPresses.filter { if case .dragBegan = $0.value { return false }; return true }
            default: break
            }
        } else if let session = pointerModel.session {
            let expected: LocalPointerModel.Expectation?
            if let atVideo { expected = pointerModel.expectation(atVideoX: atVideo.x, y: atVideo.y) }   // no fallback
            else { expected = pointerModel.expectation(now: pointerNow) }
            switch command {
            case .click, .secondaryClick, .dragBegan:
                // Not predicting yet (geometry/state pending) or suspended
                // behind stalled acknowledgements: nothing to confirm against.
                guard let expected else { showKeyboardError(PointerNoticeCopy.waiting); return }
                pointerPressID += 1; checkedPress = pointerPressID
                msg["n"] = session; msg["pid"] = pointerPressID
                msg["ex"] = expected.x; msg["ey"] = expected.y; msg["g"] = expected.epoch
            case .dragEnded:
                // Always sent. A hold confirmation arriving after this is ignored.
                pointerPresses = pointerPresses.filter { if case .dragBegan = $0.value { return false }; return true }
                msg["n"] = session
                if let expected { msg["ex"] = expected.x; msg["ey"] = expected.y; msg["g"] = expected.epoch }
            default: break
            }
        }
        if let offset = clockOffsetMs { msg["t"] = nowMs+offset }
        let now = ProcessInfo.processInfo.systemUptime
        if case .move = command,macSupportsShortcutGestures,now-lastProbe >= 0.5 {
            lastProbe = now;probeSequence += 1;probeStart = (probeSequence,now);msg["probe"] = probeSequence
        }
        let accepted = sendControl(msg)
        if case .dragBegan = command, accepted { keyboardPresentation.setPointerPress(.trackpad, down: true) }
        if case .dragEnded = command, keyboardPresentation.pointerHeld {
            keyboardPresentation.setPointerPress(.trackpad, down: false)
        }
        if let move = pointerMove {
            if !accepted, let session = pointerModel.session { pointerModel.discarded(from: move.q, through: move.q, session: session) }
            publishPointer(localTrackpadMove: accepted)
        }
        if let pid = checkedPress {
            // Feedback waits for the Mac's confirmation that it posted the press.
            if accepted {
                pointerPresses[pid] = command
                if pointerPresses.count > 32, let oldest = pointerPresses.keys.min() { pointerPresses.removeValue(forKey: oldest) }
            }
            return
        }
        if let feedback = feedbackState.trackpad(command,accepted:accepted) { inputFeedback?(feedback) }
    }

    private func sendShortcutGesture(fingers:Int,direction:TrackpadSwipeDirection) {
        guard macSupportsShortcutGestures,connected,gestureProfileID != nil || gesturePreferences != nil,
              let shortcut = (gesturePreferences?() ?? TrackpadGesturePreferences.load(scope:gestureProfileID)).shortcut(fingers:fingers,direction:direction) else { return }
        guard pendingGestureID == nil else { gestureStatus = "Wait for the previous gesture to finish.";return }
        gestureSequence += 1
        let request = TrackpadGestureRequest(id:UUID().uuidString,sequence:gestureSequence,fingers:fingers,direction:direction,shortcut:shortcut)
        guard let data = try? JSONEncoder().encode(request),var object = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return }
        object["type"] = "trackpadGesture";pendingGestureID = request.id;gestureStatus = "Sending shortcut…"
        guard sendControl(object) else { pendingGestureID = nil;gestureStatus = "Not connected.";return }
        DispatchQueue.main.asyncAfter(deadline:.now()+2) { [weak self] in
            guard let self,self.pendingGestureID == request.id else { return }
            self.pendingGestureID = nil;self.gestureStatus = "No shortcut confirmation. Check the connection before retrying; it was not resent."
        }
    }

    /// Two-finger scroll: dx/dy in video pixels (natural-scrolling sign).
    func sendScroll(dx: Double, dy: Double) {
        sendControl(["type": "scroll", "dx": dx, "dy": dy])
    }

    /// Apple Pencil stroke/hover. azimuth and altitude are radians.
    /// rotation is always 0 until Apple Pencil Pro barrel roll is wired up.
    func sendPencil(phase: String, x: Double, y: Double,
                    pressure: Double, azimuth: Double, altitude: Double) {
        var msg: [String: Any] = [
            "type": "pencil",
            "phase": phase,
            "x": x, "y": y,
            "pressure": pressure,
            "azimuth": azimuth,
            "altitude": altitude,
            "rotation": 0,   // TODO: UIKit rollAngle once Pencil Pro is available
        ]
        if let offset = clockOffsetMs { msg["t"] = nowMs + offset }
        sendControl(msg)
    }

    func sendProximity(entering: Bool, x: Double, y: Double) {
        sendControl(["type": "proximity", "entering": entering, "x": x, "y": y])
    }

    @discardableResult
    private func sendControl(_ message: [String: Any], on conn: NWConnection? = nil,
                             completion: (() -> Void)? = nil) -> Bool {
        guard let conn = conn ?? connection else { completion?(); return false }
        controlOutboxLock.lock()
        let id = ObjectIdentifier(conn)
        let outbox: InputControlOutbox
        if let existing = controlOutboxes[id] { outbox = existing.writer }
        else {
            // Pending candidates are bounded elsewhere; retire closed sockets
            // without retaining their buffered input into a new session.
            if controlOutboxes.count >= 8 {
                controlOutboxes.values.forEach { $0.writer.invalidate() }; controlOutboxes.removeAll()
            }
            outbox = InputControlOutbox(write: { [weak conn] frame, finished in
                guard let conn else { finished(false); return }
                conn.send(content: frame, completion: .contentProcessed { finished($0 == nil) })
            }, failure: { [weak conn] in
                Log.info("Input send failed or stalled; retiring the connection rather than replaying buffered input")
                conn?.cancel()
            })
            outbox.onDiscard = { [weak self] object in self?.pointerMovesDiscarded(object) }
            controlOutboxes[id] = (conn, outbox)
        }
        controlOutboxLock.unlock()
        return outbox.enqueue(message, completion: completion)
    }

    // MARK: - Socket read + length-prefixed deframing

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.onVideoQueue {
            // A replaced connection's last callback must not touch the
            // session (its EOF used to flip `connected` off for the new one).
            guard conn === self.connection else { return }
            if let data, !data.isEmpty {
                self.lastDataReceived = Date()
                self.bytesThisWindow += data.count
                self.buffer.append(data)
                self.drainFrames()
            }
            if let error {
                Log.info("receive error: \(error)")
                return
            }
            if isComplete {
                Log.info("peer closed connection")
                self.setConnected(false)
                return
            }
            // One receive remains outstanding: do not prefetch unbounded
            // video or let stale callbacks mutate a replacement session.
            self.receive(on: conn)
            }
        }
    }

    /// Far above any keyframe the sender produces (and the 24 KB sprite cap).
    static let maxFrameBytes = 32 << 20
    private func drainFrames() {
        // Cursor-based drain so we only compact the buffer once per batch.
        var cursor = buffer.startIndex
        while buffer.distance(from: cursor, to: buffer.endIndex) >= 4 {
            let len = buffer[cursor..<buffer.index(cursor, offsetBy: 4)]
                .withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard len <= Self.maxFrameBytes else {
                // Anything on the LAN can reach port 9000 before pairing gates
                // it; never buffer toward a multi-gigabyte announced frame.
                Log.info("frame of \(len) bytes exceeds \(Self.maxFrameBytes) — dropping the connection")
                buffer.removeAll()
                if let conn = connection { conn.cancel(); connection = nil; setConnected(false) }
                return
            }
            guard buffer.distance(from: cursor, to: buffer.endIndex) >= 4 + len else { break }
            let start = buffer.index(cursor, offsetBy: 4)
            let end = buffer.index(start, offsetBy: len)
            if !(pairedRemoteMode == .trackpad && connection === pairedConnection) || (len > 0 && buffer[start] == 0x7B) {
                handleAnnexB(Data(buffer[start..<end]))
            }
            cursor = end
        }
        buffer.removeSubrange(buffer.startIndex..<cursor)
    }

    // MARK: - Annex B -> CMSampleBuffer

    private func handleAnnexB(_ data: Data) {
        // Pure JSON payload = control message (pong, cursor sprite etc.).
        // Video frames also begin with '{' (telemetry prefix) but always
        // contain start codes — the null bytes make them unambiguous even
        // against multi-KB JSON (cursor sprites are base64, NUL-free).
        if data.count < 32_768, data.first == UInt8(ascii: "{"), !data.contains(0x00) {
            handleVideoChannelJSON(data)
            return
        }

        // Split on 4-byte start codes (our sender only emits 00 00 00 01).
        // Bytes before the FIRST start code are the telemetry prefix
        // ({"cap":…,"snd":…} stamped by the Mac).
        var nalus: [Data] = []
        var metaPrefix: Data?
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var naluStart: Int? = nil
            var firstSC: Int? = nil
            var i = 0
            while i + 4 <= bytes.count {
                if bytes[i] == 0, bytes[i+1] == 0, bytes[i+2] == 0, bytes[i+3] == 1 {
                    if firstSC == nil { firstSC = i }
                    if let s = naluStart, s < i { nalus.append(Data(bytes[s..<i])) }
                    naluStart = i + 4
                    i += 4
                } else {
                    i += 1
                }
            }
            if let s = naluStart, s < bytes.count { nalus.append(Data(bytes[s...])) }
            if let f = firstSC, f > 0 { metaPrefix = Data(bytes[0..<f]) }
        }

        var captureMs: Double?
        var sendMs: Double?
        if let metaPrefix,
           let meta = try? JSONSerialization.jsonObject(with: metaPrefix) as? [String: Any] {
            captureMs = meta["cap"] as? Double
            sendMs = meta["snd"] as? Double
        }

        var vclNALUs: [Data] = []
        for nalu in nalus {
            guard let first = nalu.first else { continue }
            if streamCodec == "hevc" {
                guard nalu.count >= 2 else { continue }
                switch (first >> 1) & 0x3F {
                case 32:  // VPS
                    if vps != nalu { vps = nalu; formatDesc = nil }
                case 33:  // SPS
                    if sps != nalu { sps = nalu; formatDesc = nil }
                case 34:  // PPS
                    if pps != nalu { pps = nalu; formatDesc = nil }
                case 0...31: vclNALUs.append(nalu)
                default: break  // AUD, SEI, and other non-picture NALUs
                }
            } else {
                switch first & 0x1F {
                case 7:                                  // SPS (stream may change
                    if sps != nalu {                     //  size on rotation)
                        sps = nalu
                        formatDesc = nil
                    }
                case 8:                                  // PPS
                    if pps != nalu {
                        pps = nalu
                        formatDesc = nil
                    }
                case 6: break                            // SEI — skip
                default: vclNALUs.append(nalu)           // slice data
                }
            }
        }
        if formatDesc == nil, let sps, let pps, streamCodec != "hevc" || vps != nil {
            displayLayer.flushAndRemoveImage()   // drop the previous format's last image
            if streamCodec == "hevc", let vps {
                buildHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
            } else if streamCodec == "h264" {
                buildFormatDescription(sps: sps, pps: pps)
            }
        }
        guard !vclNALUs.isEmpty else { return }
        // All slices of one wire frame go into ONE sample buffer.
        enqueueFrame(vclNALUs, captureMs: captureMs, sendMs: sendMs)
    }

    private func buildFormatDescription(sps: Data, pps: Data) {
        sps.withUnsafeBytes { spsBuf in
            pps.withUnsafeBytes { ppsBuf in
                let ptrs: [UnsafePointer<UInt8>] = [
                    spsBuf.bindMemory(to: UInt8.self).baseAddress!,
                    ppsBuf.bindMemory(to: UInt8.self).baseAddress!
                ]
                let sizes = [sps.count, pps.count]
                let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDesc
                )
                if status == noErr, let formatDesc {
                    let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
                    // Colour tags come from the SPS VUI. A BT.709 transfer tag on
                    // desktop content makes the display lift shadows (#322).
                    func tag(_ key: CFString) -> String {
                        (CMFormatDescriptionGetExtension(formatDesc, extensionKey: key) as? String) ?? "-"
                    }
                    Log.info("format description built: \(dims.width)x\(dims.height) "
                        + "primaries=\(tag(kCMFormatDescriptionExtension_ColorPrimaries)) "
                        + "transfer=\(tag(kCMFormatDescriptionExtension_TransferFunction)) "
                        + "matrix=\(tag(kCMFormatDescriptionExtension_YCbCrMatrix))")
                    DispatchQueue.main.async {
                        self.videoSize = CGSize(width: Int(dims.width), height: Int(dims.height))
                    }
                    setStatus("Receiving \(dims.width)×\(dims.height)")
                } else {
                    Log.info("format description FAILED: \(status)")
                }
            }
        }
    }

    private func buildHEVCFormatDescription(vps: Data, sps: Data, pps: Data) {
        vps.withUnsafeBytes { vpsBuf in
            sps.withUnsafeBytes { spsBuf in
                pps.withUnsafeBytes { ppsBuf in
                    let ptrs: [UnsafePointer<UInt8>] = [
                        vpsBuf.bindMemory(to: UInt8.self).baseAddress!,
                        spsBuf.bindMemory(to: UInt8.self).baseAddress!,
                        ppsBuf.bindMemory(to: UInt8.self).baseAddress!,
                    ]
                    let sizes = [vps.count, sps.count, pps.count]
                    let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &formatDesc)
                    if status != noErr { Log.info("HEVC format description FAILED: \(status)") }
                }
            }
        }
        if let formatDesc {
            let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
            Log.info("HEVC format description built: \(dims.width)x\(dims.height)")
            DispatchQueue.main.async {
                self.videoSize = CGSize(width: Int(dims.width), height: Int(dims.height))
            }
            setStatus("Receiving \(dims.width)×\(dims.height)")
        }
    }

    private func enqueueFrame(_ nalus: [Data], captureMs: Double? = nil, sendMs: Double? = nil) {
        guard let formatDesc else { return }
        // Backgrounded linger: hardware decode is off-limits there, so drop
        // frames at the door instead of feeding a failing display layer at
        // frame rate. setRenderingPaused(false) re-syncs with a keyframe.
        if renderingPaused { return }
        framesOnConnection += 1
        if framesOnConnection == 1 {
            updateSwitch { indicator, now in indicator.firstFrame(now: now) }
        }

        // Build one AVCC buffer: each NALU prefixed with 4-byte big-endian length.
        var avcc = Data(capacity: nalus.reduce(0) { $0 + $1.count + 4 })
        for nalu in nalus {
            var len = UInt32(nalu.count).bigEndian
            avcc.append(Data(bytes: &len, count: 4))
            avcc.append(nalu)
        }

        // Allocate a block buffer that OWNS its memory and copy the bytes in —
        // referencing a transient Swift buffer here is a use-after-free.
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,                   // let CoreMedia allocate
                blockLength: avcc.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0,
                dataLength: avcc.count, flags: 0,
                blockBufferOut: &blockBuffer) == noErr,
              let blockBuffer else { return }
        let copyStatus = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!, blockBuffer: blockBuffer,
                offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copyStatus == noErr else { return }

        var sample: CMSampleBuffer?
        var sizeArr = [avcc.count]
        CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &sizeArr,
            sampleBufferOut: &sample)

        guard let sample else { return }
        #if DEBUG
        idleFrameDumper?.push(sample)
        #endif

        if loggedDisplayPath != (useMetalPath && onDecodedFrame != nil) {
            loggedDisplayPath = useMetalPath && onDecodedFrame != nil
            Log.info("display path: metal=\(useMetalPath) sink=\(onDecodedFrame != nil)")
        }
        if useMetalPath, onDecodedFrame != nil {
            decodeAndRender(sample, captureMs: captureMs)
        } else {
            // Display immediately: low latency, no PTS scheduling.
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }

            if displayLayer.status == .failed {
                Log.info("display layer failed (\(String(describing: displayLayer.error))) — flushing")
                decodeFlushes += 1
                displayLayer.flush()
            }
            displayLayer.enqueue(sample)
            deliveredFPS.record(at: CACurrentMediaTime())
        }

        // Per-frame timing for the performance overlay.
        let now = Date()
        if let last = lastFrameAt {
            let ms = now.timeIntervalSince(last) * 1000
            frameIntervals.append(ms)
            if frameIntervals.count > maxSamples { frameIntervals.removeFirst() }
            if ms > 50 { stallsThisWindow += 1 }
        }
        lastFrameAt = now

        // True end-to-end latency: Mac capture timestamp vs our clock mapped
        // onto the Mac's via the ping/pong offset.
        if let captureMs, let sendMs {
            encodeWindow.append(sendMs - captureMs)
            if let offset = clockOffsetMs {
                let e2e = (nowMs + offset) - captureMs
                if e2e > -50, e2e < 5000 {
                    e2eWindow.append(e2e)
                    e2eRing.append(max(e2e, 0))
                    if e2eRing.count > maxSamples { e2eRing.removeFirst() }
                    // On the Metal path the presented handler supplies the
                    // glass-time sample instead (see recordPresented).
                    if !(useMetalPath && liveGlass) {
                        liveSamples.append(max(e2e, 0))
                        reportSamples.append(max(e2e, 0))
                    }
                }
            }
        }

        framesThisWindow += 1
        liveFrames += 1
        liveTick(now)
        let elapsed = now.timeIntervalSince(fpsWindowStart)
        if elapsed >= 1.0 {
            let fps = deliveredFPS.rate(at: CACurrentMediaTime())
            var stats = PerfStats()
            stats.fps = fps
            stats.mbps = Double(bytesThisWindow) * 8 / elapsed / 1_000_000
            stats.samples = frameIntervals
            if !frameIntervals.isEmpty {
                stats.avgFrameMs = frameIntervals.reduce(0, +) / Double(frameIntervals.count)
                stats.maxFrameMs = frameIntervals.max() ?? 0
            }
            stats.stalls = stallsThisWindow
            stats.cursorPerSec = Int(Double(cursorUpdatesThisWindow) / elapsed)
            stats.cursorLost = cursorLostThisWindow
            stats.decodeFlushes = decodeFlushes
            stats.e2eP50 = percentile(e2eWindow, 0.5)
            stats.e2eP95 = percentile(e2eWindow, 0.95)
            stats.encodeP50 = percentile(encodeWindow, 0.5)
            stats.rttMs = lastRttMs
            stats.e2eSamples = e2eRing
            stats.transport = transport
            stats.codec = streamCodec == "hevc" ? "HEVC" : "H.264"
            let medianInterval = percentile(frameIntervals, 0.5)
            stats.hitches = frameIntervals.filter { $0 > medianInterval * 1.5 }.count
            stats.macDrops = macDrops
            stats.macEncDrops = macEncDrops
            stats.macNetDrops = macNetDrops
            stats.macPending = macPending
            stats.inputP50 = macInputP50
            stats.inputP95 = macInputP95
            stats.capFps = macCapFps
            stats.decodeP50 = percentile(decodeWindow, 0.5)
            stats.photonP50 = percentile(photonWindow, 0.5)
            stats.photonP95 = percentile(photonWindow, 0.95)
            framesThisWindow = 0
            bytesThisWindow = 0
            stallsThisWindow = 0
            cursorUpdatesThisWindow = 0
            cursorLostThisWindow = 0
            fpsWindowStart = now

            // ~1 Hz: tell the Mac what this phone actually sees, so its menu
            // bar can show it. Same numbers as the HUD: capture -> display
            // latency (needs the ping/pong clock offset, so `ms` is omitted
            // until that is known) and frames received per second. Older Macs
            // ignore the unknown message type.
            var live: [String: Any] = ["type": WireMessage.live, "fps": fps]
            if !reportSamples.isEmpty {
                live["ms"] = (percentile(reportSamples, 0.5) * 10).rounded() / 10
                live["p95"] = (percentile(reportSamples, 0.95) * 10).rounded() / 10
                live["kind"] = (useMetalPath && liveGlass) ? "glass" : "handoff"
            }
            reportSamples.removeAll(keepingCapacity: true)
            sendControl(live)

            // Every 5s, report the aggregate to the Mac so its log holds the
            // full pipeline picture for offline analysis.
            statsReportCounter += 1
            if statsReportCounter >= 5 {
                statsReportCounter = 0
                controlOutboxLock.lock()
                let writers = controlOutboxes.values.map { $0.writer }
                controlOutboxLock.unlock()
                let inputQueues = writers.map { $0.metricsSnapshot(reset:true) }
                sendControl([
                    "type": "stats",
                    "transport": transport,
                    "fps": fps,
                    "mbps": (stats.mbps * 10).rounded() / 10,
                    "e2e50": stats.e2eP50.rounded(),
                    "e2e95": stats.e2eP95.rounded(),
                    "enc50": stats.encodeP50.rounded(),
                    "rtt": lastRttMs.rounded(),
                    "stalls": stats.stalls,
                    "cur": stats.cursorPerSec,
                    "curLost": stats.cursorLost,
                    "inp50": macInputP50.rounded(),
                    "inp95": macInputP95.rounded(),
                    "inputQueuePeak": inputQueues.map(\.peakPending).max() ?? 0,
                    "inputQueueNow": inputQueues.map(\.pendingNow).reduce(0,+),
                    "inputQueueP95Ms": (inputQueues.map(\.waitP95Ms).max() ?? 0).rounded(),
                    "inputQueueMaxMs": (inputQueues.map(\.maxWaitMs).max() ?? 0).rounded(),
                    "inputEnqueued": inputQueues.map(\.enqueued).reduce(0,+),
                    "inputWrites": inputQueues.map(\.writes).reduce(0,+),
                    "inputMaxStep": (inputQueues.map(\.maxMoveStep).max() ?? 0).rounded(),
                    "inputMerged": inputQueues.map(\.merged).reduce(0,+),
                    "inputStaleDropped": inputQueues.map(\.staleDropped).reduce(0,+),
                    "inputOverflowDropped": inputQueues.map(\.overflowDropped).reduce(0,+),
                    "capFps": macCapFps,
                    "dec50": stats.decodeP50.rounded(),
                    "ph50": stats.photonP50.rounded(),
                    "ph95": stats.photonP95.rounded(),
                    "offsetKnown": clockOffsetMs != nil,
                    // Frame pacing over the last ~120 frames: a "hitch" is a gap
                    // over 1.5x the median, i.e. at least one frame missing from
                    // an otherwise steady cadence (what reads as stutter).
                    "int50": percentile(frameIntervals, 0.5).rounded(),
                    "int95": percentile(frameIntervals, 0.95).rounded(),
                    "hitch": stats.hitches,
                    "codec": stats.codec,
                ])
                e2eWindow.removeAll(keepingCapacity: true)
                encodeWindow.removeAll(keepingCapacity: true)
                decodeWindow.removeAll(keepingCapacity: true)
                photonWindow.removeAll(keepingCapacity: true)
            }

            DispatchQueue.main.async {
                self.fps = fps
                self.perf = stats
                #if os(iOS)
                // The home screen shows the last measured session throughput.
                if stats.mbps > 0 { UserDefaults.standard.set(stats.mbps, forKey: PhoneHomeSnapshot.throughputKey) }
                #endif
            }
        }
    }


    /// Publishes the corner HUD readout every ~250 ms, but only while the HUD
    /// is switched on (cheap early-out otherwise). Runs on the receiver queue.
    private func liveTick(_ now: Date) {
        let dt = now.timeIntervalSince(liveTickStart)
        guard dt >= 0.25 else { return }
        guard UserDefaults.standard.bool(forKey: "showLatencyHUD") else {
            liveSamples.removeAll(keepingCapacity: true)
            liveFrames = 0
            liveTickStart = now
            return
        }
        let fps = deliveredFPS.rate(at: CACurrentMediaTime())
        let tickMs = liveSamples.isEmpty ? nil : percentile(liveSamples, 0.5)
        liveRolling.append(contentsOf: liveSamples)
        if liveRolling.count > 600 { liveRolling.removeFirst(liveRolling.count - 600) }
        liveSamples.removeAll(keepingCapacity: true)
        if let tickMs {
            liveTrend.append(tickMs)
            if liveTrend.count > 60 { liveTrend.removeFirst() }
        }
        let kind = clockOffsetMs == nil ? "" : (useMetalPath && liveGlass ? "glass" : "handoff")
        let p50 = percentile(liveRolling, 0.5), p95 = percentile(liveRolling, 0.95)
        let trend = liveTrend
        liveFrames = 0
        liveTickStart = now
        DispatchQueue.main.async {
            if let tickMs { self.live.latencyMs = tickMs }
            self.live.p50 = p50
            self.live.p95 = p95
            self.live.fps = fps
            self.live.trend = trend
            self.live.kind = kind
        }
    }

    // MARK: - Explicit decode (Metal renderer path)

    private func ensureDecompressionSession() {
        guard let formatDesc else { return }
        if let session = decompressionSession {
            if VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: formatDesc) {
                return
            }
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        // NV12: the decoder's native output — BGRA would add a conversion
        // pass inside VideoToolbox (measured ~7ms); the YUV→RGB happens in
        // the renderer's fragment shader instead (~free).
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: formatDesc, decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session)
        if status != noErr { Log.info("VTDecompressionSessionCreate failed: \(status)") }
        decompressionSession = session
    }

    /// Synchronous hardware decode — the handler runs before this returns,
    /// so blocking in the renderer (nextDrawable) is our frame pacing.
    private func decodeAndRender(_ sample: CMSampleBuffer, captureMs: Double?) {
        ensureDecompressionSession()
        guard let session = decompressionSession else { return }
        let t0 = nowMs
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            if status == noErr, let imageBuffer {
                self.decodeWindow.append(self.nowMs - t0)
                #if targetEnvironment(simulator)
                self.deliveredFPS.record(at: CACurrentMediaTime())
                #endif
                self.onDecodedFrame?(imageBuffer, captureMs)
            } else {
                if self.decodeErrorCount % 60 == 0 {
                    Log.info("decode output error: \(status) imageBuffer=\(imageBuffer != nil)")
                }
                self.decodeErrorCount += 1
                // Joined mid-GOP (e.g. the renderer attached after the
                // connect-time IDR, and periodic keyframes are off) — ask
                // the Mac for a fresh sync point.
                self.requestKeyframeIfNeeded()
            }
        }
        if status != noErr {
            decodeFlushes += 1
            decodeErrorCount += 1
            if decodeErrorCount % 60 == 1 {
                Log.info("decode call error: \(status) (\(decodeErrorCount) total)")
            }
            requestKeyframeIfNeeded()
        }
    }

    private var lastKeyframeRequest = Date.distantPast
    private func requestKeyframeIfNeeded() {
        guard Date().timeIntervalSince(lastKeyframeRequest) > 1 else { return }
        lastKeyframeRequest = Date()
        Log.info("requesting keyframe (decoder needs sync)")
        sendControl(["type": "kf"])
    }

    private func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, Int(Double(sorted.count) * p))
        return sorted[idx]
    }

    // MARK: - Helpers

    private func setStatus(_ text: String) {
        Log.info("status: \(text)")
        DispatchQueue.main.async { self.status = text }
    }

    /// Run `change` on the main thread against the switch tracker, then
    /// publish whatever it decided and schedule the next expiry check.
    private func updateSwitch(_ change: @escaping (inout ConnectionIndicator, Date) -> Void) {
        DispatchQueue.main.async {
            let now = Date()
            change(&self.indicator, now)
            self.publishSwitch(now: now)
        }
    }

    private func publishSwitch(now: Date) {
        indicator.tick(now: now)
        let target = indicator.tracker.target
        switchLock.lock()
        switchHoldingFlag = target != nil
        switchLock.unlock()
        if target != transportSwitch {
            Log.info("transport switch overlay: \(target?.label ?? "off")")
            transportSwitch = target
        }
        let status = ConnectionStatus(phase: indicator.phase, notice: indicator.notice)
        if status != link {
            if status.phase != link.phase { Log.info("connection: \(status.phase.fullLabel)") }
            link = status
        }
        switchWake?.cancel()
        switchWake = nil
        if let wait = indicator.nextWake(now: now) {
            let work = DispatchWorkItem { [weak self] in self?.publishSwitch(now: Date()) }
            switchWake = work
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        }
    }

    #if DEBUG
    /// Simulator UI harness (DEBUG builds only): drives the real
    /// `ConnectionIndicator` through a scripted event sequence with no
    /// sockets, so the stats, Settings and notice can be inspected. It
    /// proves the UI follows the indicator, not that real USB/Wi-Fi does.
    /// `steps` stops the script after that many events to freeze a state.
    func debugRunLinkScenario(_ name: String, steps: Int?, panel: CGSize) {
        enum Step { case adopt(StreamTransport?), ready(StreamTransport), frame, lost, announce(TransportSwitchTracker.Target) }
        let usb: [(Double, Step)] = [(0, .adopt(.usb)), (0, .ready(.usb)), (0.1, .frame)]
        let wifi: [(Double, Step)] = [(0, .adopt(nil)), (0, .ready(.wifi)), (0.1, .frame)]
        let script: [(Double, Step)]
        switch name {
        case "usb": script = usb
        case "wifi": script = wifi
        case "unplug": script = usb + [(2, .lost), (4, .adopt(nil)), (4, .ready(.wifi)), (6, .frame)]
        case "plugin": script = wifi + [(2, .announce(.usb)), (2.3, .lost), (4, .adopt(.usb)), (4, .ready(.usb)), (5, .frame)]
        case "nowifi": script = usb + [(2, .lost)]
        case "usbfail": script = wifi + [(2, .announce(.usb)), (2.3, .lost), (7, .adopt(nil)), (7, .ready(.wifi)), (8, .frame)]
        default: return
        }
        debugOffline = true
        let limited = steps.map { Array(script.prefix($0)) } ?? script
        Log.info("DEBUG link scenario \(name), \(limited.count) steps")
        DispatchQueue.main.async {
            self.videoSize = panel
            self.perf.codec = "HEVC"
        }
        for (delay, step) in limited {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                let now = Date()
                switch step {
                case .adopt(let t): self.indicator.linkAdopted(t, now: now)
                case .ready(let t): self.indicator.linkReady(t, now: now); self.connected = true
                case .frame: self.indicator.firstFrame(now: now)
                case .lost:
                    self.indicator.linkLost(hadFrames: true, deliberate: false, now: now)
                    self.connected = false
                case .announce(let target): self.indicator.announced(target, now: now)
                }
                self.publishSwitch(now: now)
                if case .ready(let t) = step { self.perf.transport = t == .usb ? "USB" : "WiFi" }
            }
        }
    }
    #endif

    /// `deliberate` marks a close this side chose (sleep, quit): never an unplug.
    private func setConnected(_ value: Bool, deliberate: Bool = false) {
        if !value {
            #if os(iOS)
            phoneAudio.reset()
            phoneClipboardConsent = nil
            #endif
            endPointerSession()
            fileTransferOffered = false
            fileQueue.async { self.endFileTransfer("The connection to the Mac ended. Try again once it’s back.") }
            let hadFrames = framesOnConnection > 0
            framesOnConnection = 0
            updateSwitch { indicator, now in
                indicator.linkLost(hadFrames: hadFrames, deliberate: deliberate, now: now)
            }
        }
        DispatchQueue.main.async {
            self.connected = value
            if !value {
                self.trackpadOnlySessionID = nil
                self.pointerPresses.removeAll()
                self.macProtocolVersion = WireProtocol.assumedWhenAbsent
                self.macSupportsTrackpad = false
                self.macSupportsShortcutGestures = false;self.pendingGestureID = nil;self.probeStart = nil
                self.macSupportsFileTransfer = false
                self.feedbackState.reset();self.timingSamples.removeAll();self.trackpadTimingSummary = "No input timing samples yet"
                self.resetPhoneKeyboardSession(); self.resetPhoneArrangementSession(); self.resetDisplayViewSession()
            }
        }
        if !value { setStatus("Ready to connect") }
        else {
            setStatus("Connected")
            // Remember the first ever successful connection to a Mac so the
            // first-run onboarding hint never reappears (issue #49).
            if !UserDefaults.standard.bool(forKey: "hasConnectedBefore") {
                UserDefaults.standard.set(true, forKey: "hasConnectedBefore")
            }
        }
    }
}

/// `hello.panel` (PROTOCOL.md 6.7): facts about the panel in its current
/// orientation. The sender decides the desktop from them.
struct PanelAnnouncement: Equatable, CustomStringConvertible {
    /// Physical pixels shown 1:1 (minus any strip never shown, like a notch).
    let pixelsWide: Int
    let pixelsHigh: Int
    /// Real backing scale; may be fractional.
    let scale: Double
    /// The desktop size a Mac receiver currently runs; nil elsewhere.
    var pointsWide: Int? = nil
    var pointsHigh: Int? = nil

    var json: [String: Any] {
        var panel: [String: Any] = ["pixelsWide": pixelsWide, "pixelsHigh": pixelsHigh,
                                    "scale": scale]
        if let pointsWide, let pointsHigh {
            panel["pointsWide"] = pointsWide
            panel["pointsHigh"] = pointsHigh
        }
        return panel
    }

    var description: String {
        "\(pixelsWide)x\(pixelsHigh) @\(scale)"
            + (pointsWide.map { " points \($0)x\(pointsHigh ?? 0)" } ?? "")
    }
}
