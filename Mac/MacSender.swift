// MacSender — captures a display, H.264-encodes it, streams it to the phone.
//
// Milestone 1 (mirror):  capture the main display.
// Milestone 2 (extend):  create a CGVirtualDisplay sized to the phone panel
//                        (announced by the phone in a "hello" message) and
//                        capture that — macOS gains a true second monitor.
//
// Pipeline:  ScreenCaptureKit -> VideoToolbox (H.264) -> framed TCP
// Roles: the PHONE listens, the MAC connects (required for usbmux/USB).
//
// Wire protocol, Mac -> phone:   [4-byte big-endian length][Annex B payload]
//   (keyframes prefixed with SPS+PPS, NALUs delimited by 00 00 00 01)
// Wire protocol, phone -> Mac:   [4-byte big-endian length][JSON message]
//   e.g. {"type":"hello","pixelsWide":2556,"pixelsHigh":1179,"scale":3}

import ScreenCaptureKit
import VideoToolbox
import Network
import CoreMedia
import AppKit
import IOKit.pwr_mgt

enum CaptureMode: String {
    case mirror   // main display (Milestone 1)
    case extend   // virtual display (Milestone 2)
    /// Remote Control: view/control the Mac's EXISTING monitors over an
    /// authenticated internet transport. Never creates a virtual display.
    case remote
}

/// How the sender reaches the receiver. Reconnects re-dial from scratch, so
/// a USB device that was replugged (new usbmuxd DeviceID) is found again.
enum SenderTransport {
    case tcp(NWEndpoint)                   // WiFi (Bonjour) or -host/-port override
    case usb(udid: String?, port: UInt16)  // native usbmuxd dial; nil = first device
    case accessory(serial: String)         // Android over USB in accessory mode (AOA)
}

@available(macOS 14.0, *)
final class MacSender: NSObject, SCStreamOutput, SCStreamDelegate {

    // Status surfaced to the UI (updated on main thread).
    @MainActor var onStatus: ((String) -> Void)?
    @MainActor var onStats: ((Int, Double) -> Void)?   // framesSent, mbps
    // ~1 Hz latency + FPS the receiver measured (the `live` control message).
    @MainActor var onLiveStats: ((LiveStats) -> Void)?
    // Fired when a previously connected device stays gone past the grace
    // period — the controller ends the session (capture, virtual display,
    // recording indicator all torn down) instead of dialing forever or
    // silently coming back over a different transport.
    @MainActor var onDisconnected: (() -> Void)?
    // Fired when the receiver announces its device locked. The controller
    // ends this session — an invisible display strands the cursor — and
    // starts a fresh one that waits for the wake.
    @MainActor var onPeerSleeping: (() -> Void)?
    // Fired when the receiver announces the app is quitting: deliberate,
    // so the controller ends the session without arming a reconnect.
    // `cableHold`: the user disconnected on the phone and wants the cable
    // left alone until they choose it again (PROTOCOL.md 6.1).
    @MainActor var onPeerClosed: ((_ cableHold: Bool) -> Void)?
    // Fired once a TCP connection is live, with whether it runs over a
    // wired path (Thunderbolt Bridge / Ethernet) rather than WiFi — the UI
    // labels the row so the user can see the cable is actually in use.
    @MainActor var onTransportPath: ((_ wired: Bool) -> Void)?
    // Fired on every hello — carries the receiver's install id so the
    // controller can deduplicate USB/WiFi sessions to the same device.
    @MainActor var onHello: ((PhoneInfo) -> Void)?
    @MainActor var onRemoteStreamEstablished: ((NWEndpoint.Port) -> Void)?
    // Fired when the user stopped the capture from the system UI (menu-bar
    // recording indicator / "Stop Extending"). The controller disconnects
    // the session — teardown plus auto-connect opt-out — so the app honors
    // the stop instead of fighting it.
    @MainActor var onCaptureStoppedByUser: (() -> Void)?
    /// Remote Control: capture ended for any other reason. Remote mode never
    /// self-recovers capture behind the user's back; the session ends instead.
    @MainActor var onRemoteCaptureEnded: ((String) -> Void)?
    // Fired when the device's display identity had to be abandoned (macOS
    // saved hostile state for it — see setupExtend) and a bumped identity
    // came online instead: carries the validated TOTAL offset from the
    // device's base identity, for the controller to store as-is. Absolute,
    // not a delta — repeated bumps in one session must not accumulate into
    // an offset nothing ever validated.
    @MainActor var onDisplayIdentityBumped: ((UInt32) -> Void)?

    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var connection: NWConnection?
    private var virtualDisplay: VirtualDisplay?
    private let queue = DispatchQueue(label: "sender.video")
    private let startCode: [UInt8] = [0, 0, 0, 1]

    // The dial target. Written on `queue` only (after init): the controller
    // can migrate a live session between transports via switchTransport.
    private var transport: SenderTransport
    /// The device's resolved name, for status text and the virtual display.
    /// Renaming updates it without touching the stream (`setDisplayName`);
    /// the virtual display takes the name current when it is created.
    private let nameLock = NSLock()
    private var currentEndpointName: String
    private var endpointName: String {
        nameLock.lock(); defer { nameLock.unlock() }
        return currentEndpointName
    }
    /// Resolves the device's name from its hello (thread-safe; called on the
    /// sender queue right before the virtual display is created).
    var displayNameResolver: (@Sendable (PhoneInfo) -> String?)?

    func setDisplayName(_ name: String) {
        nameLock.lock(); defer { nameLock.unlock() }
        currentEndpointName = name
    }
    private let mode: CaptureMode
    private var selectedQuality: StreamQuality
    private var quality: StreamQuality {
        pipelineLock.lock(); defer { pipelineLock.unlock() }
        return selectedQuality
    }
    private var peerIdentity: PeerIdentityGate
    private var switchingTransport = false
    @MainActor var onTransportReady: ((Bool) -> Void)?
    @MainActor var onTransportUnavailable: (() -> Void)?
    @MainActor var onIdentityMismatch: (() -> Void)?
    @MainActor var onUSBUnavailable: (() -> Void)?
    // Stable per-device serial for the virtual display, so macOS can tell
    // multiple SideExtend monitors apart and persist their arrangement.
    private let displaySerial: UInt32
    // How far this device's identity has already moved off its base serial
    // and productID (identities macOS saved hostile state for are abandoned
    // permanently — see setupExtend). Advanced in-session when a fallback
    // identity is validated, so a rotation rebuild doesn't re-probe the
    // poisoned one.
    private var baseIdentityOffset: UInt32

    // ── Encoder parallelism limiter ─────────────────────────────────────────
    //
    // VTCompressionSessionEncodeFrame returns immediately; the hardware H.264
    // encoder runs asynchronously. If ScreenCaptureKit delivers the next frame
    // before the previous encode callback fires, VideoToolbox will run multiple
    // encodes in parallel inside the same session.
    //
    // Capping pendingEncodes at 1 enforces "latest frame wins" on the encoder:
    // skip captures while an encode is in flight (enc drops), then feed the next
    // fresh buffer when the callback clears the slot. The reference chain stays
    // valid (pre-encode skip → normal P-frame n→n+2); we do NOT force keyframes
    // on enc drops. Same for both codecs: measured on an M5 Pro, a second slot
    // buys frames only below 5K and roughly doubles p95 latency, at 5K it buys
    // none (research/hevc-m5-2026-09-29).
    private var pendingEncodes = 0
    private var maxPendingEncodes: Int {
        #if DEBUG
        let override = UserDefaults.standard.integer(forKey: "maxPendingEncodes")
        if override > 0 { return override }   // A/B knob: -maxPendingEncodes N
        #endif
        return 1
    }

    // ── Outstanding send backpressure (maxPendingSends = 3) ──────────────────
    //
    // pendingSends counts frames still waiting for the local network stack's
    // send completion. The remote loopback/splice/relay can have more bytes
    // waiting downstream, so remote bitrate tuning also uses phone frame-age reports.
    //
    // When pendingSends hits the cap we skip the capture before encode (net
    // drops). Same drop point as enc drops, but means “TCP send queue full”, not
    // “encoder busy” — split counters (enc↓ vs net↓) so the HUD shows which
    // bottleneck fired. Never encode-then-discard: dropping here avoids wasting
    // VT work on frames that would only add latency.
    private var pendingSends = 0
    // SideExtend: 1 over USB (a cable never needs a pipeline to keep busy,
    // and a queued frame is only added latency), 3 elsewhere. Read under
    // `pipelineLock`; written by `applyTransportTuning()`.
    private var maxPendingSends = 3
    // ScreenCaptureKit's minimum queueDepth is 3 (it throws below that); one
    // buffer is held for keyframe replay and one is in the encoder, so 3 is
    // the floor that does not starve capture. Non-USB keeps upstream's 8.
    private var captureQueueDepth: Int {
        if remoteWireMode != nil { return 3 }
        if case .usb = transport {
            let override = UserDefaults.standard.integer(forKey: "captureQueueDepth")
            return override > 0 ? min(max(override, 3), 8) : 3
        }
        return 8
    }

    private var transportLabel: String {
        switch transport {
        case .tcp: return "tcp"
        case .usb: return "usb"
        case .accessory: return "accessory"
        }
    }

    /// Per-transport latency tuning. Call on `queue` (and from init).
    private func applyTransportTuning() {
        var pending = remoteWireMode != nil ? 2 : 3
        if case .usb = transport {
            let override = UserDefaults.standard.integer(forKey: "usbMaxPendingSends")
            pending = override > 0 ? min(override, 3) : 1
        }
        pipelineLock.lock()
        maxPendingSends = pending
        pipelineLock.unlock()
        Log.info("pipeline tuning: maxPendingSends=\(pending) captureQueueDepth=\(captureQueueDepth)")
    }
    private let pipelineLock = NSLock()
    private var dropsEncThisWindow = 0
    private var dropsNetThisWindow = 0
    private var dropsEncTotal = 0
    private var dropsNetTotal = 0
    private var needsKeyframe = true
    private var connectionReady = false
    // Queue-confined. A reconnect can land on a different receiver app at the
    // same address (e.g. an H.264-only release build): until this connection's
    // hello offers HEVC, an HEVC stream is neither announced nor sent to it.
    private var helloSeenOnConnection = false
    private var peerAcceptsActiveCodec: Bool {
        guard activeStreamConfigurationSnapshot?.codec == VideoStreamConfiguration.hevcCodec
        else { return true }
        return helloSeenOnConnection && lastHello?.videoCaps?.contains(where: {
            $0.codec.lowercased() == VideoStreamConfiguration.hevcCodec }) == true
    }
    private var stopped = false
    /// Set immediately when macOS reports the screen locked; blocks all remote
    /// input and halts capture until unlocked. Never unlocks or bypasses macOS.
    private var sessionLocked = false
    // The liveness monitors are self-rescheduling chains guarded only by
    // `stopped`; arm them at most once per instance so a double start() can't
    // stack parallel loops (the failure mode behind #75). Mirrors the
    // `monitorsStarted` guard the iOS PhoneReceiver already uses.
    private var monitorsStarted = false

    // Disconnect detection: before the first connection we dial patiently
    // (the user may start the Mac side first); once connected, a device that
    // stays gone past the grace ends the session via onDisconnected.
    private var everConnected = false
    private var disconnectedSince: Date?
    // A redial over accessory mode resets the device, waits for it twice and
    // relaunches the app: 5-7 s on a Pixel, so it gets more room.
    private var disconnectGraceSeconds: TimeInterval {
        if remoteWireMode != nil { return RemoteAccess.reconnectTimeout + 5 }
        if case .accessory = transport { return 20 }
        return 10
    }

    private var lastHello: PhoneInfo?
    private var helloContinuation: CheckedContinuation<PhoneInfo, Error>?
    private let arrangementLease = KeyboardSessionGuard()
    @MainActor private var arrangementApplying = false
    private var arrangementTimer: DispatchSourceTimer?
    private var arrangementSession = UUID()
    private var arrangementPollInFlight = false
    private var lastArrangementReport: PhoneArrangementReport?
    @MainActor private var phoneArrangementController: PhoneArrangementController?
    private let keyboardFocus = KeyboardFocusMonitor()
    private let keyboardQueue = DispatchQueue(label:"DuoDisplay.keyboard-focus",qos:.userInitiated)
    private let keyboardSession = KeyboardSessionGuard()
    private var keyboardSampleInFlight = false
    private var keyboardAdmission = KeyboardAdmission()
    private var gestureAdmission = TrackpadGestureAdmission()
    private var macActionAdmission = MacActionAdmission()
    private var systemKeyAdmission = MacSystemKeyAdmission()
    private var hardwareAdmission = HardwareInputAdmission()
    /// Runs on `queue` while the phone's keyboard or mouse holds anything.
    private var hardwareWatchdog: DispatchSourceTimer?
    private var appLaunchAdmission = MacAppLaunchAdmission()
    /// Queue-confined. The Dock apps offered on this connection: the launch
    /// allowlist. Offered once per connection.
    private var offeredMacApps: Set<String> = []
    private var macAppsOffered = false
    private var directTypingIntent = PointerTypingIntent()
    private var keyboardTimer: DispatchSourceTimer?
    private var lastKeyboardFocus: KeyboardFocusReport?
    private var inputInjector: InputInjector? {
        didSet {
            oldValue?.releaseAll()
            inputInjector?.onWindowRefused = { [weak self] in self?.windowControlRefused() }
            viewLock.lock(); followInjector = inputInjector; let mapping = viewMappingLocked; viewLock.unlock()
            if mapping.displayID != 0 { inputInjector?.setView(mapping) }
        }
    }

    // Liveness: both sides ping every 2s; if nothing arrives for 5s the link
    // is half-open (e.g. usbmuxd accepted but the device is gone) — reconnect.
    private var lastReceived = Date()

    // Session created after the receiver went to sleep: it refuses
    // connections until its screen is back, so dial failures mean "asleep",
    // not "app closed" — surface that instead of the usual hints. Cleared by
    // the first successful connection.
    private var awaitingWake: Bool

    // A capture that keeps dying is not coming back on its own (capture
    // authorization revoked, or saved display state blocks the identity) —
    // retrying forever spams WindowServer with create/destroy cycles and,
    // after a user-initiated stop, amounts to defying the user. Counted per
    // failed recovery round, reset by a capture that comes back up. On
    // `queue`.
    private var captureRecoveryFailures = 0
    private let maxCaptureRecoveryFailures = 5
    // Display sleep and screen lock make every recovery attempt fail until
    // the user is back, so rounds are deferred instead of spent on them —
    // otherwise any sleep longer than the budget ends the session. Set while
    // deferring so the wait logs once. On `queue`.
    private var waitingForConsole = false
    // The one pending recovery tick, cancelled and replaced on every arm so
    // a stream dying while a round is in flight can't leave two chains
    // running (both would fire on unlock and race `startCapture`, orphaning
    // an SCStream). A tick that finds a round in flight leaves re-arming to
    // that round. On `queue`.
    private var captureRecoveryWork: DispatchWorkItem?
    private var captureRecoveryInFlight = false

    // Consecutive actively-refused dials on a previously connected session.
    // Refusal is unambiguous: the device is reachable but nothing listens,
    // so the app was quit (a suspended app's kernel still accepts, and a
    // network blip times out instead of refusing). Three in a row (~3s)
    // ends the session early; the full 10s grace stays reserved for the
    // ambiguous failure kinds.
    private var consecutiveRefusals = 0
    private let refusalsBeforeGivingUp = 3
    private var dropsTotal: Int { dropsEncTotal + dropsNetTotal }

    // Local cursor echo: a cursor baked into the video carries the full
    // capture→encode→stream→display latency (~30ms perceived). Instead we
    // hide it from capture and stream its position on the control channel —
    // the phone draws it locally on the ~2ms path the touches use.
    // Escape hatch: `defaults write com.peetzweg.opensidecar.mac localCursor -bool false`.
    private let prefersLocalCursor = UserDefaults.standard.object(forKey: "localCursor") == nil
        || UserDefaults.standard.bool(forKey: "localCursor")
    private let phoneOptionsLock = NSLock()
    private var acceptedPhoneOptions: PhoneStreamingOptions?
    private var phoneOptions: PhoneStreamingOptions? { phoneOptionsLock.withLock { acceptedPhoneOptions } }
    private var localCursor: Bool { prefersLocalCursor && phoneOptions?.capturePointer != true }
    private let phoneAudioEncoder = PhoneAudioEncoder()
    private var audioSendID: UUID?
    private var congestionUntil: TimeInterval = 0
    private var remoteClipboardConsent = false  // sender queue
    @MainActor private var clipboardConnection: ObjectIdentifier?
    @MainActor private var clipboardChangeCount: Int?
    // Send to Mac (Shared/FileTransfer.swift). Sender queue; one transfer,
    // bound to the connection it started on and reset whenever that ends.
    private let fileHost = FileTransferHost(destination: {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    })
    // Cursor sampling must not share ScreenCaptureKit's serial callback queue:
    // a 4K encode submission can otherwise delay the next poll long before the
    // dedicated UDP channel gets a chance to help. Sampling lives here; only
    // confirmed UDP positions leave directly from this queue, independent of
    // capture, encoding, and TCP video delivery.
    private let cursorQueue = DispatchQueue(label: "sender.cursor", qos: .userInteractive)
    private var cursorTimer: DispatchSourceTimer?
    private var cursorImageTimer: DispatchSourceTimer?
    // Cable upgrade (PROTOCOL.md 6.4): while a WiFi session runs, probe the
    // receiver's advertised addresses over non-WiFi paths and migrate the
    // session the moment one answers — the Mac-to-Mac analogue of the
    // iPhone's WiFi→USB transport switch. All confined to `queue`.
    private var upgradeTimer: DispatchSourceTimer?
    private var upgradeProbes: [NWConnection] = []
    private var probeRoundGeneration = 0
    private var lastLoggedCandidates: [String] = []
    private var peerAddrs: [String] = []
    // The Mac-to-Mac USB link takes ~25-30s to negotiate, and either side
    // can finish last. Peer-side lateness arrives as a re-hello; this
    // monitor catches OUR side coming up, so a probe fires the moment the
    // local interface is routable instead of up to 10s later.
    private var wiredPathMonitor: NWPathMonitor?
    // Probing is gated on this, not on wired-ness: the upgrade exists to get
    // OFF WiFi, and any non-WiFi path (bridge, USB-C link, even loopback)
    // is already as good as a probe could find — re-probing there would
    // migrate in a circle.
    private var currentPathUsesWiFi = false
    // Set while the live session rides the direct cable link (USB-C /
    // Thunderbolt host-to-host to a Mac receiver, link-local addressed).
    // Losing that link is treated as intent — see linkDied(). A merely-
    // wired path (a docked Mac on Ethernet streaming to a phone on WiFi)
    // must NOT count: silence there is a backgrounded receiver or the
    // phone's radio, and undocking should fall back to WiFi like it always
    // has. Computed by refreshDirectLinkClassification, cleared the moment
    // the session decides to redial (scheduleReconnect/switchTransport):
    // dial-phase failures take the grace/refusal rules, never this exit.
    private var currentPathDirectLink = false
    private var lastCursorSent: (x: Double, y: Double, visible: Bool) = (-1, -1, false)
    private var lastCursorPNGHash = 0
    // Cursor side channel (UDP, WiFi only): positions queue behind video
    // frames on the shared TCP socket and stutter under head-of-line
    // blocking. Opened when hello advertises cursorPort; while ready,
    // pollCursorPosition sends there instead. Sprites stay on TCP (up to
    // 24 KB, must arrive intact). Network state lives on `queue`; position
    // sampling, sequencing, and `lastCursorSent` live on `cursorQueue`.
    // The lock only publishes UDP readiness across those two queues.
    private let cursorNetworkLock = NSLock()
    private var cursorConnection: NWConnection?
    private var cursorChannelPort: NWEndpoint.Port?
    // Connection generation that negotiated `cursorConnection`. Protected by
    // `cursorNetworkLock` with the socket so an old cursorQueue sample cannot
    // resume after reconnect and adopt the new session's UDP flow.
    private var cursorConnectionGeneration: UInt64 = 0
    // True once the receiver acked a datagram (cursorAck). Until then every
    // position also rides TCP: UDP .ready proves only a local route, and a
    // silently firewalled port must not eat the cursor. Duplicates are
    // harmless — both paths carry the same sequence and the receiver drops
    // whatever is not newer.
    private var cursorChannelConfirmed = false
    private var cursorConnectionReady = false
    private var cursorSeq: UInt64 = 0
    // The TCP fallback crosses from `cursorQueue` to the sender `queue`.
    // Carry the session that owned the sample so a position queued just before
    // reconnect cannot adopt the fresh socket with its old, high sequence.
    // Only touched on `cursorQueue`.
    private var cursorSessionGeneration: UInt64 = 0
    private var captureDisplayID: CGDirectDisplayID = 0
    // Acknowledged phone-rendered pointer (PROTOCOL.md "Phone-rendered
    // pointer"). Session, epochs and acknowledgements live on `queue`, the same
    // serial queue that handles every trackpad message, so the acknowledged
    // sequence and the ledger position read after it describe the same moves.
    // Only the "live" flag crosses to `cursorQueue` (under cursorNetworkLock):
    // while live, the poll stops the legacy `cursor` echo and asks `queue` to
    // publish authenticated state instead.
    private lazy var pointerFeedback = PointerFeedbackCoordinator(
        send: { [weak self] object in self?.sendKeyboardObject(object) },
        view: { [weak self] in
            guard let self else { return nil }
            let current = self.viewMappingSnapshot
            let mapping = current.displayID != 0 ? current : DisplayViewMapping(displayID: self.captureDisplayID)
            guard mapping.displayID != 0 else { return nil }
            let bounds = mapping.bounds(display: CGDisplayBounds)
            guard bounds.width > 0, bounds.height > 0 else { return nil }
            return (bounds, mapping.content)
        })
    private var pointerFeedbackLive = false   // cursorNetworkLock
    private var pointerPollKey: (x: CGFloat, y: CGFloat, view: DisplayViewMapping)?   // cursorQueue
    private var pointerPollTick = 0   // cursorQueue
    /// Only touched on `queue` (the SCK sample queue).
    private var captureSourceCheck = CaptureSourceCheck()

    // MARK: Display viewing state (Shared/DisplayViewing.swift)
    // Queue-confined (`queue`) unless marked otherwise.
    private let viewLock = NSLock()
    /// viewLock: read by the cursor poll, Follow Mouse and input paths.
    private var viewMappingLocked = DisplayViewMapping(displayID: 0)
    /// viewLock: display frames for Follow Mouse hit-testing.
    private var viewFollowFramesLocked: [(id: CGDirectDisplayID, frame: CGRect)] = []
    /// viewLock: the live injector, read from `cursorQueue`.
    private weak var followInjector: InputInjector?
    private var viewOwnID: CGDirectDisplayID = 0
    private var streamReferenceDisplayID: CGDirectDisplayID = 0
    private var viewVideoSize = CGSize.zero
    private var viewedSize = CGSize.zero
    private var viewDisplays: [DisplayViewDescriptor] = []
    private var viewTokens: [String: CGDirectDisplayID] = [:]
    private var viewSCDisplays: [CGDirectDisplayID: SCDisplay] = [:]
    private var viewFollow = false
    private var viewManualTarget: String?
    private var viewSwitchGeneration: UInt64 = 0
    private var viewSwitching = false
    private var viewSwitchTarget: ViewSource?
    private var viewSwitchChangedMode = false
    private var viewSequencer = ViewSourceSequencer<ViewSource>(confirmed: .display(0))
    private var viewGate = SourceConfirmationGate()
    private var viewPendingMapping: DisplayViewMapping?
    /// Single-window viewing: the shown (or pending) window as the phone sees it.
    private var viewWindow: WindowViewDescriptor?
    private var viewWindowUnavailable = false
    private var viewPendingWindow: WindowViewDescriptor?
    private var viewWindowWatch: DispatchSourceTimer?
    private var viewWindowStateQueued = false
    private var windowListSeq = 0
    private var lastWindowListRequest = -Double.infinity
    private var lastWindowPreviewRequest = -Double.infinity
    private var windowListTask: Task<Void, Never>?
    private var lastWindowRaise = -Double.infinity
    private var viewPendingStarted = 0.0
    private var viewNotice: String?
    private var viewStateSeq = 0
    private var viewListRefreshing = false
    private var viewListRefreshAgain = false
    /// cursorQueue only.
    private var followTimer: DispatchSourceTimer?
    private var followArbiter = FollowMouseArbiter()
    /// `queue` only: an explicit display pick centres the pointer once.
    private var pointerCentering = ManualPointerCentering()
    /// Main thread only.
    private var displayReconfigObserver: DisplayReconfigObserver?
    /// Remote Control: keeps displays awake so capture continues (released in stop()).
    private var remoteAwakeAssertion: IOPMAssertionID = 0
    private let remoteDisplayModes = RemoteDisplayModeLease()
    /// Remote Control desktop in the phone's shape (`usesPhoneDesktop`).
    private let phoneDesktop: PhoneDesktopLease
    @MainActor var onPhoneDesktopChange: ((Bool) -> Void)?
    /// Remote Control: the phone asked to turn the Privacy Screen on/off.
    @MainActor var onPrivacyRequest: ((Bool) -> Void)?
    /// #391 re-attaches this session. If a fresh stream is misbound too,
    /// restarting forever is worse than a wrong picture: stop checking.
    private var wrongDisplayReattaches = 0
    private let maxWrongDisplayReattaches = 3
    // ScreenCaptureKit and VideoToolbox finish work asynchronously. During a
    // rotation, an old capture callback or a late encoder completion must not
    // put a frame from the retired display onto this device's new socket.
    // Bumped on `queue` but read from the SCK sample queue and the VideoToolbox
    // callback queue, so it lives under `pipelineLock` like the other counters
    // those callbacks touch — read it via `captureGenerationNow`.
    private var captureGeneration: UInt64 = 0
    private var captureGenerationNow: UInt64 {
        pipelineLock.lock()
        defer { pipelineLock.unlock() }
        return captureGeneration
    }

    // Input latency: touches arrive stamped in our clock (the phone applies
    // its sync offset); delta to now = network + deframe + dispatch.
    private var inputLatencies: [Double] = []
    // Per-window aggregate performance only; never retain touch locations/text.
    private var trackpadMovesReceived = 0, trackpadMovesStale = 0
    private var trackpadLastMoveAt: Double?
    private var trackpadArrivalGaps: [Double] = [], trackpadHandlerTimes: [Double] = []
    private var trackpadArrivalMax = 0.0, trackpadHandlerMax = 0.0
    private let inputQueueProbe = InputQueueDelayProbe()
    private var inputQueueProbeTimer: DispatchSourceTimer?
    private let cursorPollTimingLock = NSLock()
    private var cursorPollCount = 0, cursorPollOver8Ms = 0
    private var cursorPollMaxMs = 0.0, cursorQueryMaxMs = 0.0
    private func cursorPollTimingSummary() -> String {
        cursorPollTimingLock.lock(); defer { cursorPollTimingLock.unlock() }
        let summary = String(format:" cursorPolls=%d cursorPollMax=%.1fms cursorQueryMax=%.1fms cursorPollOver8=%d",
                             cursorPollCount,cursorPollMaxMs,cursorQueryMaxMs,cursorPollOver8Ms)
        cursorPollCount = 0; cursorPollOver8Ms = 0; cursorPollMaxMs = 0; cursorQueryMaxMs = 0
        return summary
    }
    private func startInputQueueProbe() {
        inputQueueProbeTimer?.cancel(); inputQueueProbe.invalidate()
        let timer = DispatchSource.makeTimerSource(queue:DispatchQueue.global(qos:.utility))
        timer.schedule(deadline:.now()+0.02,repeating:.milliseconds(20),leeway:.milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.inputQueueProbe.sample { marker in self.queue.async(execute:marker) }
        }
        inputQueueProbeTimer = timer; timer.resume()
    }
    private func trackpadTimingSummary() -> String {
        func p95(_ samples: [Double]) -> Double {
            let values = samples.sorted()
            return values.isEmpty ? 0 : values[min(values.count-1,Int(Double(values.count)*0.95))]
        }
        let readback = inputInjector?.pointerReadbackMetrics() ?? RelativePointerLedger.Metrics()
        let queueDelay = inputQueueProbe.snapshot(reset:true)
        let result = String(format:"trackpad moves=%d stale=%d arrival95=%.1fms handler95=%.1fms arrivalMax=%.1fms handlerMax=%.1fms queueMax=%.1fms queueOver16=%d queueSamples=%d readbackAmbiguous=%d readbackUnmatched=%d readbackExpired=%d",
            trackpadMovesReceived,trackpadMovesStale,p95(trackpadArrivalGaps),p95(trackpadHandlerTimes),
            trackpadArrivalMax,trackpadHandlerMax,queueDelay.maximumMs,queueDelay.over16Ms,queueDelay.samples,
            readback.ambiguousReadbacks,readback.unmatchedReadbacks,readback.expiredTargets)
        trackpadArrivalMax = 0; trackpadHandlerMax = 0
        trackpadMovesReceived = 0;trackpadMovesStale = 0
        trackpadArrivalGaps.removeAll(keepingCapacity:true);trackpadHandlerTimes.removeAll(keepingCapacity:true)
        return result + cursorPollTimingSummary()
    }
    // These policies bound noisy paths while retaining an explicit record when
    // details were suppressed. Unknown types and unparseable messages live on
    // `queue` with the rest of the control-connection state; encoder failures
    // are guarded by `pipelineLock` with the other pipeline counters.
    private var unknownTypeLogPolicy = UnknownControlTypeLogPolicy()
    // Encode failures repeat every frame once the session goes bad; throttle
    // the log to one line a second and carry the count.
    private var encodeFailureLogPolicy = ThrottledLogPolicy<OSStatus>()
    // Same for the encoder output callback rejecting a frame; separate policy
    // so "submit failed" and "output rejected" stay distinguishable.
    private var encodeOutputFailureLogPolicy = ThrottledLogPolicy<OSStatus>()
    // A framing desync feeds this garbage at the peer's message rate until the
    // watchdog redials, so it needs the same treatment. Detail is the byte
    // count of the last message that would not parse.
    private var unparseableControlLogPolicy = ThrottledLogPolicy<Int>()
    // Capture cadence: SCK only emits on content change, so the phone can't
    // tell "Mac rendered 45fps" from "frames got lost" — count deliveries here.
    private var capFrames = 0
    private var capWindowStart = Date()
    // Selection and pacing cross the async capture setup task, the serial SCK
    // queue and VideoToolbox callbacks. Keep both under pipelineLock so a
    // reconfiguration cannot race a frame admission or announcement.
    private var activeStreamConfiguration: VideoStreamConfiguration?
    private var frameRateLimiter = FrameRateLimiter(framesPerSecond: 60)

