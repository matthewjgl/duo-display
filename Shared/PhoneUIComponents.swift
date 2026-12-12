import SwiftUI

/// Compact-height layouts use a short leading column, not a scaled portrait
/// card. Accessibility sizes always stack and scroll without clipping.
enum PhoneLayoutPolicy {
    static func columns(width:Double,height:Double,accessibility:Bool) -> Int {
        !accessibility && width >= 640 && (height < 540 || width >= 900) ? 2 : 1
    }
}

/// Keep the dashboard in one reading order. Taller panels can show larger art
/// and tiles, and short panels scroll through the same groups.
struct PhoneDashboardLayout {
    let size: CGSize
    let textSize: DynamicTypeSize

    var roomy: Bool { size.width >= 540 && size.height >= 560 && !textSize.isAccessibilitySize }
    var margin: CGFloat { min(34, max(14, (size.width * 0.047).rounded())) }
    var spacing: CGFloat { roomy ? 17 : 12 }
    var logoWidth: CGFloat { roomy ? 55 : 40 }
    var laptopWidth: CGFloat { roomy ? 144 : 84 }
    var tileHeight: CGFloat { roomy ? 126 : 88 }
    var rowHeight: CGFloat { roomy ? 50 : 44 }
}

/// Store the control's location as fractions of the space its center can
/// travel, so rotation, safe areas and the keyboard cannot strand it.
struct SessionControlPosition: Equatable {
    var x: Double = 1
    var y: Double = 0.68

    func center(in area: CGRect, inset: CGFloat, drag: CGSize = .zero) -> CGPoint {
        CGPoint(x: position(x, in: area.minX...area.maxX, inset: inset, delta: drag.width),
                y: position(y, in: area.minY...area.maxY, inset: inset, delta: drag.height))
    }

    func moved(by drag: CGSize, in area: CGRect, inset: CGFloat) -> Self {
        let point = center(in: area, inset: inset, drag: drag)
        func fraction(_ value: CGFloat, in axis: ClosedRange<CGFloat>, previous: Double) -> Double {
            let span = axis.upperBound - axis.lowerBound - 2 * inset
            guard span > 0 else { return previous }
            return (value - axis.lowerBound - inset) / span
        }
        return Self(x: fraction(point.x, in: area.minX...area.maxX, previous: x),
                    y: fraction(point.y, in: area.minY...area.maxY, previous: y))
    }

    static func travelBounds(in area: CGRect, inset: CGFloat) -> CGRect {
        area.insetBy(dx: min(inset, area.width / 2), dy: min(inset, area.height / 2))
    }

    /// Place a released bubble or a saved position on the closest usable edge.
    static func dock(_ point: CGPoint, in area: CGRect, inset: CGFloat,
                     occlusions: [CGRect] = []) -> CGPoint {
        let travel = travelBounds(in: area, inset: inset)
        let blocked = occlusions.filter { !$0.isEmpty && $0.intersects(area) }
            .map { $0.insetBy(dx: -inset, dy: -inset) }
        func onEdge(_ p: CGPoint) -> Bool {
            if p.x == travel.minX || p.x == travel.maxX {
                return (travel.minY...travel.maxY).contains(p.y)
            }
            return (travel.minX...travel.maxX).contains(p.x) && (p.y == travel.minY || p.y == travel.maxY)
        }
        if onEdge(point), !blocked.contains(where: { $0.contains(point) }) { return point }
        let xs = [point.x, travel.minX, travel.maxX] + blocked.flatMap { [$0.minX - 1, $0.maxX + 1] }
        let ys = [point.y, travel.minY, travel.maxY] + blocked.flatMap { [$0.minY - 1, $0.maxY + 1] }
        let candidates = xs.flatMap { x in ys.map { y in CGPoint(x: x, y: y) } }
            .filter(onEdge)
        // Resolve ties in favor of retaining the requested horizontal edge.
        func distance(_ p: CGPoint) -> (CGFloat, CGFloat) {
            let dx = p.x - point.x, dy = p.y - point.y
            return (dx * dx + dy * dy, abs(dx))
        }
        let safe = candidates.filter { p in !blocked.contains(where: { $0.contains(p) }) }
        return (safe.isEmpty ? candidates : safe).min { distance($0) < distance($1) } ?? point
    }

    static func dragged(from point: CGPoint, by translation: CGSize, in travel: CGRect) -> CGPoint {
        CGPoint(x: min(travel.maxX, max(travel.minX, point.x + translation.width)),
                y: min(travel.maxY, max(travel.minY, point.y + translation.height)))
    }

