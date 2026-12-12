// Display viewing: which Mac display the phone's live video shows.
//
// Compiled into the Mac sender, Mac receiver, iOS app and the Mac test bundle;
// Keep it buildable at macOS 12 / iOS 15.
//
// The phone's own SideExtend display stays alive (windows stay in place) while
// another display is viewed. Switching changes only the capture source; it never
// moves windows or changes the Mac's display arrangement.

import Foundation
import CoreGraphics
import ImageIO

/// Same type as macOS `CGDirectDisplayID`; spelled out so iOS compiles this file.
typealias DisplayViewID = UInt32

enum DisplayViewWire {
    /// Mac -> phone: the selectable displays and what is currently shown.
    static let state = "displayViews"
    /// Phone -> Mac: a manual selection or a Follow Mouse change.
    static let request = "displayView"
    /// Stable token for the phone's own extended display. Its CoreGraphics UUID
    /// can change between sessions, so it never travels as a UUID.
    static let ownToken = "own"
}

/// One selectable display, as the phone sees it.
struct DisplayViewDescriptor: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case own, builtIn, external, virtual }
    /// Stable identity: `DisplayViewWire.ownToken` or the CoreGraphics display UUID.
    let id: String
    let name: String
    let kind: Kind
    /// Global desktop frame in points (y-down), for the arrangement preview.
    let frame: CGRect
    let main: Bool
}

struct DisplayViewState: Codable, Equatable {
    let displays: [DisplayViewDescriptor]
    /// Token of the display being shown.
    let viewing: String
    let follow: Bool
    /// A switch is in flight (the previous picture is still on screen).
    let switching: Bool
    /// Short user-facing explanation of a fallback, e.g. a removed monitor.
    let notice: String?
    let seq: Int
    /// Actual picture inside the encoded frame. Older senders omit this.
    var content: CGRect? = nil
    /// The single Mac window being shown, when `viewing` is a window token.
    /// Older senders and display views omit it.
    var window: WindowViewDescriptor? = nil
    var windowUnavailable: Bool? = nil

    var viewingDisplay: DisplayViewDescriptor? { displays.first { $0.id == viewing } }
    var viewingOwn: Bool { viewing == DisplayViewWire.ownToken }
    /// Nothing to switch between: hide the controls entirely.
    var hasAlternatives: Bool { displays.count > 1 }
}

/// Phone -> Mac request. Exactly one of `target` / `follow` drives the change:
/// a manual target always turns Follow Mouse off; follow=false keeps the view.
struct DisplayViewRequest: Equatable {
    var target: String?
    var follow: Bool?
    var restore = false

    var object: [String: Any] {
        var o: [String: Any] = ["type": DisplayViewWire.request]
        if let target { o["target"] = target }
        if let follow { o["follow"] = follow }
        if restore { o["restore"] = true }
        return o
    }

    init(target: String? = nil, follow: Bool? = nil, restore: Bool = false) {
        self.target = target; self.follow = follow; self.restore = restore
    }

    init?(_ object: [String: Any]) {
        guard object["type"] as? String == DisplayViewWire.request else { return nil }
        let target = object["target"] as? String
        let follow = object["follow"] as? Bool
        guard target != nil || follow != nil else { return nil }
        if let target, target.isEmpty || target.count > 128 { return nil }
        self.init(target: target, follow: follow, restore: object["restore"] as? Bool == true)
    }
}

/// How the shown display sits inside the encoded video frame, and how phone
/// coordinates (normalized to the video frame) map to the Mac desktop.
struct DisplayViewMapping: Equatable {
    var displayID: DisplayViewID
    /// Normalized rect of the display picture inside the video frame. The own
    /// display is exactly the unit rect, preserving the existing mapping bit for bit.
    var content: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    var own = true
    /// Encoded video width in pixels; scroll deltas arrive in video pixels.
    var videoPixelsWide = 0
    /// Set while one Mac window is shown: input maps onto its current frame
    /// instead of the display. `displayID` is then the display under it.
    var window: WindowViewTarget? = nil

    /// Global logical rect that the picture shows: the window frame, or the display.
    func bounds(display: (DisplayViewID) -> CGRect) -> CGRect { window?.frame ?? display(displayID) }

    static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Aspect-fit (letterbox/pillarbox) of a display into the encoded frame,
    /// centred, normalized to the frame. Matches ScreenCaptureKit's
    /// `preservesAspectRatio` output for a display filter.
    static func aspectFit(display: CGSize, video: CGSize) -> CGRect {
        guard display.width > 0, display.height > 0, video.width > 0, video.height > 0,
              [display.width, display.height, video.width, video.height].allSatisfy({ $0.isFinite }) else { return unit }
        let scale = min(video.width / display.width, video.height / display.height)
        let w = min(1, display.width * scale / video.width), h = min(1, display.height * scale / video.height)
        return CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }

    /// Video-normalized point -> display-normalized point, clamped to the
    /// picture so touches in the black bars land on the nearest edge.
    func displayNormalized(x: Double, y: Double) -> CGPoint {
        guard content != Self.unit, content.width > 0, content.height > 0 else { return CGPoint(x: x, y: y) }
        let u = (x - content.minX) / content.width, v = (y - content.minY) / content.height
        return CGPoint(x: min(max(u, 0), 1), y: min(max(v, 0), 1))
    }

    /// Video-normalized point -> global desktop point on the viewed display.
    func globalPoint(x: Double, y: Double, bounds: CGRect) -> CGPoint {
        let p = displayNormalized(x: x, y: y)
        return CGPoint(x: bounds.minX + p.x * bounds.width, y: bounds.minY + p.y * bounds.height)
    }

    /// A global (logical desktop) rect, e.g. a focused text field from AX, as a
    /// region of the VIDEO frame: clipped to the shown display, normalized, then
    /// placed inside the letterboxed picture. nil when it isn't on the shown display.
    func videoRegion(global rect: CGRect, bounds: CGRect) -> CGRect? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let clipped = rect.intersection(bounds)
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        let n = CGRect(x: (clipped.minX - bounds.minX) / bounds.width, y: (clipped.minY - bounds.minY) / bounds.height,
                       width: clipped.width / bounds.width, height: clipped.height / bounds.height)
        return CGRect(x: content.minX + n.minX * content.width, y: content.minY + n.minY * content.height,
                      width: n.width * content.width, height: n.height * content.height)
    }

    /// Display-normalized point -> video-normalized point (cursor echo).
    func videoNormalized(_ p: CGPoint) -> CGPoint {
        CGPoint(x: content.minX + p.x * content.width, y: content.minY + p.y * content.height)
    }
}

/// Follow Mouse: decides when the pointer has really moved onto another display.
///
/// A switch needs the pointer to stay on the new display for `dwell`, AND
/// either reach `depth` points past its edge or stay `settle` seconds. Switches
/// are at least `minimumInterval` apart. Pointer jitter along a shared edge
/// therefore never flaps the view, while a deliberate crossing switches in
/// roughly one dwell period.
struct FollowMouseArbiter {
    var dwell: Double = 0.05
    var settle: Double = 0.25
    var depth: CGFloat = 12
    var minimumInterval: Double = 0.3
    private var candidate: DisplayViewID?
    private var candidateSince = 0.0
    private var lastSwitch = -Double.infinity

    init(dwell: Double = 0.05, settle: Double = 0.25, depth: CGFloat = 12, minimumInterval: Double = 0.3) {
        self.dwell = dwell; self.settle = settle; self.depth = depth; self.minimumInterval = minimumInterval
    }

    mutating func reset() { candidate = nil }
    /// Call after any switch (manual or automatic) so follow waits a moment.
    mutating func noteSwitch(at now: Double) { lastSwitch = now; candidate = nil }

    /// Returns the display to switch to, or nil to stay.
    mutating func update(pointer: CGPoint, displays: [(id: DisplayViewID, frame: CGRect)],
                         viewing: DisplayViewID, now: Double) -> DisplayViewID? {
        guard pointer.x.isFinite, pointer.y.isFinite,
              let hit = displays.first(where: { Self.contains($0.frame, pointer) }) else { candidate = nil; return nil }
        guard hit.id != viewing else { candidate = nil; return nil }
        if candidate != hit.id { candidate = hit.id; candidateSince = now }
        let held = now - candidateSince
        guard held >= dwell, now - lastSwitch >= minimumInterval else { return nil }
        let inset = min(pointer.x - hit.frame.minX, hit.frame.maxX - pointer.x,
                        pointer.y - hit.frame.minY, hit.frame.maxY - pointer.y)
        // A display smaller than 2×depth in some direction can never be entered
        // that deep; settle time alone decides there.
        let reachable = min(hit.frame.width, hit.frame.height) / 2
        guard inset >= min(depth, reachable) || held >= settle else { return nil }
        noteSwitch(at: now)
        return hit.id
    }

    /// Half-open containment, like the desktop: a point on the shared edge
    /// belongs to exactly one display.
    static func contains(_ r: CGRect, _ p: CGPoint) -> Bool {
        p.x >= r.minX && p.x < r.maxX && p.y >= r.minY && p.y < r.maxY
    }
}