    private var framesSent = 0
    private var bytesSent = 0
    private var statsWindowStart = Date()

    // ScreenCaptureKit emits frames only when content changes. After a
    // reconnect on a static screen there is nothing to hang the forced
    // keyframe on — so keep the last frame around and re-encode it.
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastCaptureAt = Date.distantPast
    /// One pending replay, cancelled by the next successful submission.
    private var dropReplayTimer: DispatchSourceTimer?
    private var finalFrameRetry = FinalFrameRetry()
    #if DEBUG
    /// Settle refinement (#322 step 2, Debug-only experiment): once capture has been
    /// quiet for `refineIdleMs`, re-encode `lastPixelBuffer` for
    /// `refineFrames` frames at `refineBoost` x the base bitrate. One timer,
    /// cancelled and replaced by every changed capture frame.
    private let refineFrames = UserDefaults.standard.integer(forKey: "refineFrames")
    private let refineBoost = UserDefaults.standard.object(forKey: "refineBoost") == nil
        ? 4.0 : UserDefaults.standard.double(forKey: "refineBoost")
    private let refineIdleMs = UserDefaults.standard.object(forKey: "refineIdleMs") == nil
        ? 150 : UserDefaults.standard.integer(forKey: "refineIdleMs")
    private var refineTimer: DispatchSourceTimer?
    private var refineRemaining = 0
    #endif
    /// Bitrate the encoder was configured with; refinement restores it.
    private var baseBitrate = 0
    private var remoteBitrate = RemoteBitrateRecovery()

    init(transport: SenderTransport, name: String, mode: CaptureMode,
         quality: StreamQuality = .best, displaySerial: UInt32 = 0x0001,
         identityOffset: UInt32 = 0, awaitingWake: Bool = false, expectedPeerID: String? = nil,
         remoteWireMode: RemoteAccess.Mode? = nil, localDesktop: Bool = false) {
        self.transport = transport
        self.currentEndpointName = name
        self.mode = mode
        self.selectedQuality = quality
        self.peerIdentity = PeerIdentityGate(expected: expectedPeerID)
        self.displaySerial = displaySerial
        self.baseIdentityOffset = identityOffset
        self.awaitingWake = awaitingWake
        self.remoteWireMode = remoteWireMode
        self.localDesktop = localDesktop
        self.phoneDesktop = PhoneDesktopLease(system: LivePhoneDesktopSystem(name: "SideExtend — \(name)",
                                                                             serial: displaySerial))
        super.init()
        applyTransportTuning()
    }

    // MARK: - Lifecycle

    func start() async throws {
        try Task.checkCancellation()
        stopped = false
        if remoteWireMode == .trackpad {
            inputInjector = InputInjector(displayID: CGMainDisplayID())
        }
        queue.async { self.connect() }   // dial state lives on `queue`
        if !monitorsStarted {
            monitorsStarted = true
            schedulePing()
            scheduleWatchdog()
            startInputQueueProbe()
        }
        if remoteWireMode == .trackpad { return }

        // Screen Recording permission: poll until granted. No auto-prompt at
        // launch — the permission panel's Grant button triggers the system
        // dialog, so the request always has visible context.
        if !CGPreflightScreenCaptureAccess() {
            await status("Screen Recording permission needed — see Permissions below")
            Log.info("Screen Recording permission missing — waiting for grant via the permission panel")
            while !CGPreflightScreenCaptureAccess() {
                try await Task.sleep(for: .seconds(2))
                if stopped { return }
            }
            Log.info("Screen Recording permission granted")
        }

        switch mode {
        case .mirror, .remote:
            // Mirror also waits for hello so receiver capabilities are applied
            // before the first encoder is created. Legacy receivers omit the
            // new fields and retain the existing H.264 behavior.
            let info = try await waitForHello()
            let main = CGMainDisplayID()
            if mode == .remote {
                inputInjector = InputInjector(displayID: main)
                beginRemoteKeepAwake()
            }
            try await startExistingDisplayCapture(receiver: info, preferred: main)
            if mode == .remote, let latest = lastHello,
               streamSelectionInputsChanged(from: info, to: latest) {
                await reconfigure(latest)
            }

        case .extend:
            if remoteWireMode != nil { beginRemoteKeepAwake() }
            // awaitingWake is queue-confined — read it there before surfacing.
            queue.async { [weak self] in
                guard let self else { return }
                let text = self.awaitingWake
                    ? "\(self.endpointName) is asleep — reconnects when it wakes…"
                    : "Waiting for the device to connect…"
                Task { await self.status(text) }
            }
            let info = try await waitForHello()
            try await setupExtend(info)
            // A hello during setup (a rotation inside the identity retry or
            // promotion window) found no stream to reconfigure; apply it now.
            // Same for a canvas rebuild requested before any stream existed
            // (a 2x refusal or an HEVC failure during setup).
            if let latest = lastHello,
               streamSelectionInputsChanged(from: info, to: latest) || canvasNeedsRebuild {
                canvasNeedsRebuild = false
                await reconfigure(latest)
            }

            // Touch back-channel needs permission to synthesize CGEvents;
            // streaming works without it, so don't interrupt with a prompt —
            // the permission panel's Grant button asks when the user is ready.
            if !InputInjector.hasInputControlPermission {
                await status("Extending — allow \(InputInjector.permissionSettingsName) for touch input")
                // Event posting is trust-checked per-post, so it starts working
                // the moment the user grants — poll just to log/report it.
                while !InputInjector.hasInputControlPermission {
                    try await Task.sleep(for: .seconds(2))
                    if stopped { return }
                }
                Log.info("Event-posting permission granted — touch input permitted")
            }
        }
    }

    /// Build (or rebuild) the virtual display + capture for the announced
    /// phone dimensions. Called at startup and again whenever the phone
    /// rotates (it re-sends hello with swapped dimensions).
    /// The desktop the sender decides for this receiver (`DesktopPolicy`).
    private func desktopPlan(for info: PhoneInfo) -> DesktopPlan {
        var plan = DesktopPolicy.plan(facts: info.facts, choice: displaySize(for: info))
        #if DEBUG
        // `-forceDesktopPoints 374x666` asks for a 2x desktop macOS refuses,
        // to exercise the 1x fallback (#292).
        if let forced = UserDefaults.standard.string(forKey: "forceDesktopPoints")?
            .split(separator: "x").compactMap({ Int($0) }), forced.count == 2 {
            plan = DesktopPlan(desktop: VirtualCanvasSize(pointsWide: forced[0], pointsHigh: forced[1]),
                               explicit: true, presentable: plan.presentable)
        }
        #endif
        if isRefused(plan.desktop) {
            plan = DesktopPolicy.oneXFallback(facts: info.facts)
        }
        return plan
    }

