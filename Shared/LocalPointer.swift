import Foundation
import CoreGraphics

// Phone-rendered pointer (local prediction with Mac reconciliation).
//
// The phone draws accepted Trackpad / Desk-pad movement immediately on its
// existing cursor layer. The Mac's real system pointer stays authoritative:
// every relative move carries a per-session sequence `q`; the Mac answers on
// the AUTHENTICATED control channel (paired TLS or the OS-trusted USB link,
// never the plaintext UDP cursor side channel) with the last processed `q`
// and, read atomically with it, the pointer position and sub-point remainder
// from its relative-pointer ledger, plus the epoch of the global display
// geometry it used. The phone shows that acknowledged position plus the moves
// it has sent but not yet seen acknowledged, replayed with the Mac's own
// rounding and clipping. Clicks and drag presses carry the position the phone
// showed; the Mac refuses them when its real pointer is elsewhere, and
// confirms each press so the phone gives press feedback only for real presses.

enum PointerWire {
    /// `welcome` flag: this Mac speaks the acknowledged pointer protocol.
    static let capability = "pointerAck"
    /// Phone -> Mac `{n}`: start (or restart) a pointer session on this connection.
    static let sync = "pointerSync"
    /// Mac -> phone `{n,g,d,v,c}`: global logical display geometry, epoch `g`.
    static let geometry = "pointerGeometry"
    /// Mac -> phone `{n,s,a,g,x,y,rx,ry}`: authoritative pointer state.
    static let state = "pointerState"
    /// Mac -> phone `{n,pid,action,accepted,reason?}`: what happened to a press
    /// the phone sent with an expected position (and release notices).
    static let press = "pointerPress"
    /// Largest per-axis disagreement (points) at which a press still posts.
    static let pressTolerance: CGFloat = 1.0
    static let maxDisplays = 32

    static func rect(_ r: CGRect) -> [Double] { [r.origin.x, r.origin.y, r.width, r.height].map { Double($0) } }
    static func rect(_ value: Any?) -> CGRect? {
        guard let a = value as? [Any], a.count == 4 else { return nil }
        let n = a.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard n.count == 4, n.allSatisfy({ $0.isFinite && abs($0) < 1e6 }), n[2] >= 0, n[3] >= 0 else { return nil }
        return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    }
}

/// The Mac's relative step, shared by the injector and the phone model so both
/// sides round and clip identically. `remainder` keeps sub-point gain.
enum RelativePointerStep {
    static func quantize(_ value: CGFloat) -> CGFloat { (value + (value >= 0 ? 1e-9 : -1e-9)).rounded(.towardZero) }
    /// Returns the new position (nil = no event is posted) and the remainder after the step.
    static func apply(from current: CGPoint, remainder: CGPoint, dx: Double, dy: Double,
                      displays: [CGRect]) -> (point: CGPoint?, remainder: CGPoint) {
        guard dx.isFinite, dy.isFinite, abs(dx) <= 2048, abs(dy) <= 2048 else { return (nil, remainder) }
        var r = CGPoint(x: remainder.x + dx, y: remainder.y + dy)
        let x = quantize(r.x), y = quantize(r.y)
        r.x -= x; r.y -= y
        if abs(r.x) < 1e-9 { r.x = 0 }
        if abs(r.y) < 1e-9 { r.y = 0 }
        guard x != 0 || y != 0,
              let point = PointerMapping.relative(from: current, dx: x, dy: y, displays: displays) else { return (nil, r) }
        return (point, r)
    }
}

struct PointerGeometry: Equatable {
    var epoch: Int
    /// Every active display, global logical points (what the Mac clips to).
    var displays: [CGRect]
    /// The display shown in the video, global logical points.
    var view: CGRect
    /// Where that display sits inside the video frame (normalized).
    var content: CGRect