/// Phone-side preference: what to show after (re)connecting.
struct DisplayViewPreference: Equatable {
    static let followKey = "duo.displayView.follow.v1"
    static let selectionKey = "duo.displayView.selection.v1"
    var follow: Bool
    var selection: String?

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        Self(follow: defaults.bool(forKey: followKey), selection: defaults.string(forKey: selectionKey))
    }
    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(follow, forKey: Self.followKey)
        if let selection { defaults.set(selection, forKey: Self.selectionKey) } else { defaults.removeObject(forKey: Self.selectionKey) }
    }

    /// The single request to send once the Mac first reports its displays on a
    /// connection, or nil when the default (own display, follow off) applies.
    /// A remembered monitor that is no longer connected falls back silently.
    func restoreRequest(for state: DisplayViewState) -> DisplayViewRequest? {
        if follow { return state.follow ? nil : DisplayViewRequest(follow: true, restore: true) }
        guard let selection, selection != state.viewing,
              state.displays.contains(where: { $0.id == selection }) else { return nil }
        return DisplayViewRequest(target: selection, restore: true)
    }
}

/// Serializes capture-source changes (Codex review item 1). At most one filter
/// change is in flight; newer requests coalesce to the LATEST target and start
/// only after the in-flight one is confirmed or fails. A completion for a
/// target that is no longer in flight is ignored. A failed change re-applies
/// the last confirmed source (once — a failing revert does not loop).
struct ViewSourceSequencer<Source: Equatable>: Equatable {
    private(set) var confirmed: Source
    private(set) var inFlight: Source?
    private(set) var pending: Source?
    /// The in-flight change is a revert to `confirmed`, not a user request.
    private(set) var reverting = false

    init(confirmed: Source) { self.confirmed = confirmed }

    /// Returns a target to apply NOW, or nil when queued/coalesced/no-op.
    mutating func request(_ id: Source, force: Bool = false) -> Source? {
        if inFlight != nil {
            pending = (id == inFlight && !force) ? nil : id
            return nil
        }
        guard force || id != confirmed else { pending = nil; return nil }
        inFlight = id; reverting = false
        return id
    }

    /// The filter change for `id` was confirmed by a verified frame (success)
    /// or failed/timed out. Returns the next target to apply, if any.
    mutating func finish(_ id: Source, success: Bool) -> Source? {
        guard inFlight == id else { return nil }          // stale completion
        let wasRevert = reverting
        inFlight = nil; reverting = false
        if success { confirmed = id }
        if let next = pending {
            pending = nil
            if next != confirmed || !success { inFlight = next; return next }
            return nil
        }
        if !success && !wasRevert {
            // The stream may now point anywhere: re-apply the verified source.
            inFlight = confirmed; reverting = true
            return confirmed
        }
        return nil
    }

    /// Capture (re)started on `id`: everything in flight belonged to the old stream.
    mutating func reset(confirmed id: Source) { self = Self(confirmed: id) }
}

/// Stale-frame gate (Codex review item 2). While a source change is unconfirmed,
/// only a frame whose ScreenCaptureKit `screenRect` matches the target display
/// confirms it. Mismatched frames and frames WITHOUT metadata are dropped; there
/// is no timeout acceptance — a timeout fails the change and the sequencer
/// reverts, so new-display input is never paired with an unverified picture.
///
/// A window can move while its switch is in flight, so a window target is
/// matched by size only (within a point); SCK reports a window frame's
/// global rect as `screenRect`, a display's as its bounds.
struct SourceConfirmationGate: Equatable {
    enum Verdict: Equatable { case pass, drop, confirm }
    private(set) var expected: CGRect?
    private(set) var sizeOnly = false
    mutating func arm(_ rect: CGRect, sizeOnly: Bool = false) { expected = rect; self.sizeOnly = sizeOnly }
    mutating func disarm() { expected = nil; sizeOnly = false }
    var armed: Bool { expected != nil }
    mutating func evaluate(screenRect: CGRect?) -> Verdict {
        guard let expected else { return .pass }
        guard let screenRect, sizeOnly ? Self.sameSize(screenRect, expected) : Self.same(screenRect, expected) else { return .drop }
        disarm()
        return .confirm
    }
    static func sameSize(_ a: CGRect, _ b: CGRect) -> Bool {
        [a.width, a.height, b.width, b.height].allSatisfy { $0.isFinite && $0 > 0 }
            && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }
    static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        zip([a.minX, a.minY, a.width, a.height], [b.minX, b.minY, b.width, b.height])
            .allSatisfy { $0.isFinite && $1.isFinite && abs($0 - $1) <= 0.000_001 }
    }
}