    /// The virtual display for the receiver: the plan's desktop, a default
    /// one capped at the stream size so capture is 1:1 (`DesktopPolicy.canvas`).
    /// Debug builds: `-canvasAtStreamSize NO` keeps the uncapped desktop for A/B tests.
    private func desktopCanvas(for info: PhoneInfo) -> VirtualCanvasSize {
        let plan = desktopPlan(for: info)
        #if DEBUG
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "canvasAtStreamSize") != nil,
           !defaults.bool(forKey: "canvasAtStreamSize") { return plan.desktop }
        #endif
        let canvas = DesktopPolicy.canvas(
            for: plan,
            codec: preferredCodec(for: info, source: plan.desktopPixels),
            legacyCeiling: legacyEncodeCeiling(for: info),
            videoCaps: info.videoCaps,
            displayMaxFrameRate: info.displayMaxFrameRate)
        if isRefused(canvas) {
            return DesktopPolicy.oneXFallback(facts: info.facts).desktop
        }
        if canvas != plan.desktop {
            Log.info("canvas capped at the stream size: \(canvas.pointsWide)x\(canvas.pointsHigh)pt "
                + "@\(canvas.scale)x for a \(plan.desktop.pointsWide)x\(plan.desktop.pointsHigh)pt desktop")
        }
        return canvas
    }

    @discardableResult
    func setQuality(_ choice: StreamQuality, for deviceID: String?) -> Bool {
        guard DeviceSetupStore.update(deviceID, { $0.quality = choice.rawValue }) else { return false }
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.pipelineLock.lock()
            self.selectedQuality = choice
            self.pipelineLock.unlock()
            self.scheduleCanvasRebuild()
        }
        return true
    }

    /// The user's per-device desktop size (the Display size control),
    /// read on every hello so a reconnect, a transport switch and a rotation
    /// all apply it.
    private func displaySize(for info: PhoneInfo) -> DisplaySize {
        DisplaySizeStore.load(key: displaySizeKey(for: info))
    }

    func displaySizeKey(for info: PhoneInfo) -> String {
        DisplaySizeStore.key(installID: info.id, serial: displaySerial)
    }

    /// Store a new choice and resize this session's display in place.
    func setDisplaySize(_ size: DisplaySize, for info: PhoneInfo) {
        let key = displaySizeKey(for: info)
        guard DisplaySizeStore.load(key: key) != size else { return }
        DisplaySizeStore.save(size, key: key)
        Log.info("display size set to \(size.rawValue) for \(key)")
        guard mode == .extend else { return }
        scheduleCanvasRebuild()
    }

    /// What every choice gives this receiver now (Best quality, so the
    /// caption describes the size, not the quality setting). Empty when
    /// mirroring: the desktop is this Mac's own display there.
    func displaySizeOutcomes(for info: PhoneInfo) -> [DisplaySizeOutcome] {
        guard mode == .extend else { return [] }
        return DisplaySize.allCases.map { choice in
            var plan = DesktopPolicy.plan(facts: info.facts, choice: choice)
            if isRefused(plan.desktop) {
                plan = DesktopPolicy.oneXFallback(facts: info.facts)
            }
            return DesktopPolicy.outcome(
                of: plan, choice: choice,
                codec: preferredCodec(for: info, source: plan.desktopPixels),
                legacyCeiling: legacyEncodeCeiling(for: info),
                videoCaps: info.videoCaps,
                displayMaxFrameRate: info.displayMaxFrameRate)
        }
    }

    /// 2x desktops macOS refused on this session's display (#292); the
    /// desktop policy runs the 1x fallback instead of any of them.
    /// Written from the display's enforcement loop, read from capture and
    /// control paths, so it lives under `pipelineLock`.
    private var refusedDesktopsStorage: Set<VirtualCanvasSize> = []

    private func isRefused(_ desktop: VirtualCanvasSize) -> Bool {
        pipelineLock.lock(); defer { pipelineLock.unlock() }
        return refusedDesktopsStorage.contains(desktop)
    }

    /// Runs on `queue`, where `lastHello` lives.
    private func modeRefused(_ refused: VirtualCanvasSize, info: PhoneInfo) {
        pipelineLock.lock()
        let inserted = refusedDesktopsStorage.insert(refused).inserted
        pipelineLock.unlock()
        guard inserted else { return }
        let fallback = DesktopPolicy.oneXFallback(facts: info.facts).desktop
        Log.info("macOS refused \(refused.pointsWide)x\(refused.pointsHigh) @2x, running "
            + "\(fallback.pointsWide)x\(fallback.pointsHigh) @1x")
        scheduleCanvasRebuild()
    }

    /// Log once per session that a receiver's `panel` failed validation.
    private var loggedInvalidPanel = false

    /// HEVC when the receiver offers it and this Mac can encode that stream
    /// in hardware (see `VideoStreamConfiguration.preferredCodec`). The encoder
    /// is probed at the real stream size before the canvas is sized, so a Mac
    /// that cannot encode it gets an H.264-sized desktop from the start. A
    /// failed HEVC encoder later switches this session to H.264.
    private func preferredCodec(for info: PhoneInfo, source: PixelSize) -> String {
        let codec = VideoStreamConfiguration.preferredCodec(
            receiverCapabilities: info.videoCaps,
            senderEncodesHEVC: Self.hardwareHEVCEncoder && !hevcEncoderFailed,
            override: CodecPreference.stored)
        guard codec == VideoStreamConfiguration.hevcCodec else { return codec }
        guard let best = try? VideoStreamConfiguration.make(
            source: source, quality: mode == .remote ? quality : .best, codec: codec,
            receiverCapabilities: info.videoCaps,
            displayMaxFrameRate: info.displayMaxFrameRate,
            presentable: presentationLimit(for: info, source: source)) else { return codec }
        if Self.canEncodeHEVC(best.encodedSize) { return codec }
        return VideoStreamConfiguration.h264Codec
    }

    /// Apple silicon only for now: Intel senders' HEVC encode speed is
    /// unmeasured, and H.264 is the known-good path there.
    private static let hardwareHEVCEncoder: Bool = {
        #if arch(arm64)
        let available = canEncodeHEVC(PixelSize(width: 1920, height: 1080))
        Log.info("hardware HEVC encoder: \(available ? "available" : "unavailable")")
        return available
        #else
        return false
        #endif
    }()
    private var hevcEncoderFailed: Bool {
        get { pipelineLock.lock(); defer { pipelineLock.unlock() }; return hevcEncoderFailedStorage }
        set { pipelineLock.lock(); hevcEncoderFailedStorage = newValue; pipelineLock.unlock() }
    }
    private var hevcEncoderFailedStorage = false
    private var consecutiveEncodeFailures = 0   // guarded by pipelineLock

    /// A session can be created and then reject every frame, which leaves the
    /// receiver black. For HEVC that is recoverable: after a run of failures
    /// with no success, switch this sender to H.264 and rebuild the stream
    /// (canvas included) from the latest hello.
    private func noteEncodeResult(succeeded: Bool) {
        pipelineLock.lock()
        consecutiveEncodeFailures = succeeded ? 0 : consecutiveEncodeFailures + 1
        let giveUp = !succeeded && consecutiveEncodeFailures == 30
            && activeStreamConfiguration?.codec == VideoStreamConfiguration.hevcCodec
            && !hevcEncoderFailedStorage
        if giveUp { hevcEncoderFailedStorage = true }
        pipelineLock.unlock()
        guard giveUp else { return }
        Log.info("HEVC encoder failed 30 frames in a row; switching to H.264")
        queue.async { [weak self] in
            guard let self, let info = self.lastHello else { return }
            Task { await self.reconfigure(info) }
        }
    }
    private static let hevcProbeLock = NSLock()
    private static var hevcProbeResults: [String: Bool] = [:]

    /// Throwaway hardware HEVC session at this size, cached per size.
    private static func canEncodeHEVC(_ size: PixelSize) -> Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "failHEVCEncoder") { return false }
        #endif
        let key = "\(size.width)x\(size.height)"
        hevcProbeLock.lock()
        defer { hevcProbeLock.unlock() }
        if let known = hevcProbeResults[key] { return known }
        var session: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue] as CFDictionary
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(size.width), height: Int32(size.height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        if let session { VTCompressionSessionInvalidate(session) }
        let ok = status == noErr && session != nil
        hevcProbeResults[key] = ok
        // Logged once per size, however often the Display size captions ask.
        if !ok { Log.info("HEVC encoder unavailable at \(key); using H.264") }
        return ok
    }

    private func legacyEncodeCeiling(for info: PhoneInfo) -> PixelSize? {
        guard let maxW = info.maxEncodeWide, let maxH = info.maxEncodeHigh,
              maxW > 0, maxH > 0 else { return nil }
        return PixelSize(width: maxW, height: maxH)
    }

    private func setupExtend(_ info: PhoneInfo) async throws {
        let facts = info.facts
        Log.info("phone hello: " + (info.panel?.facts != nil
            ? "panel \(facts.pixelsWide)x\(facts.pixelsHigh) @\(facts.scale)"
                + (facts.pointsWide.map { " points \($0)x\(facts.pointsHigh ?? 0)" } ?? "")
            : "legacy \(info.pixelsWide)x\(info.pixelsHigh) @\(info.scale)x"))
        noteInvalidPanel(info)

        // The desktop comes from `DesktopPolicy` (2x HiDPI for Retina-like
        // panels, 1x otherwise). Large modes are applied only after a
        // conservative bootstrap mode is online; some saved macOS display
        // states reject the same mode when it is present at creation.
        let canvas = desktopCanvas(for: info)
        guard let canvasPlan = VirtualCanvasSizing.plan(
            pixelsWide: canvas.pixelsWide, pixelsHigh: canvas.pixelsHigh,
            scale: canvas.scale) else {
            throw NSError(domain: "MacSender", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "the receiver reported an invalid display size"])
        }
        let requestedCanvas = canvasPlan.requested
        let bootstrapCanvas = canvasPlan.bootstrap
        let pointsWide = bootstrapCanvas.pointsWide
        let pointsHigh = bootstrapCanvas.pointsHigh
        // Rough physical size so macOS picks a sane default UI scale.
        let mm = canvas.pointsWide >= canvas.pointsHigh
            ? CGSize(width: 147, height: 68)
            : CGSize(width: 68, height: 147)

        // USB sessions can start before lockdown resolves the device name —
        // fall back to the kind from the hello rather than the generic label.
        if let resolved = displayNameResolver?(info) { setDisplayName(resolved) }
        let displayName = endpointName.hasPrefix("iPhone / iPad")
            ? "SideExtend — \(info.kind)"
            : "SideExtend — \(endpointName)"
        // Keep one stable identity across rotations. Reconfiguration below
        // applies a new mode to the existing virtual monitor, so macOS keeps
        // its windows and arrangement attached to this physical device.
        let serial = displaySerial
        // Arrangement memory (#116): keyed on the device's install id so the
        // display returns to its spot across transports and orientations —
        // the serial-keyed memory macOS keeps starts from scratch whenever
        // the serial changes. Old receivers without an id fall back to the
        // session serial, which is at least orientation-stable.
        let arrangementKey = info.id ?? String(format: "serial-%08x", displaySerial)
        let sizeInPoints = CGSize(width: pointsWide, height: pointsHigh)
        // Creating a display whose serial is still registered fails — e.g. a
        // just-quit instance's display lingers in WindowServer for a moment
        // after the process dies. Retry through that window instead of
        // parking the session on "Failed" until a manual reconnect.
        //
        // macOS also keys SAVED display state on this identity, and that
        // state can be hostile: the system UI's "Stop Extending" records a
        // config under which the identity never comes online again —
        // creation "succeeds" but the display joins neither the active
        // display list nor shareable content (#206, #221). Unlike the saved
        // mirror-set (#100) and 1x-mode variants, no post-creation
        // enforcement can undo that, so an identity that never surfaces is
        // abandoned for a fresh serial. The controller persists the working
        // offset, so the device skips its poisoned identities from then on.
        var vd: VirtualDisplay?
        var display: SCDisplay?
        var identityError = NSError(domain: "MacSender", code: 2,
                                    userInfo: [NSLocalizedDescriptionKey: "CGVirtualDisplay creation failed"])
        // Only a created-but-never-surfaced display proves the identity is
        // poisoned. Creation refusing outright usually means a twin still
        // holds the serial (just-quit instance, parallel debug build) —
        // moving to a fallback identity is fine for THIS session, but the
        // move must not be persisted over a merely-transient condition.
        var sawPoisonedIdentity = false
        identities: for probe in 0..<UInt32(3) {
            let totalOffset = baseIdentityOffset &+ probe
            // A lingering serial belongs to a just-quit twin of the CURRENT
            // identity; fresh fallback identities get a shorter window.
            var created: VirtualDisplay?
            for attempt in 0..<(probe == 0 ? 8 : 3) {
                if attempt > 0 { try await Task.sleep(for: .seconds(2)) }
                // A Disconnect during the retry window tore the session down. Bail
                // before creating/assigning the display: the serial the old display
                // held is likely free now, so a late attempt would *succeed* and
                // resurrect the very zombie this retry exists to avoid. (Mirrors the
                // `if stopped` checks in the permission-poll loops above.)
                if stopped { return }
                let make: @MainActor () -> VirtualDisplay? = {
                    guard !self.stopped else { return nil }
                    let restoreOrigin = DisplayArrangement.origin(for: sizeInPoints, device: arrangementKey)
                    // The productID moves with the serial: field data in #206
                    // suggests some macOS versions key the hostile state on
                    // the product, not the serial — bumping both escapes
                    // either keying.
                    return VirtualDisplay(name: displayName,
                                          pointsWide: pointsWide, pointsHigh: pointsHigh,
                                          scale: bootstrapCanvas.scale,
                                          descriptorMaxPixelsPerAxis: canvasPlan.descriptorMaxPixelsPerAxis,
                                          sizeInMillimeters: mm,
                                          serialNum: serial &+ totalOffset,
                                          productID: 0x4F53 &+ totalOffset,
                                          restoreOrigin: restoreOrigin,
                                          onOriginChange: { origin, currentSize in
                                              DisplayArrangement.save(origin: origin, size: currentSize,
                                                                      device: arrangementKey)
                                          })
                }
                created = await makeAvoidingUnitClash(make)
                if stopped { throw CancellationError() }
                if let created {
                    await MainActor.run {
                        created.onModeRefused = { [weak self] refused in
                            self?.queue.async {
                                guard let self, let info = self.lastHello else { return }
                                self.modeRefused(refused, info: info)
                            }
                        }
                    }
                    break
                }
                Log.info("virtual display creation failed (identity +\(totalOffset), attempt \(attempt + 1)) — retrying")
                await status("Preparing virtual display…")
            }
            guard let candidate = created else { continue }
            virtualDisplay = candidate
            do {
                display = try await findSCDisplay(id: candidate.displayID)
                try ensureActiveDisplay(candidate)
                vd = candidate
                if probe > 0, sawPoisonedIdentity {
                    Log.info("display identity +\(totalOffset) came online — the previous one is "
                        + "poisoned by saved system state; persisting the offset")
                    baseIdentityOffset = totalOffset   // rebuilds skip the dead probe
                    Task { @MainActor in self.onDisplayIdentityBumped?(totalOffset) }
                }
                break identities
            } catch {
                if error is CancellationError {
                    if virtualDisplay === candidate { virtualDisplay = nil }
                    throw error
                }
                virtualDisplay = nil   // release the dead display and its serial
                // No shareable displays at all is a permission-side failure —
                // a different identity cannot help there.
                if (error as NSError).domain == "MacSender", (error as NSError).code == 4 { throw error }
                identityError = error as NSError
                sawPoisonedIdentity = true
                if stopped { return }
                Log.info("virtual display (identity +\(totalOffset)) never came online — trying a fresh identity")
                await status("Display blocked by saved macOS state — trying a fresh identity…")
            }
        }
        guard let vd, let display else {
            if sawPoisonedIdentity {
                throw NSError(domain: "MacSender", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: "saved display state in macOS is blocking "
                        + "SideExtend's displays — log out and back in (or restart the Mac), then reconnect"])
            }
            throw identityError
        }
        try ensureActiveDisplay(vd)
        var captureDisplay = display
        if requestedCanvas != bootstrapCanvas {
            let promoted = await resizeInPlace(vd, pointsWide: requestedCanvas.pointsWide,
                                               pointsHigh: requestedCanvas.pointsHigh,
                                               arrangementKey: arrangementKey)
            try ensureActiveDisplay(vd)
            if promoted {
                do {
                    captureDisplay = try await findSCDisplay(
                        id: vd.displayID, expectedSize: requestedCanvas.cgSize)
                    try ensureActiveDisplay(vd)
                    Log.info("virtual display \(vd.displayID) promoted from "
                        + "\(bootstrapCanvas.pixelsWide)x\(bootstrapCanvas.pixelsHigh) to "
                        + "\(requestedCanvas.pixelsWide)x\(requestedCanvas.pixelsHigh)")
                } catch {
                    try ensureActiveDisplay(vd)
                    if error is CancellationError { throw error }
                    Log.info("large virtual display mode did not come online (\(error)) — "
                        + "continuing with a \(bootstrapCanvas.pixelsWide)x\(bootstrapCanvas.pixelsHigh) desktop canvas")
                    let rolledBack = await resizeInPlace(vd, pointsWide: bootstrapCanvas.pointsWide,
                                                         pointsHigh: bootstrapCanvas.pointsHigh,
                                                         arrangementKey: arrangementKey)
                    try ensureActiveDisplay(vd)
                    guard rolledBack else { throw error }
                    captureDisplay = try await findSCDisplay(
                        id: vd.displayID, expectedSize: bootstrapCanvas.cgSize)
                    try ensureActiveDisplay(vd)
                }
            } else {
                Log.info("large virtual display mode was rejected — continuing with a "
                    + "\(bootstrapCanvas.pixelsWide)x\(bootstrapCanvas.pixelsHigh) desktop canvas")
            }
        }

        try ensureActiveDisplay(vd)
        await MainActor.run { vd.ensureNotMirrored() }
        inputInjector = InputInjector(displayID: vd.displayID)
        try await startCapture(display: captureDisplay,
                               sourcePixelsWide: vd.pixelsWide,
                               sourcePixelsHigh: vd.pixelsHigh,
                               receiver: info)
        try ensureActiveDisplay(vd)

        // Debug aid (`defaults write com.peetzweg.opensidecar.mac testPattern -bool true`):
        // an animated window on the virtual display generates a constant frame
        // stream so steady-state latency can be measured without user activity.
        if UserDefaults.standard.bool(forKey: "testPattern") {
            let id = vd.displayID
            Task { @MainActor in TestPattern.show(on: id) }
        }
    }

    /// Tear down and rebuild when the receiver changes dimensions or video
    /// constraints. Loops until the stream matches the latest hello, so a
    /// capability update that arrives mid-rebuild is not lost.
    private var reconfiguring = false
    /// The rebuild waiting out a burst of hellos; replaced by each new one.
    private var pendingReconfigure: Task<Void, Never>?
    private var lastSelectionChange: ContinuousClock.Instant?
    /// When the latest selection change may be built: 25 ms after a lone
    /// change, 150 ms after the last change of a burst. Confined to `queue`,
    /// like the two above.
    private var selectionSettlesAt = ContinuousClock.now

    /// A lone change (a fold, a single rotation) rebuilds almost at once:
    /// every millisecond here is a stale picture on the receiver. The 25 ms
    /// grace lets a change a receiver announces in several hellos sent back
    /// to back (a new refresh rate, then the new size) land as one rebuild.
    /// A burst (a quick double rotation, a live window resize) waits until
    /// it settles. `reconfigure` itself picks up hellos that land while it
    /// runs, under the same rule.
    private func scheduleReconfigure() {
        // Part of the change already waiting out its grace: that rebuild
        // reads the latest hello when it starts.
        guard let wait = noteSelectionChange() else { return }
        pendingReconfigure?.cancel()
        pendingReconfigure = Task {
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            guard let current = self.lastHello else { return }
            // Its own task: cancelling the wait must never abort a rebuild
            // that already tore the old stream down.
            Task { await self.reconfigure(current) }
        }
    }

    /// Starts the settle clock for a selection change and returns its wait,
    /// or nil when the change is part of one still inside its grace. Hellos
    /// that land mid-rebuild, while no stream exists, only start the clock:
    /// `reconfigure` builds them after its pass, once they settle.
    private func noteSelectionChange() -> Duration? {
        let now = ContinuousClock.now
        if let last = lastSelectionChange, now - last < .milliseconds(25) { return nil }
        let isLoneChange = lastSelectionChange.map { now - $0 > .milliseconds(500) } ?? true
        let wait: Duration = isLoneChange ? .milliseconds(25) : .milliseconds(150)
        lastSelectionChange = now
        selectionSettlesAt = now + wait
        return wait
    }

    private func reconfigure(_ info: PhoneInfo) async {
        guard !reconfiguring, !stopped else { return }
        reconfiguring = true
        defer { reconfiguring = false }
        var target = info
        while !stopped {
            let facts = target.facts
            Log.info("reconfiguring stream for a \(facts.pixelsWide)x\(facts.pixelsHigh) panel")
            // A cached frame is valid for a network reconnect to the same
            // display, but never for a rotation: it belongs to the retired
            // desktop and can otherwise be replayed onto the new one.
            invalidateCapturePipeline(discardingLastFrame: true)
            if let stream { try? await stream.stopCapture() }
            stream = nil
            if let encoder { VTCompressionSessionInvalidate(encoder) }
            encoder = nil
            needsKeyframe = true
            do {
                switch mode {
                case .mirror, .remote:
                    try await startExistingDisplayCapture(receiver: target, preferred: viewMappingSnapshot.displayID)
                case .extend:
                    if try await resizeExistingDisplay(for: target) {
                        // The display identity survived, so WindowServer has no
                        // reason to migrate this device's windows to a sibling.
                    } else {
                        // Safety fallback for a system that refuses an in-place
                        // mode switch. This keeps the old recovery behaviour.
                        virtualDisplay = nil
                        try await setupExtend(target)
                    }
                }
            } catch {
                if error is CancellationError { return }
                Log.info("reconfigure failed: \(error)")
                await status("Stream reconfiguration failed: \(error.localizedDescription)")
                return
            }
            guard let pending = lastHello,
                  streamSelectionInputsChanged(from: target, to: pending) || canvasNeedsRebuild else { return }
            // A burst that outlasts a pass (a Stage Manager drag) settles
            // first, as in scheduleReconfigure: every pass rebuilds the
            // display and can rearrange the Mac's windows, so jumping to each
            // newest hello would rebuild at sizes the user only passes through.
            await waitForSelectionToSettle()
            guard let latest = lastHello,
                  streamSelectionInputsChanged(from: target, to: latest) || canvasNeedsRebuild else { return }
            canvasNeedsRebuild = false
            target = latest
        }
    }

    private func waitForSelectionToSettle() async {
        while !stopped {
            let settlesAt = await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: self.selectionSettlesAt) }
            }
            guard settlesAt > .now else { return }
            do { try await Task.sleep(until: settlesAt, clock: .continuous) } catch { return }
        }
    }

    /// Set when the HEVC encoder failed after the canvas was sized for HEVC:
    /// the next reconfigure resizes it for H.264 so capture is 1:1 again.
    private var canvasNeedsRebuild = false
    private func scheduleCanvasRebuild() {
        canvasNeedsRebuild = true
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard let info = self.lastHello, self.canvasNeedsRebuild else { return }
            // Still in setup: `start()` picks the flag up once setupExtend
            // returns, so a second capture path never starts beside it.
            guard self.stream != nil else { return }
            // A running reconfigure picks the flag up at the end of its pass.
            if !self.reconfiguring { self.canvasNeedsRebuild = false }
            await self.reconfigure(info)
        }
    }

    private func streamSelectionInputsChanged(from old: PhoneInfo,
                                              to new: PhoneInfo) -> Bool {
        let receiverConstraintsChanged = old.maxEncodeWide != new.maxEncodeWide
            || old.maxEncodeHigh != new.maxEncodeHigh
            || old.displayMaxFrameRate != new.displayMaxFrameRate
            || old.videoCaps != new.videoCaps
            || old.facts.pixels != new.facts.pixels
        // The derived desktop, not the raw fields: a hello that changes
        // nothing the policy reads keeps the display as it is.
        let desktopChanged = mode == .extend
            && desktopPlan(for: old) != desktopPlan(for: new)
        return receiverConstraintsChanged || desktopChanged ||
            (permitsRelativeInput && old.streamingOptions != new.streamingOptions) ||
            (mode == .remote && matchesRemoteDisplay(old) != matchesRemoteDisplay(new)) ||
            usesPhoneDesktop(old) != usesPhoneDesktop(new)
    }

    private func matchesRemoteDisplay(_ info: PhoneInfo) -> Bool {
        mode == .remote && requiredPairedPeer != nil && info.session == RemoteAccess.sessionValue
            && info.remoteMatchesDisplay == true
    }

    private func usesPhoneDesktop(_ info: PhoneInfo) -> Bool {
        remoteWireMode == .desktop && matchesRemoteDisplay(info) && info.phoneDesktop == true
    }

    private func presentationLimit(for info: PhoneInfo, source: PixelSize) -> PixelSize {
        let panel = info.facts.pixels
        return matchesRemoteDisplay(info)
            ? VideoStreamConfiguration.remotePresentationLimit(source: source, panel: panel)
            : panel
    }

    private func startExistingDisplayCapture(receiver info: PhoneInfo, preferred: CGDirectDisplayID) async throws {
        if mode == .remote {
            let active = try await startPhoneDesktopCapture(info)
            await MainActor.run { onPhoneDesktopChange?(active) }
            if active { return }
        }
        let content = try await SCShareableContent.current
        let preferredDisplay = mode == .remote
            ? content.displays.first { $0.displayID == preferred }
              ?? content.displays.first { $0.displayID == CGMainDisplayID() }
            : nil
        guard var display = preferredDisplay ?? content.displays.first else {
            throw NSError(domain: "MacSender", code: 1, userInfo: [NSLocalizedDescriptionKey: "no displays found"])
        }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let displayID = display.displayID
        if mode == .remote {
            if matchesRemoteDisplay(info) && !usesPhoneDesktop(info) {
                if remoteDisplayModes.match(displayID, panel: info.facts.pixels) {
                    Log.info("Remote Control: matched display \(displayID) to \(CGDisplayBounds(displayID).size)")
                    display = (try? await SCShareableContent.current.displays.first { $0.displayID == displayID }) ?? display
                }
            } else if remoteDisplayModes.restoreAll() {
                display = (try? await SCShareableContent.current.displays.first { $0.displayID == displayID }) ?? display
            }
        }
        func capture(_ display: SCDisplay) async throws {
            // Read backing pixels for sharp Retina capture. An external display
            // turned on its side can report an unrotated Core Graphics mode.
            let displayMode = CGDisplayCopyDisplayMode(displayID)
            let width = displayMode?.pixelWidth ?? display.width
            let height = displayMode?.pixelHeight ?? display.height
            let bounds = CGDisplayBounds(displayID)
            let rotated = (width > height && bounds.width < bounds.height)
                || (width < height && bounds.width > bounds.height)
            try await startCapture(display: display, sourcePixelsWide: rotated ? height : width,
                                   sourcePixelsHigh: rotated ? width : height, receiver: info)
        }
        do {
            try await capture(display)
        } catch where !(error is CancellationError) && remoteDisplayModes.restore(displayID) {
            Log.info("Remote Control: retrying capture at the original display resolution")
            let restored = (try? await SCShareableContent.current.displays.first { $0.displayID == displayID }) ?? display
            try await capture(restored)
        }
    }

    /// The whole desktop in the phone's shape. False: capture the Mac's own display.
    private func startPhoneDesktopCapture(_ info: PhoneInfo) async throws -> Bool {
        guard usesPhoneDesktop(info) else {
            await phoneDesktop.end()
            return false
        }
        remoteDisplayModes.restoreAll()
        guard let desktop = await phoneDesktop.prepare(panel: info.facts.pixels) else { return false }
        do {
            let display = try await findSCDisplay(id: desktop.display, expectedSize: desktop.canvas.cgSize)
            try await startCapture(display: display, sourcePixelsWide: desktop.canvas.pixelsWide,
                                   sourcePixelsHigh: desktop.canvas.pixelsHigh, receiver: info)
        } catch where !(error is CancellationError) {
            await phoneDesktop.end(failing: "capture did not start: \(error)")
            return false
        }
        return true
    }

    /// Apply a rotated mode when needed and restart the capture/encoder pieces.
    /// The canvas follows the panel and the stream cap (`canvasPixels`), so a
    /// capability update that changes the cap also resizes the desktop.
    /// Returns false only when there is no reusable display or its previous
    /// canvas cannot be recovered, letting the caller rebuild as a last resort.
    private func resizeExistingDisplay(for info: PhoneInfo) async throws -> Bool {
        guard let vd = virtualDisplay else { return false }
        try ensureActiveDisplay(vd)

        let canvas = desktopCanvas(for: info)
        let scale = canvas.scale
        let pointsWide = canvas.pointsWide
        let pointsHigh = canvas.pointsHigh
        let arrangementKey = info.id ?? String(format: "serial-%08x", displaySerial)
        let size = CGSize(width: pointsWide, height: pointsHigh)
        let previous = VirtualCanvasSize(pointsWide: vd.pointsWide,
                                         pointsHigh: vd.pointsHigh,
                                         scale: vd.scale)
        let dimensionsChanged = vd.pointsWide != pointsWide || vd.pointsHigh != pointsHigh
            || vd.scale != scale
        let didResize = if dimensionsChanged {
            await resizeInPlace(vd, pointsWide: pointsWide, pointsHigh: pointsHigh, scale: scale,
                                arrangementKey: arrangementKey)
        } else {
            true
        }
        try ensureActiveDisplay(vd)
        guard didResize else {
            Log.info("virtual display mode \(canvas.pixelsWide)x\(canvas.pixelsHigh) was rejected — "
                + "resuming the existing \(previous.pixelsWide)x\(previous.pixelsHigh) desktop canvas")
            return try await resumeExistingCanvas(vd, canvas: previous,
                                                  receiver: info)
        }

        let display: SCDisplay
        do {
            display = try await findSCDisplay(id: vd.displayID, expectedSize: size)
            try ensureActiveDisplay(vd)
        } catch {
            try ensureActiveDisplay(vd)
            if error is CancellationError { throw error }
            let nsError = error as NSError
            guard dimensionsChanged,
                  !(nsError.domain == "MacSender" && nsError.code == 4) else { throw error }
            Log.info("virtual display mode \(canvas.pixelsWide)x\(canvas.pixelsHigh) did not come online "
                + "(\(error)) — rolling back to \(previous.pixelsWide)x\(previous.pixelsHigh)")
            let rolledBack = await resizeInPlace(vd, pointsWide: previous.pointsWide,
                                                 pointsHigh: previous.pointsHigh,
                                                 scale: previous.scale,
                                                 arrangementKey: arrangementKey)
            try ensureActiveDisplay(vd)
            guard rolledBack else { return false }
            return try await resumeExistingCanvas(vd, canvas: previous,
                                                  receiver: info)
        }
        try ensureActiveDisplay(vd)
        try await startCapture(display: display,
                               sourcePixelsWide: pointsWide * scale,
                               sourcePixelsHigh: pointsHigh * scale,
                               receiver: info)
        try ensureActiveDisplay(vd)
        if dimensionsChanged {
            inputInjector = InputInjector(displayID: vd.displayID)
        }

        if dimensionsChanged, UserDefaults.standard.bool(forKey: "testPattern") {
            let id = vd.displayID
            Task { @MainActor in TestPattern.show(on: id) }
        }
        return true
    }

    /// Resume capture on the last known-good mode without replacing the
    /// virtual monitor. Returning false tells the caller that this identity
    /// really is unavailable and a rebuild is the remaining recovery path.
    private func noteInvalidPanel(_ info: PhoneInfo) {
        guard info.hasInvalidPanel, !loggedInvalidPanel else { return }
        loggedInvalidPanel = true
        Log.info("receiver sent an invalid hello.panel (\(String(describing: info.panel))); "
            + "using the legacy \(info.pixelsWide)x\(info.pixelsHigh) fields")
    }

    private func resumeExistingCanvas(_ vd: VirtualDisplay, canvas: VirtualCanvasSize,
                                      receiver info: PhoneInfo) async throws -> Bool {
        do {
            try ensureActiveDisplay(vd)
            let display = try await findSCDisplay(id: vd.displayID,
                                                  expectedSize: canvas.cgSize)
            try ensureActiveDisplay(vd)
            try await startCapture(display: display,
                                   sourcePixelsWide: canvas.pixelsWide,
                                   sourcePixelsHigh: canvas.pixelsHigh,
                                   receiver: info)
            try ensureActiveDisplay(vd)
            inputInjector = InputInjector(displayID: vd.displayID)
            return true
        } catch {
            try ensureActiveDisplay(vd)
            if error is CancellationError { throw error }
            let nsError = error as NSError
            if nsError.domain == "MacSender", nsError.code == 4 { throw error }
            Log.info("existing virtual display \(vd.displayID) could not resume at "
                + "\(canvas.pixelsWide)x\(canvas.pixelsHigh) (\(error))")
            return false
        }
    }

    /// Apply a new mode to this session's display, unless the session has
    /// stopped or moved on to another display.
    @MainActor
    private func resizeInPlace(_ vd: VirtualDisplay, pointsWide: Int, pointsHigh: Int,
                               scale: Int? = nil, arrangementKey: String) async -> Bool {
        guard !stopped, virtualDisplay === vd else { return false }
        let origin = DisplayArrangement.origin(for: CGSize(width: pointsWide, height: pointsHigh),
                                               device: arrangementKey, resizing: vd.displayID)
        return await vd.resize(pointsWide: pointsWide, pointsHigh: pointsHigh, scale: scale,
                               movingTo: origin,
                               stillCurrent: { !self.stopped && self.virtualDisplay === vd })
    }

    private func ensureActiveDisplay(_ display: VirtualDisplay) throws {
        try Task.checkCancellation()
        guard !stopped, virtualDisplay === display else { throw CancellationError() }
    }

    /// Every live sender, so a unit clash can renumber its neighbours (#391).
    /// Main actor only.
    @MainActor private static let live = NSHashTable<MacSender>.weakObjects()

    /// Set while this sender's display is released so a sibling can take a
    /// clash-free unit number; capture recovery stays off until it is rebuilt.
    private var releasedForRenumbering = false

    /// Create a display with `make`, keeping unit numbers unique (#391).
    ///
    /// macOS numbers displays by count, so a display rebuilt while a later
    /// one survives lands on the survivor's number, and the two get crossed.
    /// Renumber in creation order instead: release the new display and every
    /// sibling display at or above the clashing number, recreate this one
    /// first, then let the siblings rebuild after it. A sibling's rebuild
    /// also replaces the display the clash damaged. This must hold the only
    /// reference to the display: a rebuild reuses the serial, which fails
    /// while the old object lives.
    @MainActor
    private func makeAvoidingUnitClash(_ make: @MainActor () -> VirtualDisplay?) async -> VirtualDisplay? {
        Self.live.add(self)
        var current: VirtualDisplay? = make()
        guard let id = current?.displayID, let clash = await DisplayUnits.clash(for: id) else { return current }
        let held = Self.live.allObjects
            .filter { $0 !== self && !$0.stopped && $0.mode == .extend }
            .compactMap { sender -> (sender: MacSender, unit: UInt32, display: CGDirectDisplayID)? in
                guard let displayID = sender.virtualDisplay?.displayID else { return nil }
                let unit = CGDisplayUnitNumber(displayID)
                return unit != UInt32.max && unit >= clash.unit ? (sender, unit, displayID) : nil
            }
            .sorted { $0.unit < $1.unit }
        // Only our own displays can be renumbered. A clash with anything
        // else (a real monitor, a display a stopped session left behind
        // while asleep) would re-clash on every rebuild and ping-pong.
        guard held.contains(where: { $0.display == clash.other }) else {
            Log.info("virtual display \(id) came up on unit \(clash.unit), already held by display "
                + "\(clash.other), which no live session owns — leaving it (#391)")
            return current
        }
        let siblings = held.map(\.sender)
        Log.info("virtual display \(id) came up on unit \(clash.unit), already held by display \(clash.other) — "
            + "renumbering \(siblings.count + 1) display(s) in creation order (#391)")
        current = nil
        var released = [id]
        for sibling in siblings {
            if let displayID = await sibling.releaseDisplayForRenumbering() { released.append(displayID) }
        }
        await DisplayUnits.waitUntilOffline(released)
        // The siblings are rebuilt whatever happens to this session from
        // here: one stopped mid-renumber must not strand them displayless.
        // One at a time, in their old order, each after this display is up.
        defer {
            Task { @MainActor in
                for sibling in siblings { await sibling.rebuildDisplayAfterRenumbering() }
            }
        }
        guard !stopped else { return nil }
        current = make()
        if let id = current?.displayID, let clash = await DisplayUnits.clash(for: id) {
            Log.info("virtual display \(id) still shares unit \(clash.unit) with display \(clash.other) after renumbering")
        }
        return current
    }

    /// Release this session's display so a sibling can renumber (#391).
    /// Returns the released display's id.
    @MainActor
    private func releaseDisplayForRenumbering() async -> CGDirectDisplayID? {
        // A recovery round or reconfigure in flight holds the display and
        // would race the rebuild with its own setupExtend: let it finish.
        for _ in 0..<50 where captureRecoveryInFlight || reconfiguring {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !stopped, !releasedForRenumbering, let displayID = virtualDisplay?.displayID else { return nil }
        releasedForRenumbering = true
        invalidateCapturePipeline(discardingLastFrame: true)
        let retired = stream
        stream = nil
        try? await retired?.stopCapture()
        virtualDisplay = nil
        return displayID
    }

    @MainActor
    private func rebuildDisplayAfterRenumbering() async {
        guard releasedForRenumbering else { return }
        // Cleared on entry: a second renumbering caller must not start a
        // second setupExtend on the same session.
        releasedForRenumbering = false
        guard !stopped, let info = lastHello else { return }
        Log.info("rebuilding display after renumbering (#391)")
        do {
            try await setupExtend(info)
        } catch {
            Log.info("rebuild after renumbering failed (\(error)) — falling back to capture recovery")
            scheduleCaptureRecovery()
        }
    }

    /// The virtual display takes a moment to show up in shareable content.
    private func findSCDisplay(id: CGDirectDisplayID, expectedSize: CGSize? = nil) async throws -> SCDisplay {
        var lastDisplayCount = 0
        for _ in 0..<20 {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            let content = try await SCShareableContent.current
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            lastDisplayCount = content.displays.count
            if let display = content.displays.first(where: {
                $0.displayID == id
                    && (expectedSize == nil
                        || ($0.width == Int(expectedSize!.width)
                            && $0.height == Int(expectedSize!.height)))
            }) {
                return display
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        // An empty display list is a different disease from "ours is
        // missing": capture authorization is broken app-wide, and callers
        // must not burn fallback identities on it.
        if lastDisplayCount == 0 {
            throw NSError(domain: "MacSender", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "macOS returned no capturable displays — "
                              + "the screen may be locked; if this persists unlocked, re-grant "
                              + "Screen Recording in System Settings and relaunch"])
        }
        throw NSError(domain: "MacSender", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "virtual display never appeared in SCShareableContent"])
    }

    private func startCapture(display: SCDisplay,
                              sourcePixelsWide: Int, sourcePixelsHigh: Int,
                              receiver info: PhoneInfo) async throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let legacyCeiling = legacyEncodeCeiling(for: info)
        let source = PixelSize(width: sourcePixelsWide, height: sourcePixelsHigh)
        // Every stream is bounded by the receiver's physical panel. Extend
        // captures our own virtual display, whose canvas may be capped below
        // the desktop; presets keep scaling from the desktop as the receiver
        // presents it (#322).
        let presentable = presentationLimit(for: info, source: source)
        let phone = phoneOptions
        let requestedFPS = phone?.frameRateCap ?? VideoStreamConfiguration.defaultFramesPerSecond
        func select(_ codec: String) throws -> VideoStreamConfiguration {
            mode == .extend
                ? try VideoStreamConfiguration.makeForCanvas(
                    source,
                    panel: desktopPlan(for: info).streamReference,
                    quality: quality,
                    codec: codec,
                    legacyCeiling: legacyCeiling,
                    receiverCapabilities: info.videoCaps,
                    displayMaxFrameRate: info.displayMaxFrameRate,
                    presentable: presentable,
                    requestedFramesPerSecond: requestedFPS,
                    localDesktop: localDesktop)
                : try VideoStreamConfiguration.make(
                    source: source,
                    quality: quality,
                    codec: codec,
                    legacyCeiling: legacyCeiling,
                    receiverCapabilities: info.videoCaps,
                    displayMaxFrameRate: info.displayMaxFrameRate,
                    presentable: presentable,
                    requestedFramesPerSecond: requestedFPS,
                    localDesktop: localDesktop)
        }
        var selected = try select(preferredCodec(for: info, source: source))
        var pixelsWide = selected.encodedSize.width
        var pixelsHigh = selected.encodedSize.height
        let sourceDescription = "\(sourcePixelsWide)x\(sourcePixelsHigh)"
        Log.info("stream selected: \(selected.codec.uppercased()) \(pixelsWide)x\(pixelsHigh) @\(selected.framesPerSecond)fps from \(sourceDescription) quality=\(quality.rawValue) transport=\(transportLabel) codecOverride=\(CodecPreference.stored.rawValue)")

        let filter = try await captureFilter(display)

        let config = SCStreamConfiguration()
        config.width = pixelsWide
        config.height = pixelsHigh
        if mode == .remote || mode == .extend {
            config.preservesAspectRatio = true
        }
        if mode == .remote {
            RemoteCapture.excludeChildWindows(config)
        }
        // Ask for 120 even though the virtual display is 60Hz: requesting
        // exactly 1/60 makes SCK's rate limiter skip frames that arrive a
        // hair early (beat frequency) — measured ~51fps instead of 60.
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        if phone?.captureAudio == true {
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = phone?.safeAudioSampleRate ?? 48000
            config.channelCount = phone?.safeChannels ?? 2
        }
        // 420v matches the encoder's native input — skips a BGRA→YUV conversion
        // inside VideoToolbox. (`-pixfmt bgra` reverts for A/B testing.)
        config.pixelFormat = UserDefaults.standard.string(forKey: "pixfmt") == "bgra"
            ? kCVPixelFormatType_32BGRA
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // One buffer is held permanently (keyframe replay) and one sits in
        // the encoder for ~13ms — headroom prevents SCK starvation drops.
        // 3 is SCK's minimum and the USB default (8 elsewhere); see
        // captureQueueDepth. A deep queue only adds capture-side latency.
        config.queueDepth = captureQueueDepth
        Log.info("capture: queueDepth=\(config.queueDepth) transport=\(transportLabel)")
        config.showsCursor = !localCursor

        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        invalidateCapturePipeline(discardingLastFrame: true)
        let generation = captureGenerationNow
        do {
            try setupEncoder(selected)
        } catch where selected.codec == VideoStreamConfiguration.hevcCodec {
            // Never strand a session on HEVC: fall back to H.264 now, and
            // resize the canvas for H.264 (scheduleCanvasRebuild).
            Log.info("HEVC encoder failed (\(error.localizedDescription)); falling back to H.264")
            hevcEncoderFailed = true
            if mode == .extend { scheduleCanvasRebuild() }
            selected = try select(VideoStreamConfiguration.h264Codec)
            pixelsWide = selected.encodedSize.width
            pixelsHigh = selected.encodedSize.height
            config.width = pixelsWide
            config.height = pixelsHigh
            Log.info("stream selected: H264 \(pixelsWide)x\(pixelsHigh) @\(selected.framesPerSecond)fps from \(sourceDescription) quality=\(quality.rawValue)")
            try setupEncoder(selected)
        }
        let chosen = selected
        setActiveStreamConfiguration(chosen)
        // `queue` is also the SCK sample queue. Enqueue the selection before
        // capture starts so a new receiver sees it before the first video frame.
        queue.async { [weak self] in
            guard self?.activeStreamConfigurationSnapshot == chosen else { return }
            self?.sendStreamConfiguration(chosen)
        }

        func startConfiguredStream() async throws -> SCStream {
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            if config.capturesAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
            self.stream = stream
            do { try await stream.startCapture() }
            catch {
                if self.stream === stream { self.stream = nil }
                throw error
            }
            return stream
        }
        let stream: SCStream
        do { stream = try await startConfiguredStream() }
        catch where config.capturesAudio {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            Log.info("Capture with audio failed. Retrying with screen output only.")
            config.capturesAudio = false
            stream = try await startConfiguredStream()
            queue.async { [weak self, weak stream] in
                guard let self, let stream, self.stream === stream, self.permitsRelativeInput else { return }
                self.sendJSONFrame("{\"type\":\"phoneAudioUnavailable\"}")
            }
        }
        do {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
        } catch {
            try? await stream.stopCapture()
            if self.stream === stream {
                self.stream = nil
                invalidateCapturePipeline(discardingLastFrame: true)
                if let encoder { VTCompressionSessionInvalidate(encoder) }
                encoder = nil
            }
            throw error
        }
        captureDisplayID = display.displayID
        viewCaptureRestarted(displayID: display.displayID,
                             videoSize: CGSize(width: pixelsWide, height: pixelsHigh))
        lastCursorPNGHash = 0      // rotation rebuilds: re-send the sprite
        startCursorEcho()
        // A capture that came back through any path (recovery, rotation,
        // identity fallback) earns the full recovery budget again — without
        // this, a pending recovery timer that finds the stream alive exits
        // without ever resetting the counter, and the next unrelated death
        // starts with as little as one round left.
        queue.async {
            self.captureRecoveryFailures = 0
            self.waitingForConsole = false
        }
        Log.info("capture started: \(pixelsWide)x\(pixelsHigh) display \(display.displayID) generation \(generation) mode \(mode.rawValue) localCursor=\(localCursor)")
        let kind = lastHello?.kind ?? "device"
        await status("\(mode == .extend ? "Extending to" : mode == .remote ? "Remote Control from" : "Mirroring to") \(kind) (\(pixelsWide)×\(pixelsHigh))")
    }

    func stop() {
        inputQueueProbeTimer?.cancel(); inputQueueProbeTimer = nil; inputQueueProbe.invalidate()
        stopFollowTimer()
        unregisterDisplayReconfiguration()
        endRemoteKeepAwake()
        arrangementLease.invalidate(); arrangementSession = UUID()
        keyboardSession.invalidate()
        inputInjector?.releaseAll()
        stopped = true
        remoteDisplayModes.restoreAll(ending: true)
        invalidateCapturePipeline(discardingLastFrame: true)
        stopCursorPositionEcho()
        cursorImageTimer?.cancel()
        cursorImageTimer = nil
        stream?.stopCapture { _ in }
        stream = nil
        let phoneDesktop = phoneDesktop
        if Thread.isMainThread { MainActor.assumeIsolated { phoneDesktop.finish() } }
        else { Task { @MainActor in phoneDesktop.finish() } }
        // Say goodbye first: a receiver that sees its USB link die with no word
        // reads it as an unplug and starts "Switching to Wi-Fi"; this tells it
        // the end is deliberate (PROTOCOL.md 6.8). Best effort, then close.
        if let conn = connection {
            let wasReady = connectionReady
            // Strong self on purpose: the controller drops its reference right
            // after stop(), and the goodbye must still go out.
            queue.async {
                if wasReady {
                    self.announceAndCancel(conn, json: "{\"type\":\"\(WireMessage.sessionEnd)\"}")
                } else {
                    conn.cancel()
                }
            }
        }
        connection = nil
        // Cursor-channel state is confined to `queue` (the 120Hz poll and the
        // UDP callbacks run there); tearing it down from the main actor races
        // them.
        queue.async { [weak self] in
            self?.windowListTask?.cancel()
            self?.stopArrangementReports()
            self?.stopKeyboardReports()
            self?.inputInjector?.releaseAll()
            self?.closeCursorChannel()
            self?.stopUpgradeProbing()
            self?.fileHost.reset()
            self?.captureRecoveryWork?.cancel()
            self?.captureRecoveryWork = nil
            // Scheduled from hello handling, which runs on `queue` too.
            self?.pendingReconfigure?.cancel()
            self?.pendingReconfigure = nil
        }
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil
        virtualDisplay = nil   // releasing it removes the display
        cancelDropReplayTimer()
        #if DEBUG
        queue.async { [weak self] in self?.cancelSettleRefinement() }
        #endif
        queue.async { [weak self] in
            self?.dialTask?.cancel()
            // Unblock a start() that is still waiting for the hello.
            self?.helloContinuation?.resume(throwing: CancellationError())
            self?.helloContinuation = nil
        }
    }

    /// Migrate the live session to another transport: swap the socket under
    /// the pipeline — virtual display, capture and encoder stay up (no
    /// display destroy/create, so no screen flash and no window reshuffle)
    /// while the connection redials over the new transport. The receiver
    /// treats it like any reconnect: the fresh connection replaces the old
    /// one and the video resyncs with a keyframe. Which transport to be on
    /// is the controller's call (cable-in upgrade, unplug failover).
    func switchTransport(to newTransport: SenderTransport, expectedPeerID: String) {
        queue.async { [weak self] in
            guard let self, !self.stopped,
                  DeviceIdentity.matches(self.peerIdentity.pinnedID, expectedPeerID) else { return }
            if case .tcp = newTransport, self.requiredPairedPeer == nil,
               let kind = self.lastHello?.device, kind != "Mac" {
                self.reportGone("Pair this phone with this Mac before switching to Wi-Fi. Open Find Macs on the phone, compare the codes and approve on both devices.")
                return
            }
            self.switchingTransport = true
            let label = if case .tcp = newTransport { "WiFi" } else { "USB" }
            Log.info("switching \(self.endpointName) to \(label)")
            // Tell the receiver before the old socket goes, so it can dim its
            // last frame and say "Switching to …" while the new link comes up
            // (PROTOCOL.md 6.8). After an unplug the old link is already dead
            // and this goes nowhere: the receiver infers that case itself.
            let outgoing = self.connectionReady ? self.connection : nil
            self.transport = newTransport
            self.applyTransportTuning()
            // Fresh grace window: if the new link can't come up either, the
            // session ends like any other disconnect instead of dialing
            // a dead transport forever.
            self.disconnectedSince = Date()
            self.connectionReady = false
            self.currentPathDirectLink = false   // the new transport re-classifies
            self.dialGeneration += 1   // a dial still in flight must not adopt
            let retiring = self.connection
            self.stopArrangementReports()
            self.stopKeyboardReports()
            self.inputInjector?.releaseAll()
            self.connection = nil
            if let outgoing, outgoing === retiring {
                self.announceAndCancel(outgoing,
                    json: "{\"type\":\"\(WireMessage.transportSwitch)\",\"to\":\"\(label == "WiFi" ? "wifi" : "usb")\"}")
            } else {
                retiring?.cancel()
            }
            self.closeCursorChannel()
            self.stopUpgradeProbing()
            self.pendingSends = 0
            // The encoder survives the socket swap. Its outstanding jobs
            // still count until their callbacks finish.
            self.connect()
        }
    }

    /// Send one last control message on `conn`, then close it once the bytes
    /// are out (or after 0.3 s, whichever is first). Must be called on `queue`.
    private func announceAndCancel(_ conn: NWConnection, json: String) {
        let payload = Data(json.utf8)
        var header = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &header, count: 4)
        frame.append(payload)
        var done = false
        let finish = {
            guard !done else { return }
            done = true
            conn.cancel()
        }
        let q = queue
        conn.send(content: frame, completion: .contentProcessed { _ in
            q.async { finish() }
        })
        q.asyncAfter(deadline: .now() + 0.3) { finish() }
    }

    // The controller's end() is idempotent, but several detectors (grace,
    // refusals, service withdrawal) can conclude "gone" repeatedly while the
    // stop is in flight — report once so the log tells the story once.
    private var goneReported = false

    /// Declare the device gone and end the session (must be called on `queue`).
    private func reportGone(_ reason: String, identityMismatch: Bool = false) {
        guard !goneReported, !stopped else { return }
        goneReported = true
        Log.info(reason)
        Task { @MainActor in
            if identityMismatch { self.onIdentityMismatch?() }
            self.onDisconnected?()
        }
    }

    /// A live connection just died (must be called on `queue`). On the
    /// direct cable link the death is almost always someone pulling the
    /// plug, and unplugging is how people intentionally end a session —
    /// falling back to WiFi would resurrect what they just killed. Every
    /// other path (WiFi, routed Ethernet, the dev loopback) keeps the
    /// redial loop: a drop there is never intent.
    private func linkDied(_ detail: String) {
        inputInjector?.releaseAll()
        fileHost.reset()
        if currentPathDirectLink, case .tcp = transport {
            reportGone("cable link lost (\(detail)) — unplugging means disconnect, ending session")
        } else {
            scheduleReconnect("link lost: \(detail)")
        }
    }

    /// (Re)decide whether the live session rides the direct host-to-host
    /// cable (must be called on `queue`). Address shape alone is not
    /// enough: on a bridged LAN a phone's Bonjour record can resolve to
    /// its fe80, and a DHCP-less switch hands out 169.254 to everyone —
    /// so the peer must also be a Mac receiver, the only receiver a TCP
    /// cable session can exist with (phones ride usbmuxd). Runs again when
    /// hello arrives: a fresh dial reaches ready before the first hello
    /// names the device.
    private func refreshDirectLinkClassification(for conn: NWConnection) {
        guard connection === conn, case .tcp = transport,
              lastHello?.device == "Mac",
              let path = conn.currentPath else {
            currentPathDirectLink = false
            return
        }
        let wired = !path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.loopback)
            && !path.usesInterfaceType(.cellular)
        currentPathDirectLink = wired
            && DirectCable.isLinkLocal(path.remoteEndpoint ?? conn.endpoint)
    }

    /// A dial was actively refused (must be called on `queue`). On a session
    /// that has streamed before, enough refusals in a row prove the receiver
    /// app is gone — end now instead of waiting out the grace.
    private func dialRefused() {
        guard everConnected, !stopped else { return }
        consecutiveRefusals += 1
        if consecutiveRefusals >= refusalsBeforeGivingUp {
            reportGone("dial refused \(consecutiveRefusals)x — receiver app is gone, ending session")
        }
    }

    /// The receiver's Bonjour advertisement disappeared (the system
    /// deregisters a dead app's service within ~1s, while a suspended app
    /// keeps it). Only meaningful once the connection is already down —
    /// a live connection outranks a flapping mDNS cache. Together they
    /// prove a WiFi receiver quit, where dials just stall instead of
    /// being refused.
    func peerServiceWithdrawn() {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.everConnected,
                  !self.connectionReady, !self.switchingTransport else { return }
            // Bonjour withdrawal can also mean roaming or network loss. It
            // does not prove the app quit; only its explicit closing message
            // does. Keep the existing bounded recovery deadline.
            if self.disconnectedSince == nil { self.disconnectedSince = Date() }
            Task { await self.status("Receiver is no longer discovered — retrying briefly…") }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // A retired stream commonly reports its stop after the replacement is
        // already live. It must not tear down that replacement (#203).
        guard stream === self.stream else { return }
        Log.info("stream stopped with error: \(error)")
        // The user stopped this capture from the system UI (the menu bar's
        // recording indicator / "Stop Extending"). That is a disconnect, not
        // a fault: restarting capture would defy the user — and macOS
        // answers such defiance by saving display state that keeps this
        // identity from ever coming online again (#206). Hand it to the
        // controller to honor exactly like the in-app Disconnect.
        if let scError = error as? SCStreamError, scError.code == .userStopped,
           consoleIsInteractive {
            Task { @MainActor in self.onCaptureStoppedByUser?() }
            return
        }
        Task { await status("Capture stopped: \(error.localizedDescription)") }
        if remoteWireMode != nil {
            invalidateCapturePipeline(discardingLastFrame: true)
            self.stream = nil
            let reason = "Screen capture on the Mac stopped (\(error.localizedDescription))."
            Task { @MainActor in self.onRemoteCaptureEnded?(reason) }
            return
        }
        // E.g. display sleep can tear the virtual display down underneath the
        // stream — rebuild instead of sitting dead until an app restart.
        guard !stopped, mode == .extend else { return }
        invalidateCapturePipeline()
        self.stream = nil
        scheduleCaptureRecovery()
    }

    /// Retry until capture is back. Per issue #29 fix-plan point 1: a dead
    /// stream does NOT mean the display is gone. If our own virtual display
    /// still exists, just re-attach the capture to it — rebuilding the display
    /// (destroy+create) is what killed the NEIGHBOR's stream and ping-ponged
    /// the infinite rebuild loop. Only do a full `reconfigure` when the display
    /// is actually gone (e.g. display sleep tore it down).
    private func scheduleCaptureRecovery() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.captureRecoveryWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.runCaptureRecoveryRound() }
            self.captureRecoveryWork = work
            self.queue.asyncAfter(deadline: .now() + 3.0, execute: work)
        }
    }

    /// On `queue`: one recovery tick armed by `scheduleCaptureRecovery`.
    private func runCaptureRecoveryRound() {
        captureRecoveryWork = nil
        guard !stopped, !captureRecoveryInFlight, stream == nil, !releasedForRenumbering,
              let hello = lastHello else { return }
        guard consoleCanCapture else {
            if !waitingForConsole {
                waitingForConsole = true
                Log.info("capture down while the display sleeps or the screen is locked — waiting for the user before retrying")
            }
            scheduleCaptureRecovery()
            return
        }
        if waitingForConsole {
            waitingForConsole = false
            Log.info("console is back — resuming capture recovery")
        }
        captureRecoveryInFlight = true
        // Does our virtual display still exist? CGDisplayBounds returns a
        // zero rect for an unknown id, so a non-empty bounds means it's live.
        // Test isEmpty, not isNull: isNull is only true for the special
        // CGRect.null, so it reads as "live" for a dead display too and the
        // rebuild fallback below would become unreachable.
        if let vd = self.virtualDisplay,
           !CGDisplayBounds(vd.displayID).isEmpty {
            Log.info("capture died — display still present, re-attaching capture only (#29)")
            Task {
                do {
                    let display = try await self.findSCDisplay(id: vd.displayID)
                    // Capture at the display's pixel resolution (points × its
                    // scale), not SCDisplay.width (logical points) — matches setupExtend.
                    try await self.startCapture(display: display,
                                                sourcePixelsWide: vd.pixelsWide,
                                                sourcePixelsHigh: vd.pixelsHigh,
                                                receiver: hello)
                    self.needsKeyframe = true
                } catch {
                    Log.info("re-attach failed (\(error)) — falling back to full rebuild")
                    await self.reconfigure(hello)
                }
                self.queue.async { self.recoveryRoundEnded() }
            }
            return
        }
        // Display genuinely gone — full rebuild (preserves old behavior).
        Log.info("capture died — rebuilding pipeline")
        Task {
            await self.reconfigure(hello)
            self.queue.async { self.recoveryRoundEnded() }
        }
    }

    /// SCK can report `.userStopped` for stops the user did not initiate
    /// when the console goes non-interactive (screen lock, fast user
    /// switch). Only a stop from an interactive console can be a deliberate
    /// menu-bar "stop sharing"; everything else stays on the recovery path,
    /// which was already how those transitions healed before this check
    /// existed.
    private var consoleIsInteractive: Bool {
        MacSessionLockState.current().isInteractive
    }

    /// Whether a recovery attempt can succeed right now. SCK finds no
    /// capturable displays while the main display sleeps or the screen is
    /// locked (display sleep drops capture seconds before the lock engages),
    /// so attempts then are doomed and must not count against the budget.
    private var consoleCanCapture: Bool {
        consoleIsInteractive && CGDisplayIsAsleep(CGMainDisplayID()) == 0
    }

    /// On `queue`: after a recovery round, re-arm the loop while capture is
    /// still down — up to the cap, then declare the session gone. A capture
    /// dead this many rounds is not coming back by itself, and ending the
    /// session (display torn down, reconnect is the user's call) beats
    /// hammering WindowServer with create/destroy cycles forever.
    private func recoveryRoundEnded() {
        captureRecoveryInFlight = false
        guard stream == nil else {
            captureRecoveryFailures = 0
            return
        }
        captureRecoveryFailures += 1
        guard captureRecoveryFailures < maxCaptureRecoveryFailures else {
            Task { await status("Capture could not be restarted") }
            reportGone("capture recovery failed \(captureRecoveryFailures)x — ending session")
            return
        }
        scheduleCaptureRecovery()
    }

    // MARK: - Connection (with retry)

    // Guards against a stale async USB dial adopting after a newer one (or a
    // migration) superseded it. Only touched on `queue`. Superseding also
    // cancels the dial itself: an accessory dial opens the app on the
    // device and holds the device for up to a minute.
    private var dialGeneration = 0 {
        didSet { dialTask?.cancel() }
    }
    private var dialTask: Task<Void, Never>?
    // Encoded output is asynchronous. Tag it with the connection that was
    // active at submission so an old WiFi frame cannot become the first video
    // payload after a live migration to cable. Only touched on `queue`.
    private var connectionGeneration: UInt64 = 0

    private func connect() {
        guard !stopped else { return }
        switch transport {
        case .tcp(let endpoint): connectTCP(endpoint)
        case .usb(let udid, let port):
            connectWired { (try await Usbmux.dial(udid: udid, port: port, queue: self.queue), nil) }
        case .accessory(let serial):
            connectWired { try await AOA.dial(serial: serial, queue: self.queue) }
        }
    }

    /// Bookkeeping shared by both transports once a connection is live.
    private func becomeReady(_ conn: NWConnection) {
        Log.info("connection ready to \(endpointName)")
        fileHost.reset()
        trackpadLastMoveAt = nil
        trackpadArrivalMax = 0; trackpadHandlerMax = 0
        trackpadMovesReceived = 0;trackpadMovesStale = 0
        trackpadArrivalGaps.removeAll(keepingCapacity:true);trackpadHandlerTimes.removeAll(keepingCapacity:true)
        inputLatencies.removeAll(keepingCapacity:true)
        connectionGeneration &+= 1
        let readyGeneration = connectionGeneration
        // Per-session; the receiver rewound its floor with the connection.
        // Keep both cursor-side resets on the cursor queue so reconnects do
        // not race the 120 Hz sampler. Publishing the matching generation in
        // the same block lets queued samples from the retired session be
        // rejected when they eventually reach the sender queue.
        cursorQueue.async {
            self.cursorSeq = 0
            self.lastCursorSent = (-1, -1, false)
            self.cursorSessionGeneration = readyGeneration
            self.pointerPollKey = nil
        }
        endPointerFeedback()
        needsKeyframe = true   // new peer needs SPS/PPS + IDR
        resetFrameRateLimiterForReconnect()
        // Announce an already-running stream before enabling frame sends on
        // this socket. VideoToolbox callbacks run independently of `queue`, so
        // setting connectionReady first would allow the reconnect IDR to win.
        stopArrangementReports()
        stopKeyboardReports()
        helloSeenOnConnection = false
        offeredMacApps = []; macAppsOffered = false
        connectionReady = false
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.stopped, self.connection === conn,
                  !self.helloSeenOnConnection else { return }
            if self.switchingTransport {
                self.switchingTransport = false
                Task { @MainActor in self.onTransportUnavailable?() }
            }
            self.scheduleReconnect("hello deadline")
        }
        // Keep cached pixels: ScreenCaptureKit stays quiet on a static
        // display, and the watchdog needs them to force the reconnect IDR.
        cancelDropReplayTimer()
        // A reconnect can recreate the phone's video view with no cursor
        // sprite; the sprite is otherwise only sent on shape change, so the
        // cursor would stay invisible until the user hovers something that
        // changes it. Reset the dedup state to re-send sprite + position to
        // the fresh peer — the cursor analogue of forcing a keyframe.
        lastCursorPNGHash = 0
        lastReceived = Date()  // fresh grace period for the watchdog
        // An established connection whose interface vanishes does NOT get a
        // .failed/.waiting state update — NW keeps it and flags it non-viable
        // (field-tested: pulling the USB-C cable left the state handler
        // silent and only the 5s watchdog noticed). Viability is the prompt
        // unplug signal. Only the direct cable link acts on it: WiFi blips
        // go non-viable routinely and NW rides them out on its own, and a
        // docked Mac losing its Ethernet (undock) should fall back to WiFi,
        // not end the session.
        conn.viabilityUpdateHandler = { [weak self] viable in
            guard let self, self.connection === conn, !viable,
                  self.currentPathDirectLink else { return }
            self.linkDied("path no longer viable")
        }
        receiveControl(on: conn)
        refreshDirectLinkClassification(for: conn)
        if let path = conn.currentPath {
            let wired = !path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.loopback)
                && !path.usesInterfaceType(.cellular)
            currentPathUsesWiFi = path.usesInterfaceType(.wifi)
            let names = path.availableInterfaces.map(\.name).joined(separator: ",")
            Log.info("connection path to \(endpointName): \(names) wired=\(wired) direct=\(currentPathDirectLink)")
            Task { @MainActor in self.onTransportPath?(wired) }
        }
        // -forceUpgradeProbe YES: dev knob — loopback runs never look like
        // WiFi, so this is the only way to exercise probe+migrate on one Mac.
        if currentPathUsesWiFi || UserDefaults.standard.bool(forKey: "forceUpgradeProbe") {
            startUpgradeProbing()
        } else {
            stopUpgradeProbing()   // already off WiFi — nothing better to find
        }
        Task { await self.status("Connected to \(self.endpointName)") }
    }

    // MARK: - Cable upgrade (PROTOCOL.md 6.4)

    /// Arm the periodic probe. Cheap when there is nothing to find: with no
    /// advertised addresses, or on the USB transport, it never fires a dial.
    private func startUpgradeProbing() {
        lastLoggedCandidates = []
        upgradeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.0, repeating: 10.0)
        timer.setEventHandler { [weak self] in self?.probeForCablePath() }
        timer.resume()
        upgradeTimer = timer
        wiredPathMonitor?.cancel()
        let monitor = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
        // The handler also fires once at start with the current state; only
        // a transition to satisfied means a cable was just plugged.
        var wasSatisfied: Bool? = nil
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            defer { wasSatisfied = satisfied }
            guard let self, satisfied, wasSatisfied == false else { return }
            Log.info("local wired path appeared — probing cable paths now")
            self.probeForCablePath(force: true)
        }
        monitor.start(queue: queue)
        wiredPathMonitor = monitor
    }

    private func stopUpgradeProbing() {
        upgradeTimer?.cancel()
        upgradeTimer = nil
        wiredPathMonitor?.cancel()
        wiredPathMonitor = nil
        probeRoundGeneration += 1   // orphan any pending sweep
        upgradeProbes.forEach { $0.cancel() }
        upgradeProbes.removeAll()
    }

    /// One probe round: dial every candidate (receiver address × local
    /// interface for link-local IPv6) with WiFi forbidden. mDNS resolution
    /// stalls under interface restrictions; literal addresses do not.
    private func probeForCablePath(force: Bool = false) {
        guard !stopped, connectionReady,
              currentPathUsesWiFi || UserDefaults.standard.bool(forKey: "forceUpgradeProbe"),
              case .tcp = transport, !peerAddrs.isEmpty else { return }
        if force {
            // Something changed (peer re-hello, local interface up): a round
            // of stale candidates still in flight must not swallow this one.
            upgradeProbes.forEach { $0.cancel() }
            upgradeProbes.removeAll()
        } else {
            guard upgradeProbes.isEmpty else { return }   // a round is still in flight
        }

        // Directly-dialable addresses first (IPv4, routable IPv6): they are
        // one candidate each and usually enough. Link-local IPv6 needs a
        // local zone and fans out across interfaces, so it goes last and
        // only across interfaces that hold a link-local themselves — a cap
        // eaten by dead scopes would starve the real candidates.
        var candidates: [NWEndpoint.Host] = []
        var linkLocal: [NWEndpoint.Host] = []
        let scopes = Self.candidateInterfaceNames()
        for addr in peerAddrs {
            if addr.lowercased().hasPrefix("fe80:") {
                for iface in scopes {
                    linkLocal.append(NWEndpoint.Host("\(addr)%\(iface)"))
                }
            } else {
                candidates.append(NWEndpoint.Host(addr))
            }
        }
        candidates.append(contentsOf: linkLocal)
        guard !candidates.isEmpty else { return }
        // Log a round only when its candidate set differs from the last
        // logged one: the first round of a session and every cable-plug
        // transition show up, an unchanged set repeating every 10s does not.
        let candidateNames = candidates.prefix(16).map { "\($0)" }
        if candidateNames != lastLoggedCandidates {
            lastLoggedCandidates = candidateNames
            Log.info("probing \(candidateNames.count) candidate cable paths"
                     + " (direct \(candidates.count - linkLocal.count),"
                     + " fe80 scopes \(scopes.joined(separator: ","))) — repeats every 10s")
        }
        probeRoundGeneration += 1
        let round = probeRoundGeneration

        for host in candidates.prefix(16) {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            params.prohibitedInterfaceTypes = [.wifi, .cellular]
            let probe = NWConnection(host: host, port: 9000, using: params)
            upgradeProbes.append(probe)
            probe.stateUpdateHandler = { [weak self] state in
                guard let self, self.upgradeProbes.contains(where: { $0 === probe }) else { return }
                switch state {
                case .ready:
                    if let path = probe.currentPath, !path.usesInterfaceType(.wifi) {
                        self.migrate(to: probe)
                    } else {
                        self.upgradeProbes.removeAll { $0 === probe }
                        probe.cancel()
                    }
                case .failed, .waiting:
                    self.upgradeProbes.removeAll { $0 === probe }
                    probe.cancel()
                default: break
                }
            }
            probe.start(queue: queue)
        }
        // Sweep stragglers so the next round starts clean. Generation-gated:
        // a forced round may have replaced this one, and the old sweep must
        // not cancel the new round's probes mid-dial.
        queue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, self.probeRoundGeneration == round else { return }
            self.upgradeProbes.forEach { $0.cancel() }
            self.upgradeProbes.removeAll()
        }
    }

    /// Swap the live session onto the probed connection. Same shape as a
    /// reconnect: the receiver parks the newcomer, adopts it on our first
    /// bytes, and the abandoned WiFi socket's EOF is ignored as stale.
    private func migrate(to conn: NWConnection) {
        let names = conn.currentPath?.availableInterfaces.map(\.name)
            .joined(separator: ",") ?? "?"
        Log.info("cable path answered (\(names)) — migrating the session off WiFi")
        upgradeProbes.removeAll { $0 === conn }
        stopUpgradeProbing()
        dialGeneration += 1   // a redial in flight must not clobber this
        closeCursorChannel()  // rebuilt from the next hello on the new path
        // Close the video gate before publishing the new socket. Encoded
        // callbacks deliver on `queue` and carry the old connection generation,
        // so anything already in flight is either sent on WiFi before this
        // method runs or discarded after the generation advances below.
        connectionReady = false
        inputInjector?.releaseAll()
        stopArrangementReports()
        stopKeyboardReports()
        // Detach the old connection's handler BEFORE cancelling: its
        // .cancelled callback arrives after becomeReady below and would
        // reset connectionReady, silently blackholing every send on the
        // migrated connection.
        connection?.stateUpdateHandler = nil
        connection?.viabilityUpdateHandler = nil
        connection?.cancel()
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === conn else { return }
            switch state {
            case .failed(let error):
                Log.info("connection failed: \(error)")
                self.connectionReady = false
                self.linkDied("failed: \(error)")
            case .waiting(let error):
                Log.info("connection waiting: \(error) — will retry")
                self.connectionReady = false
                self.linkDied("waiting: \(error)")
            case .cancelled:
                self.connectionReady = false
            default: break
            }
        }
        becomeReady(conn)
    }

    /// Local zones a link-local probe could ride: interfaces that are up,
    /// not loopback, and hold a link-local IPv6 address of their own (a
    /// scope with no fe80 of its own answers every dial with "network is
    /// down"). Names only — the probe carries the actual restriction via
    /// prohibitedInterfaceTypes.
    private static func candidateInterfaceNames() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET6) else { continue }
            let name = String(cString: ifa.ifa_name)
            // anpi* completes TCP handshakes but cannot carry the stream —
            // see the matching exclusion in StreamReceiver.
            if name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("utun")
                || name.hasPrefix("gif") || name.hasPrefix("stf")
                || name.hasPrefix("anpi") { continue }
            let isLinkLocal = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                var a = $0.pointee.sin6_addr
                return withUnsafeBytes(of: &a) { $0[0] == 0xfe && ($0[1] & 0xc0) == 0x80 }
            }
            guard isLinkLocal else { continue }
            if !result.contains(name) { result.append(name) }
        }
        return result
    }

    /// Set only by an explicitly verified pair before the pipeline starts.
    var requiredPairedPeer: (peerID: String, identity: String)?
    /// Remote Control: nonce of the attempt this sender serves; keys the TLS session.
    var remoteSessionNonce: Data?
    private let remoteWireMode: RemoteAccess.Mode?
    private let localDesktop: Bool
    var pairedWiFiEndpoint: NWEndpoint?
    var pairedWiFiFallbackEndpoint: NWEndpoint?
    func configurePairedPeer(peerID: String, identity: String, endpoint: NWEndpoint) {
        queue.async {
            self.requiredPairedPeer = (peerID, identity)
            self.pairedWiFiEndpoint = endpoint
            self.pairedWiFiFallbackEndpoint = nil
            self.closeCursorChannel()
        }
    }

    private func connectTCP(_ endpoint: NWEndpoint) {
        let endpoint = requiredPairedPeer == nil ? endpoint : (pairedWiFiEndpoint ?? endpoint)
        let options = NWProtocolTCP.Options()
        options.noDelay = true   // latency matters more than throughput here
        // No interface steering: macOS already ranks a Thunderbolt Bridge or
        // Ethernet link above WiFi, so a plain dial lands on the cable when
        // there is one (field-tested: en10 chosen over en0). A WiFi-prohibited
        // pre-dial was tried and only ever hung until its timeout, adding 2s
        // to every connect. becomeReady reports which path won.
        let params: NWParameters
        if let pair = requiredPairedPeer {
            do {
                guard let key = try SecurePairingKeyStore.load(peerID: pair.peerID) else {
                    reportGone("Paired key missing — pair again before connecting")
                    return
                }
                // Remote Control: forward-secret ECDHE-PSK suite and a separate key
                // purpose. Never the LAN suite, never plaintext (no fallback).
                if let remoteWireMode {
                    guard let session = remoteSessionNonce, session.count == 16 else {
                        reportGone("Remote Control attempt missing — refusing to dial"); return
                    }
                    params = RemoteAccess.transportParameters(pairingKey: key, identity: pair.identity, session: session, mode: remoteWireMode)
                } else {
                    params = PairedTransport.parameters(key: key, identity: pair.identity)
                }
            } catch {
                reportGone("Paired key unavailable — pair again before connecting")
                return
            }
        } else {
            guard remoteWireMode == nil else { reportGone("Away from Home requires a paired device"); return }
            params = NWParameters(tls: nil, tcp: options)
        }
        let conn = NWConnection(to: endpoint, using: params)
        connection = conn
        // A dial to a withdrawn Bonjour service (receiver asleep or app
        // closed) sits in .preparing forever — it neither fails nor resolves
        // when the service later returns, observed on macOS 26. Give every
        // dial a deadline and redial fresh: a new NWConnection re-runs
        // Bonjour resolution, so the retry loop reaches the receiver the
        // moment it advertises again.
        let generation = dialGeneration
        queue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self, generation == self.dialGeneration, !self.stopped,
                  self.connection === conn, conn.state != .ready else { return }
            Log.info("dial timed out in \(conn.state) — redialing")
            self.scheduleReconnect("dial deadline")
        }
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === conn else { return }
            switch state {
            case .ready:
                self.becomeReady(conn)
            case .failed(let error):
                Log.info("connection failed: \(error)")
                self.connectionReady = false
                if case .posix(let code) = error, code == .ECONNREFUSED {
                    self.dialRefused()
                }
                // Dial-phase state: this connection never carried the
                // session, so its failure says nothing about a cable —
                // plain reconnect, under the grace/refusal rules.
                self.scheduleReconnect("dial failed")
            case .waiting(let error):
                // On loopback there is no "path change" to wake us up again
                // (e.g. a manual -host tunnel not started yet) — treat
                // waiting as failure and poll by reconnecting.
                Log.info("connection waiting: \(error) — will retry")
                self.connectionReady = false
                // Read the queue-confined flag here (handler runs on queue),
                // not inside the detached status Task.
                let text = self.awaitingWake
                    ? "\(self.endpointName) is asleep — reconnects when it wakes…"
                    : "Waiting for receiver at \(self.endpointName)…"
                Task { await self.status(text) }
                self.scheduleReconnect("dial waiting")
            case .cancelled:
                if self.connection === conn { self.connectionReady = false }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    /// Dial over the cable: macOS's built-in usbmuxd for iPhones and iPads,
    /// accessory mode for Android — no external tunnel needed. The dial may
    /// already have read the receiver's first message (accessory mode, where
    /// only hello proves the app opened); it is handled right after adoption.
    /// The handshake is async, so adoption is gated on `dialGeneration`.
    private func connectWired(_ dial: @escaping () async throws -> (NWConnection, Data?)) {
        dialGeneration += 1
        let generation = dialGeneration
        dialTask = Task { [weak self] in
            guard let self else { return }
            do {
                let (conn, firstMessage) = try await dial()
                queue.async {
                    guard generation == self.dialGeneration, !self.stopped else {
                        conn.cancel()
                        return
                    }
                    // A dial deadline can fire between the dial returning
                    // and this block; adopting the cancelled socket would
                    // look connected until the watchdog noticed.
                    guard conn.state == .ready else {
                        conn.cancel()
                        self.scheduleReconnect("USB adoption not ready")
                        return
                    }
                    self.connection = conn
                    conn.stateUpdateHandler = { [weak self] state in
                        guard let self, self.connection === conn else { return }
                        switch state {
                        case .failed(let error):
                            Log.info("usb connection failed: \(error)")
                            self.connectionReady = false
                            self.scheduleReconnect("USB connection failed")
                        case .cancelled:
                            // A retired socket closing late must not mark its
                            // replacement not-ready.
                            if self.connection === conn { self.connectionReady = false }
                        default:
                            break
                        }
                    }
                    self.becomeReady(conn)
                    if let firstMessage { self.handleControl(firstMessage) }
                }
            } catch {
                queue.async {
                    guard generation == self.dialGeneration, !self.stopped else { return }
                    if self.switchingTransport {
                        self.switchingTransport = false
                        Task { @MainActor in self.onTransportUnavailable?() }
                    }
                    // Distinct guidance per failure: cable missing vs app
                    // closed. Composed on `queue`: awaitingWake lives there.
                    let hint: String
                    switch error {
                    case Usbmux.Failure.noDevice:
                        Task { @MainActor in self.onUSBUnavailable?() }
                        hint = "Waiting for a USB device — plug in the iPhone or iPad…"
                    case AOA.Failure.noDevice:
                        Task { @MainActor in self.onUSBUnavailable?() }
                        hint = "Waiting for the Android device — plug it in…"
                    case AOA.Failure.notAccessory:
                        // A locked device refuses accessory mode until unlocked.
                        hint = self.awaitingWake
                            ? "\(self.endpointName) is asleep — reconnects when it wakes…"
                            : "Unlock the Android device to connect over USB…"
                    case AOA.Failure.noApp:
                        // Every accessory dial opens the app on the device,
                        // so retrying a device that never answered would
                        // keep popping a dialog: give up unless the session
                        // already streamed (a dropped link) or waits for
                        // the device to wake (it answers once unlocked).
                        if self.awaitingWake {
                            hint = "\(self.endpointName) is asleep — reconnects when it wakes…"
                        } else if self.everConnected {
                            self.dialRefused()
                            hint = "Device found — open the SideExtend app on it…"
                        } else {
                            // Never answered: end like a receiver that quit, so
                            // auto-connect leaves the device alone until it is
                            // replugged or connected by hand.
                            hint = "Install SideExtend on the Android device and allow it to use the USB accessory"
                            if !self.goneReported, !self.stopped {
                                self.goneReported = true
                                Log.info("SideExtend did not open on the Android device — ending session")
                                Task { @MainActor in self.onPeerClosed?(false) }
                            }
                        }
                    case Usbmux.Failure.refused:
                        self.dialRefused()
                        hint = self.awaitingWake
                            ? "\(self.endpointName) is asleep — reconnects when it wakes…"
                            : "Device found — open the SideExtend app on it…"
                    default:
                        Log.info("usb dial failed: \(error)")
                        hint = "USB connection failed: \(error.localizedDescription)"
                    }
                    Task { await self.status(hint) }
                    self.scheduleReconnect("USB dial failed")
                }
            }
        }
    }

    private func scheduleReconnect(_ reason: String) {
        guard !stopped else { return }
        Log.info("stream reconnect: \(reason)")
        // A phone request supplies a fresh authenticated host/port. Try that
        // directly first; only a later failure falls back to fresh Bonjour
        // resolution, still using the identical paired TLS identity/key.
        if let fallback = pairedWiFiFallbackEndpoint {
            pairedWiFiEndpoint = fallback; pairedWiFiFallbackEndpoint = nil
            Log.info("paired stream retry: resolving Bonjour fallback after direct route")
        }
        stopArrangementReports()
        stopKeyboardReports()
        inputInjector?.releaseAll()
        guard !stopped else { return }
        if everConnected {
            if let since = disconnectedSince {
                if Date().timeIntervalSince(since) > disconnectGraceSeconds {
                    reportGone("device gone for >\(Int(disconnectGraceSeconds))s — ending session")
                    return
                }
            } else {
                disconnectedSince = Date()
                Task { await status("Connection lost — retrying for \(Int(disconnectGraceSeconds))s…") }
            }
        }
        connectionReady = false
        // Whatever this session rode is gone; deciding to redial means it is
        // an ordinary reconnecting session now. A stale direct-link flag here
        // would let the first dial hiccup end the session via linkDied.
        currentPathDirectLink = false
        dialGeneration += 1   // a USB dial still in flight must not adopt
        let generation = dialGeneration
        connection?.cancel()
        connection = nil
        windowListTask?.cancel()
        closeCursorChannel()   // rebuilt from the next hello
        pendingSends = 0
        // Outstanding encoder jobs survive redial and retire normally.
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            // Generation-guarded so a switchTransport (or another reconnect)
            // that landed in this 1s window supersedes this dial instead of
            // racing it — otherwise the queued connect() re-dials the new
            // transport, briefly running two live connections. (No bare
            // self-rescheduling asyncAfter — the pattern banned in #76.)
            guard let self, generation == self.dialGeneration, !self.stopped else { return }
            self.connect()
        }
    }

    // MARK: - Liveness (ping + watchdog)

    private func schedulePing() {
        queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, !self.stopped else { return }
            if self.connectionReady {
                // Liveness + send-side health for the phone's overlay.
                let elapsed = Date().timeIntervalSince(self.capWindowStart)
                let capFps = elapsed > 0 ? Int(Double(self.capFrames) / elapsed) : 0
                self.capFrames = 0
                self.capWindowStart = Date()
                let sorted = self.inputLatencies.sorted()
                let inp50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2].rounded()
                let inp95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))].rounded()
                // Report this interval, not an old rolling tail that remains
                // high long after the user has stopped moving. Additive fields
                // let newer diagnostics distinguish no samples from low age.
                self.inputLatencies.removeAll(keepingCapacity:true)
                self.sendJSONFrame("{\"type\":\"ping\",\"drops\":\(self.dropsTotal),\"encDrops\":\(self.dropsEncTotal),\"netDrops\":\(self.dropsNetTotal),\"pending\":\(self.pendingSends),\"inp50\":\(inp50),\"inp95\":\(inp95),\"inpMax\":\(sorted.last?.rounded() ?? 0),\"inpSamples\":\(sorted.count),\"capFps\":\(capFps)}")
                self.pollPhoneClipboard()
                self.fileHost.expireIfIdle().replies.forEach(self.sendJSONObject)
            }
            self.schedulePing()
        }
    }

    private func scheduleWatchdog() {
        queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, !self.stopped else { return }
            if self.connectionReady, Date().timeIntervalSince(self.lastReceived) > 5 {
                // A suspended receiver app (user switched apps) goes silent
                // like this while its kernel still accepts redials — the
                // session and display are kept on purpose so the user's
                // window arrangement survives until they come back. Genuine
                // network loss fails the redials and ends via the grace.
                if self.currentPathDirectLink, case .tcp = self.transport {
                    // Backstop for the viability handler: silence on the
                    // direct cable is an unplug (or a dead peer) — never
                    // redial onto WiFi.
                    self.linkDied("silent for >5s")
                } else {
                    Log.info("watchdog: nothing from the phone for >5s — reconnecting")
                    // Can't tell a backgrounded receiver from a brief stall here
                    // (both go silent while redials still succeed) — hedge.
                    Task { await self.status("\(self.endpointName) is silent — keeping the display (app in background or brief stall)") }
                    self.scheduleReconnect("watchdog silence")
                }
            }
            // The disconnect grace is otherwise only evaluated when a dial
            // changes state — a dial stuck in .preparing (withdrawn Bonjour
            // service) would keep a dead session's display up forever.
            // Enforce it from here too, where the clock always ticks.
            if !self.connectionReady, self.everConnected,
               let since = self.disconnectedSince,
               Date().timeIntervalSince(since) > self.disconnectGraceSeconds {
                self.reportGone("device gone for >\(Int(self.disconnectGraceSeconds))s — ending session")
            }
            // A reconnect on a static screen produces no capture frames, so
            // the receiver would stay black — replay the last frame as IDR.
            if self.connectionReady, self.needsKeyframe,
               Date().timeIntervalSince(self.lastCaptureAt) > 1,
                let pixelBuffer = self.lastPixelBuffer {
                Log.info("static screen after reconnect to \(self.endpointName) — replaying last frame as keyframe")
                self.encode(pixelBuffer, pts: CMClockGetTime(CMClockGetHostTimeClock()),
                            generation: self.captureGenerationNow)
            }
            self.scheduleWatchdog()
        }
    }

    // MARK: - Local cursor echo (Mac -> phone)

    private func startCursorEcho() {
        guard localCursor else { return }
        let displayID = captureDisplayID
        cursorQueue.async { [weak self] in
            guard let self else { return }
            self.cursorTimer?.cancel()
            self.lastCursorSent = (-1, -1, false)
            let timer = DispatchSource.makeTimerSource(queue: self.cursorQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(8))   // 120Hz
            timer.setEventHandler { [weak self] in
                self?.pollCursorPosition(displayID: displayID)
            }
            timer.resume()
            self.cursorTimer = timer
        }
        scheduleCursorImagePoll()
    }

    private func stopCursorPositionEcho() {
        cursorQueue.async { [weak self] in
            self?.cursorTimer?.cancel()
            self?.cursorTimer = nil
        }
    }

    /// Sprite changes (arrow ↔ I-beam ↔ resize…) must land fast or the wrong
    /// cursor shows over hot areas — poll at 30Hz on the main thread (NSCursor
    /// is AppKit), hash the raw bitmap, and only PNG-encode + send on change.
    ///
    /// A dedicated timer (cancelled+replaced here, like cursorTimer above) — not
    /// a self-rescheduling asyncAfter chain. Every rebuild re-enters
    /// startCursorEcho, and sleep/wake rebuilds happen often; a recursive chain
    /// guarded only by `stopped` would stack one extra 30Hz main-thread
    /// TIFF-encode loop per rebuild, creeping CPU to ~50% until a restart (#75).
    private func scheduleCursorImagePoll() {
        cursorImageTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.033, repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped, self.localCursor else { return }
            self.pollCursorImage()
        }
        timer.resume()
        cursorImageTimer = timer
    }

    private func pollCursorPosition(displayID captured: CGDirectDisplayID) {
        // The viewed display can change under a running echo timer; positions
        // travel in video-frame coordinates (identical to before on the own display).
        let current = viewMappingSnapshot
        let mapping = current.displayID != 0 ? current : DisplayViewMapping(displayID: captured)
        let displayID = mapping.displayID
        guard !stopped, displayID != 0,
              let loc = CGEvent(source: nil)?.location else { return }
        cursorNetworkLock.lock(); let pointerLive = pointerFeedbackLive; cursorNetworkLock.unlock()
        if pointerLive {
            // Authenticated pointer session: no legacy `cursor` echo. Publish
            // from `queue` when the readback or view changed, and at ~10 Hz so
            // a display rearrangement still reaches the phone as a new epoch.
            pointerPollTick &+= 1
            let key = (x: loc.x, y: loc.y, view: mapping)
            let changed = pointerPollKey.map { $0.x != key.x || $0.y != key.y || $0.view != key.view } ?? true
            pointerPollKey = key
            if changed || pointerPollTick % 12 == 0 {
                queue.async { [weak self] in self?.emitPointerFeedback() }
            }
            return
        }
        let bounds = mapping.bounds(display: CGDisplayBounds)
        guard bounds.width > 0, bounds.height > 0 else { return }
        if bounds.contains(loc) {
            let video = mapping.videoNormalized(CGPoint(x: (loc.x - bounds.minX) / bounds.width,
                                                        y: (loc.y - bounds.minY) / bounds.height))
            let x = video.x, y = video.y
            if !lastCursorSent.visible
                || abs(x - lastCursorSent.x) > 0.0004 || abs(y - lastCursorSent.y) > 0.0004 {
                lastCursorSent = (x, y, true)
                sendCursor(String(format: "\"x\":%.4f,\"y\":%.4f,\"v\":1", x, y))
            }
        } else if lastCursorSent.visible {
            lastCursorSent.visible = false
            sendCursor("\"v\":0")
        }
    }

    /// Cursor position: UDP side channel while it is up, TCP otherwise. The
    /// datagram carries a sequence so the receiver can drop reordered ones;
    /// the TCP frame is byte-identical to the pre-side-channel wire. Never
    /// blocks: a send on a dead UDP socket just fails in its completion.
    private func sendCursor(_ fields: String) {
        cursorSeq &+= 1
        let sessionGeneration = cursorSessionGeneration
        let message = "{\"type\":\"cursor\",\(fields),\"s\":\(cursorSeq)}"
        cursorNetworkLock.lock()
        let udp = cursorConnection
        let udpReady = cursorConnectionReady
        let udpConfirmed = cursorChannelConfirmed
        let udpGeneration = cursorConnectionGeneration
        cursorNetworkLock.unlock()
        if let udp, udpReady, udpGeneration == sessionGeneration {
            udp.send(content: Data(message.utf8), completion: .contentProcessed { _ in })
            if udpConfirmed { return }
        }
        // Before the UDP ack (and whenever UDP is unavailable), retain the
        // established TCP fallback. Its queue may be busy with video, but a
        // confirmed side channel never takes this path.
        queue.async { [weak self] in
            guard let self, self.connectionGeneration == sessionGeneration else { return }
            self.sendJSONFrame(message)
        }
    }

    /// Dial the receiver's UDP cursor port (must be called on `queue`). WiFi
    /// only: usbmuxd tunnels TCP streams, there is no UDP through it. The
    /// host is the one the live TCP connection actually reached, so a
    /// Bonjour or Thunderbolt-bridged dial lands on the same interface. Any
    /// failure here is silent: the cursor keeps riding TCP.
    private func openCursorChannel(port: Int) {
        // Paired sessions carry cursor and touch on authenticated TLS TCP.
        guard requiredPairedPeer == nil else { closeCursorChannel(); return }
        guard case .tcp = transport, let conn = connection, connectionReady,
              port > 0, port <= Int(UInt16.max),
              let udpPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            closeCursorChannel()
            return
        }
        cursorNetworkLock.lock()
        let existing = cursorConnection
        let existingPort = cursorChannelPort
        cursorNetworkLock.unlock()
        if let existing, existingPort == udpPort {
            switch existing.state {
            case .failed, .cancelled: break   // dead flow, dial again below
            default: return   // rotation re-hello: keep the flow and its sequence
            }
        }
        guard case .hostPort(let host, _)? = conn.currentPath?.remoteEndpoint else {
            Log.info("cursor channel: no remote host for \(endpointName), cursor stays on TCP")
            closeCursorChannel()
            return
        }
        closeCursorChannel()
        let params = NWParameters.udp
        params.serviceClass = .responsiveData
        let udp = NWConnection(host: host, port: udpPort, using: params)
        cursorNetworkLock.lock()
        cursorConnection = udp
        cursorChannelPort = udpPort
        cursorConnectionGeneration = connectionGeneration
        cursorNetworkLock.unlock()
        // cursorSeq is session-scoped (reset in becomeReady), not per flow:
        // TCP frames carry the same sequence, and a flow-local restart would
        // read as stale against a floor the TCP path already advanced.
        udp.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.cursorNetworkLock.lock()
            let isCurrent = self.cursorConnection === udp
            if isCurrent {
                switch state {
                case .ready: self.cursorConnectionReady = true
                case .failed, .waiting, .cancelled: self.cursorConnectionReady = false
                default: break
                }
            }
            self.cursorNetworkLock.unlock()
            guard isCurrent else { return }
            switch state {
            case .ready:
                Log.info("cursor channel ready: udp \(host):\(udpPort)")
                // Probe immediately: positions only flow while the cursor is
                // on the captured display, which can be minutes away — the
                // ack round-trip must not wait for that.
                self.cursorQueue.async { [weak self] in
                    guard let self else { return }
                    if self.lastCursorSent.visible {
                        self.sendCursor(String(format: "\"x\":%.4f,\"y\":%.4f,\"v\":1",
                                              self.lastCursorSent.x, self.lastCursorSent.y))
                    } else {
                        self.sendCursor("\"v\":0")
                    }
                }
                // No ack = nobody is listening (firewall, dead listener):
                // drop the channel and let the TCP fallback carry on.
                self.queue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    guard let self else { return }
                    self.cursorNetworkLock.lock()
                    let unconfirmed = self.cursorConnection === udp
                        && !self.cursorChannelConfirmed
                    self.cursorNetworkLock.unlock()
                    guard unconfirmed else { return }
                    Log.info("cursor channel: no ack after 3s — staying on TCP")
                    self.closeCursorChannel()
                }
            case .failed(let error):
                Log.info("cursor channel failed: \(error), cursor stays on TCP")
                self.closeCursorChannel()
            case .waiting(let error):
                Log.info("cursor channel waiting: \(error), cursor stays on TCP")
            case .cancelled: break
            default:
                break
            }
        }
        udp.start(queue: queue)
    }

    private func closeCursorChannel() {
        cursorNetworkLock.lock()
        let oldConnection = cursorConnection
        cursorChannelConfirmed = false
        cursorConnectionReady = false
        cursorConnection = nil
        cursorChannelPort = nil
        cursorConnectionGeneration = 0
        cursorNetworkLock.unlock()
        oldConnection?.cancel()
    }

    private func pollCursorImage() {
        // Display size read LIVE, not snapshotted at capture start: the
        // HiDPI mode settles (and macOS re-flips it) asynchronously, and a
        // sprite normalized against the 1x size renders at half size on the
        // device. Mixing the size into the dedup hash re-sends the sprite
        // whenever the mode flips, so the proportion always heals.
        guard connectionReady, captureDisplayID != 0 else { return }
        let pollStart = ProcessInfo.processInfo.systemUptime
        let cursor = NSCursor.currentSystem
        let queryMs = (ProcessInfo.processInfo.systemUptime-pollStart)*1000
        defer {
            let duration = (ProcessInfo.processInfo.systemUptime-pollStart)*1000
            cursorPollTimingLock.lock()
            cursorPollCount += 1; cursorPollMaxMs = max(cursorPollMaxMs,duration)
            cursorQueryMaxMs = max(cursorQueryMaxMs,queryMs)
            if duration > 8 { cursorPollOver8Ms += 1 }
            cursorPollTimingLock.unlock()
        }
        guard let cursor else { return }
        let mapping = viewMappingSnapshot
        let shownID = mapping.displayID != 0 ? mapping.displayID : captureDisplayID
        let displaySize = (mapping.displayID != 0 ? mapping.bounds(display: CGDisplayBounds) : CGDisplayBounds(shownID)).size   // points, current mode
        guard displaySize.width > 0, displaySize.height > 0 else { return }
        // Normalized to the video frame: a viewed display is scaled into it.
        let spriteScale = CGSize(width: mapping.displayID != 0 ? mapping.content.width : 1,
                                 height: mapping.displayID != 0 ? mapping.content.height : 1)
        let image = cursor.image
        guard let tiff = image.tiffRepresentation else { return }
        let hash = tiff.hashValue ^ Int(displaySize.width) &* 31 ^ Int(spriteScale.width * 10_000) &* 131
        guard hash != lastCursorPNGHash else { return }
        guard let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]),
              png.count < 24_000 else { return }
        lastCursorPNGHash = hash
        let size = image.size            // Mac points
        let hot = cursor.hotSpot
        // Normalized against the display so the phone can size/anchor the
        // sprite without knowing capture scale or HiDPI factor.
        let msg = String(format:
            "{\"type\":\"cursorImg\",\"nw\":%.5f,\"nh\":%.5f,\"ax\":%.3f,\"ay\":%.3f,\"png\":\"%@\"}",
            size.width / displaySize.width * spriteScale.width,
            size.height / displaySize.height * spriteScale.height,
            size.width > 0 ? hot.x / size.width : 0,
            size.height > 0 ? hot.y / size.height : 0,
            png.base64EncodedString())
        queue.async { self.sendJSONFrame(msg) }
    }

    // MARK: - Control messages (phone -> Mac)

    private func receiveControl(on conn: NWConnection) {
        receiveControl(on: conn, frames: InputControlFrames())
    }

    private func receiveControl(on conn: NWConnection, frames: InputControlFrames) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self, self.connection === conn else { return }
            var frames = frames
            if let data, !data.isEmpty {
                do {
                    for payload in try frames.append(data) {
                        guard self.connection === conn, !self.stopped else { return }
                        self.handleControl(payload) // Existing peer/session admission remains authoritative.
                    }
                } catch {
                    self.linkDied("Invalid input frame; reconnect to continue.")
                    return
                }
            }
            if let error {
                if case .posix(let code) = error, code == .ECANCELED { return }
                self.linkDied("receive failed: \(error)")
            } else if complete {
                self.linkDied("Input connection closed")
            } else {
                self.receiveControl(on: conn, frames: frames)
            }
        }
    }

    private func handleControl(_ payload: Data) {
        guard !stopped else { return }
        lastReceived = Date()
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let type = obj["type"] as? String else {
            handleUnparseableControlLogAction(
                unparseableControlLogPolicy.record(
                    payload.count,
                    at: ProcessInfo.processInfo.systemUptime
                )
            )
            return
        }
        guard type == "hello" || type == "ping" || helloSeenOnConnection else { return }
        if remoteWireMode == .trackpad {
            switch type {
            case "hello", "ping", "trackpad", "trackpadGesture", "inputReset", WireMessage.closing, WireMessage.sleeping: break
            default: return
            }
        }
        switch type {
        case "ping":
            // Echo with our clock so the phone can estimate the offset
            // (NTP-style) and compute true end-to-end frame latency.
            if let t = obj["t"] as? Double {
                let mt = Date().timeIntervalSince1970 * 1000
                sendJSONFrame("{\"type\":\"pong\",\"t\":\(t),\"mt\":\(mt)}")
            }
        case "live":
            // What the phone itself measures, ~1 Hz — shown in the menu bar.
            // A malformed or empty message is ignored (the UI shows "—").
            if let live = LiveStats.parse(obj) {
                if remoteWireMode != nil, helloSeenOnConnection, let median = live.latencyMs,
                   let bitrate = remoteBitrate.receiverFeedback(median: median, p95: live.p95Ms,
                       base: baseBitrate, now: ProcessInfo.processInfo.systemUptime) {
                    setEncoderBitrate(bitrate)
                    Log.info("remote video congestion: phone frame age \(Int(median)) ms, target \(bitrate) bps")
                }
                Task { @MainActor in self.onLiveStats?(live) }
            }
        case "stats":
            // Aggregated pipeline health measured on the phone — logged here
            // so one file holds both ends of the story.
            if let json = try? JSONSerialization.data(withJSONObject: obj),
               let line = String(data: json, encoding: .utf8) {
                Log.info("PHONE-STATS \(line) | mac enc↓=\(dropsEncThisWindow) net↓=\(dropsNetThisWindow) pending=\(pendingSends) | \(trackpadTimingSummary())")
                dropsEncThisWindow = 0
                dropsNetThisWindow = 0
            }
        case "cursorAck":
            // The receiver saw our first datagram: the side channel delivers,
            // stop mirroring positions onto TCP (PROTOCOL.md 6.3).
            cursorNetworkLock.lock()
            let becameConfirmed = cursorConnection != nil && !cursorChannelConfirmed
            if becameConfirmed { cursorChannelConfirmed = true }
            cursorNetworkLock.unlock()
            if becameConfirmed {
                Log.info("cursor channel confirmed by the receiver")
            }
        case "hello":
            if let info = try? JSONDecoder().decode(PhoneInfo.self, from: payload) {
                // Session mode is negotiated, never inferred from the address:
                // a remote transport must carry a remote hello and vice versa.
                guard info.session == remoteWireMode?.rawValue else {
                    connectionReady = false
                    connection?.cancel()
                    reportGone("session mode mismatch — refusing")
                    return
                }
                guard peerIdentity.accept(info.id) else {
                    connectionReady = false
                    connection?.cancel()
                    reportGone("receiver identity mismatch — refusing automatic continuity", identityMismatch: true)
                    return
                }
                let previous = lastHello
                let options = permitsRelativeInput && remoteWireMode != .trackpad ? info.streamingOptions : nil
                if remoteWireMode != nil {
                    pipelineLock.lock(); selectedQuality = .remote(for: options?.quality); pipelineLock.unlock()
                } else if previous == nil {
                    let restored = DeviceSetupStore.quality(info.id, fallback: quality)
                    pipelineLock.lock(); selectedQuality = restored; pipelineLock.unlock()
                }
                everConnected = true
                awaitingWake = false
                consecutiveRefusals = 0
                disconnectedSince = nil
                switchingTransport = false
                if !helloSeenOnConnection {
                    // Discard encodes submitted while this socket was still
                    // unverified, then require a fresh IDR for the accepted peer.
                    connectionGeneration &+= 1
                    let acceptedGeneration = connectionGeneration
                    cursorQueue.async { self.cursorSessionGeneration = acceptedGeneration }
                    pendingSends = 0
                    audioSendID = nil
                    remoteClipboardConsent = false
                    needsKeyframe = true
                }
                connectionReady = true
                let isUSB: Bool = if case .tcp = transport { false } else { true }
                Task { @MainActor in self.onTransportReady?(isUSB) }
                lastHello = info
                phoneOptionsLock.withLock { acceptedPhoneOptions = options }
                helloSeenOnConnection = true
                // A fresh dial classifies before the hello names the device —
                // now that it has, decide again (see the comment on the func).
                if let conn = connection { refreshDirectLinkClassification(for: conn) }
                Task { @MainActor in self.onHello?(info) }
                if remoteWireMode != nil, case .hostPort(_, let port)? = connection?.currentPath?.localEndpoint {
                    Task { @MainActor in self.onRemoteStreamEstablished?(port) }
                }
                if remoteWireMode != .trackpad, let port = info.cursorPort {
                    openCursorChannel(port: port)
                } else {
                    closeCursorChannel()
                }
                let addrs = info.addrs ?? []
                if addrs != peerAddrs {
                    let firstHello = peerAddrs.isEmpty
                    peerAddrs = addrs
                    // A re-hello with a changed address set usually means a
                    // cable was just plugged — probe now, not in up to 10s,
                    // and cancel any stale round still in flight.
                    if upgradeTimer != nil, !firstHello {
                        Log.info("receiver addrs changed (\(addrs.count)) — probing cable paths now")
                        probeForCablePath(force: true)
                    }
                }
                // Version handshake (issue #132). Reply with our identity, and
                // if the receiver is below the version we support, tell it to
                // update. Both are additive: older receivers ignore unknown
                // message types. Sending on every hello is idempotent — the
                // phone dedupes by content.
                sendWelcome()
                if let selected = activeStreamConfigurationSnapshot, peerAcceptsActiveCodec {
                    sendStreamConfiguration(selected)
                }
                if info.protocolVersion < WireProtocol.minSupportedPeer {
                    Log.info("receiver protocol \(info.protocolVersion) below supported \(WireProtocol.minSupportedPeer) — requesting update")
                    sendUpdateRequired(kind: info.kind)
                }
                if let continuation = helloContinuation {
                    helloContinuation = nil
                    continuation.resume(returning: info)
                } else if let previous, streamSelectionInputsChanged(from: previous, to: info) {
                    if stream != nil { scheduleReconfigure() } else { _ = noteSelectionChange() }
                }
            }
        case "phoneArrangement":
            guard permitsArrangementInput, let request = try? JSONDecoder().decode(PhoneArrangementRequest.self,from:payload) else { return }
            switch request.action {
            case .subscribe: startArrangementReports()
            case .unsubscribe: stopArrangementReports(invalidate:false)
            case .place,.undo: performPhoneArrangement(request)
            }
        case "keyboardInput":
            guard permitsKeyboardInput, let conn = connection, let session = keyboardSession.current(),
                  let command = try? JSONDecoder().decode(KeyboardCommand.self,from:payload) else { return }
            let keyboardIntent = obj["keyboardIntent"] as? Int
            let expires = ProcessInfo.processInfo.systemUptime + 2
            let injector = inputInjector
            keyboardQueue.async { [weak self,weak conn] in
                guard let self, let conn, self.keyboardSession.matches(session) else { return }
                let focus = self.keyboardFocus.sample(settledOnly:false)
                let destination = focus.flatMap { self.keyboardFocus.destination(for:$0) }
                let accepted = self.keyboardSession.perform(session,expires:expires) {
                    guard let focus, let destination, let injector,
                          self.keyboardAdmission.accept(command,focus:focus,authenticated:true) else { return false }
                    let posted = injector.handleKeyboard(command,to:destination)
                    if posted, command.action == .enter, let keyboardIntent, keyboardIntent > 0 {
                        self.keyboardFocus.notePhoneClick(intent:keyboardIntent)
                    }
                    return posted
                }
                self.queue.async {
                    guard self.connection === conn, self.keyboardSession.matches(session) else { return }
                    self.sendKeyboardObject(["type":"keyboardAck","sequence":command.sequence,"focus":command.focus,"accepted":accepted])
                    if !accepted { self.lastKeyboardFocus = nil; self.pollKeyboardFocus() }
                }
            }
        case "inputReset": inputInjector?.releaseAll();directTypingIntent.cancel()
            if pointerFeedback.active { emitPointerFeedback() }
        case PointerWire.sync: beginPointerFeedback(obj)
        case DisplayViewWire.request:
            if let request = DisplayViewRequest(obj) { handleDisplayViewRequest(request) }
        case WindowViewWire.listRequest:
            sendWindowList(includePreviews: obj[WindowViewWire.includePreviews] as? Bool == true)
        case WireMessage.macAction:
            // Allowlisted system actions on the authorized input path only,
            // at most one per second (PROTOCOL.md 6.11).
            guard let action = macActionAdmission.admit(obj, authorized: permitsRelativeInput,
                                                        now: ProcessInfo.processInfo.systemUptime) else { return }
            Log.info("mac action \(action.rawValue) requested by the receiver")
            performMacAction(action)
        case MacSystemKey.type:
            // Media and brightness keys, where keyboard input is authorized (PROTOCOL.md 6.12).
            guard let key = systemKeyAdmission.admit(obj, authorized: permitsKeyboardInput,
                                                     now: ProcessInfo.processInfo.systemUptime) else { return }
            if inputInjector?.postSystemKey(key) != true { Log.info("system key not posted: input permission missing") }
        case HardwareInputEvent.keyType, HardwareInputEvent.mouseType:
            // The phone's own keyboard and mouse, where keyboard input is authorized (PROTOCOL.md 6.14).
            guard let event = hardwareAdmission.admit(obj, authorized: permitsKeyboardInput,
                                                      secureInput: InputInjector.secureEventInputEnabled,
                                                      now: ProcessInfo.processInfo.systemUptime) else { return }
            if inputInjector?.handleHardware(event) == true { armHardwareWatchdog() }
        case MacAppWire.launch:
            // Only an app offered on this connection, at most one per second (PROTOCOL.md 6.13).
            guard let id = appLaunchAdmission.admit(obj, offered: offeredMacApps, authorized: permitsAppShortcuts,
                                                    now: ProcessInfo.processInfo.systemUptime) else { return }
            Log.info("launching Dock app requested by the receiver")
            Task { @MainActor in
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                    if let error { Log.info("Dock app did not open: \(error.localizedDescription)") }
                }
            }
        case "privacyScreen":
            // Authenticated Remote Control sessions only; the Mac applies it.
            guard mode == .remote, permitsRelativeInput, let on = obj["on"] as? Bool else { return }
            Task { @MainActor in self.onPrivacyRequest?(on) }
        case FileTransferWire.offer, FileTransferWire.chunk, FileTransferWire.end, FileTransferWire.cancel:
            handleFileTransfer(obj)
        case "phoneClipboardConsent":
            guard permitsRelativeInput, phoneOptions != nil else { return }
            remoteClipboardConsent = obj["enabled"] as? Bool == true
        case "phoneClipboard":
            guard canSharePhoneClipboard, let conn = connection, let item = PhoneClipboardItem(obj) else { return }
            DispatchQueue.main.async { [weak self, weak conn] in
                guard let self, let conn, self.queue.sync(execute: { self.connection === conn && self.canSharePhoneClipboard }),
                      self.clipboardSessionUnlocked else { return }
                self.clipboardChangeCount = ClipboardSharing.apply(item)
            }
        case "trackpadGesture":
            guard permitsRelativeInput,(lastHello?.protocolVersion ?? 1) >= WireProtocol.gestureWireVersion,
                  let request = try? JSONDecoder().decode(TrackpadGestureRequest.self,from:payload) else { return }
            let admitted = gestureAdmission.accept(request,authenticated:true,now:ProcessInfo.processInfo.systemUptime)
            let posted = admitted && inputInjector?.handleGestureShortcut(request.shortcut) == true
            sendKeyboardObject(["type":"trackpadGestureResult","id":request.id,"accepted":posted])
        case "trackpad":
            guard permitsRelativeInput, let action = obj["action"] as? String else { return }
            // Acknowledged pointer (Mac/PointerFeedback.swift): session nonce and
            // strictly increasing `q` on moves, checked shown position on presses.
            let stale = TrackpadPacketFreshness.skip(action:action,sentMacMs:obj["t"] as? Double,nowMacMs:Date().timeIntervalSince1970*1000)
            let gate = pointerFeedback.before(obj, action: action, stale: stale, injector: inputInjector)
            if gate == .drop {
                if action == "dragBegan" { Log.info("trackpad drag start refused: pointer session or geometry not confirmed") }
                return
            }
            let handlingStart = ProcessInfo.processInfo.systemUptime
            if action == "move" {
                trackpadMovesReceived += 1
                if let previous = trackpadLastMoveAt {
                    let gap = (handlingStart-previous)*1000
                    trackpadArrivalMax = max(trackpadArrivalMax,gap) // Includes pauses in the user's movement.
                    trackpadArrivalGaps.append(gap)
                    if trackpadArrivalGaps.count > 128 { trackpadArrivalGaps.removeFirst() }
                }
                trackpadLastMoveAt = handlingStart
            }
            // A stalled socket/video queue must not play old pointer movement
            // after recovery. Click/down/up/reset ordering is never discarded.
            if gate == .stale {
                trackpadMovesStale += 1
                if let probe = obj["probe"] as? Int { sendKeyboardObject(["type":"trackpadTiming","probe":probe,"stale":true]) }
                return   // consumed, not applied; an active session acknowledged it
            }
            // A press whose shown position disagrees with the real pointer is not
            // posted (checked under the injector's lock); a release always is.
            var expected: CGPoint?
            if case .proceed(let expect) = gate { expected = expect }
            if ["move","scroll","dragBegan"].contains(action) { suppressKeyboardInteraction() }
            let result = inputInjector?.handleTrackpad(action: action, dx: obj["dx"] as? Double ?? 0,
                                                       dy: obj["dy"] as? Double ?? 0, count: obj["count"] as? Int ?? 1,
                                                       expect: expected)
            if remoteWireMode == .trackpad, let id = obj["feedbackID"] as? Int,
               ["click", "secondaryClick", "dragBegan"].contains(action) {
                sendKeyboardObject(["type": "trackpadFeedback", "id": id, "accepted": result == .handled])
            }
            if action == "dragBegan" || action == "dragEnded" {
                let outcome: String
                switch result {
                case .handled?: outcome = "posted"
                case .refused?: outcome = "refused: pointer position changed"
                case .ignored?, nil: outcome = "ignored: no matching input state"
                }
                Log.info("trackpad drag \(action == "dragBegan" ? "start" : "release"): \(outcome)")
            }
            guard pointerFeedback.after(obj, result: result, action: action, injector: inputInjector) else { return }
            if action == "move" {
                let duration = (ProcessInfo.processInfo.systemUptime-handlingStart)*1000
                trackpadHandlerMax = max(trackpadHandlerMax,duration)
                trackpadHandlerTimes.append(duration)
                if trackpadHandlerTimes.count > 128 { trackpadHandlerTimes.removeFirst() }
            }
            if action == "click" { noteKeyboardInteraction(obj["keyboardIntent"] as? Int) }
            if let timestamp = obj["t"] as? Double {
                let age = Date().timeIntervalSince1970*1000-timestamp
                if age > -50 && age < 3000 { inputLatencies.append(max(0,age));if inputLatencies.count > 240 { inputLatencies.removeFirst(120) } }
            }
            if let probe = obj["probe"] as? Int { sendKeyboardObject(["type":"trackpadTiming","probe":probe,"handlingMs":(ProcessInfo.processInfo.systemUptime-handlingStart)*1000]) }
        case "touch":
            guard permitsRelativeInput else { return }
            if let phase = obj["phase"] as? String,
               let x = obj["x"] as? Double,
               let y = obj["y"] as? Double {
                inputInjector?.handleTouch(phase: phase, x: x, y: y)
                let point = inputInjector?.globalPoint(nx: x, ny: y) ?? .zero
                switch phase {
                case "began":suppressKeyboardInteraction();directTypingIntent.begin(point,time:ProcessInfo.processInfo.systemUptime)
                case "moved":suppressKeyboardInteraction();directTypingIntent.move(point)
                case "cancelled":directTypingIntent.cancel()
                case "ended":if directTypingIntent.end(point,time:ProcessInfo.processInfo.systemUptime) { noteKeyboardInteraction(obj["keyboardIntent"] as? Int) }
                default:break
                }
                if let t = obj["t"] as? Double {
                    let delta = Date().timeIntervalSince1970 * 1000 - t
                    if delta > -50, delta < 1000 {
                        inputLatencies.append(max(delta, 0))
                        if inputLatencies.count > 240 { inputLatencies.removeFirst(120) }
                    }
                }
            }
        case "scroll":
            guard permitsRelativeInput else { return }
            if let dx = obj["dx"] as? Double, let dy = obj["dy"] as? Double {
                inputInjector?.handleScroll(dx: dx, dy: dy)
            }
        case "pencil":
            guard permitsRelativeInput else { return }
            if let phase = obj["phase"] as? String,
               let x = obj["x"] as? Double,
               let y = obj["y"] as? Double {
                inputInjector?.handlePencil(
                    phase: phase, x: x, y: y,
                    pressure: obj["pressure"] as? Double ?? 0,
                    azimuth: obj["azimuth"] as? Double ?? 0,
                    altitude: obj["altitude"] as? Double ?? (.pi / 2),
                    rotation: obj["rotation"] as? Double ?? 0)
                if let t = obj["t"] as? Double {
                    let delta = Date().timeIntervalSince1970 * 1000 - t
                    if delta > -50, delta < 1000 {
                        inputLatencies.append(max(delta, 0))
                        if inputLatencies.count > 240 { inputLatencies.removeFirst(120) }
                    }
                }
            }
        case "proximity":
            guard permitsRelativeInput else { return }
            if let entering = obj["entering"] as? Bool,
               let x = obj["x"] as? Double,
               let y = obj["y"] as? Double {
                inputInjector?.handleProximity(entering: entering, x: x, y: y)
            }
        case "kf":
            // The phone's decoder lost sync (e.g. it attached mid-GOP and
            // periodic keyframes are off) — force an IDR on the next frame.
            Log.info("phone requested keyframe")
            needsKeyframe = true
        case WireMessage.sleeping:
            // The device locked and is about to close on us. Hand the
            // session to the controller right away: it tears the virtual
            // display down (returning the cursor to a visible screen) and
            // starts a wake-waiting replacement session.
            Log.info("receiver went to sleep — ending session, reconnect armed for wake")
            Task { @MainActor in self.onPeerSleeping?() }
        case WireMessage.closing:
            // The app on the device is quitting for real — end the session
            // without the silence grace and without waiting for a wake.
            let cableHold = obj["cableHold"] as? Bool == true
            Log.info(cableHold ? "receiver disconnected by the user — ending session, cable held"
                               : "receiver app closed — ending session")
            Task { @MainActor in self.onPeerClosed?(cableHold) }
        default:
            // Unknown types are a normal consequence of the additive wire
            // protocol: a newer peer can send messages this build predates.
            // Log each type once per session, never per message. A peer can
            // drive this at input rates (a pencil stroke is ~240 messages/sec),
            // so the policy also caps distinct types and reports that cap once.
            switch unknownTypeLogPolicy.record(type) {
            case .logType(let type):
                Log.info("unknown control message type: \(type) — ignoring (logged once)")
            case .logSuppression(let limit):
                Log.info("additional unknown control message types suppressed after \(limit) distinct types")
            case .none:
                break
            }
        }
    }

    private func waitForHello() async throws -> PhoneInfo {
        if let lastHello { return lastHello }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let hello = self.lastHello {
                    continuation.resume(returning: hello)
                } else {
                    self.helloContinuation = continuation
                }
            }
        }
    }

    // MARK: - Encoder setup

    /// Create the compression session into `encoder`, optionally requiring an
    /// encoder that supports low-latency rate control.
    private func createCompressionSession(width: Int, height: Int,
                                          codec: String, lowLatency: Bool) -> OSStatus {
        var spec: [CFString: Any] = [:]
        if lowLatency {
            spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = kCFBooleanTrue
        }
        if codec == VideoStreamConfiguration.hevcCodec {
            spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = kCFBooleanTrue
        }
        return VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width), height: Int32(height),
            codecType: codec == VideoStreamConfiguration.hevcCodec
                ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec.isEmpty ? nil : spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &encoder
        )
    }

    private func setupEncoder(_ configuration: VideoStreamConfiguration) throws {
        #if DEBUG
        if configuration.codec == VideoStreamConfiguration.hevcCodec,
           UserDefaults.standard.bool(forKey: "failHEVCSession") {   // late-fallback test knob
            throw NSError(domain: "MacSender", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "HEVC encoder disabled by -failHEVCSession"])
        }
        #endif
        let width = configuration.encodedSize.width
        let height = configuration.encodedSize.height
        // Low-latency rate control: the hardware encoder emits every frame
        // immediately instead of pipelining. (`-lowlatency NO` for A/B.)
        let lowLatency = UserDefaults.standard.object(forKey: "lowlatency") == nil
            || UserDefaults.standard.bool(forKey: "lowlatency")
        // The spec filters which encoder VideoToolbox is allowed to pick, so an
        // unsupported key fails creation outright rather than being ignored the
        // way the properties below are: this key *requires* an encoder that
        // offers the mode, and Macs whose only encoder is AMD have none (#133).
        // Retrying without it is close to free — the guarantees the mode makes
        // (infinite GOP, no reordering, High profile) are all set explicitly
        // below, and the default rate controller only pipelines when it is fed
        // faster than real time, which the pendingEncodes backpressure already
        // prevents. Measured on Apple silicon at a paced 60fps: 5.3ms mean
        // submit→emit without the spec vs 6.1ms with it, 1 frame held either
        // way. (Overfeeding it at ~320fps does queue ~8 frames, hence the cap.)
        var status = createCompressionSession(width: width, height: height,
                                              codec: configuration.codec, lowLatency: lowLatency)
        var usedFallback = false
        if encoder == nil, lowLatency {
            Log.info("VTCompressionSessionCreate failed with low-latency rate control (status \(status)) — retrying without an encoder specification")
            status = createCompressionSession(width: width, height: height,
                                              codec: configuration.codec, lowLatency: false)
            usedFallback = true
        }
        guard let encoder else {
            // Returning here used to leave the session "connected, all green"
            // with a dead encoder and a black receiver. Throw so the failure
            // reaches the UI as a red "Failed:" status.
            Log.info("FATAL: VTCompressionSessionCreate failed (status \(status))")
            throw NSError(domain: "MacSender", code: 4, userInfo: [
                NSLocalizedDescriptionKey:
                    "This Mac's video encoder could not be started (VideoToolbox error \(status))"
            ])
        }
        // Low-latency settings: real-time, no B-frames, periodic keyframes.
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: configuration.codec == VideoStreamConfiguration.hevcCodec
                                 ? kVTProfileLevel_HEVC_Main_AutoLevel
                                 : kVTProfileLevel_H264_High_AutoLevel)
        // No periodic IDRs: each one is a bitrate spike → transmit-time hiccup.
        // TCP never loses data, and we force a keyframe on reconnect/drop.
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 3600 as CFNumber)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 60 as CFNumber)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        baseBitrate = configuration.bitrate
        #if DEBUG
        // -bitrate <Mbps>: dev override for the wired-bitrate A/B (#322 step 1).
        let bitrateOverride = UserDefaults.standard.integer(forKey: "bitrate")
        if bitrateOverride > 0 { baseBitrate = bitrateOverride * 1_000_000 }
        #endif
        if let cap = phoneOptions?.bitrateCap {
            baseBitrate = min(cap, baseBitrate)
            VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_DataRateLimits,
                                 value: [cap / 8, 1] as CFArray)
        }
        congestionUntil = 0
        let isRemote = remoteWireMode != nil
        remoteBitrate = RemoteBitrateRecovery(needsReceiverFeedback: isRemote, localDesktop: localDesktop)
        let initialBitrate = remoteBitrate.target(baseBitrate)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: initialBitrate as CFNumber)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: configuration.framesPerSecond as CFNumber)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(encoder)
        if prepareStatus != noErr, configuration.codec == VideoStreamConfiguration.hevcCodec {
            VTCompressionSessionInvalidate(encoder)
            self.encoder = nil
            throw NSError(domain: "MacSender", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "HEVC encoder could not prepare (status \(prepareStatus))"])
        }
        pipelineLock.lock()
        consecutiveEncodeFailures = 0
        pipelineLock.unlock()
        if isRemote { Log.info("remote video starting at \(initialBitrate) bps, limit \(baseBitrate) bps") }
        Log.info("encoder ready: \(width)x\(height) \(configuration.codec.uppercased()) \(baseBitrate / 1_000_000)Mbps @\(configuration.framesPerSecond)fps quality=\(quality.rawValue) lowLatencyRC=\(lowLatency && !usedFallback)\(usedFallback ? " (fallback)" : "")")
    }

    // MARK: - Capture callback

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        if type == .audio {
            sendPhoneAudio(sampleBuffer, stream: stream)
            return
        }
        guard stream === self.stream,
              type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let generation = captureGenerationNow

        // A display-view switch is in flight: drop frames still coming from
        // the previous source so neither the phone nor a replay shows them.
        guard viewSwitchFrameAccepted(sampleBuffer, buffer: CGSize(width: CVPixelBufferGetWidth(pixelBuffer),
                                                                   height: CVPixelBufferGetHeight(pixelBuffer))) else { return }

        if capturingAnotherDisplay(sampleBuffer) {
            reattachCaptureToOwnDisplay()
            return
        }

        lastPixelBuffer = pixelBuffer
        if localDesktop { finalFrameRetry.captured() }
        lastCaptureAt = Date()
        capFrames += 1
        #if DEBUG
        scheduleSettleRefinement()
        #endif

        // No receiver, or a pipeline stage is backed up: skip this frame.
        guard connectionReady else { return }
        if shouldDropFrame(reason: "pending_encode") { return }  // encoder busy
        if shouldDropFrame(reason: "pending_sends") { return }   // TCP send queue full

        encode(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer), generation: generation)
    }

    /// On `queue`: whether this stream has been delivering some other
    /// display's picture for a sustained stretch (#391).
    private func capturingAnotherDisplay(_ sampleBuffer: CMSampleBuffer) -> Bool {
        let displayID = captureDisplayID
        guard mode == .extend, displayID != 0,
              wrongDisplayReattaches < maxWrongDisplayReattaches,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rectDictionary = info[.screenRect] as? NSDictionary,
              let screenRect = CGRect(dictionaryRepresentation: rectDictionary)
        else { return false }
        let expected = CGDisplayBounds(displayID)
        guard captureSourceCheck.frame(screenRect: screenRect, expected: expected) else { return false }
        wrongDisplayReattaches += 1
        Log.info("capture of display \(displayID) is delivering \(screenRect), not its own \(expected)"
            + " — re-attaching capture (#391, \(wrongDisplayReattaches)/\(maxWrongDisplayReattaches))")
        if wrongDisplayReattaches == maxWrongDisplayReattaches {
            Log.info("capture keeps landing on another display — no further checks this session (#391)")
        }
        return true
    }

    /// On `queue`: drop the misbound stream and let the recovery loop attach
    /// a fresh one to our display. A new SCShareableContent lookup resolves
    /// the display correctly; the running stream is what went wrong.
    private func reattachCaptureToOwnDisplay() {
        guard !stopped, mode == .extend, let stream else { return }
        // The last frame is the other display's picture: never replay it.
        invalidateCapturePipeline(discardingLastFrame: true)
        self.stream = nil
        stream.stopCapture { _ in }
        scheduleCaptureRecovery()
    }

    private func isPipelineBackedUp() -> Bool {
        pipelineLock.lock()
        defer { pipelineLock.unlock() }
        return pendingEncodes >= maxPendingEncodes || pendingSends >= maxPendingSends
    }

    /// Schedule (or reset) a one-shot replay of `lastPixelBuffer` after drops.
    private func scheduleDropReplayTimer() {
        dropReplayTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // A pacing drop may be the final changed capture frame. Retry after
        // one selected frame interval so it is admitted without adding a
        // fixed delay that is too short for slower receiver envelopes.
        let framesPerSecond = activeStreamConfigurationSnapshot?.framesPerSecond ?? 60
        let delay = max(1, Int(ceil(1_000 / Double(framesPerSecond))))
        let generation = captureGenerationNow
        let connection = connectionGeneration
        timer.schedule(deadline: .now() + .milliseconds(delay))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.dropReplayTimer = nil
            guard generation == self.captureGenerationNow, connection == self.connectionGeneration else { return }
            self.replayLastFrameAfterDrop()
        }
        timer.resume()
        dropReplayTimer = timer
    }

    private func cancelDropReplayTimer() {
        dropReplayTimer?.cancel()
        dropReplayTimer = nil
    }

    #if DEBUG
    /// Restart the settle countdown (must be called on `queue`). A changed
    /// frame also ends any refinement in progress and restores the base rate
    /// before that frame is encoded.
    private func scheduleSettleRefinement() {
        guard remoteWireMode == nil, refineFrames > 0, phoneOptions?.bitrateCap == nil, congestionUntil == 0 else { return }
        cancelSettleRefinement()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = max(1, Int(ceil(1_000 / Double(activeStreamConfigurationSnapshot?.framesPerSecond ?? 60))))
        timer.schedule(deadline: .now() + .milliseconds(refineIdleMs),
                       repeating: .milliseconds(interval))
        refineRemaining = refineFrames
        timer.setEventHandler { [weak self] in self?.refineStep() }
        timer.resume()
        refineTimer = timer
    }

    private func cancelSettleRefinement() {
        guard let timer = refineTimer else { return }
        timer.cancel()
        refineTimer = nil
        if refineRemaining < refineFrames { setEncoderBitrate(baseBitrate) }
        refineRemaining = 0
    }

    private func refineStep() {
        guard !stopped, connectionReady, let pixelBuffer = lastPixelBuffer else {
            cancelSettleRefinement()
            return
        }
        // Wait out backpressure; the timer ticks again one frame later.
        if isPipelineBackedUp() { return }
        if refineRemaining == refineFrames {
            setEncoderBitrate(Int(Double(baseBitrate) * refineBoost))
            Log.info("settle refinement: \(refineFrames) frames at \(refineBoost)x")
        }
        refineRemaining -= 1
        encode(pixelBuffer, pts: CMClockGetTime(CMClockGetHostTimeClock()),
               generation: captureGenerationNow)
        if refineRemaining <= 0 {
            refineTimer?.cancel()
            refineTimer = nil
            setEncoderBitrate(baseBitrate)
        }
    }
    #endif

    private func setEncoderBitrate(_ bitrate: Int) {
        guard let encoder, bitrate > 0 else { return }
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: bitrate as CFNumber)
    }
    /// Re-encode the most recent pixel buffer once backpressure clears.
    private func replayLastFrameAfterDrop() {
        guard !stopped, connectionReady, let pixelBuffer = lastPixelBuffer else { return }
        if isPipelineBackedUp() {
            scheduleDropReplayTimer()
            return
        }
        encode(pixelBuffer, pts: CMClockGetTime(CMClockGetHostTimeClock()),
               generation: captureGenerationNow)
    }

    /// Drop when encode or send pipeline is busy.
    /// Pre-encode drops are invisible to the decoder — the H.264 reference
    /// chain stays intact, so the next frame can be a normal P-frame (n → n+2).
    /// Do NOT force keyframes here; that causes IDR pulsing / blockiness.
    private func shouldDropFrame(reason: String) -> Bool {
        pipelineLock.lock()
        let drop: Bool
        switch reason {
        case "pending_encode":
            drop = pendingEncodes >= maxPendingEncodes
        case "pending_sends":
            drop = pendingSends >= maxPendingSends
        default:
            drop = false
        }
        pipelineLock.unlock()
        guard drop else { return false }
        scheduleDropReplayTimer()
        switch reason {
        case "pending_encode":
            dropsEncThisWindow += 1
            dropsEncTotal += 1
        case "pending_sends":
            dropsNetThisWindow += 1
            dropsNetTotal += 1
            if remoteWireMode != nil {
                if let bitrate = remoteBitrate.backpressure(base: baseBitrate, now: ProcessInfo.processInfo.systemUptime) {
                    setEncoderBitrate(bitrate)
                }
            } else if case .tcp = transport, !currentPathDirectLink,
               phoneOptions?.congestion == .responsiveness {
                if congestionUntil == 0 { setEncoderBitrate(max(1_000_000, baseBitrate / 2)) }
                congestionUntil = ProcessInfo.processInfo.systemUptime + 2
            }
        default:
            break
        }
        return true
    }

    private func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, generation: UInt64) {
        guard generation == captureGenerationNow, let encoder else { return }
        if remoteWireMode != nil,
           let bitrate = remoteBitrate.recover(base: baseBitrate, now: ProcessInfo.processInfo.systemUptime) {
            setEncoderBitrate(bitrate)
            Log.info("remote video recovered: target \(bitrate) bps")
        }
        if congestionUntil > 0, ProcessInfo.processInfo.systemUptime >= congestionUntil {
            congestionUntil = 0
            setEncoderBitrate(baseBitrate)
        }
        guard shouldSubmitFrame(at: CMTimeGetSeconds(pts)) else {
            // Preserve the latest changed frame if capture goes idle before the
            // next admission slot; the existing replay path sends it later.
            scheduleDropReplayTimer()
            return
        }
        pipelineLock.lock()
        pendingEncodes += 1
        pipelineLock.unlock()
        let deliveryGeneration = connectionGeneration
        let capture = finalFrameRetry.capture
        let capturedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        var frameProperties: CFDictionary?
        if needsKeyframe {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary
            needsKeyframe = false
        }
        let submitStatus = VTCompressionSessionEncodeFrame(
            encoder,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { [weak self] status, flags, buffer in
            guard let self else { return }
            var deliveryEnqueued = false
            defer {
                if !deliveryEnqueued { self.finishPendingEncode() }
            }
            self.noteEncodeResult(succeeded: status == noErr && buffer != nil)
            guard status == noErr, let buffer else {
                if self.localDesktop, status == noErr, flags.contains(.frameDropped) {
                    // VideoToolbox skipped a submitted frame under rate pressure.
                    // A still desktop won't produce another capture to replace it.
                    self.queue.async { [weak self] in
                        guard let self, !self.stopped, self.connectionReady,
                              self.connectionGeneration == deliveryGeneration,
                              self.captureGenerationNow == generation, self.lastPixelBuffer != nil,
                              self.dropReplayTimer == nil,
                              self.finalFrameRetry.retryDroppedOutput(for: capture) else { return }
                        self.scheduleDropReplayTimer()
                    }
                    return
                }
                // A session rejecting every frame looks healthy in all other
                // counters — the receiver just stays black. Don't be silent.
                self.pipelineLock.lock()
                let logAction = self.encodeOutputFailureLogPolicy.record(
                    status,
                    at: ProcessInfo.processInfo.systemUptime
                )
                self.pipelineLock.unlock()
                self.handleEncodeOutputFailureLogAction(logAction)
                return
            }
            if let data = self.annexB(from: buffer) {
                let sndMs = Int64(Date().timeIntervalSince1970 * 1000)
                var framed = Data("{\"cap\":\(capturedAtMs),\"snd\":\(sndMs)}".utf8)
                framed.append(data)
                // Transfer the pending unit to the sender queue. It remains an
                // encode-in-flight until delivery/discard, then becomes a
                // pending send without an observable backpressure gap.
                deliveryEnqueued = true
                self.enqueueFramed(framed, captureGeneration: generation,
                                   connectionGeneration: deliveryGeneration)
            }
        }
        if submitStatus == noErr {
            // Encode submission commits this frame to the pipeline; stale in-flight
            // encodes started before a drop won't reach here again, so cancel replay.
            cancelDropReplayTimer()
        } else {
            pipelineLock.lock()
            pendingEncodes = max(0, pendingEncodes - 1)
            // A dead encoder session keeps failing, and this runs per frame, so
            // an unthrottled line here is ~60/sec for as long as the problem
            // lasts. Report at most once a second and carry the count: the
            // status code is the diagnosis, the rate is just a number.
            let logAction = encodeFailureLogPolicy.record(
                submitStatus,
                at: ProcessInfo.processInfo.systemUptime
            )
            pipelineLock.unlock()
            handleEncodeFailureLogAction(logAction)
            noteEncodeResult(succeeded: false)
        }
    }

    private func finishPendingEncode() {
        pipelineLock.lock()
        pendingEncodes = max(0, pendingEncodes - 1)
        pipelineLock.unlock()
    }

    private func handleEncodeFailureLogAction(_ action: ThrottledLogPolicy<OSStatus>.Action) {
        switch action {
        case .report(let report):
            reportEncodeFailures(report)
        case .schedule(let delay):
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.flushEncodeFailureLog()
            }
        case .none:
            break
        }
    }

    private func flushEncodeFailureLog() {
        pipelineLock.lock()
        let report = encodeFailureLogPolicy.flush(at: ProcessInfo.processInfo.systemUptime)
        pipelineLock.unlock()
        if let report { reportEncodeFailures(report) }
    }

    private func reportEncodeFailures(_ report: ThrottledLogPolicy<OSStatus>.Report) {
        Log.info("VTCompressionSessionEncodeFrame failed: \(report.detail) (\(report.count) since last report)")
    }

    private func handleEncodeOutputFailureLogAction(_ action: ThrottledLogPolicy<OSStatus>.Action) {
        switch action {
        case .report(let report):
            reportEncodeOutputFailures(report)
        case .schedule(let delay):
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.flushEncodeOutputFailureLog()
            }
        case .none:
            break
        }
    }

    private func flushEncodeOutputFailureLog() {
        pipelineLock.lock()
        let report = encodeOutputFailureLogPolicy.flush(at: ProcessInfo.processInfo.systemUptime)
        pipelineLock.unlock()
        if let report { reportEncodeOutputFailures(report) }
    }

    private func reportEncodeOutputFailures(_ report: ThrottledLogPolicy<OSStatus>.Report) {
        // VideoToolbox can reject a frame with noErr + a nil buffer (e.g.
        // above the H.264 level pixel-rate ceiling) — call that case out.
        let cause = report.detail == noErr ? "nil buffer despite noErr" : "status \(report.detail)"
        Log.info("encoder output rejected: \(cause) (\(report.count) since last report)")
    }

    // Runs on `queue`, where the policy and the control connection both live.
    private func handleUnparseableControlLogAction(_ action: ThrottledLogPolicy<Int>.Action) {
        switch action {
        case .report(let report):
            reportUnparseableControl(report)
        case .schedule(let delay):
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.flushUnparseableControlLog()
            }
        case .none:
            break
        }
    }

    private func flushUnparseableControlLog() {
        if let report = unparseableControlLogPolicy.flush(at: ProcessInfo.processInfo.systemUptime) {
            reportUnparseableControl(report)
        }
    }

    private func reportUnparseableControl(_ report: ThrottledLogPolicy<Int>.Report) {
        Log.info("unparseable control message (\(report.detail) bytes, \(report.count) since last report)")
    }

    // MARK: - VideoToolbox NALUs -> Annex B

    private func annexB(from sample: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var len = 0, total = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0,
                lengthAtOffsetOut: &len, totalLengthOut: &total,
                dataPointerOut: &ptr) == noErr, let ptr else { return nil }

        var out = Data(capacity: total + 128)
        // On keyframes, prepend decoder parameter sets from the format description.
        if isKeyframe(sample), let fmt = CMSampleBufferGetFormatDescription(sample) {
            let hevc = CMFormatDescriptionGetMediaSubType(fmt) == kCMVideoCodecType_HEVC
            for i in 0..<(hevc ? 3 : 2) {  // HEVC: VPS/SPS/PPS; H.264: SPS/PPS
                var psPtr: UnsafePointer<UInt8>?
                var psLen = 0
                let status = hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        fmt, parameterSetIndex: i,
                        parameterSetPointerOut: &psPtr,
                        parameterSetSizeOut: &psLen,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        fmt, parameterSetIndex: i,
                        parameterSetPointerOut: &psPtr,
                        parameterSetSizeOut: &psLen,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if status == noErr,
                   let psPtr {
                    out.append(contentsOf: startCode)
                    out.append(Data(bytes: psPtr, count: psLen))
                }
            }
        }
        // Convert AVCC (4-byte length-prefixed NALUs) to Annex B start codes.
        let raw = UnsafeRawPointer(ptr)
        var offset = 0
        while offset + 4 <= total {
            var nalLen: UInt32 = 0
            memcpy(&nalLen, raw + offset, 4)
            nalLen = CFSwapInt32BigToHost(nalLen)
            offset += 4
            guard offset + Int(nalLen) <= total else { break }
            out.append(contentsOf: startCode)
            out.append(Data(bytes: raw + offset, count: Int(nalLen)))
            offset += Int(nalLen)
        }
        return out
    }

    private func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false),
              let dict = (arr as? [[CFString: Any]])?.first else { return true }
        return !(dict[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }

    // MARK: - Wire framing: [4-byte big-endian length][payload]

    /// Control messages on the video channel (pong etc.) — framed JSON without
    /// start codes; the receiver routes payloads starting with '{'.
    // MARK: - Power actions

    /// Ask the receiver to shut down (PROTOCOL.md 6.6). Only offered when
    /// its current hello lists the action; the receiver says "closing" and
    /// the existing handler ends the session, or the cable drop does if the
    /// goodbye never arrives.
    func requestPower(_ action: PowerAction) {
        queue.async { [weak self] in
            guard let self else { return }
            Log.info("asking the receiver to \(action.rawValue)")
            self.sendJSONFrame("{\"type\":\"\(WireMessage.power)\",\"action\":\"\(action.rawValue)\"}")
        }
    }

    // MARK: - Version handshake (issue #132)

    /// Identify ourselves to the receiver: our protocol version and the oldest
    /// receiver version we still support.
    private func sendKeyboardObject(_ object: [String:Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject:object), let json = String(data:data,encoding:.utf8) else { return }
        sendJSONFrame(json)
    }
    private func noteKeyboardInteraction(_ intent:Int?) {
        guard let intent, intent > 0, let session = keyboardSession.current() else { return }
        let point = inputInjector?.lastPostedPoint
        keyboardQueue.async { [weak self] in
            guard let self, self.keyboardSession.matches(session) else { return }
            self.keyboardFocus.notePhoneClick(intent:intent,point:point)
        }
    }
    private func suppressKeyboardInteraction() {
        guard let session = keyboardSession.current() else { return }
        keyboardQueue.async { [weak self] in
            guard let self,self.keyboardSession.matches(session) else { return }
            self.keyboardFocus.cancelPhoneIntent()
        }
    }
    /// Sender queue. Releases what the phone's keyboard and mouse stopped
    /// refreshing, and keys under Secure Event Input; stops once nothing is held.
    private func armHardwareWatchdog() {
        guard hardwareWatchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self, self.inputInjector?.expireHardwareInput() != true else { return }
            self.hardwareWatchdog?.cancel(); self.hardwareWatchdog = nil
        }
        hardwareWatchdog = timer
        timer.resume()
    }
    private func stopKeyboardReports() {
        gestureAdmission = TrackpadGestureAdmission();macActionAdmission = MacActionAdmission();directTypingIntent.cancel()
        systemKeyAdmission = MacSystemKeyAdmission(); appLaunchAdmission = MacAppLaunchAdmission()
        hardwareAdmission = HardwareInputAdmission()
        keyboardTimer?.cancel(); keyboardTimer = nil; lastKeyboardFocus = nil
        keyboardSession.invalidate(); keyboardSampleInFlight = false
        keyboardQueue.async { [weak self] in
            guard let self, self.keyboardSession.current() == nil else { return }
            self.keyboardFocus.resetSession(); self.keyboardAdmission = KeyboardAdmission()
        }
    }
    private func startKeyboardReports() {
        guard keyboardTimer == nil, permitsKeyboardInput, let conn = connection else { return }
        let session = keyboardSession.begin()
        keyboardQueue.async { [weak self] in
            guard let self, self.keyboardSession.matches(session) else { return }
            self.keyboardFocus.resetSession(); self.keyboardAdmission = KeyboardAdmission()
        }
        let timer = DispatchSource.makeTimerSource(queue:queue)
        keyboardTimer = timer
        timer.schedule(deadline:.now()+0.15,repeating:0.4)
        timer.setEventHandler { [weak self,weak conn] in
            guard let self, let conn, self.connection === conn, !self.stopped else { return }
            self.pollKeyboardFocus()
        }
        timer.resume()
    }
    private func pollKeyboardFocus() {
        guard permitsKeyboardInput, helloSeenOnConnection, !keyboardSampleInFlight,
              let conn = connection, let session = keyboardSession.current() else { return }
        // The CONFIRMED shown display (switched monitor, Remote mode) and its picture rect.
        let mapping = viewMappingSnapshot
        let focusDisplayBounds = mapping.displayID != 0 ? mapping.bounds(display: CGDisplayBounds)
                                                        : virtualDisplay.map { CGDisplayBounds($0.displayID) }
        keyboardSampleInFlight = true
        keyboardQueue.async { [weak self,weak conn] in
            guard let self, let conn, self.keyboardSession.matches(session) else { return }
            self.keyboardFocus.streamBounds = focusDisplayBounds
            self.keyboardFocus.streamMapping = mapping
            let report = self.keyboardFocus.sample()
            self.queue.async {
                guard self.connection === conn, self.keyboardSession.matches(session) else { return }
                self.keyboardSampleInFlight = false
                guard let report, report != self.lastKeyboardFocus else { return }
                self.lastKeyboardFocus = report
                guard let data = try? JSONEncoder().encode(report), var object = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return }
                object["type"] = "keyboardFocus"; self.sendKeyboardObject(object)
            }
        }
    }
    private var permitsArrangementInput: Bool {
        permitsRelativeInput && (lastHello?.protocolVersion ?? 1) >= WireProtocol.arrangementWireVersion
    }
    private func stopArrangementReports(invalidate:Bool = true) {
        arrangementTimer?.cancel(); arrangementTimer = nil
        if invalidate { arrangementLease.invalidate(); arrangementSession = UUID() }
        arrangementPollInFlight = false; lastArrangementReport = nil
    }
    private func startArrangementReports() {
        guard arrangementTimer == nil, permitsArrangementInput else { return }
        if arrangementLease.current() == nil { arrangementSession = arrangementLease.begin() }
        let timer = DispatchSource.makeTimerSource(queue:queue); arrangementTimer = timer
        timer.schedule(deadline:.now(),repeating:1)
        timer.setEventHandler { [weak self] in self?.pollPhoneArrangement() }
        timer.resume()
    }
    @MainActor private func arrangementController() -> PhoneArrangementController {
        if let phoneArrangementController { return phoneArrangementController }
        let lease = arrangementLease
        let controller = PhoneArrangementController(read:PublicDisplayArrangement.read,configure:{ before,desired in
            guard let active = lease.current() else { throw PublicDisplayArrangement.Failure.topologyChanged }
            try await PublicDisplayArrangement.apply(from:before,to:desired,authorized:{ lease.matches(active) })
        })
        phoneArrangementController = controller; return controller
    }
    @MainActor private func arrangementContext(_ session:UUID) -> PhoneArrangementController.Context {
        let display = virtualDisplay
        let target = display?.displayID
        let reason = mode != .extend ? "Arrangement is unavailable while mirroring. Select Extend on the Mac." :
            (display == nil || captureDisplayID == 0 ? "The extended display is changing. Wait for video and try again." : nil)
        return .init(session:session.uuidString + "-" + (display.map{String(describing:ObjectIdentifier($0))} ?? "none"),target:target,unavailable:reason)
    }
    private func sendArrangement(_ report:PhoneArrangementReport,requestID:String? = nil) {
        guard let data = try? JSONEncoder().encode(report), var object = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return }
        object["type"] = "phoneArrangementState"; if let requestID { object["requestID"] = requestID }
        guard let payload = try? JSONSerialization.data(withJSONObject:object),let json = String(data:payload,encoding:.utf8) else { return }
        sendJSONFrame(json)
    }
    private func pollPhoneArrangement() {
        guard !arrangementPollInFlight, permitsArrangementInput, let conn = connection else { return }
        arrangementPollInFlight = true
        let session = arrangementSession
        Task { @MainActor [weak self,weak conn] in
            guard let self,let conn,!self.stopped,self.arrangementLease.matches(session) else { return }
            let report = self.arrangementController().snapshot(self.arrangementContext(session))
            self.queue.async {
                guard self.connection === conn,self.arrangementLease.matches(session) else { return }
                self.arrangementPollInFlight = false
                if report != self.lastArrangementReport { self.lastArrangementReport = report; self.sendArrangement(report) }
            }
        }
    }
    private func performPhoneArrangement(_ request:PhoneArrangementRequest) {
        guard let conn = connection else { return }
        let session = arrangementSession
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        inputInjector?.releaseAll()
        Task { @MainActor [weak self,weak conn] in
            guard let self,let conn,!self.stopped,self.arrangementLease.matches(session) else { return }
            let controller = self.arrangementController(), context = self.arrangementContext(session)
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                let report = controller.snapshot(context,message:"The request expired before applying. Refresh and preview the current layout again.")
                self.queue.async { if self.connection === conn && self.arrangementLease.matches(session) { self.sendArrangement(report,requestID:request.requestID) } }
                return
            }
            guard !self.arrangementApplying else {
                let report = controller.snapshot(context,message:"An arrangement is already being applied.")
                self.queue.async { if self.connection === conn { self.sendArrangement(report,requestID:request.requestID) } }
                return
            }
            self.arrangementApplying = true
            defer { self.arrangementApplying = false }
            let display = self.virtualDisplay
            display?.beginPhoneArrangement()
            let report = await controller.handle(request,context:context,stillCurrent:{
                !self.stopped && self.connection === conn && self.arrangementLease.matches(session) &&
                self.virtualDisplay === display && self.arrangementContext(session) == context
            })
            let success = report.applied
            display?.finishPhoneArrangement(persist:success)
            self.queue.async {
                guard self.connection === conn,self.arrangementLease.matches(session) else { return }
                self.lastArrangementReport = report; self.sendArrangement(report,requestID:request.requestID)
            }
        }
    }
    private var permitsKeyboardInput: Bool {
        remoteWireMode != .trackpad && permitsRelativeInput && (lastHello?.protocolVersion ?? 1) >= WireProtocol.keyboardWireVersion
    }
    private var permitsRelativeInput: Bool {
        guard !sessionLocked && consoleIsInteractive else { return false }
        if case .tcp = transport { return requiredPairedPeer != nil }
        return true // OS-trusted USB/usbmux/accessory transport
    }
    /// Acknowledged pointer feedback rides only the connection relative input
    /// is already authorized on (paired TLS or the OS-trusted USB link) and
    /// needs a video without the Mac's own cursor (one cursor, not two).
    private var permitsPointerFeedback: Bool { remoteWireMode != .trackpad && permitsRelativeInput && localCursor }

    // MARK: - Acknowledged phone-rendered pointer (sender queue)

    private func setPointerFeedbackLive(_ live: Bool) {
        cursorNetworkLock.lock(); pointerFeedbackLive = live; cursorNetworkLock.unlock()
    }
    private func endPointerFeedback() {
        pointerFeedback.end(); setPointerFeedbackLive(false)
    }
    private func beginPointerFeedback(_ obj: [String: Any]) {
        guard permitsPointerFeedback, connectionReady else { return }
        if pointerFeedback.begin(obj, injector: inputInjector) { setPointerFeedbackLive(true) } else { endPointerFeedback() }
    }
    private func emitPointerFeedback(force: Bool = false) {
        guard connectionReady, !stopped else { return }
        pointerFeedback.emit(injector: inputInjector, force: force)
    }
    private func sendWelcome() {
        let remote = remoteWireMode.map { ",\"session\":\"\($0.rawValue)\",\"privacyScreen\":\($0 == .desktop)" } ?? ""
        sendJSONFrame("{\"type\":\"\(WireMessage.welcome)\",\"pv\":\(WireProtocol.version),\"min\":\(WireProtocol.minSupportedPeer),\"trackpad\":\(permitsRelativeInput),\"keyboard\":\(permitsKeyboardInput),\"keyboardKeys\":\(permitsKeyboardInput),\"displayArrangement\":\(permitsArrangementInput),\"shortcutGestures\":\(permitsRelativeInput && (lastHello?.protocolVersion ?? 1) >= WireProtocol.gestureWireVersion),\"\(PointerWire.capability)\":\(permitsPointerFeedback),\"displayViews\":\(permitsDisplayViews),\"\(WindowViewWire.capability)\":\(permitsWindowViews),\"\(FileTransferWire.capability)\":\(permitsFileTransfer)\(MacAction.welcomeField(authorized: permitsRelativeInput && remoteWireMode != .trackpad))\(MacSystemKey.welcomeField(authorized: permitsKeyboardInput))\(HardwareInputEvent.welcomeField(authorized: permitsKeyboardInput))\(remote)}")
        if permitsDisplayViews { refreshDisplayList() }
        offerMacApps()
        startKeyboardReports()
        if permitsRelativeInput, phoneOptions != nil { sendClipboardCapability() }
    }

    /// Dock app shortcuts ride the connection relative input is authorized on,
    /// never a trackpad-only session.
    private var permitsAppShortcuts: Bool { permitsRelativeInput && remoteWireMode != .trackpad }

    /// Offer the pinned Dock apps once per connection: the list, then one
    /// icon per frame. The list is this connection's launch allowlist.
    private func offerMacApps() {
        guard permitsAppShortcuts, !macAppsOffered, connectionReady, let conn = connection else { return }
        macAppsOffered = true
        DispatchQueue.global(qos: .utility).async { [weak self, weak conn] in
            let apps = MacDockApps.current()
            let icons = apps.map { (id: $0.app.id, png: MacDockApps.iconPNG(for: $0.url)) }
            self?.queue.async {
                guard let self, let conn, self.connection === conn, self.connectionReady else { return }
                self.offeredMacApps = Set(apps.map(\.app.id))
                self.sendJSONObject(MacAppWire.listMessage(apps.map(\.app)))
                for icon in icons {
                    if let png = icon.png, let message = MacAppWire.iconMessage(id: icon.id, png: png) { self.sendJSONObject(message) }
                }
            }
        }
    }

    /// Control frames stay under the 32768-byte demux limit (PROTOCOL.md section 4).
    private func sendJSONObject(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]),
              data.count < 32_768, let json = String(data: data, encoding: .utf8) else { return }
        sendJSONFrame(json)
    }

    /// Mission Control opens the system's own Mission Control app, which needs
    /// no input permission and works whatever the user's shortcut settings.
    /// Lock posts the standard Control-Command-Q chord.
    private func performMacAction(_ action: MacAction) {
        switch action {
        case .missionControl:
            Task { @MainActor in
                let app = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
                NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                    if let error { Log.info("Mission Control did not open: \(error.localizedDescription)") }
                }
            }
        case .lock:
            if inputInjector?.postLockScreenShortcut() != true {
                Log.info("lock shortcut not posted: input permission missing or secure input active")
            }
        }
    }

    /// Announce the operating point before video. Legacy receivers ignore the
    /// unknown control type and continue decoding the unchanged H.264 stream.
    private func sendStreamConfiguration(_ configuration: VideoStreamConfiguration,
                                         on readyConnection: NWConnection? = nil) {
        let selected: [String: Any] = [
            "type": WireMessage.streamConfig,
            "codec": configuration.codec,
            "width": configuration.encodedSize.width,
            "height": configuration.encodedSize.height,
            "framesPerSecond": configuration.framesPerSecond,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: selected),
              let json = String(data: data, encoding: .utf8) else { return }
        if let readyConnection {
            sendJSONFrame(json, on: readyConnection)
        } else {
            sendJSONFrame(json)
        }
    }

    /// Ask the receiver to update (built via JSONSerialization because the
    /// message text is user-facing prose). Dormant while minSupportedPeer is
    /// 1, but the copy must fit the platform the day a floor is raised: a
    /// Mac receiver updates via Sparkle/the site, not the App Store.
    private func sendUpdateRequired(kind: String) {
        let isMac = kind == "Mac"
        let dict: [String: Any] = [
            "type": WireMessage.updateRequired,
            "target": isMac ? "mac" : "ios",
            "store": isMac ? "https://myduodisplay.com" : AppStore.updateURL.absoluteString,
            "message": isMac
                ? "The SideExtend Receiver app on that Mac is too old for this Mac. Get the latest SideExtend Receiver to reconnect."
                : "This \(kind) app is too old for this Mac. Update SideExtend from \(AppStore.updateSourceName) to reconnect.",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let json = String(data: data, encoding: .utf8) {
            sendJSONFrame(json)
        }
    }

    private func sendJSONFrame(_ json: String) {
        guard let connection, connectionReady else { return }
        sendJSONFrame(json, on: connection)
    }

    func sendRemotePath(_ path: RemoteHostCoordinator.Path) {
        queue.async {
            guard self.remoteWireMode != nil, self.permitsRelativeInput, self.helloSeenOnConnection,
                  path != .connecting else { return }
            self.sendJSONFrame("{\"type\":\"remotePath\",\"path\":\"\(path.rawValue)\"}")
        }
    }

    /// Send to Mac rides only an authenticated desktop session (paired TLS,
    /// including Away from Home, or the OS-trusted USB link) with the setting on.
    private var permitsFileTransfer: Bool {
        connectionReady && helloSeenOnConnection && permitsRelativeInput && remoteWireMode != .trackpad
            && FileTransferWire.macAllows()
    }

    private func handleFileTransfer(_ obj: [String: Any]) {
        let chunk = remoteWireMode == nil ? FileTransferWire.localChunkBytes : FileTransferWire.remoteChunkBytes
        let outcome = fileHost.handle(obj, allowed: permitsFileTransfer, chunkBytes: chunk)
        outcome.replies.forEach(sendJSONObject)
        guard let saved = outcome.saved else { return }
        let bytes = (try? saved.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        Log.info("saved a file sent from the phone to Downloads (\(bytes) bytes)")
        // Bounces the Downloads stack in the Dock, as a finished browser download does.
        DistributedNotificationCenter.default().post(name: Notification.Name("com.apple.DownloadFileFinished"),
                                                     object: saved.resolvingSymlinksInPath().path)
    }

    private var canSharePhoneClipboard: Bool {
        connectionReady && helloSeenOnConnection && permitsRelativeInput && phoneOptions != nil &&
            remoteClipboardConsent && UserDefaults.standard.bool(forKey: PhoneClipboardItem.macEnabledKey)
    }

    private var clipboardSessionUnlocked: Bool {
        guard let state = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return state[kCGSessionOnConsoleKey as String] as? Bool == true &&
            state["CGSSessionScreenIsLocked"] as? Bool != true
    }

    private func sendClipboardCapability() {
        let on = UserDefaults.standard.bool(forKey: PhoneClipboardItem.macEnabledKey)
        sendJSONFrame("{\"type\":\"phoneClipboardCapability\",\"enabled\":\(on)}")
    }

    private func pollPhoneClipboard() {
        guard permitsRelativeInput, helloSeenOnConnection, phoneOptions != nil, let conn = connection else { return }
        sendClipboardCapability()
        guard canSharePhoneClipboard else {
            DispatchQueue.main.async { [weak self] in self?.clipboardChangeCount = nil }
            return
        }
        DispatchQueue.main.async { [weak self, weak conn] in
            guard let self, let conn,
                  self.queue.sync(execute: { self.connection === conn && self.canSharePhoneClipboard }) else { return }
            guard self.clipboardSessionUnlocked else { self.clipboardChangeCount = nil; return }
            let connectionID = ObjectIdentifier(conn)
            if self.clipboardConnection != connectionID {
                self.clipboardConnection = connectionID
                self.clipboardChangeCount = nil
            }
            let result = ClipboardSharing.readNew(since: self.clipboardChangeCount)
            guard let item = result.item else { self.clipboardChangeCount = result.count; return }
            guard let payload = try? JSONSerialization.data(withJSONObject: item.object),
                  let json = String(data: payload, encoding: .utf8) else { return }
            let sent = self.queue.sync {
                guard self.connection === conn, self.canSharePhoneClipboard,
                      self.pendingSends < self.maxPendingSends else { return false }
                self.sendJSONFrame(json)
                return true
            }
            if sent { self.clipboardChangeCount = result.count }
        }
    }

    private func sendPhoneAudio(_ sample: CMSampleBuffer, stream: SCStream) {
        guard stream === self.stream, connectionReady, helloSeenOnConnection, permitsRelativeInput,
              let conn = connection, let options = phoneOptions, options.captureAudio,
              audioSendID == nil, pendingSends < maxPendingSends else { return }
        let packets = phoneAudioEncoder.encode(sample, options: options, generation: captureGenerationNow)
        var frame = Data()
        for packet in packets {
            guard let payload = try? JSONSerialization.data(withJSONObject: packet.object) else { continue }
            var header = UInt32(payload.count).bigEndian
            frame.append(Data(bytes: &header, count: 4))
            frame.append(payload)
        }
        guard !frame.isEmpty else { return }
        let id = UUID()
        audioSendID = id
        conn.send(content: frame, completion: .contentProcessed { [weak self] _ in
            guard let self, self.audioSendID == id else { return }
            self.audioSendID = nil
        })
    }

    /// Send on a connection whose `.ready` callback is currently being
    /// handled, before `connectionReady` opens the video path.
    private func sendJSONFrame(_ json: String, on connection: NWConnection) {
        let payload = Data(json.utf8)
        var header = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &header, count: 4)
        frame.append(payload)
        connection.send(content: frame, completion: .contentProcessed { _ in })
    }

    /// VideoToolbox calls back on its own thread. Return to the sender queue so
    /// socket replacement, `streamConfig`, and the first video payload have a
    /// single total order. Frames encoded for a retired connection are dropped;
    /// `becomeReady` forces the next admitted frame to be an IDR.
    private func enqueueFramed(_ payload: Data, captureGeneration: UInt64,
                               connectionGeneration: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            self.finishPendingEncode()
            guard self.captureGenerationNow == captureGeneration,
                  self.connectionGeneration == connectionGeneration else { return }
            self.sendFramedOnQueue(payload)
        }
    }

    private func sendFramedOnQueue(_ payload: Data) {
        guard let connection, connectionReady else { return }
        guard peerAcceptsActiveCodec else {
            needsKeyframe = true   // the frame after the confirming hello must be an IDR
            return
        }
        var header = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &header, count: 4)
        frame.append(payload)
        pendingSends += 1
        let generation = connectionGeneration
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self, self.connectionGeneration == generation else { return }
            self.pendingSends -= 1
            if let error {
                Log.info("send error: \(error)")
                return
            }
            self.framesSent += 1
            self.bytesSent += frame.count
            // Report stats roughly once a second.
            let elapsed = Date().timeIntervalSince(self.statsWindowStart)
            if elapsed >= 1.0 {
                let mbps = Double(self.bytesSent) * 8 / elapsed / 1_000_000
                let frames = self.framesSent
                self.bytesSent = 0
                self.statsWindowStart = Date()
                Task { @MainActor in self.onStats?(frames, mbps) }
            }
        })
    }

    // MARK: - Helpers

    private func status(_ text: String) async {
        await MainActor.run { onStatus?(text) }
    }

    private var activeStreamConfigurationSnapshot: VideoStreamConfiguration? {
        pipelineLock.lock()
        defer { pipelineLock.unlock() }
        return activeStreamConfiguration
    }

    private func setActiveStreamConfiguration(_ configuration: VideoStreamConfiguration) {
        pipelineLock.lock()
        activeStreamConfiguration = configuration
        frameRateLimiter = FrameRateLimiter(framesPerSecond: configuration.framesPerSecond)
        pipelineLock.unlock()
    }

    private func resetFrameRateLimiterForReconnect() {
        pipelineLock.lock()
        if let configuration = activeStreamConfiguration {
            frameRateLimiter = FrameRateLimiter(framesPerSecond: configuration.framesPerSecond)
        }
        pipelineLock.unlock()
    }

    private func shouldSubmitFrame(at time: Double) -> Bool {
        pipelineLock.lock()
        let shouldSubmit = frameRateLimiter.shouldSubmit(at: time)
        pipelineLock.unlock()
        return shouldSubmit
    }

    /// Invalidate the retired ScreenCaptureKit/VideoToolbox callbacks before
    /// changing the display or encoder they feed.
    private func invalidateCapturePipeline(discardingLastFrame: Bool = false) {
        pipelineLock.lock()
        captureGeneration &+= 1
        activeStreamConfiguration = nil
        frameRateLimiter = FrameRateLimiter(framesPerSecond: 60)
        pipelineLock.unlock()
        captureDisplayID = 0
        queue.async { self.captureSourceCheck = CaptureSourceCheck(); self.viewGate.disarm(); self.viewPendingMapping = nil }
        if discardingLastFrame {
            lastPixelBuffer = nil
            lastCaptureAt = .distantPast
        }
    }
}

