import Foundation
import CoreGraphics

struct KeyboardFocusReport: Codable, Equatable {
    enum Kind: String, Codable { case editable, notEditable, unsupported, secure, permissionRequired, unavailable }
    let token: String
    let kind: Kind
    let interaction: Int
    let phoneIntent: Bool
    /// Normalized geometry only, never field contents. Optional for older peers.
    let region: CGRect?
    init(token:String,kind:Kind,interaction:Int,phoneIntent:Bool = false,region:CGRect? = nil) {
        self.token = token; self.kind = kind; self.interaction = interaction; self.phoneIntent = phoneIntent; self.region = region
    }
    var allowsTyping: Bool { kind == .editable || kind == .unsupported || kind == .notEditable }
    var guidance: String? {
        switch kind {
        case .editable: return nil
        case .secure: return "Secure input is protected. Use the Mac’s keyboard for this field."
        case .unavailable: return "The Mac cannot verify editing focus in this app. Use the Mac keyboard until focus is available."
        case .permissionRequired: return "Automatic keyboard needs Accessibility access. On the Mac, enable Automatic phone keyboard in SideExtend → Permissions, or use the Mac keyboard."
        default: return "This app does not expose an editable field. Focus the field on your Mac, then open Keyboard manually."
        }
    }
}
struct KeyboardPresentationState: Equatable {
    enum PointerPress: Hashable { case touch, trackpad }
    private struct HeldPresentation: Equatable {
        var visible: Bool
        var manual: Bool
        let token: String?
    }
    private(set) var focus: KeyboardFocusReport?
    private(set) var visible = false
    private(set) var manual = false
    private var handledInteraction = 0
    private var latestLocalInteraction = 0
    private var pointerPresses: Set<PointerPress> = []
    private var heldPresentation: HeldPresentation?
    var pointerHeld: Bool { !pointerPresses.isEmpty }
    var presented: Bool { heldPresentation?.visible ?? visible }
    var presentedManually: Bool { heldPresentation?.manual ?? manual }
    var acceptsNativeText: Bool {
        visible && presented && focus?.allowsTyping == true && (heldPresentation == nil || heldPresentation?.token == focus?.token)
    }

    mutating func setPointerPress(_ press: PointerPress, down: Bool) {
        if down {
            if pointerPresses.isEmpty {
                heldPresentation = HeldPresentation(visible: visible, manual: manual, token: focus?.token)
            }
            pointerPresses.insert(press)
        } else {
            pointerPresses.remove(press)
            if pointerPresses.isEmpty { heldPresentation = nil }
        }
    }
    mutating func releasePointerPresses() {
        pointerPresses.removeAll()
        heldPresentation = nil
    }
    mutating func recordInteraction(_ id:Int) { latestLocalInteraction = max(latestLocalInteraction,id) }
    mutating func receive(_ report: KeyboardFocusReport, automaticallyPresent: Bool = true) {
        let deliberate = report.phoneIntent && report.interaction > handledInteraction
        let changed = focus?.token != report.token
        if deliberate && report.kind == .editable { handledInteraction = report.interaction }
        let shouldOpen = automaticallyPresent && deliberate && report.kind == .editable
        if !report.allowsTyping || (changed && !shouldOpen) { visible = false; manual = false }
        if shouldOpen { visible = true; manual = false }
        focus = report
    }
    mutating func dismiss() {
        visible = false; manual = false; handledInteraction = max(handledInteraction,max(latestLocalInteraction,focus?.interaction ?? 0))
        heldPresentation?.visible = false
        heldPresentation?.manual = false
    }
    mutating func openManually() {
        visible = focus?.allowsTyping == true; manual = visible
        if pointerHeld { heldPresentation = HeldPresentation(visible: visible, manual: manual, token: focus?.token) }
    }
    mutating func disconnect() { self = Self() }
}
struct KeyboardCommand: Codable, Equatable {
    /// `key` (Desk Mode physical keys) is sent only to a Mac whose welcome
    /// advertises `keyboardKeys`; older Macs never receive it.
    enum Action: String, Codable { case text, backspace, enter, key }
    let sequence: Int
    let focus: String
    let action: Action
    let text: String?
    let manual: Bool
    /// `key` only: an allowlisted key name (KeyboardPhysicalKey) and modifiers.
    let key: String?
    let modifiers: [String]?
    init(sequence:Int,focus:String,action:Action,text:String?,manual:Bool = false,key:String? = nil,modifiers:[String]? = nil) {
        self.sequence = sequence; self.focus = focus; self.action = action; self.text = text; self.manual = manual
        self.key = key; self.modifiers = modifiers
    }
}

