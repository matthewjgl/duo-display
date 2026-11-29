import Foundation
import CoreGraphics

/// Mac sender side of the phone-rendered pointer: the production decisions,
/// shared by `MacSender` and the connected-flow tests (which drive it with an
/// injected `InputInjector`, never the owner's pointer).
///
/// Sender-queue confined. Every trackpad message is handled synchronously on
/// that queue, so the acknowledged sequence published after a move and the
/// ledger position read with it (under the injector's input lock) describe
/// exactly the same processed moves. Messages leave through `send`, which the
/// app routes onto the same authenticated control connection the moves came
/// in on; nothing here opens a socket.
final class PointerFeedbackCoordinator {
    private(set) var session = PointerFeedbackSession()
    private let send: ([String: Any]) -> Void
    /// The shown display: its global bounds and where it sits in the video.
    private let view: () -> (bounds: CGRect, content: CGRect)?

    init(send: @escaping ([String: Any]) -> Void, view: @escaping () -> (bounds: CGRect, content: CGRect)?) {
        self.send = send; self.view = view
    }

    var active: Bool { session.active }

    /// `pointerSync`: a fresh session for this connection (caller checked the
    /// connection is authorized for relative input and the video has no cursor).
    @discardableResult
    func begin(_ obj: [String: Any], injector: InputInjector?) -> Bool {
        guard let nonce = PointerFeedbackSession.validNonce(obj["n"]) else { return false }
        session.begin(nonce)
        injector?.resetPointerRemainder()
        emit(injector: injector, force: true)
        return true
    }
    func end() { session.end() }

    /// Geometry first (a new epoch on any change), then the acknowledged state.
    func emit(injector: InputInjector?, force: Bool = false) {
        guard session.active, let injector, let shown = view() else { return }
        if let geometry = session.geometryMessage(displays: injector.pointerDisplays(), view: shown.bounds, content: shown.content) {
            send(geometry)
        }
        let snapshot = injector.pointerSnapshot()
        if let state = session.stateMessage(PointerAckState(sequence: session.lastQ, point: snapshot.point,
                                                            remainder: snapshot.remainder), force: force) {
            send(state)
        }
    }

    enum Gate: Equatable {
        /// Inject; `expect` is the press position to verify atomically.
        case proceed(expect: CGPoint?)
        /// A stale move: consumed (acknowledged), never applied.
        case stale
        /// Not applied (foreign/out-of-order move, or a refused press; the phone was told).
        case drop
    }

    static let pressActions: Set<String> = ["click", "secondaryClick", "dragBegan"]

    /// Before injection. `stale` is the sender's freshness decision for moves.
    func before(_ obj: [String: Any], action: String, stale: Bool, injector: InputInjector?) -> Gate {
        guard session.active else { return stale ? .stale : .proceed(expect: nil) }
        // While predicting, every move must belong to this session with the next
        // sequence; anything else is not applied (and so never acknowledged).
        if action == "move", !session.admitMove(obj) { return .drop }
        if stale { emit(injector: injector); return .stale }
        if Self.pressActions.contains(action) {
            let check = session.pressExpectation(obj)
            guard let expected = check.expected else {
                answer(obj, action: action, accepted: false, reason: check.refusal ?? "unconfirmed", injector: injector)
                return .drop
            }
            return .proceed(expect: expected)
        }
        if action == "dragEnded" {
            // Never refused: a release that is held back would leave the button down.
            if let expected = session.pressExpectation(obj).expected, let current = injector?.pointerSnapshot().point,
               abs(current.x - expected.x) > PointerWire.pressTolerance || abs(current.y - expected.y) > PointerWire.pressTolerance {
                answer(obj, action: action, accepted: true, reason: "releasedElsewhere", injector: nil)
            }
        }
        return .proceed(expect: nil)
    }

    /// After injection: confirm or refuse each checked press, then acknowledge.
    /// Returns false when the press was not posted.
    @discardableResult
    func after(_ obj: [String: Any], result: InputInjector.TrackpadResult?, action: String, injector: InputInjector?) -> Bool {
        guard session.active else { return true }
        if Self.pressActions.contains(action) {
            switch result {
            case .handled?:
                answer(obj, action: action, accepted: true, reason: nil, injector: nil)
            case .refused(let reason)?:
                answer(obj, action: action, accepted: false, reason: reason, injector: injector); return false
            default:
                answer(obj, action: action, accepted: false, reason: "ignored", injector: injector); return false
            }
        }
        emit(injector: injector)
        return true
    }

    /// Per-press answer on the authenticated channel; a refusal is followed by
    /// the real position so the phone shows where the pointer actually is.
    private func answer(_ obj: [String: Any], action: String, accepted: Bool, reason: String?, injector: InputInjector?) {
        guard let nonce = session.nonce else { return }
        var message: [String: Any] = ["type": PointerWire.press, "n": nonce, "action": action, "accepted": accepted]
        if let pid = obj["pid"] as? Int { message["pid"] = pid }
        if let reason { message["reason"] = reason }
        send(message)
        if !accepted { emit(injector: injector, force: true) }
    }
}