// MARK: - Display viewing: manual switching and Follow Mouse

/// Retained by the CoreGraphics reconfiguration registration (not the sender),
/// so a late callback can never touch a released sender.
final class DisplayReconfigObserver {
    let fire: () -> Void
    private var work: DispatchWorkItem?
    init(_ fire: @escaping () -> Void) { self.fire = fire }
    /// Main thread. Coalesces a burst of per-display callbacks into one refresh.
    func changed() {
        work?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.fire() }
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }
    func cancel() { work?.cancel(); work = nil }
}

private func displayReconfigurationCallback(_ display: CGDirectDisplayID,
                                            _ flags: CGDisplayChangeSummaryFlags,
                                            _ info: UnsafeMutableRawPointer?) {
    guard let info, !flags.contains(.beginConfigurationFlag) else { return }
    let observer = Unmanaged<DisplayReconfigObserver>.fromOpaque(info).takeUnretainedValue()
    if Thread.isMainThread { observer.changed() } else { DispatchQueue.main.async { observer.changed() } }
}

@available(macOS 14.0, *)
extension MacSender {
    /// Extend mode on an authenticated/OS-trusted session with a phone that
    /// understands the messages. Viewing is gated exactly like pointer control:
    /// a peer that may move the pointer anywhere may also see where it goes.
    fileprivate var permitsDisplayViews: Bool {
        remoteWireMode != .trackpad && (mode == .extend || mode == .remote) && permitsRelativeInput
            && (lastHello?.protocolVersion ?? 1) >= WireProtocol.displayViewWireVersion
    }