    private func position(_ fraction: Double, in axis: ClosedRange<CGFloat>, inset: CGFloat, delta: CGFloat) -> CGFloat {
        let length = axis.upperBound - axis.lowerBound
        let margin = min(inset, length / 2)
        let start = axis.lowerBound + margin, end = axis.upperBound - margin
        let valid = fraction.isFinite ? min(1, max(0, fraction)) : 0.5
        return min(end, max(start, start + valid * (end - start) + delta))
    }
}
struct DesktopRouteStatus: Identifiable {
    enum Readiness {
        case available
        case checking
        case unavailable(summary: String, detail: String)
    }

    let route: DesktopConnectionRoute
    let readiness: Readiness
    var id: DesktopConnectionRoute { route }

    var available: Bool {
        if case .available = readiness { return true }
        return false
    }

    var checking: Bool {
        if case .checking = readiness { return true }
        return false
    }

    var summary: String {
        switch readiness {
        case .available: return "Available"
        case .checking: return "Checking…"
        case .unavailable(let summary, _): return summary
        }
    }

    var detail: String {
        if case .unavailable(_, let detail) = readiness { return detail }
        return summary
    }
}

struct DesktopRouteRow: View {
    let status: DesktopRouteStatus
    let showsDetails: Bool
    let enabled: Bool
    let connect: () -> Void

    @Environment(\.dynamicTypeSize) private var textSize

    private var stacksStatus: Bool { showsDetails || textSize >= .xxxLarge }

    var body: some View {
        if enabled {
            Button(action: connect) { row }
                .buttonStyle(.plain)
                .accessibilityLabel(status.route.title)
                .accessibilityValue(showsDetails ? status.detail : status.summary)
                .accessibilityHint(status.available ? "Connect using this route" : "Try this route. \(status.detail)")
        } else {
            row.accessibilityElement(children: .ignore)
                .accessibilityLabel(status.route.title)
                .accessibilityValue(showsDetails ? status.detail : status.summary)
                .accessibilityHint(showsDetails ? "" : status.detail)
        }
    }

    private var row: some View {
        HStack(alignment: stacksStatus ? .top : .center, spacing: 12) {
            Image(systemName: status.route.symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(status.route.title).font(.subheadline.weight(.semibold))
                if stacksStatus { detail }
            }
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)

            Spacer(minLength: 0)
            if !stacksStatus { detail }
            if enabled {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    .frame(minHeight: stacksStatus ? 22 : 0)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: showsDetails ? 52 : 44)
        .padding(.horizontal, 12)
        .padding(.vertical, showsDetails ? 6 : 2)
        .contentShape(Rectangle())
    }

