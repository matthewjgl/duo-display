import Foundation
import Network

/// A phone-initiated Wi-Fi stream whose receiver has no legacy `_opensidecar`
/// Bonjour record visible to this Mac. Everything here comes from the
/// authenticated trusted request (TLS-PSK channel + HMAC challenge proof for
/// `peer`) or from the Mac's own records — never from copyable Bonjour metadata.
struct PairedWiFiRoute: Hashable {
    /// The receiver install ID the authenticated phone claimed. The sender
    /// still requires the paired TLS stream's hello to report exactly this ID.
    let receiverID: String
    /// The Keychain-bound pairing peer that proved the key.
    let peer: String
    /// This Mac's own earlier session identity for the same authenticated
    /// receiver (keeps the virtual display serial, so arrangement is kept).
    let sessionAlias: String?

    static let sessionPrefix = "wifi:paired:"
    var sessionID: String { sessionAlias ?? Self.sessionPrefix + receiverID }
}

/// The policy behind `TrustedConnections.serve`'s handler in the Mac app.
/// Pure, so the real TLS/HMAC request path can be integration-tested with it.
enum PhoneConnectRouting {
    /// The session (if any) already serving this receiver, as the app sees it.
    struct Existing: Equatable {
        let id: String
        let failed: Bool
        let onUSB: Bool
        let peer: String?
        let pending: Bool
        let endpoint: NWEndpoint?
    }

    struct Context {
        var captureAllowed: Bool
        var inputAllowed: Bool
        /// A legacy `_opensidecar` record with this receiver ID is visible.
        /// Optional: its absence is NOT a reason to refuse an authenticated request.
        var legacyServiceVisible: Bool
        /// The pairing peer this receiver ID was bound to earlier, if any.
        var boundPeer: String?
        var existing: Existing?
        /// The endpoint verified by the request (socket host + claimed port).
        var requestedEndpoint: NWEndpoint?
    }

    enum Decision: Equatable {
        /// Refuse with user-facing guidance. `bindingVerified` = the receiver
        /// identity check passed (the app records the binding as before).
        case reject(String, bindingVerified: Bool)
        /// The same peer's pending/live session already serves this route.
        case reuse
        /// Start a session: through the legacy Bonjour record when visible,
        /// otherwise directly to the authenticated endpoint. `replacing` is a
        /// non-failed session to end first.
        case connect(viaLegacyService: Bool, replacing: String?)
    }

    enum Copy {
        static let screenRecording = "On the Mac, enable SideExtend in Privacy & Security → Screen Recording, then reopen it."
        static let inputControl = "On the Mac, enable SideExtend input control in Privacy & Security, then reopen it."
        static let invalidReceiver = "This iPhone sent an invalid display identity. Update SideExtend on both devices."
        static let otherPairing = "This receiver identity belongs to another pairing. Pair again explicitly."
        static let streamingOverUSB = "This device is streaming over USB. Unplug before requesting Wi-Fi."
    }

    static func decide(peer: String, receiverID: String, context: Context) -> Decision {
        guard context.captureAllowed else { return .reject(Copy.screenRecording, bindingVerified: false) }
        guard context.inputAllowed else { return .reject(Copy.inputControl, bindingVerified: false) }
        guard DeviceIdentity.valid(receiverID) != nil, DeviceIdentity.valid(peer) != nil else {
            return .reject(Copy.invalidReceiver, bindingVerified: false)
        }
        if let bound = context.boundPeer, bound != peer { return .reject(Copy.otherPairing, bindingVerified: false) }
        if let existing = context.existing, !existing.failed {
            if existing.onUSB { return .reject(Copy.streamingOverUSB, bindingVerified: true) }
            if let endpoint = context.requestedEndpoint,
               TrustedSessionRouting.canReuse(peer: peer, existingPeer: existing.peer, pending: existing.pending,
                                              existingEndpoint: existing.endpoint, requestedEndpoint: endpoint) {
                return .reuse
            }
            return .connect(viaLegacyService: context.legacyServiceVisible, replacing: existing.id)
        }
        return .connect(viaLegacyService: context.legacyServiceVisible, replacing: nil)
    }