    /// Single windows: Remote Control's desktop session only (not Trackpad,
    /// not the second display), with the same input authorization.
    fileprivate var permitsWindowViews: Bool { permitsDisplayViews && mode == .remote }

    fileprivate var viewMappingSnapshot: DisplayViewMapping {
        viewLock.lock(); defer { viewLock.unlock() }
        return viewMappingLocked
    }

    fileprivate func setViewMapping(_ mapping: DisplayViewMapping) {
        viewLock.lock(); viewMappingLocked = mapping; let injector = followInjector; viewLock.unlock()
        injector?.setView(mapping)
    }

    /// Any capture (re)start lands on the own display (extend) or the main
    /// display (mirror). Re-apply the user's choice on top of it.
    fileprivate func viewCaptureRestarted(displayID: CGDirectDisplayID, videoSize: CGSize) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let previous = self.viewMappingSnapshot
            self.viewSwitchGeneration &+= 1          // an in-flight switch targeted the old stream
            self.viewSwitching = false; self.viewSwitchTarget = nil
            self.viewSwitchChangedMode = false
            self.viewGate.disarm(); self.viewPendingMapping = nil; self.viewPendingWindow = nil
            self.viewSequencer.reset(confirmed: .display(displayID))
            self.viewWindow = nil
            self.viewWindowUnavailable = false
            self.stopWindowWatch()
            self.pointerCentering.cancel()
            self.viewVideoSize = videoSize
            self.streamReferenceDisplayID = displayID
            if self.mode == .extend { self.viewOwnID = displayID }
            self.viewedSize = CGDisplayBounds(displayID).size
            self.setViewMapping(DisplayViewMapping(displayID: displayID, content: DisplayViewMapping.unit,
                                                   own: true, videoPixelsWide: Int(videoSize.width)))
            if !previous.own, previous.displayID != 0, CGDisplayBounds(previous.displayID).isEmpty {
                self.viewNotice = "The display you were viewing was disconnected."
            }
            guard self.permitsDisplayViews else { return }
            self.registerDisplayReconfiguration()
            self.refreshDisplayList { [weak self] in self?.reapplyDesiredView() }
        }
    }

    // MARK: Display list

    /// Re-reads displays (names on the main thread, SCDisplay objects once per
    /// change) and then runs `completion` on `queue`. Coalesces overlapping calls.
    fileprivate func refreshDisplayList(_ completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.permitsDisplayViews else { return }
            if self.viewListRefreshing { self.viewListRefreshAgain = true; return }
            self.viewListRefreshing = true
            let ownID = self.viewOwnID
            let kind = self.lastHello?.kind ?? "device"
            Task { @MainActor [weak self] in
                let read = Self.readDisplays(ownID: ownID, deviceKind: kind)
                let shareable = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    self.viewListRefreshing = false
                    guard !self.stopped else { return }
                    self.viewDisplays = read.descriptors
                    self.viewTokens = read.tokens
                    if let shareable {
                        self.viewSCDisplays = Dictionary(shareable.displays.map { ($0.displayID, $0) },
                                                         uniquingKeysWith: { a, _ in a })
                    }
                    self.viewLock.lock(); self.viewFollowFramesLocked = read.frames; self.viewLock.unlock()
                    self.validateViewedDisplay()
                    self.sendDisplayViewState()
                    completion?()
                    if self.viewListRefreshAgain { self.viewListRefreshAgain = false; self.refreshDisplayList() }
                }
            }
        }
    }

    @MainActor
    fileprivate static func readDisplays(ownID: CGDirectDisplayID, deviceKind: String)
        -> (descriptors: [DisplayViewDescriptor], tokens: [String: CGDirectDisplayID],
            frames: [(id: CGDirectDisplayID, frame: CGRect)]) {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return ([], [:], []) }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return ([], [:], []) }
        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                names[number.uint32Value] = screen.localizedName
            }
        }
        let main = CGMainDisplayID()
        var rows: [(id: CGDirectDisplayID, descriptor: DisplayViewDescriptor)] = []
        for id in ids.prefix(Int(count)) {
            // A mirror-set member shows another display's picture: one entry per set.
            guard CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else { continue }
            let bounds = CGDisplayBounds(id)
            guard !bounds.isEmpty, PhoneArrangementGeometry.valid(bounds) else { continue }
            let token: String
            if id == ownID { token = DisplayViewWire.ownToken }
            else if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
                token = CFUUIDCreateString(nil, uuid) as String
            } else { token = "display-\(id)" }
            let builtIn = CGDisplayIsBuiltin(id) != 0
            let kind: DisplayViewDescriptor.Kind = id == ownID ? .own
                : builtIn ? .builtIn
                : CGDisplayVendorNumber(id) == 0x5043 ? .virtual : .external
            let fallback = kind == .own ? "This \(deviceKind)" : builtIn ? "Built-in Display"
                : kind == .virtual ? "Other SideExtend display" : "Display"
            let name = kind == .own ? "This \(deviceKind)" : (names[id].map { $0.isEmpty ? fallback : $0 } ?? fallback)
            rows.append((id, DisplayViewDescriptor(id: token, name: name, kind: kind, frame: bounds, main: id == main)))
        }
        // Left-to-right, then top-to-bottom, like the Arrangement pane.
        rows.sort { ($0.descriptor.frame.minX, $0.descriptor.frame.minY) < ($1.descriptor.frame.minX, $1.descriptor.frame.minY) }
        // Two identical monitor models get readable, distinct labels.
        var seen: [String: Int] = [:]
        let descriptors = rows.map { row -> DisplayViewDescriptor in
            let d = row.descriptor
            let n = rows.filter { $0.descriptor.name == d.name }.count
            guard n > 1 else { return d }
            seen[d.name, default: 0] += 1
            return DisplayViewDescriptor(id: d.id, name: "\(d.name) (\(seen[d.name]!))", kind: d.kind, frame: d.frame, main: d.main)
        }
        return (descriptors, Dictionary(rows.map { ($0.descriptor.id, $0.id) }, uniquingKeysWith: { a, _ in a }),
                rows.map { ($0.id, $0.descriptor.frame) })
    }

    /// After a hot-plug or mode change: fall back if the viewed display is
    /// gone, and recompute the letterbox if its size or rotation changed.
    fileprivate func validateViewedDisplay() {
        let mapping = viewMappingSnapshot
        // A shown window is checked by its own watch (startWindowWatch).
        guard mapping.window == nil else { return }
        guard mapping.displayID != 0, mapping.displayID != homeDisplayID || mode == .remote else { return }
        if !viewTokens.values.contains(mapping.displayID) {
            Log.info("display view: viewed display \(mapping.displayID) removed — returning to \(mode == .remote ? "the main display" : "the extended display")")
            pointerCentering.cancel()            // a fallback is not a pick
            switchView(to: .display(homeDisplayID), notice: mode == .remote ? "That display was disconnected. Showing the main display."
                                                         : "That display was disconnected. Showing this \(lastHello?.kind ?? "device") again.")
        } else if CGDisplayBounds(mapping.displayID).size != viewedSize {
            Log.info("display view: viewed display \(mapping.displayID) changed size — refitting")
            switchView(to: .display(mapping.displayID), force: true)
        }
    }

    fileprivate func reapplyDesiredView() {
        guard permitsDisplayViews else { return }
        if viewFollow { startFollowTimer(); return }
        if let target = viewManualTarget, let window = WindowViewWire.windowID(target) {
            if permitsWindowViews { switchView(to: .window(window)) }
            return
        }
        guard let target = viewManualTarget, target != DisplayViewWire.ownToken,
              let id = viewTokens[target], id != viewMappingSnapshot.displayID else { return }
        switchView(to: .display(id))
    }

    fileprivate func currentViewToken() -> String {
        if let window = viewMappingSnapshot.window { return WindowViewWire.token(window.id) }
        let id = viewMappingSnapshot.displayID
        if id == viewOwnID { return DisplayViewWire.ownToken }
        return viewTokens.first(where: { $0.value == id })?.key ?? DisplayViewWire.ownToken
    }

    fileprivate func sendDisplayViewState() {
        // Wait for the own display: before capture starts it can't be tagged.
        guard permitsDisplayViews, connectionReady, !viewDisplays.isEmpty,
              mode == .remote || (viewOwnID != 0 && viewTokens[DisplayViewWire.ownToken] == viewOwnID) else { return }
        viewStateSeq += 1
        let state = DisplayViewState(displays: viewDisplays, viewing: currentViewToken(), follow: viewFollow,
                                     switching: viewSwitching, notice: viewNotice, seq: viewStateSeq,
                                     content: viewMappingSnapshot.content,
                                     window: viewWindow,
                                     windowUnavailable: viewWindow != nil ? viewWindowUnavailable : nil)
        viewNotice = nil
        guard let data = try? JSONEncoder().encode(state),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        object["type"] = DisplayViewWire.state
        guard let payload = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: payload, encoding: .utf8) else { return }
        sendJSONFrame(json)
    }

    // MARK: Requests

    fileprivate func handleDisplayViewRequest(_ request: DisplayViewRequest) {
        guard permitsDisplayViews else { return }
        if let target = request.target, let window = WindowViewWire.windowID(target) {
            handleWindowViewRequest(window, token: target, restore: request.restore)
        } else if let target = request.target {
            // A manual pick always turns Follow Mouse off.
            viewFollow = false; stopFollowTimer()
            viewManualTarget = target
            let resolved = viewTokens[target]
            let showing = resolved != nil && resolved == viewMappingSnapshot.displayID && !viewSwitching
                && viewMappingSnapshot.window == nil
            let centering = pointerCentering.request(resolved: resolved, restore: request.restore, showing: showing,
                                                     now: ProcessInfo.processInfo.systemUptime)
            guard let id = resolved else {
                if !request.restore { viewNotice = "That display is no longer connected." }
                sendDisplayViewState(); return
            }
            guard id != viewMappingSnapshot.displayID || viewSwitching || viewMappingSnapshot.window != nil else {
                sendDisplayViewState()
                if case .centerNow(let shown) = centering { centerPointer(on: shown) }
                return
            }
            switchView(to: .display(id))
        } else if let follow = request.follow {
            pointerCentering.cancel()
            viewFollow = follow
            if follow { viewManualTarget = nil; startFollowTimer() }
            else { stopFollowTimer(); viewManualTarget = currentViewToken() }   // keep the current view
            // Following the pointer shows whole displays: leave a shown window.
            if follow, viewMappingSnapshot.window != nil { switchView(to: .display(viewMappingSnapshot.displayID)); return }
            sendDisplayViewState()
        }
    }

    // MARK: Switching

    /// The display a capture (re)start / confirmed switch left on screen.
    fileprivate var homeDisplayID: CGDirectDisplayID { viewOwnID != 0 ? viewOwnID : CGMainDisplayID() }

    /// Request a source. Serialized by `viewSequencer`: one filter change in
    /// flight, later requests coalesce to the newest target.
    fileprivate func switchView(to source: ViewSource, notice: String? = nil, force: Bool = false) {
        guard !stopped, stream != nil, captureDisplayID != 0, viewVideoSize != .zero else { return }
        if let notice { viewNotice = notice }
        guard let target = viewSequencer.request(source, force: force) else { sendDisplayViewState(); return }
        applyViewSource(target)
    }

    /// Apply one filter change. Input mapping is NOT changed here: it moves only
    /// when a frame verified to come from `target` arrives (confirmViewSource).
    private func applyViewSource(_ source: ViewSource) {
        guard let stream else { return }
        viewSwitchGeneration &+= 1
        let generation = viewSwitchGeneration
        viewSwitching = true; viewSwitchTarget = source
        sendDisplayViewState()
        switch source {
        case .display(let id): applyDisplaySource(id, stream: stream, generation: generation)
        case .window(let id): applyWindowSource(id, stream: stream, generation: generation)
        }
    }

    private func applyDisplaySource(_ id: CGDirectDisplayID, stream: SCStream, generation: UInt64) {
        // An automatic Follow Mouse crossing must never rearrange windows.
        if !viewSequencer.reverting, viewManualTarget.flatMap({ viewTokens[$0] }) == id,
           id != viewMappingSnapshot.displayID, let info = lastHello, matchesRemoteDisplay(info), !usesPhoneDesktop(info) {
            viewSwitchChangedMode = remoteDisplayModes.match(id, panel: info.facts.pixels)
        } else {
            viewSwitchChangedMode = false
        }
        let cached = viewSwitchChangedMode ? nil : viewSCDisplays[id]
        let own = id == viewOwnID
        let usesFullCanvas = own || (mode == .remote && id == streamReferenceDisplayID && viewVideoMatches(id))
        let videoSize = viewVideoSize
        let started = ProcessInfo.processInfo.systemUptime
        Task { [weak self] in
            guard let self else { return }
            var display = cached
            if display == nil {
                display = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    .displays.first { $0.displayID == id }
            }
            let bounds = CGDisplayBounds(id)
            guard let display, !bounds.isEmpty else {
                self.queue.async { self.viewSourceFinished(generation, source: .display(id), success: false, reason: "display unavailable") }
                return
            }
            let content = usesFullCanvas
                ? DisplayViewMapping.unit : DisplayViewMapping.aspectFit(display: bounds.size, video: videoSize)
            let pending = DisplayViewMapping(displayID: id, content: content, own: own, videoPixelsWide: Int(videoSize.width))
            guard await self.armViewSource(pending, window: nil, expected: bounds, sizeOnly: false,
                                           stream: stream, generation: generation, started: started) else { return }
            do {
                let filter = try await self.captureFilter(display)
                try await stream.updateContentFilter(filter)
            } catch {
                self.queue.async { self.viewSourceFinished(generation, source: .display(id), success: false, reason: "\(error)") }
                return
            }
            self.armViewSourceDeadline(generation, source: .display(id))
        }
    }

    /// One window through SCK's desktop-independent window filter, in the
    /// same stream and encoder. Its picture, frame and app are verified by
    /// the first matching frame before input is routed to it.
    private func applyWindowSource(_ id: CGWindowID, stream: SCStream, generation: UInt64) {
        viewSwitchChangedMode = false
        let videoSize = viewVideoSize
        let started = ProcessInfo.processInfo.systemUptime
        Task { [weak self] in
            guard let self else { return }
            let policy = await RemoteCapture.policy()
            let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = content?.windows.first(where: { $0.windowID == id }), window.isOnScreen,
                  let app = window.owningApplication, policy.admits(windowID: id, pid: app.processID),
                  !window.frame.isEmpty, PhoneArrangementGeometry.valid(window.frame) else {
                self.queue.async { self.viewSourceFinished(generation, source: .window(id), success: false, reason: "window unavailable") }
                return
            }
            let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
            let displayID = content?.displays.first(where: { $0.frame.contains(center) })?.displayID ?? CGMainDisplayID()
            let pending = DisplayViewMapping(displayID: displayID,
                                             content: DisplayViewMapping.aspectFit(display: window.frame.size, video: videoSize),
                                             own: false, videoPixelsWide: Int(videoSize.width),
                                             window: WindowViewTarget(id: id, pid: app.processID, frame: window.frame))
            let descriptor = Self.windowDescriptor(window)
            guard await self.armViewSource(pending, window: descriptor, expected: window.frame, sizeOnly: true,
                                           stream: stream, generation: generation, started: started) else { return }
            do {
                try await stream.updateContentFilter(SCContentFilter(desktopIndependentWindow: window))
            } catch {
                self.queue.async { self.viewSourceFinished(generation, source: .window(id), success: false, reason: "\(error)") }
                return
            }
            self.armViewSourceDeadline(generation, source: .window(id))
        }
    }

    /// Arm the stale-frame gate for a pending source; false when superseded.
    private func armViewSource(_ pending: DisplayViewMapping, window: WindowViewDescriptor?, expected: CGRect, sizeOnly: Bool,
                               stream: SCStream, generation: UInt64, started: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            self.queue.async {
                guard generation == self.viewSwitchGeneration, self.stream === stream, !self.stopped else {
                    continuation.resume(returning: false); return
                }
                self.viewGate.arm(expected, sizeOnly: sizeOnly)
                self.viewPendingMapping = pending
                self.viewPendingWindow = window
                self.viewPendingStarted = started
                self.lastPixelBuffer = nil          // never replay the previous source
                continuation.resume(returning: true)
            }
        }
    }

    /// Confirmation must come from a verified frame within the deadline.
    private func armViewSourceDeadline(_ generation: UInt64, source: ViewSource) {
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, generation == self.viewSwitchGeneration, self.viewGate.armed else { return }
            self.viewSourceFinished(generation, source: source, success: false, reason: "no verified frame within 1.5s")
        }
    }

    /// On `queue`: the change to `source` succeeded (verified frame) or failed.
    private func viewSourceFinished(_ generation: UInt64, source: ViewSource, success: Bool, reason: String) {
        guard generation == viewSwitchGeneration else { return }
        viewGate.disarm(); viewPendingMapping = nil; viewPendingWindow = nil
        let wasRevert = viewSequencer.reverting
        let modeChanged = viewSwitchChangedMode
        viewSwitchChangedMode = false
        viewSwitching = false; viewSwitchTarget = nil
        if success {
            Log.info("display view: confirmed \(source) (\(reason))")
        } else {
            Log.info("display view: switch to \(source) failed (\(reason)) — keeping the last verified view")
            switch source {
            case .display(let id):
                if modeChanged { remoteDisplayModes.restore(id) }
                pointerCentering.failed(id)
                if !wasRevert { viewNotice = "Couldn't show that display. The previous view is kept." }
            case .window:
                if !wasRevert { viewNotice = "Couldn't show that window. It may have closed or moved to another Space." }
                // Never retry a window that could not be shown after a capture restart.
                if viewManualTarget.flatMap(WindowViewWire.windowID) != nil { viewManualTarget = currentViewToken() }
            }
        }
        let next = viewSequencer.finish(source, success: success)
        sendDisplayViewState()
        if let next { applyViewSource(next) }
    }

    /// The verified frame for the pending source: commit mapping atomically.
    private func confirmViewSource() {
        guard let mapping = viewPendingMapping else { return }
        let previousDisplay = captureDisplayID
        captureDisplayID = mapping.displayID
        captureSourceCheck = CaptureSourceCheck()
        viewedSize = CGDisplayBounds(mapping.displayID).size
        viewWindow = mapping.window != nil ? viewPendingWindow : nil
        viewWindowUnavailable = false
        setViewMapping(mapping)
        if let window = mapping.window {
            startWindowWatch()
            raiseWindow(window, force: true)
        } else {
            stopWindowWatch()
        }
        needsKeyframe = true
        lastKeyboardFocus = nil          // re-send focus geometry for the newly shown display
        cursorQueue.async { self.lastCursorSent = (-1, -1, false) }
        DispatchQueue.main.async { self.lastCursorPNGHash = 0 }
        if pointerCentering.confirmed(mapping.displayID, now: ProcessInfo.processInfo.systemUptime) {
            centerPointer(on: mapping.displayID)
        }
        if mode == .remote, !viewFollow, previousDisplay != mapping.displayID {
            remoteDisplayModes.restore(previousDisplay)
        }
        let elapsed = (ProcessInfo.processInfo.systemUptime - viewPendingStarted) * 1000
        viewSourceFinished(viewSwitchGeneration, source: mapping.window.map { .window($0.id) } ?? .display(mapping.displayID), success: true,
                           reason: String(format: "content=%.3f,%.3f %.3fx%.3f in %.0fms", mapping.content.minX,
                                          mapping.content.minY, mapping.content.width, mapping.content.height, elapsed))
        // The filter can show the new monitor right away. Once confirmed, use
        // its native aspect for the encoder instead of encoding letterboxing.
        if !viewSwitching, !viewFollow, mapping.window == nil, let info = lastHello, matchesRemoteDisplay(info),
           mapping.displayID != streamReferenceDisplayID, !viewVideoMatches(mapping.displayID) {
            scheduleReconfigure()
        }
    }

    /// `queue`: the confirmed, explicitly picked display is on screen; put the
    /// pointer at its centre. Needs the existing input-control permission.
    private func centerPointer(on id: CGDirectDisplayID) {
        guard permitsDisplayViews, !stopped, viewMappingSnapshot.displayID == id, let injector = inputInjector else { return }
        switch injector.centerPointer(in: CGDisplayBounds(id)) {
        case .centered: Log.info("display view: pointer centred on display \(id)")
        case let other: Log.info("display view: pointer not centred on display \(id) (\(other))")
        }
    }

    /// Remote mode starts on the main display at its own aspect: no letterbox.
    private func viewVideoMatches(_ id: CGDirectDisplayID) -> Bool {
        let b = CGDisplayBounds(id).size
        guard b.width > 0, b.height > 0, viewVideoSize.width > 0, viewVideoSize.height > 0 else { return false }
        return abs(b.width / b.height - viewVideoSize.width / viewVideoSize.height) < 0.01
    }

    /// On `queue`, for every frame: pass outside a change; during one, drop
    /// everything until a frame verified to be from the target arrives.
    /// A shown window also re-maps input here whenever it moves or resizes,
    /// from the same frame the phone is about to show.
    fileprivate func viewSwitchFrameAccepted(_ sampleBuffer: CMSampleBuffer, buffer: CGSize) -> Bool {
        guard !viewWindowUnavailable || viewGate.armed else { return false }
        let tracking = !viewGate.armed && viewMappingSnapshot.window != nil
        guard viewGate.armed || tracking else { return true }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]])?.first
        let rect = (info?[.screenRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        func windowGeometry() -> (frame: CGRect, content: CGRect)? {
            guard let rect, let contentRect = (info?[.contentRect] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  let scale = info?[.scaleFactor] as? CGFloat ?? (info?[.scaleFactor] as? NSNumber).map({ CGFloat($0.doubleValue) }),
                  let content = WindowFrameGeometry.content(contentRect: contentRect, scaleFactor: scale, buffer: buffer) else { return nil }
            return (rect, content)
        }
        if tracking {
            var mapping = viewMappingSnapshot
            guard let window = mapping.window, let geometry = windowGeometry() else { return true }
            let contentChanged = WindowFrameGeometry.changed(geometry.content, mapping.content, tolerance: 0.0005)
            guard contentChanged || WindowFrameGeometry.changed(geometry.frame, window.frame, tolerance: 0.25) else { return true }
            mapping.window?.frame = geometry.frame; mapping.content = geometry.content
            setViewMapping(mapping)
            if contentChanged { queueWindowViewState() }
            return true
        }
        switch viewGate.evaluate(screenRect: rect) {
        case .pass: return true
        case .drop: return false
        case .confirm:
            if viewPendingMapping?.window != nil {
                // The verified frame defines what the phone shows and where input lands.
                guard let geometry = windowGeometry() else {
                    viewGate.arm(viewPendingMapping!.window!.frame, sizeOnly: true); return false
                }
                viewPendingMapping?.window?.frame = geometry.frame
                viewPendingMapping?.content = geometry.content
            }
            confirmViewSource(); return true
        }
    }

    /// Remote Control shows SideExtend's workspace window and none of its
    /// other windows (Privacy Screen curtain, pairing approvals, sheets); see
    /// OwnWindowCapturePolicy. Extend keeps the old filter.
    fileprivate func captureFilter(_ display: SCDisplay) async throws -> SCContentFilter {
        guard mode == .remote else { return SCContentFilter(display: display, excludingWindows: []) }
        return try await RemoteCapture.displayFilter(display)
    }

    // MARK: Single windows

    fileprivate func handleWindowViewRequest(_ id: CGWindowID, token: String, restore: Bool) {
        guard permitsWindowViews, !restore else {
            if !restore { viewNotice = "This session can't show single windows." }
            sendDisplayViewState(); return
        }
        viewFollow = false; stopFollowTimer()
        pointerCentering.cancel()
        viewManualTarget = token
        if let shown = viewMappingSnapshot.window, shown.id == id, !viewSwitching {
            raiseWindow(shown, force: true)
            sendDisplayViewState(); return
        }
        switchView(to: .window(id))
    }

    /// On `queue`: the phone asked which windows it can show.
    fileprivate func sendWindowList(includePreviews: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        guard permitsWindowViews, let connection, connectionReady, now - lastWindowListRequest >= 0.5 else { return }
        lastWindowListRequest = now
        let capturePreviews = includePreviews && now - lastWindowPreviewRequest >= 2
        if capturePreviews { lastWindowPreviewRequest = now }
        windowListTask?.cancel()
        windowListSeq += 1
        let seq = windowListSeq
        windowListTask = Task { [weak self] in
            let policy = await RemoteCapture.policy()
            let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard !Task.isCancelled else { return }
            // SCK's order is unspecified: list front to back like the Window menu.
            let order = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
                .compactMap { $0[kCGWindowNumber as String] as? UInt32 }
            let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            let windows = (content?.windows ?? [])
                .filter { window in
                    window.windowLayer == 0 && window.isOnScreen && window.frame.width >= 80 && window.frame.height >= 60
                        && policy.admits(windowID: window.windowID, pid: window.owningApplication?.processID)
                        && PhoneArrangementGeometry.valid(window.frame)
                }
                .sorted { (rank[$0.windowID] ?? .max) < (rank[$1.windowID] ?? .max) }
                .prefix(WindowViewWire.maxWindows)
            self?.queue.async { [weak self] in
                guard let self, !self.stopped, self.connection === connection, self.permitsWindowViews,
                      self.windowListSeq == seq else { return }
                self.sendWindowPayload(WindowViewList(windows: windows.map(Self.windowDescriptor), seq: seq),
                                       type: WindowViewWire.list)
            }

            guard capturePreviews else { return }
            var images: [String: Data] = [:]
            for window in windows.prefix(WindowViewPreviews.maxItems) {
                guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime - now < 4 else { break }
                let own = window.owningApplication?.processID == policy.ownPID
                if let preview = await Self.captureWindowPreview(window, own: own) {
                    images[WindowViewWire.token(window.windowID)] = preview
                }
            }
            guard !Task.isCancelled, !images.isEmpty, let previews = WindowViewPreviews(seq: seq, images: images) else { return }
            self?.queue.async { [weak self] in
                guard let self, !self.stopped, self.connection === connection, self.permitsWindowViews,
                      self.windowListSeq == seq else { return }
                self.sendWindowPayload(previews, type: WindowViewWire.previews)
            }
        }
    }

    private func sendWindowPayload(_ value: some Encodable, type: String) {
        guard let data = try? JSONEncoder().encode(value),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        object["type"] = type
        guard let payload = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: payload, encoding: .utf8) else { return }
        sendJSONFrame(json)
    }

    private static func captureWindowPreview(_ window: SCWindow, own: Bool) async -> Data? {
        let frame = window.frame
        let scale = Double(WindowViewPreviews.maxSide) / max(frame.width, frame.height)
        let config = SCStreamConfiguration()
        config.width = max(1, Int((frame.width * scale).rounded()))
        config.height = max(1, Int((frame.height * scale).rounded()))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        if own { RemoteCapture.excludeChildWindows(config) }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              max(image.width, image.height) <= WindowViewPreviews.maxSide,
              let jpeg = MacScreenPreview.jpeg(image), jpeg.count <= WindowViewPreviews.maxJPEGBytes else { return nil }
        return jpeg
    }

    fileprivate static func windowDescriptor(_ window: SCWindow) -> WindowViewDescriptor {
        let app = window.owningApplication?.applicationName ?? ""
        let title = window.title.map { String($0.prefix(120)) } ?? ""
        return WindowViewDescriptor(id: WindowViewWire.token(window.windowID), title: title,
                                    app: String(app.prefix(60)), frame: window.frame)
    }

    /// Resizes re-crop the phone's picture: report the new content rect, at most every 150 ms.
    private func queueWindowViewState() {
        guard !viewWindowStateQueued else { return }
        viewWindowStateQueued = true
        queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.viewWindowStateQueued = false
            if self.viewMappingSnapshot.window != nil { self.sendDisplayViewState() }
        }
    }

    /// Pause if the selected window closes, minimizes or leaves this Space.
    /// The user can wait for it to return or choose another source.
    private func startWindowWatch() {
        stopWindowWatch()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: .milliseconds(500), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.windowWatchTick() }
        timer.resume()
        viewWindowWatch = timer
    }

    fileprivate func stopWindowWatch() {
        viewWindowWatch?.cancel(); viewWindowWatch = nil
    }

    private func windowWatchTick() {
        guard !stopped, let window = viewMappingSnapshot.window else { stopWindowWatch(); return }
        guard !viewSwitching else { return }
        let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], window.id) as? [[String: Any]])?.first
        let unavailable = info?[kCGWindowIsOnscreen as String] as? Bool != true
            || info?[kCGWindowOwnerPID as String] as? Int32 != window.pid
        guard unavailable != viewWindowUnavailable else { return }
        viewWindowUnavailable = unavailable
        if unavailable {
            lastPixelBuffer = nil
            inputInjector?.releaseAll()
            viewNotice = "The selected window is no longer visible."
        } else {
            needsKeyframe = true
        }
        sendDisplayViewState()
    }

    /// From the input path (under its lock): a press or key was refused.
    fileprivate func windowControlRefused() {
        queue.async { [weak self] in
            guard let self, !self.viewWindowUnavailable, let window = self.viewMappingSnapshot.window else { return }
            self.raiseWindow(window, force: false)
        }
    }

    /// Bring the shown window's app forward and raise that window, so the
    /// next press reaches it. Needs Accessibility for the raise; never posts
    /// input. At most twice a second unless forced by an explicit pick.
    private func raiseWindow(_ target: WindowViewTarget, force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastWindowRaise >= 0.5 else { return }
        lastWindowRaise = now
        DispatchQueue.main.async {
            let app = NSRunningApplication(processIdentifier: target.pid)
            app?.activate()
            guard AXIsProcessTrusted() else { return }
            let element = AXUIElementCreateApplication(target.pid)
            AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
                  let windows = value as? [AXUIElement] else { return }
            // AX has no public window number: match the window by its frame.
            let match = windows.first { window in
                var position: CFTypeRef?, size: CFTypeRef?
                guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
                      AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success,
                      let position, let size else { return false }
                var origin = CGPoint.zero, extent = CGSize.zero
                guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                      AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return false }
                return !WindowFrameGeometry.changed(CGRect(origin: origin, size: extent), target.frame, tolerance: 1)
            }
            guard let match else { return }
            AXUIElementPerformAction(match, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(match, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
    }

    // MARK: Follow Mouse

    fileprivate func startFollowTimer() {
        cursorQueue.async { [weak self] in
            guard let self, self.followTimer == nil else { return }
            self.followArbiter = FollowMouseArbiter()
            let timer = DispatchSource.makeTimerSource(queue: self.cursorQueue)
            // 60 Hz: one pointer-location read per tick, no capture work.
            timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(4))
            timer.setEventHandler { [weak self] in self?.followTick() }
            timer.resume()
            self.followTimer = timer
        }
    }

    fileprivate func stopFollowTimer() {
        cursorQueue.async { [weak self] in
            self?.followTimer?.cancel(); self?.followTimer = nil
        }
    }

    /// `cursorQueue`. Physical mouse, trackpad mode and keyboard-driven pointer
    /// movement all move the same global pointer, so one reading covers them.
    private func followTick() {
        guard !stopped, let location = CGEvent(source: nil)?.location else { return }
        viewLock.lock()
        let mapping = viewMappingLocked, frames = viewFollowFramesLocked, injector = followInjector
        viewLock.unlock()
        guard mapping.displayID != 0, !frames.isEmpty else { return }
        // A finger/pencil pressed in Touch mode is mapped onto the shown
        // display; switching under it would teleport the press.
        if injector?.absoluteContactActive == true { followArbiter.reset(); return }
        guard let target = followArbiter.update(pointer: location, displays: frames, viewing: mapping.displayID,
                                                now: ProcessInfo.processInfo.systemUptime) else { return }
        queue.async { [weak self] in
            guard let self, self.viewFollow, self.permitsDisplayViews else { return }
            self.switchView(to: .display(target))
        }
    }

    // MARK: Hot-plug

    fileprivate func registerDisplayReconfiguration() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped, self.displayReconfigObserver == nil else { return }
            let observer = DisplayReconfigObserver { [weak self] in self?.refreshDisplayList() }
            let pointer = Unmanaged.passRetained(observer).toOpaque()
            guard CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, pointer) == .success else {
                Unmanaged<DisplayReconfigObserver>.fromOpaque(pointer).release(); return
            }
            self.displayReconfigObserver = observer
        }
    }

    fileprivate func unregisterDisplayReconfiguration() {
        let work = { [weak self] in
            guard let self, let observer = self.displayReconfigObserver else { return }
            self.displayReconfigObserver = nil
            observer.cancel()
            let pointer = Unmanaged.passUnretained(observer).toOpaque()
            CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, pointer)
            Unmanaged<DisplayReconfigObserver>.fromOpaque(pointer).release()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

// MARK: - Remote Control: keep-awake and Privacy Screen state

@available(macOS 14.0, *)
extension MacSender {
    /// Public IOKit power assertion: displays stay on while a remote viewer
    /// depends on capture. Does not unlock, wake a locked session or hide indicators.
    fileprivate func beginRemoteKeepAwake() {
        guard remoteAwakeAssertion == 0 else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "SideExtend Remote Control session" as CFString, &id)
        if result == kIOReturnSuccess { remoteAwakeAssertion = id }
    }
    fileprivate func endRemoteKeepAwake() {
        guard remoteAwakeAssertion != 0 else { return }
        IOPMAssertionRelease(remoteAwakeAssertion); remoteAwakeAssertion = 0
    }
    /// Report the Privacy Screen state to the phone (Remote Control only).
    func sendPrivacyState(on: Bool, message: String?) {
        queue.async { [weak self] in
            guard let self, self.mode == .remote else { return }
            var object: [String: Any] = ["type": "privacyState", "on": on]
            if let message { object["message"] = message }
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let json = String(data: data, encoding: .utf8) else { return }
            self.sendJSONFrame(json)
        }
    }
    func announceRemoteHostSleep() {
        queue.async { [weak self] in
            guard let self, self.remoteSessionNonce != nil else { return }
            self.sendJSONFrame("{\"type\":\"\(WireMessage.hostWillSleep)\"}")
        }
    }
    /// Immediately blocks remote input, notifies the authenticated phone that
    /// the Mac session is locked, and stops screen capture so no frames leak.
    func handleMacSessionLocked() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.sessionLocked = true
            self.inputInjector?.releaseAll()
            self.directTypingIntent.cancel()
            if self.remoteSessionNonce != nil {
                self.sendJSONFrame("{\"type\":\"\(WireMessage.hostLocked)\"}")
            }
            if let activeStream = self.stream {
                self.stream = nil
                activeStream.stopCapture { _ in }
            }
            Log.info("mac session locked — capture stopped and remote input blocked")
        }
    }
    /// Re-enables input gating only after macOS reports the console interactive again.
    func handleMacSessionUnlocked() {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.consoleIsInteractive else { return }
            self.sessionLocked = false
        }
    }
    var isRemote: Bool { mode == .remote }
}