    private var detail: some View {
        Text(showsDetails ? status.detail : status.summary).font(.footnote)
            .foregroundStyle(status.available ? Color.accentColor : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct PhoneWorkspaceHeader:View {
    let name:String
    let title:String
    let detail:String
    let compact:Bool
    var deviceKind = "iPhone"
    var body:some View {
        VStack(alignment:.leading,spacing:compact ? 10 : 14) {
            Image(systemName:"display.2").font(compact ? .title2 : .largeTitle).foregroundStyle(.tint).accessibilityHidden(true)
            Text(title).font(compact ? .title2.bold() : .largeTitle.bold()).fixedSize(horizontal:false,vertical:true).accessibilityAddTraits(.isHeader)
            Text(detail).font(.body).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Label(name,systemImage:deviceKind == "iPad" ? "ipad" : "iphone").font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true).accessibilityLabel("This \(deviceKind): "+name)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}
struct PhoneMacChoiceRow:View {
    let name:String,detail:String,actionTitle:String
    let enabled:Bool,busy:Bool
    var action:()->Void
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo:.title2) private var iconWidth:CGFloat = 32
    private var stacksAction:Bool { textSize >= .xxxLarge }
    private var identity:some View {
        HStack(alignment:.top,spacing:12) {
            Image(systemName:"desktopcomputer").font(.title2).foregroundStyle(.tint).frame(width:iconWidth).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:5) {
                Text(name).font(.headline).fixedSize(horizontal:false,vertical:true)
                Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
    private var button:some View {
        Button(action:action) {
            HStack(spacing:8) {
                if busy { ProgressView().controlSize(.small) }
                Text(actionTitle).fixedSize(horizontal:!stacksAction,vertical:true)
            }
            .padding(.horizontal,16)
            .frame(minWidth:112,maxWidth:stacksAction ? .infinity : nil,minHeight:48)
        }.buttonStyle(.borderedProminent).disabled(!enabled)
            .fixedSize(horizontal:!stacksAction,vertical:false)
            .layoutPriority(1)
            .accessibilityLabel(actionTitle+" to "+name)
            .accessibilityHint(detail)
    }
    var body:some View {
        Group {
            if stacksAction { VStack(alignment:.leading,spacing:12) { identity;button } }
            else { HStack(spacing:12) { identity;button } }
        }.padding(.vertical,8)
    }
}
struct PhonePairingContent:View {
    let name:String,code:String,approved:Bool
    var deviceKind = "iPhone"
    var approve:()->Void
    var cancel:()->Void
    @Environment(\.dynamicTypeSize) private var textSize
    private var identity:some View {
        VStack(alignment:.leading,spacing:12) {
            Label("Secure pairing",systemImage:"lock.shield").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            Text(name).font(.title2.bold()).fixedSize(horizontal:false,vertical:true).accessibilityAddTraits(.isHeader)
            Text(code).font(.system(.largeTitle,design:.monospaced).weight(.semibold))
                .tracking(3).minimumScaleFactor(0.8)
                .accessibilityLabel("Pairing code "+code.map(String.init).joined(separator:" "))
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    private var actions:some View {
        VStack(alignment:.leading,spacing:16) {
            Text(approved ? "Waiting for approval on your Mac." : "Make sure this code matches your Mac, then approve on both devices.")
                .font(.body).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Button(action:approve) {
                Label(approved ? "Approved on this \(deviceKind)" : "Codes match — approve",systemImage:approved ? "checkmark.circle.fill" : "checkmark.shield")
                    .frame(maxWidth:.infinity,minHeight:44)
            }.buttonStyle(.borderedProminent).disabled(approved)
            Button(role:.cancel,action:cancel) {
                Text("Cancel pairing").frame(minHeight:44).contentShape(Rectangle())
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    var body:some View {
        GeometryReader { geometry in
            ScrollView {
                Group {
                    if PhoneLayoutPolicy.columns(width:geometry.size.width,height:geometry.size.height,accessibility:textSize.isAccessibilitySize) == 2 {
                        HStack(alignment:.center,spacing:32) { identity;actions }
                    } else { VStack(alignment:.leading,spacing:24) { identity;actions } }
                }.padding(24).frame(maxWidth:760).frame(maxWidth:.infinity,alignment:.leading)
            }
        }
    }
}

enum PhoneErrorCopy {
    static func summary(_ detail:String) -> String {
        let value = detail.lowercased()
        // The Mac's own specific guidance must not collapse into the generic line.
        if value.contains("turn on allow remote control") || value.contains("allow this phone under devices") { return detail }
        if value.contains("phone discovery is still pending") {
            return "Your Mac can’t see this iPhone’s display service yet. Update SideExtend on the Mac, keep both apps open, then try again."
        }
        if value.contains("screen recording") { return "On your Mac, allow Screen Recording for SideExtend, then reopen it." }
        if value.contains("input control") { return "On your Mac, allow input control for SideExtend, then reopen it." }
        if value.contains("wake and unlock") || value.contains("session unavailable") { return "Wake and unlock your Mac, then try again." }
        if value.contains("streaming over usb") { return "This iPhone is streaming over USB. Unplug it to switch to Wi-Fi." }
        if value.contains("belongs to another pairing") || value.contains("no longer paired") || value.contains("pairing revoked") {
            return "This pairing changed. Pair this iPhone with the Mac again."
        }
        if value.contains("invalid display identity") { return "Update SideExtend on both devices, then try again." }
        if value.contains("update sideextend on both devices") { return "Update SideExtend on both devices to pair securely." }
        if value.contains("already paired") { return "Already paired. Use Connect, or forget the pairing on both devices to pair again." }
        if value.contains("pairing verification failed") { return "Codes couldn’t be verified. Cancel on both devices and try again." }
        if value.contains("pairing port is closed") {
            return "The Mac closed its pairing port. Open Devices on the Mac, enable visibility, then refresh Nearby Macs or scan the current nearby QR code."
        }
        if value.contains("policy denied") || value.contains("policydenied") || value.contains("local network access denied") || value.contains("ios denied local-network discovery") {
            return "Local discovery is blocked. Check Local Network access in Settings."
        }
        if value.hasPrefix("network discovery is temporarily unavailable") || value.hasPrefix("discovery did not become ready") {
            return "Local discovery is unavailable. Check the network and refresh Nearby Macs."
        }
        if value.contains("rejected") || value.contains("not approved") { return "Pairing wasn’t approved. You can try again." }
        if value.hasPrefix("pairing approval expired") || value.hasPrefix("pairing timed out") ||
            value.hasPrefix("pairing interrupted or declined") { return detail }
        if value.contains("couldn’t reach the mac") { return "Couldn’t reach your Mac over Wi-Fi. Check that both are on the same network, or connect a USB cable." }
        if value.contains("timed out") || value.contains("timeout") || value.contains("expired") { return "Your Mac didn’t respond. Keep it awake and try again." }
        return "Couldn’t connect. Try again or check Diagnostics."
    }
}