    /// Short, ID-free diagnostic for the log.
    static func diagnostic(_ decision: Decision) -> String {
        switch decision {
        case .reject(let message, _):
            switch message {
            case Copy.screenRecording: return "reject(screen-recording)"
            case Copy.inputControl: return "reject(input-control)"
            case Copy.invalidReceiver: return "reject(invalid-receiver-id)"
            case Copy.otherPairing: return "reject(receiver-bound-to-other-pairing)"
            case Copy.streamingOverUSB: return "reject(streaming-over-usb)"
            default: return "reject(other)"
            }
        case .reuse: return "reuse-pending-session"
        case .connect(let legacy, let replacing):
            return "connect(\(legacy ? "legacy-bonjour" : "authenticated-endpoint")\(replacing == nil ? "" : ",replacing"))"
        }
    }
}

/// What the trusted-request handler needs from the Mac app's session
/// coordinator. The app conforms; tests inject a recording host (no capture,
/// no virtual display, no input).
@MainActor protocol PhoneConnectHost: AnyObject {
    var phoneConnectCaptureAllowed: Bool { get }
    var phoneConnectInputAllowed: Bool { get }
    func legacyServiceVisible(receiverID: String) -> Bool
    func coveringSession(receiverID: String) -> PhoneConnectRouting.Existing?
    func boundPeer(receiverID: String) -> String?
    func recordBinding(receiverID: String, peer: String)
    func endSession(id: String)
    /// Start the sender: via the legacy record when `viaLegacyService`, else
    /// directly to `endpoint` over the paired TLS stream for `peer`.
    func startPhoneInitiated(receiverID: String, peer: String, endpoint: NWEndpoint, viaLegacyService: Bool, preferVerifiedUSB: Bool)
    func logPhoneConnect(_ line: String)
}

extension PhoneConnectRouting {
    /// The production handler body for `TrustedConnections.serve`. Returns nil
    /// to accept, or user-facing guidance to refuse. Never retryable "pending":
    /// a missing reverse Bonjour record is not a reason to refuse.
    @MainActor static func handle(host: PhoneConnectHost, peer: String, receiverID: String, endpoint: NWEndpoint) -> String? {
        let boundPeer = host.boundPeer(receiverID: receiverID)
        let decision = decide(peer: peer, receiverID: receiverID, context: Context(
            captureAllowed: host.phoneConnectCaptureAllowed, inputAllowed: host.phoneConnectInputAllowed,
            legacyServiceVisible: host.legacyServiceVisible(receiverID: receiverID),
            boundPeer: boundPeer,
            existing: host.coveringSession(receiverID: receiverID), requestedEndpoint: endpoint))
        host.logPhoneConnect("trusted request: route \(diagnostic(decision))")
        switch decision {
        case .reject(let message, let bindingVerified):
            if bindingVerified { host.recordBinding(receiverID: receiverID, peer: peer) }
            return message
        case .reuse:
            host.recordBinding(receiverID: receiverID, peer: peer)
            return nil
        case .connect(let legacy, let replacing):
            host.recordBinding(receiverID: receiverID, peer: peer)
            if let replacing { host.endSession(id: replacing) }
            host.startPhoneInitiated(receiverID: receiverID, peer: peer, endpoint: endpoint, viaLegacyService: legacy,
                                     preferVerifiedUSB: boundPeer == peer)
            return nil
        }
    }
}

/// USB → Wi-Fi for a session whose receiver has no legacy Bonjour record: the
/// last authenticated paired route may carry it, but only for the SAME proven
/// receiver and pairing peer, with a current (unrevoked) Keychain key and the
/// device's wireless handoff allowed. The sender then still dials over paired
/// TLS with that key and pins the hello's install ID — there is no unpaired or
/// plaintext fallback.
enum PairedWiFiHandoff {
    struct Inputs {
        var sessionDeviceID: String?
        var sessionPeer: String?
        var wirelessAllowed: Bool
        var routeReceiverID: String?
        var routePeer: String?
        var routeEndpoint: NWEndpoint?
        var keyPresent: Bool
        var revoked: Bool
    }
    static func endpoint(_ i: Inputs) -> NWEndpoint? {
        guard i.wirelessAllowed, let device = DeviceIdentity.valid(i.sessionDeviceID),
              DeviceIdentity.matches(device, i.routeReceiverID),
              let peer = i.sessionPeer, peer == i.routePeer,
              i.keyPresent, !i.revoked, let endpoint = i.routeEndpoint else { return nil }
        return endpoint
    }
}