/// ScreenCaptureKit side of OwnWindowCapturePolicy, shared by Remote Control
/// video, its Windows list and Mac screen previews.
enum RemoteCapture {
    /// SCK did not list SideExtend, so its windows cannot be excluded.
    struct OwnApplicationMissing: Error {}

    static var childWindowsExcludable: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// Allocates the workspace shell where an exception is possible, so SCK
    /// lists it before its first show.
    static func policy() async -> OwnWindowCapturePolicy {
        let number = childWindowsExcludable ? await MainWindow.captureWindowNumber() : nil
        return OwnWindowCapturePolicy(ownPID: ProcessInfo.processInfo.processIdentifier,
                                      workspaceWindowNumber: number,
                                      childWindowsExcludable: childWindowsExcludable)
    }

    /// The display without SideExtend, except its workspace window. Throws
    /// rather than capture unfiltered when SideExtend is missing from SCK.
    static func displayFilter(_ display: SCDisplay) async throws -> SCContentFilter {
        let policy = await policy()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return try displayFilter(display, content: content, policy: policy)
    }

    static func displayFilter(_ display: SCDisplay, content: SCShareableContent,
                              policy: OwnWindowCapturePolicy) throws -> SCContentFilter {
        let own = content.applications.filter { $0.processID == policy.ownPID }
        guard !own.isEmpty else { throw OwnApplicationMissing() }
        let workspace = policy.exception(in: content.windows, id: \.windowID, pid: { $0.owningApplication?.processID })
        return SCContentFilter(display: display, excludingApplications: own, exceptingWindows: workspace.map { [$0] } ?? [])
    }

    /// Keeps the workspace's sheets and other child windows out of a capture.
    static func excludeChildWindows(_ config: SCStreamConfiguration) {
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
    }
}