    init(epoch: Int, displays: [CGRect], view: CGRect, content: CGRect) {
        self.epoch = epoch; self.displays = displays; self.view = view; self.content = content
    }
    init?(_ obj: [String: Any]) {
        guard let g = obj["g"] as? Int, g > 0, let list = obj["d"] as? [Any], !list.isEmpty, list.count <= PointerWire.maxDisplays,
              let view = PointerWire.rect(obj["v"]), view.width > 0, view.height > 0,
              let content = PointerWire.rect(obj["c"]), content.width > 0, content.height > 0,
              content.minX >= 0, content.minY >= 0, content.maxX <= 1.0001, content.maxY <= 1.0001 else { return nil }
        let displays = list.compactMap(PointerWire.rect)
        guard displays.count == list.count else { return nil }
        self.init(epoch: g, displays: displays, view: view, content: content)
    }
    var json: [String: Any] {
        ["g": epoch, "d": displays.map(PointerWire.rect), "v": PointerWire.rect(view), "c": PointerWire.rect(content)]
    }
    /// Global point -> video-normalized point; visible only on the shown display.
    func video(_ p: CGPoint) -> (x: Double, y: Double, visible: Bool) {
        let mapping = DisplayViewMapping(displayID: 1, content: content, own: content == DisplayViewMapping.unit)
        let v = mapping.videoNormalized(CGPoint(x: (p.x - view.minX) / view.width, y: (p.y - view.minY) / view.height))
        return (Double(v.x), Double(v.y), view.contains(p))
    }
}

/// Authoritative state read atomically on the Mac (sequence + ledger position).
struct PointerAckState: Equatable {
    var sequence: Int
    var point: CGPoint
    var remainder: CGPoint
}

/// Phone-side model. Main-thread confined in the app (owned by StreamReceiver);
/// a pure value so the policy is testable without sockets or UIKit.
struct LocalPointerModel {
    struct Pending: Equatable { var q: Int; var dx: Double; var dy: Double; var time: Double }
    struct Base: Equatable { var s: Int; var a: Int; var epoch: Int; var point: CGPoint; var remainder: CGPoint }
    struct Expectation: Equatable { var x: Double; var y: Double; var epoch: Int }

    static let maxPending = 256
    /// Unacknowledged movement older than this means the acknowledgements are
    /// stalled. A written move can still arrive late, so it is never silently
    /// subtracted: prediction is SUSPENDED (cursor frozen, presses refused)
    /// until acknowledgements retire it, then resumes from the Mac's state.
    static let maxPendingAge = 0.5

    private(set) var session: String?
    private(set) var geometry: PointerGeometry?
    private(set) var base: Base?
    private(set) var pending: [Pending] = []
    private(set) var lastSentQ = 0
    /// Phone-side quantization: only whole points go on the wire, so merged
    /// moves sum exactly and the Mac's remainder stays what it acknowledged.
    private(set) var sendRemainder = CGPoint.zero
    /// Pending tracking was lost (bound exceeded): suspended until the Mac
    /// acknowledges at least this sequence.
    private(set) var resyncThrough = 0

    var active: Bool {
        guard session != nil, let geometry, let base else { return false }
        return base.epoch == geometry.epoch
    }
    /// Acknowledgements are behind: show and press nothing new until they catch up.
    func suspended(now: Double) -> Bool {
        if let base, base.a < resyncThrough { return true }
        if base == nil, resyncThrough > 0 { return true }
        guard let oldest = pending.first else { return false }
        return now - oldest.time > Self.maxPendingAge
    }

    mutating func begin(session: String) {
        self = LocalPointerModel(); self.session = session
    }
    mutating func end() { self = LocalPointerModel() }
    /// Gesture cancelled / inputs reset: drop the sub-point remainder not yet sent.
    mutating func resetRemainder() { sendRemainder = .zero }

    /// A speed-adjusted delta from an accepted Trackpad/Desk-pad gesture.
    /// Returns the whole-point move to send, or nil when it rounds to zero.
    mutating func move(dx: Double, dy: Double, now: Double) -> Pending? {
        guard session != nil, dx.isFinite, dy.isFinite else { return nil }
        var r = CGPoint(x: sendRemainder.x + dx, y: sendRemainder.y + dy)
        // Whole points within the wire limit; anything beyond stays local.
        let x = min(2048, max(-2048, RelativePointerStep.quantize(r.x)))
        let y = min(2048, max(-2048, RelativePointerStep.quantize(r.y)))
        r.x -= x; r.y -= y
        sendRemainder = CGPoint(x: abs(r.x) < 1e-9 ? 0 : min(4096, max(-4096, r.x)),
                                y: abs(r.y) < 1e-9 ? 0 : min(4096, max(-4096, r.y)))
        guard x != 0 || y != 0 else { return nil }
        lastSentQ += 1
        let item = Pending(q: lastSentQ, dx: Double(x), dy: Double(y), time: now)
        pending.append(item)
        if pending.count > Self.maxPending {
            let removed = pending.prefix(pending.count - Self.maxPending)
            resyncThrough = max(resyncThrough, removed.last?.q ?? 0)
            pending.removeFirst(removed.count)
        }
        return item
    }