/// The closed set of non-text keys a phone may request, as public macOS
/// virtual key codes (ANSI positions). Nothing outside this table can be
/// posted; there is no raw key-code field on the wire. Character keys are
/// admitted only as Command/Control/Option shortcuts — plain and Shift-only
/// characters travel as committed Unicode text through the existing path.
enum KeyboardPhysicalKey {
    static let modifierNames = ["shift","control","option","command"]
    static let named: [String:UInt16] = [
        "escape":53,"tab":48,"return":36,"delete":51,"forwardDelete":117,"space":49,
        "left":123,"right":124,"down":125,"up":126,"home":115,"end":119,"pageUp":116,"pageDown":121,
        "f1":122,"f2":120,"f3":99,"f4":118,"f5":96,"f6":97,"f7":98,"f8":100,"f9":101,"f10":109,"f11":103,"f12":111]
    static let characters: [String:UInt16] = [
        "a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,"e":14,"r":15,
        "y":16,"t":17,"1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"=":24,"9":25,"7":26,"-":27,"8":28,"0":29,
        "]":30,"o":31,"u":32,"[":33,"i":34,"p":35,"l":37,"j":38,"'":39,"k":40,";":41,"\\":42,",":43,"/":44,
        "n":45,"m":46,".":47,"`":50]
    static let functionKeys: Set<String> = Set((1...12).map { "f\($0)" } + ["home","end","pageUp","pageDown","forwardDelete"])
    static func keyCode(_ name:String) -> UInt16? { named[name] ?? characters[name] }
    /// Validated, canonical (sorted, unique) modifier list, or nil when invalid.
    static func canonical(_ modifiers:[String]) -> [String]? {
        guard modifiers.count <= modifierNames.count, Set(modifiers).count == modifiers.count,
              modifiers.allSatisfy(modifierNames.contains) else { return nil }
        return modifierNames.filter(modifiers.contains)
    }
    static func valid(key:String?,modifiers:[String]?) -> Bool {
        guard let key, let mods = canonical(modifiers ?? []) else { return false }
        if named[key] != nil { return true }
        guard characters[key] != nil else { return false }
        return mods.contains("command") || mods.contains("control") || mods.contains("option")
    }
    /// CGEventFlags raw values (public constants), plus the flags a real
    /// keyboard sets on arrow/navigation/function keys.
    static func flags(key:String,modifiers:[String]) -> UInt64 {
        var raw: UInt64 = 0
        for m in modifiers {
            switch m {
            case "shift": raw |= 0x20000
            case "control": raw |= 0x40000
            case "option": raw |= 0x80000
            case "command": raw |= 0x100000
            default: break
            }
        }
        if ["left","right","up","down"].contains(key) { raw |= 0x200000 | 0x800000 }   // numericPad | secondaryFn
        else if functionKeys.contains(key) { raw |= 0x800000 }                               // secondaryFn
        return raw
    }
}
struct KeyboardAdmission {
    private var lastSequence = 0
    mutating func accept(_ command: KeyboardCommand, focus: KeyboardFocusReport, authenticated: Bool) -> Bool {
        guard authenticated, focus.allowsTyping, (focus.kind == .editable || command.manual), command.focus == focus.token,
              command.sequence > lastSequence, command.sequence > 0 else { return false }
        if command.action == .text {
            guard let text = command.text, !text.isEmpty, text.utf16.count <= 4096,
                  !text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\t" }) else { return false }
        } else if command.text != nil { return false }
        if command.action == .key {
            guard KeyboardPhysicalKey.valid(key:command.key,modifiers:command.modifiers) else { return false }
        } else if command.key != nil || command.modifiers != nil { return false }
        lastSequence = command.sequence
        return true
    }
}
enum KeyboardText {
    static let sentinel = "\u{200B}"
    /// UIKit retains only active marked text. Never transmit partial IME updates.
    static func committed(_ text: String, marked: Bool) -> String? {
        guard !marked else { return nil }
        let value = text.hasPrefix(sentinel) ? String(text.dropFirst()) : text
        return value.isEmpty ? nil : value
    }
    /// Public CGEvent Unicode payloads, never split a surrogate pair.
    static func chunks(_ text: String, maxUnits: Int = 20) -> [[UniChar]] {
        var chunks: [[UniChar]] = [], current: [UniChar] = []
        for scalar in text.unicodeScalars {
            let units = Array(String(scalar).utf16)
            if current.count + units.count > max(2,maxUnits) { chunks.append(current); current = [] }
            current += units
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
/// Used by both video layout and touch normalization when keyboard safe areas resize.
enum ReceiverViewport {
    /// The active divider must cross most of the window and leave usable
    /// regions both above and below it. A vertical book fold does not qualify.
    static func isSidewaysDeskFold(_ fold: CGRect, in size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0, !fold.isEmpty else { return false }
        return fold.width > fold.height && fold.width >= size.width * 0.65
            && fold.minY > 0 && fold.maxY < size.height
    }

    /// A docked software keyboard reserves substantial space below the video.
    /// A home indicator or a hardware-keyboard accessory alone must not zoom.
    static func hasSoftwareKeyboard(window:CGRect,viewport:CGRect)->Bool {
        window.maxY-viewport.maxY > 100
    }
    static func normalized(_ point: CGPoint, in frame: CGRect, inside content: CGRect? = nil) -> CGPoint? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        let x = (point.x - frame.minX) / frame.width
        let y = (point.y - frame.minY) / frame.height
        if let content, !(content.minX...content.maxX).contains(x) || !(content.minY...content.maxY).contains(y) { return nil }
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }
}

enum KeyboardFocusPolicy {
    static func kind(role:String?,subrole:String?,writable:Bool,enabled:Bool,secureInput:Bool,permission:Bool) -> KeyboardFocusReport.Kind {
        guard permission else { return .permissionRequired }
        if secureInput || subrole == "AXSecureTextField" || role == "AXSecureTextField" { return .secure }
        let textRole = ["AXTextField","AXTextArea","AXComboBox"].contains(role ?? "")
        if textRole && writable && enabled { return .editable }
        return textRole || role == nil ? .unsupported : .notEditable
    }
}

/// Focus alone is not typing intent: the click must hit that same editable
/// element and its focus must settle. Window title-bar drags fail this gate.
struct KeyboardClickEvidence {
    private var expires:Double = 0
    private var settle:Double = 0
    private var candidate:String?
    private var candidateSince:Double = 0
    mutating func begin(now:Double) { expires = now+1.5;settle = now+0.12;candidate = nil }
    mutating func reset() { self = Self() }
    mutating func confirms(token:String,editable:Bool,hitMatches:Bool,now:Double) -> Bool {
        guard now >= settle,now < expires,editable,hitMatches else { candidate = nil;return false }
        guard candidate == token else { candidate = token;candidateSince = now;return false }
        return now-candidateSince >= 0.06
    }
}

/// A transient message that clears itself. Each new message gets a fresh token,
/// so an older expiry can never hide a newer message.
struct ExpiringNotice: Equatable {
    static let lifetime: TimeInterval = 6
    private(set) var text: String?
    private(set) var token = 0
    /// Returns the token to expire later, or nil when the notice was cleared.
    mutating func show(_ message: String?) -> Int? {
        token &+= 1; text = message
        return message == nil ? nil : token
    }
    mutating func expire(_ expected: Int) { if expected == token { text = nil } }
}

/// Delivery metadata only: never retains text. No automatic resend can duplicate
/// text after an uncertain network failure; the user gets an explicit warning.
struct KeyboardDeliveryLedger {
    private var pending: [Int:String] = [:]
    var count: Int { pending.count }
    mutating func register(_ sequence:Int,focus:String) -> Bool {
        guard pending.count < 128, pending[sequence] == nil else { return false }
        pending[sequence] = focus; return true
    }
    mutating func complete(_ sequence:Int,focus:String) -> Bool {
        guard pending[sequence] == focus else { return false }
        pending.removeValue(forKey:sequence); return true
    }
    mutating func reset() { pending.removeAll() }
}

/// Small synchronization gate; AX calls never run while holding this lock.
final class KeyboardSessionGuard {
    private let lock = NSLock()
    private var active: UUID?
    func begin() -> UUID { lock.lock(); defer { lock.unlock() }; let id = UUID(); active = id; return id }
    func invalidate() { lock.lock(); active = nil; lock.unlock() }
    func current() -> UUID? { lock.lock(); defer { lock.unlock() }; return active }
    func matches(_ id:UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return active == id }
    func perform(_ id:UUID,expires:Double,_ action:() -> Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active == id, ProcessInfo.processInfo.systemUptime < expires else { return false }
        return action()
    }
}

/// Local zoom and pan for the keyboard and the remote desktop.
struct KeyboardZoomViewport {
    var fitDesktop = false
    private(set) var zoom:CGFloat = 1
    private(set) var center = CGPoint(x:0.5,y:0.5)
    mutating func focus(_ region: CGRect?, fallback: CGPoint, content: CGRect = DisplayViewMapping.unit) {
        zoom = 1
        let point: CGPoint
        if let region, region.minX.isFinite, region.minY.isFinite, region.width.isFinite, region.height.isFinite,
           region.width > 0, region.height > 0, content.intersects(region) {
            point = CGPoint(x: region.midX, y: region.midY)
        } else {
            point = fallback
        }
        center = DisplayViewMapping(displayID: 0, content: content).displayNormalized(x: point.x, y: point.y)
    }
    func rect(video:CGSize,in bounds:CGRect)->CGRect? {
        guard video.width > 0,video.height > 0,bounds.width > 0,bounds.height > 0 else { return nil }
        let horizontal = bounds.width / video.width, vertical = bounds.height / video.height
        let scale = (fitDesktop ? min(horizontal, vertical) : max(horizontal, vertical)) * zoom
        let size = CGSize(width: video.width * scale, height: video.height * scale)
        let x = size.width <= bounds.width ? bounds.midX - size.width / 2
            : min(bounds.minX,max(bounds.maxX-size.width,bounds.midX-center.x*size.width))
        let y = size.height <= bounds.height ? bounds.midY - size.height / 2
            : min(bounds.minY,max(bounds.maxY-size.height,bounds.midY-center.y*size.height))
        return CGRect(origin:CGPoint(x:x,y:y),size:size)
    }
    /// Crop the active picture even when the Mac encoded it with padding.
    /// Expand back to video coordinates for the layer, cursor and input mapping.
    func videoRect(video: CGSize, content: CGRect, in bounds: CGRect) -> CGRect? {
        guard let picture = rect(video: Self.pictureSize(video: video, content: content), in: bounds) else { return nil }
        let width = picture.width / content.width, height = picture.height / content.height
        return CGRect(x: picture.minX - content.minX * width, y: picture.minY - content.minY * height,
                      width: width, height: height)
    }

    static func pictureSize(video: CGSize, content: CGRect) -> CGSize {
        CGSize(width: video.width * content.width, height: video.height * content.height)
    }

    mutating func pan(_ delta:CGPoint,video:CGSize,in bounds:CGRect) {
        guard let rect = rect(video:video,in:bounds) else { return }
        center = CGPoint(x:(bounds.midX-rect.minX-delta.x)/rect.width,y:(bounds.midY-rect.minY-delta.y)/rect.height)
        clamp(video:video,in:bounds)
    }
    mutating func pinch(_ factor:CGFloat,at point:CGPoint,video:CGSize,in bounds:CGRect) {
        transform(factor, from: point, to: point, video: video, in: bounds)
    }
    /// Keep the same image point under the moving pinch centroid, clamping the
    /// combined scale and translation once at the viewport edges.
    mutating func transform(_ factor: CGFloat, from origin: CGPoint, to destination: CGPoint,
                            video: CGSize, in bounds: CGRect) {
        guard factor.isFinite,factor > 0,let before = rect(video:video,in:bounds) else { return }
        let anchor = CGPoint(x:(origin.x-before.minX)/before.width,y:(origin.y-before.minY)/before.height)
        zoom = min(6, max(1, zoom * factor))
        guard let after = rect(video:video,in:bounds) else { return }
        center = CGPoint(x:anchor.x+(bounds.midX-destination.x)/after.width,y:anchor.y+(bounds.midY-destination.y)/after.height)
        clamp(video:video,in:bounds)
    }
    private mutating func clamp(video:CGSize,in bounds:CGRect) {
        guard let rect = rect(video:video,in:bounds) else { return }
        center = CGPoint(x:(bounds.midX-rect.minX)/rect.width,y:(bounds.midY-rect.minY)/rect.height)
    }
}

/// Holds the desktop crop and zoom. The phone keeps the remote state across
/// video view replacements so a carrier loss preserves framing.
final class RemoteViewportState {
    private var session: Data?
    private var panelSize: CGSize?
    private(set) var zoom = KeyboardZoomViewport()
    var manuallyZoomed: Bool { zoom.zoom > 1 }

    func prepare(session: Data?, fitDesktop: Bool = false) {
        guard let session, self.session != session || zoom.fitDesktop != fitDesktop else { return }
        self.session = session
        zoom = KeyboardZoomViewport(fitDesktop: fitDesktop)
    }

    /// A new physical panel or orientation gets its own framing. Temporary
    /// overlays and reconnects on the same panel keep the current crop.
    func updatePanel(size: CGSize) {
        guard size.width > 0, size.height > 0, panelSize != size else { return }
        defer { panelSize = size }
        guard panelSize != nil else { return }
        zoom = KeyboardZoomViewport(fitDesktop: zoom.fitDesktop)
    }

    func pinch(_ factor: CGFloat, from origin: CGPoint, to destination: CGPoint,
               video: CGSize, content: CGRect, in bounds: CGRect) {
        let picture = KeyboardZoomViewport.pictureSize(video: video, content: content)
        zoom.transform(factor, from: origin, to: destination, video: picture, in: bounds)
    }

    func canPan(video: CGSize, content: CGRect, in bounds: CGRect) -> Bool {
        guard manuallyZoomed, let frame = zoom.rect(video: KeyboardZoomViewport.pictureSize(video: video, content: content), in: bounds) else { return false }
        return frame.width > bounds.width + 1 || frame.height > bounds.height + 1
    }

    func pan(_ delta: CGPoint, video: CGSize, content: CGRect, in bounds: CGRect) {
        guard canPan(video: video, content: content, in: bounds) else { return }
        zoom.pan(delta, video: KeyboardZoomViewport.pictureSize(video: video, content: content), in: bounds)
    }

    func videoRect(video: CGSize, content: CGRect, in bounds: CGRect) -> CGRect? {
        zoom.videoRect(video: video, content: content, in: bounds)
    }

    /// Reveal the pointer behind the automatic crop. Manual zoom and pan are left
    /// alone unless the pointer is followed there too (local trackpad movement).
    func reveal(pointer: CGPoint, video: CGSize, content: CGRect, in bounds: CGRect, followingManualZoom: Bool = false) -> Bool {
        guard followingManualZoom || !manuallyZoomed, content.contains(pointer),
              let frame = videoRect(video: video, content: content, in: bounds) else { return false }
        let location = CGPoint(x: frame.minX + pointer.x * frame.width, y: frame.minY + pointer.y * frame.height)
        let visible = bounds.insetBy(dx: min(36, bounds.width * 0.12), dy: min(36, bounds.height * 0.12))
        let delta = CGPoint(x: min(visible.maxX, max(visible.minX, location.x)) - location.x,
                            y: min(visible.maxY, max(visible.minY, location.y)) - location.y)
        guard delta != .zero else { return false }
        let previous = zoom.center
        zoom.pan(delta, video: KeyboardZoomViewport.pictureSize(video: video, content: content), in: bounds)
        return zoom.center != previous
    }

    static func pictureRect(_ content: CGRect?) -> CGRect {
        guard let content, !content.isEmpty, DisplayViewMapping.unit.contains(content) else { return DisplayViewMapping.unit }
        return content
    }
}