extension DisplayViewPreference {
    /// Preferences are scoped per paired Mac and per session mode (review item 3),
    /// so a monitor choice for one Mac never applies to another. Scope strings are
    /// hashed; no identifiers are stored in key names in the clear.
    static func scopedKey(_ base: String, scope: String) -> String {
        let digest = scope.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return base + "." + String(digest, radix: 16)
    }
    static func load(scope: String, _ defaults: UserDefaults = .standard) -> Self {
        Self(follow: defaults.bool(forKey: scopedKey(followKey, scope: scope)),
             selection: defaults.string(forKey: scopedKey(selectionKey, scope: scope)))
    }
    func save(scope: String, _ defaults: UserDefaults = .standard) {
        defaults.set(follow, forKey: Self.scopedKey(Self.followKey, scope: scope))
        let key = Self.scopedKey(Self.selectionKey, scope: scope)
        if let selection { defaults.set(selection, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}

/// Manual display pick -> centre the Mac pointer on that display, once.
///
/// Only an explicit, non-restore pick arms it. The pointer moves only after the
/// capture source for the LATEST picked display is confirmed by a verified
/// frame (or immediately when that display is already confirmed on screen).
/// Follow Mouse, restored preferences, reconnects, hot-plug fallbacks, failed
/// or superseded switches never centre. The intent expires so a very late
/// confirmation cannot move the pointer unexpectedly.
struct ManualPointerCentering: Equatable {
    static let lifetime: Double = 4
    private(set) var target: DisplayViewID?
    private var expires = 0.0

    enum Decision: Equatable {
        /// Centre now on this display (already confirmed on screen).
        case centerNow(DisplayViewID)
        /// Wait for the switch to this display to be confirmed.
        case awaitConfirmation(DisplayViewID)
        case none
    }

    /// A phone `displayView` request with a target. `resolved` is nil when the
    /// target is not connected; `showing` means it is the confirmed source
    /// with no switch in flight.
    mutating func request(resolved: DisplayViewID?, restore: Bool, showing: Bool, now: Double) -> Decision {
        target = nil
        guard !restore, let id = resolved, id != 0 else { return .none }
        if showing { return .centerNow(id) }
        target = id; expires = now + Self.lifetime
        return .awaitConfirmation(id)
    }

    /// The capture source `id` was confirmed. True exactly once for the armed target.
    mutating func confirmed(_ id: DisplayViewID, now: Double) -> Bool {
        guard let target else { return false }
        if now > expires { self.target = nil; return false }
        guard target == id else { return false }
        self.target = nil
        return true
    }

    /// A switch to `id` failed: never centre for it later.
    mutating func failed(_ id: DisplayViewID) { if target == id { target = nil } }
    /// Follow Mouse, fallback, capture restart, session end.
    mutating func cancel() { target = nil }

    /// Centre of a display's global logical bounds (CoreGraphics points, y-down;
    /// negative origins, scaling and rotation are already applied by CGDisplayBounds).
    static func center(of bounds: CGRect) -> CGPoint? {
        guard !bounds.isNull, !bounds.isInfinite, bounds.width >= 1, bounds.height >= 1,
              [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy({ $0.isFinite }) else { return nil }
        // Integral point inside the half-open rect, so it belongs to this display.
        return CGPoint(x: (bounds.minX + bounds.width / 2).rounded(.down), y: (bounds.minY + bounds.height / 2).rounded(.down))
    }
}

// MARK: - Single-window viewing (Remote Control desktop sessions)

/// What the capture shows: a whole display or one window.
enum ViewSource: Equatable {
    case display(DisplayViewID)
    case window(UInt32)
}

enum WindowViewWire {
    /// Mac welcome flag: this Mac lists and shows single windows.
    static let capability = "windowViews"
    /// Phone -> Mac: send the current window list.
    static let listRequest = "windowList"
    /// Mac -> phone: the window list (`WindowViewList`).
    static let list = "windowViews"
    static let previews = "windowViewPreviews"
    static let includePreviews = "includePreviews"
    /// Window picks travel as `displayView` targets with this prefix.
    static let tokenPrefix = "window-"
    static let maxWindows = 40

    static func token(_ id: UInt32) -> String { tokenPrefix + String(id) }
    static func windowID(_ token: String) -> UInt32? {
        guard token.hasPrefix(tokenPrefix), let id = UInt32(token.dropFirst(tokenPrefix.count)), id != 0 else { return nil }
        return id
    }
}

/// One selectable Mac window, as the phone sees it.
struct WindowViewDescriptor: Codable, Equatable, Identifiable {
    /// `WindowViewWire.token(windowID)`.
    let id: String
    let title: String
    let app: String
    /// Global frame in points (y-down) when listed.
    let frame: CGRect
}

struct WindowViewList: Codable, Equatable {
    let windows: [WindowViewDescriptor]
    let seq: Int
}

/// One on-demand set of JPEG snapshots for the corresponding window list.
struct WindowViewPreviews: Codable, Equatable {
    static let maxItems = 6
    static let maxSide = 224
    static let maxJPEGBytes = 16 * 1024

    let seq: Int
    let images: [String: Data]

    init?(seq: Int, images: [String: Data]) {
        guard seq > 0, images.count <= Self.maxItems,
              images.allSatisfy({ WindowViewWire.windowID($0.key) != nil && Self.validJPEG($0.value) }) else { return nil }
        self.seq = seq
        self.images = images
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let seq = try container.decode(Int.self, forKey: .seq)
        let images = try container.decode([String: Data].self, forKey: .images)
        guard let valid = Self(seq: seq, images: images) else {
            throw DecodingError.dataCorruptedError(forKey: .images, in: container, debugDescription: "Invalid window previews")
        }
        self = valid
    }

    func matching(_ list: WindowViewList?) -> [String: Data] {
        guard let list, list.seq == seq else { return [:] }
        let ids = Set(list.windows.map(\.id))
        return images.filter { ids.contains($0.key) }
    }

    private static func validJPEG(_ data: Data) -> Bool {
        guard (1...maxJPEGBytes).contains(data.count),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = info[kCGImagePropertyPixelWidth as String] as? Int,
              let height = info[kCGImagePropertyPixelHeight as String] as? Int else { return false }
        return (1...maxSide).contains(width) && (1...maxSide).contains(height)
    }
}

/// The window input is routed to while it is shown.
struct WindowViewTarget: Equatable {
    let id: UInt32
    let pid: Int32
    /// Current global frame (CoreGraphics points, y-down), from the latest frame's `screenRect`.
    var frame: CGRect
}

enum WindowFrameGeometry {
    /// SCK draws a window anchored top-left inside the output buffer.
    /// `contentRect` is in points; scaled by `scaleFactor` it is buffer pixels.
    /// Returns the picture normalized to the buffer, or nil when unusable.
    static func content(contentRect: CGRect, scaleFactor: CGFloat, buffer: CGSize) -> CGRect? {
        let values = [contentRect.minX, contentRect.minY, contentRect.width, contentRect.height,
                      scaleFactor, buffer.width, buffer.height]
        guard values.allSatisfy({ $0.isFinite }), contentRect.width > 0, contentRect.height > 0,
              scaleFactor > 0, buffer.width > 0, buffer.height > 0 else { return nil }
        let rect = CGRect(x: contentRect.minX * scaleFactor / buffer.width, y: contentRect.minY * scaleFactor / buffer.height,
                          width: contentRect.width * scaleFactor / buffer.width, height: contentRect.height * scaleFactor / buffer.height)
        // Rounding in SCK's reported rect can exceed the buffer by a hair.
        let clipped = rect.intersection(DisplayViewMapping.unit)
        guard !clipped.isNull, clipped.width > 0.01, clipped.height > 0.01 else { return nil }
        return clipped
    }

    /// Whether a new frame's geometry differs enough to re-map input.
    static func changed(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        zip([a.minX, a.minY, a.width, a.height], [b.minX, b.minY, b.width, b.height]).contains { abs($0 - $1) > tolerance }
    }
}

/// Fail-closed admission of input while one window is shown. Only that
/// window (or a sheet, menu or popover of the same app on top of it) may
/// receive a press; keys only while its app is frontmost.
enum WindowControlGate {
    /// An on-screen, normal-level window, front to back.
    struct Window: Equatable {
        let id: UInt32
        let pid: Int32
        let frame: CGRect
    }

    static func admitsPress(at point: CGPoint, target: WindowViewTarget, windows: [Window]) -> Bool {
        guard point.x.isFinite, point.y.isFinite, windows.contains(where: { $0.id == target.id }),
              let hit = windows.first(where: { FollowMouseArbiter.contains($0.frame, point) }) else { return false }
        return hit.id == target.id && hit.pid == target.pid
    }

    static func admitsKeys(frontmost pid: Int32?, target: WindowViewTarget, windows: [Window]) -> Bool {
        pid == target.pid && windows.first(where: { $0.pid == pid })?.id == target.id
    }
}