    /// Moves the phone queue discarded (stale/overflow/failed send): never reach
    /// the Mac. Only for THIS session: an old socket's outbox failing after a
    /// reconnect carries the old nonce and must not retire the new session's moves.
    @discardableResult
    mutating func discarded(from first: Int, through last: Int, session n: String) -> Bool {
        guard n == session, first <= last else { return false }
        let before = pending.count
        pending.removeAll { $0.q >= first && $0.q <= last }
        return pending.count != before
    }

    @discardableResult
    mutating func applyGeometry(_ g: PointerGeometry, session n: String) -> Bool {
        guard n == session else { return false }
        if let current = geometry, g.epoch <= current.epoch { return false }
        geometry = g; return true
    }

    /// Rejects wrong-session, replayed/reordered, acknowledging-unsent or
    /// unknown-epoch state. Retires every pending move at or below `a`
    /// (applied, merged, skipped as stale or otherwise consumed by the Mac).
    @discardableResult
    mutating func applyState(s: Int, a: Int, epoch: Int, point: CGPoint, remainder: CGPoint, session n: String) -> Bool {
        guard n == session, s > (base?.s ?? 0), a >= (base?.a ?? 0), a <= lastSentQ, a >= 0,
              point.x.isFinite, point.y.isFinite, abs(point.x) < 1e6, abs(point.y) < 1e6,
              remainder.x.isFinite, remainder.y.isFinite, abs(remainder.x) < 1, abs(remainder.y) < 1,
              let geometry, epoch == geometry.epoch else { return false }
        base = Base(s: s, a: a, epoch: epoch, point: point, remainder: remainder)
        pending.removeAll { $0.q <= a }
        return true
    }

    /// Acknowledged Mac position plus unacknowledged moves, Mac rounding/clipping.
    /// nil while not predicting (no session/geometry/state yet, or suspended).
    func displayed(now: Double) -> CGPoint? {
        guard active, !suspended(now: now), let base, let geometry else { return nil }
        var point = base.point, remainder = base.remainder
        for move in pending {
            let step = RelativePointerStep.apply(from: point, remainder: remainder, dx: move.dx, dy: move.dy, displays: geometry.displays)
            remainder = step.remainder
            if let p = step.point { point = p }
        }
        return point
    }
    func video(now: Double) -> (x: Double, y: Double, visible: Bool)? {
        guard let geometry, let p = displayed(now: now) else { return nil }
        return geometry.video(p)
    }
    /// Where a press should land, as shown to the user. nil = not predicting.
    func expectation(now: Double) -> Expectation? {
        guard let geometry, let p = displayed(now: now) else { return nil }
        return Expectation(x: Double(p.x), y: Double(p.y), epoch: geometry.epoch)
    }
    /// A press at an absolute video point (Touch mode's two-finger tap, which
    /// first moves the pointer there with `touch moved`): the global point the
    /// Mac computes for the same touch (`DisplayViewMapping.globalPoint` on the
    /// shown display), on the current epoch. nil until geometry and state are
    /// confirmed for this session.
    func expectation(atVideoX x: Double, y: Double) -> Expectation? {
        guard active, let geometry, x.isFinite, y.isFinite else { return nil }
        let mapping = DisplayViewMapping(displayID: 1, content: geometry.content, own: geometry.content == DisplayViewMapping.unit)
        let p = mapping.globalPoint(x: x, y: y, bounds: geometry.view)
        return Expectation(x: Double(p.x), y: Double(p.y), epoch: geometry.epoch)
    }
}

/// Mac-side per-connection session state (sender queue confined).
struct PointerFeedbackSession {
    private(set) var nonce: String?
    private(set) var lastQ = 0
    private(set) var stateSequence = 0
    private(set) var epoch = 0
    private(set) var geometry: PointerGeometry?
    private var lastSent: (a: Int, epoch: Int, point: CGPoint, remainder: CGPoint)?

    var active: Bool { nonce != nil }

    static func validNonce(_ n: Any?) -> String? {
        guard let s = n as? String, UUID(uuidString: s) != nil else { return nil }
        return s
    }
    mutating func begin(_ n: String) { self = PointerFeedbackSession(); nonce = n }
    mutating func end() { self = PointerFeedbackSession() }

    /// Moves must arrive with strictly increasing `q` (an in-order authenticated stream).
    mutating func admitMove(_ obj: [String: Any]) -> Bool {
        guard active, owns(obj), let q = obj["q"] as? Int, q > lastQ, q - lastQ <= 1 << 20 else { return false }
        lastQ = q; return true
    }

    /// New epoch when the topology/view changes; returns the message to send first.
    mutating func geometryMessage(displays: [CGRect], view: CGRect, content: CGRect) -> [String: Any]? {
        guard let nonce, !displays.isEmpty, view.width > 0, view.height > 0 else { return nil }
        let usable = Array(displays.prefix(PointerWire.maxDisplays))
        if let g = geometry, g.displays == usable, g.view == view, g.content == content { return nil }
        epoch += 1
        let g = PointerGeometry(epoch: epoch, displays: usable, view: view, content: content)
        geometry = g
        var obj = g.json; obj["type"] = PointerWire.geometry; obj["n"] = nonce
        return obj
    }

    /// The state message, or nil when nothing changed since the last one.
    mutating func stateMessage(_ ack: PointerAckState, force: Bool = false) -> [String: Any]? {
        guard let nonce, geometry != nil else { return nil }
        let a = min(ack.sequence, lastQ)
        if !force, let last = lastSent, last.a == a, last.epoch == epoch, last.point == ack.point, last.remainder == ack.remainder { return nil }
        lastSent = (a, epoch, ack.point, ack.remainder)
        stateSequence += 1
        return ["type": PointerWire.state, "n": nonce, "s": stateSequence, "a": a, "g": epoch,
                "x": Double(ack.point.x), "y": Double(ack.point.y), "rx": Double(ack.remainder.x), "ry": Double(ack.remainder.y)]
    }

    /// Session metadata on a phone message: the nonce of THIS session.
    func owns(_ obj: [String: Any]) -> Bool { nonce != nil && obj["n"] as? String == nonce }

    /// While a session is active every press must carry this session's nonce,
    /// a finite shown position and the current epoch; otherwise it is refused
    /// (never posted unchecked). The position itself is compared atomically
    /// inside the injector.
    func pressExpectation(_ obj: [String: Any]) -> (expected: CGPoint?, refusal: String?) {
        guard active else { return (nil, nil) }
        guard owns(obj), let ex = (obj["ex"] as? NSNumber)?.doubleValue, let ey = (obj["ey"] as? NSNumber)?.doubleValue,
              ex.isFinite, ey.isFinite, abs(ex) < 1e6, abs(ey) < 1e6, let g = obj["g"] as? Int else { return (nil, "unconfirmed") }
        guard g == epoch, geometry != nil else { return (nil, "geometry") }
        return (CGPoint(x: ex, y: ey), nil)
    }
}

enum PointerNoticeCopy {
    static let waiting = "Pointer is waiting for the Mac to confirm its position; the press was not sent. Try again in a moment."
    static func refused(action: String, reason: String) -> String {
        let what: String
        switch action {
        case "dragBegan": what = "Drag not started"
        case "secondaryClick": what = "Right-click not sent"
        default: what = "Click not sent"
        }
        switch reason {
        case "geometry": return "\(what): the Mac display layout changed. The pointer now shows its real position; tap again."
        case "moved": return "\(what): the Mac pointer was elsewhere (moved on the Mac, or movement was dropped). The pointer now shows its real position; tap again."
        default: return "\(what): the pointer position could not be confirmed. Tap again."
        }
    }
    static let dragEndedElsewhere = "Drag ended where the Mac pointer was; it differed from the phone's pointer (movement was dropped or changed on the Mac)."
}
