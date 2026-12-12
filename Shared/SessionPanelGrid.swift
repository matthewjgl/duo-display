import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Editing

/// The panel's one editing state. Idle controls work; arranging controls
/// jiggle and only move; dragging lifts one control under the finger.
enum SessionPanelEdit: Equatable {
    case idle
    case arranging
    case dragging(SessionPanelDrag)

    var isIdle: Bool { self == .idle }

    var drag: SessionPanelDrag? {
        if case .dragging(let drag) = self { return drag }
        return nil
    }
}

/// The lifted control and where the finger has taken it.
struct SessionPanelDrag: Equatable {
    let control: SessionControl
    /// The finger in the grid's coordinate space; nil until it first moves.
    var location: CGPoint?
    /// Where the finger holds the control, from the control's top-left.
    var grab: CGSize = .zero
    /// The control the finger is over. Entering a different control moves the
    /// lifted one there; staying over the same one, even after the grid
    /// reflows under the finger, does nothing.
    var over: SessionControl?

    /// The lifted control's top-left while it follows the finger.
    var origin: CGPoint? {
        location.map { CGPoint(x: $0.x - grab.width, y: $0.y - grab.height) }
    }

    /// Follows the finger to `point`; returns true when that moved a control.
    mutating func follow(to point: CGPoint, in arrangement: inout SessionPanelArrangement,
                         frames: (SessionPanelArrangement) -> [SessionControl: CGRect]) -> Bool {
        location = point
        let target = SessionPanelLayout.control(at: point, in: frames(arrangement), excluding: control)
        guard target != over else { return false }
        over = target
        guard let target else { return false }
        arrangement.move(control, onto: target)
        over = SessionPanelLayout.control(at: point, in: frames(arrangement), excluding: control)
        return true
    }
}

// MARK: - Placement

/// Where each visible control and group title sits in the grid.
struct SessionPanelPlacement: Equatable {
    /// Each control's slot: its row's full height, so captions of one or two
    /// lines leave no gaps between neighbours.
    var controls: [SessionControl: CGRect] = [:]
    var headers: [SessionControl.Group: CGRect] = [:]
    var size: CGSize = .zero
}

extension SessionPanelLayout {
    static let lineGap: CGFloat = 20

    static func width(span: Int, cell: CGFloat) -> CGFloat {
        CGFloat(span) * cell + CGFloat(span - 1) * gap
    }

    /// The packed lines as frames: blocks side by side in a line, a title
    /// over each block's rows, each row as tall as its tallest item.
    static func place(_ lines: [[SessionPanelBlock]], cell: CGFloat,
                      header: (SessionControl.Group) -> CGFloat,
                      height: (SessionControl) -> CGFloat) -> SessionPanelPlacement {
        var placement = SessionPanelPlacement()
        var y: CGFloat = 0
        for (index, line) in lines.enumerated() {
            if index > 0 { y += lineGap }
            var column = 0
            var bottom = y
            for block in line {
                let x = CGFloat(column) * (cell + gap)
                let title = header(block.group)
                placement.headers[block.group] = CGRect(x: x, y: y, width: width(span: block.width, cell: cell), height: title)
                var rowY = y + title + gap
                for row in block.rows {
                    let rowHeight = row.map(height).max() ?? 0
                    var rowX = x
                    for control in row {
                        let itemWidth = width(span: control.span, cell: cell)
                        placement.controls[control] = CGRect(x: rowX, y: rowY, width: itemWidth, height: rowHeight)
                        rowX += itemWidth + gap
                    }
                    rowY += rowHeight + gap
                }
                bottom = max(bottom, rowY - gap)
                column += block.width
            }
            placement.size.width = max(placement.size.width, column > 0 ? width(span: column, cell: cell) : 0)
            y = bottom
        }
        placement.size.height = y
        return placement
    }

    /// The control under `point`, other than the lifted one.
    static func control(at point: CGPoint, in frames: [SessionControl: CGRect],
                        excluding lifted: SessionControl?) -> SessionControl? {
        frames.first { $0.key != lifted && $0.value.contains(point) }?.key
    }
}

// MARK: - Grid

/// The panel's controls in one flat layer. Each control keeps one identity
/// wherever the arrangement puts it, so a drag survives moving between rows
/// and groups and every move animates.
struct SessionPanelGrid: View {
    let snapshot: SessionPanelSnapshot
    @Binding var arrangement: SessionPanelArrangement
    @Binding var edit: SessionPanelEdit
    let columns: Int
    let cell: CGFloat
    let perform: (SessionControl, SessionControlInput) -> Void

    @State private var heights: [SessionPanelSlot: CGFloat] = [:]
    /// The grid's height when editing began. While editing it never gets
    /// shorter, so the centred panel does not shift under the finger.
    @State private var editingHeight: CGFloat = 0
    @GestureState private var holding: SessionControl?
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var scale

    private static let space = "session-panel-grid"

    var body: some View {
        let lines = SessionPanelLayout.lines(snapshot, arrangement: arrangement, columns: columns)
        let placement = place(lines)
        ZStack(alignment: .topLeading) {
            ForEach(slots(lines)) { slot in
                switch slot {
                case .header(let group): header(group, in: placement.headers[group] ?? .zero)
                case .control(let control): tile(control, slot: placement.controls[control] ?? .zero)
                }
            }
        }
        .frame(width: placement.size.width, height: max(placement.size.height, editingHeight), alignment: .topLeading)
        .coordinateSpace(name: Self.space)
        .onPreferenceChange(SessionPanelHeights.self) { heights = $0 }
        .onChange(of: edit.isIdle) { idle in
            withAnimation(idle ? .easeOut(duration: 0.2) : nil) { editingHeight = idle ? 0 : placement.size.height }
        }
        .onChange(of: holding) { if $0 == nil { drop() } }
    }

    /// Titles and controls in reading order, which is also VoiceOver's.
    private func slots(_ lines: [[SessionPanelBlock]]) -> [SessionPanelSlot] {
        lines.joined().flatMap { [SessionPanelSlot.header($0.group)] + $0.rows.joined().map(SessionPanelSlot.control) }
    }

    private func place(_ lines: [[SessionPanelBlock]]) -> SessionPanelPlacement {
        // Until an item reports its height, assume a one-line caption.
        SessionPanelLayout.place(lines, cell: cell,
                                 header: { heights[.header($0)] ?? 14 },
                                 height: { heights[.control($0)] ?? SessionPanelLayout.button + 23 })
    }

    private func frames(_ arrangement: SessionPanelArrangement) -> [SessionControl: CGRect] {
        place(SessionPanelLayout.lines(snapshot, arrangement: arrangement, columns: columns)).controls
    }

    private func header(_ group: SessionControl.Group, in frame: CGRect) -> some View {
        Text(group.title)
            .textCase(.uppercase)
            .font(.panel(.caption2, weight: .semibold, size: textSize))
            .foregroundColor(PhoneHomeStyle.tertiary)
            .accessibilityAddTraits(.isHeader)
            .frame(width: frame.width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(SessionPanelHeightReader(slot: .header(group)))
            .offset(pixelAligned(frame.origin))
    }

    private func tile(_ control: SessionControl, slot: CGRect) -> some View {
        let drag = edit.drag?.control == control ? edit.drag : nil
        let following = drag?.origin
        let origin = following ?? slot.origin
        return item(control, width: slot.width)
            .fixedSize(horizontal: false, vertical: true)
            .allowsHitTesting(edit.isIdle)
            .environment(\.sessionPanelArranging, !edit.isIdle)
            .background(SessionPanelHeightReader(slot: .control(control)))
            .overlay(arrangingCue(lifted: drag != nil))
            .modifier(SessionPanelWiggle(active: !edit.isIdle && drag == nil && !reduceMotion,
                                         phase: (SessionControl.allCases.firstIndex(of: control) ?? 0).isMultiple(of: 2)))
            .scaleEffect(drag == nil ? 1 : 1.1)
            .shadow(color: .black.opacity(drag == nil ? 0 : 0.4), radius: drag == nil ? 0 : 16, y: drag == nil ? 0 : 8)
            .contentShape(Rectangle())
            .simultaneousGesture(hold(control))
            .simultaneousGesture(follow(control))
            .accessibilityAction(named: Text("Move Earlier")) { step(control, by: -1) }
            .accessibilityAction(named: Text("Move Later")) { step(control, by: 1) }
            .offset(pixelAligned(origin))
            // The lifted control tracks the finger exactly; the rest spring.
            .transaction { if following != nil { $0.animation = nil } }
            .zIndex(drag == nil ? 0 : 1)
    }

    /// Whole display pixels, as stacks place their children, so text stays
    /// sharp when cells are a fractional width.
    private func pixelAligned(_ point: CGPoint) -> CGSize {
        let scale = max(1, scale)
        return CGSize(width: (point.x * scale).rounded() / scale, height: (point.y * scale).rounded() / scale)
    }

    @ViewBuilder private func item(_ control: SessionControl, width: CGFloat) -> some View {
        let state = snapshot.state(control)
        let use: (SessionControlInput) -> Void = { input in
            if edit.isIdle { perform(control, input) }
        }
        switch state {
        case .mode(let mode):
            SessionInputModePill(mode: mode, width: width) { use(.mode($0)) }
        case .level(let level):
            SessionVolumePill(level: level, width: width) { use(.level($0)) }
        default:
            SessionControlButton(control: control, state: state, width: width,
                                 value: snapshot.accessibilityValue(control)) { use(.tap) }
        }
    }

    /// With Reduce Motion nothing jiggles, so a dashed outline marks each
    /// control as movable instead.
    @ViewBuilder private func arrangingCue(lifted: Bool) -> some View {
        if !edit.isIdle && reduceMotion && !lifted {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(PhoneHomeStyle.accent, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                .padding(-4)
                .accessibilityHidden(true)
        }
    }

    // MARK: Gestures

    private var moveAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.32, dampingFraction: 0.82)
    }

    /// Holding a control lifts it.
    private func hold(_ control: SessionControl) -> some Gesture {
        LongPressGesture(minimumDuration: 0.4).onEnded { _ in carry(control, nil) }
    }

    /// Carries the lifted control with the finger; while arranging, a touch
    /// lifts it at once. When idle it never starts, because a drag gesture
    /// that could start would stop a swipe beginning on a control from
    /// scrolling the panel. The same touch carries on once a hold lifts it.
    private func follow(_ control: SessionControl) -> some Gesture {
        DragGesture(minimumDistance: edit.isIdle ? Self.never : 0, coordinateSpace: .named(Self.space))
            .updating($holding) { _, state, _ in state = control }
            .onChanged { carry(control, $0) }
            .onEnded { _ in drop() }
    }

    /// Farther than any finger travels.
    private static let never: CGFloat = 100_000

    private func carry(_ control: SessionControl, _ value: DragGesture.Value?) {
        guard var drag = edit.drag else {
            #if os(iOS)
            if edit.isIdle { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
            #endif
            withAnimation(moveAnimation) { edit = .dragging(SessionPanelDrag(control: control)) }
            if value != nil { carry(control, value) }
            return
        }
        guard drag.control == control, let value else { return }
        if drag.location == nil, let slot = frames(arrangement)[control] {
            drag.grab = CGSize(width: value.startLocation.x - slot.minX, height: value.startLocation.y - slot.minY)
        }
        var updated = arrangement
        if drag.follow(to: value.location, in: &updated, frames: frames) {
            withAnimation(moveAnimation) {
                arrangement = updated
                edit = .dragging(drag)
            }
        } else {
            edit = .dragging(drag)
        }
    }

    private func drop() {
        guard edit.drag != nil else { return }
        withAnimation(moveAnimation) { edit = .arranging }
    }

    private func step(_ control: SessionControl, by offset: Int) {
        var updated = arrangement
        updated.step(control, by: offset, among: SessionControl.Group.allCases.flatMap { snapshot.visible($0, in: arrangement) })
        withAnimation(moveAnimation) { arrangement = updated }
    }
}

private struct SessionPanelArrangingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Controls only move while arranging, so they show no pressed state,
    /// even for the touch that lifted one.
    var sessionPanelArranging: Bool {
        get { self[SessionPanelArrangingKey.self] }
        set { self[SessionPanelArrangingKey.self] = newValue }
    }
}

/// One thing the grid places: a group title or a control.
private enum SessionPanelSlot: Hashable, Identifiable {
    case header(SessionControl.Group)
    case control(SessionControl)

    var id: Self { self }
}

private struct SessionPanelHeights: PreferenceKey {
    static var defaultValue: [SessionPanelSlot: CGFloat] = [:]

    static func reduce(value: inout [SessionPanelSlot: CGFloat], nextValue: () -> [SessionPanelSlot: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Reports an item's own height, which depends only on its width and text.
private struct SessionPanelHeightReader: View {
    let slot: SessionPanelSlot

    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: SessionPanelHeights.self, value: [slot: proxy.size.height])
        }
    }
}

/// The arranging jiggle: a small endless rotation, alternate controls in
/// opposite phase.
private struct SessionPanelWiggle: ViewModifier {
    let active: Bool
    let phase: Bool

    func body(content: Content) -> some View {
        TimelineView(.animation(minimumInterval: nil, paused: !active)) { context in
            content.rotationEffect(.degrees(active ? angle(at: context.date) : 0))
        }
    }

    private func angle(at date: Date) -> Double {
        let turn = date.timeIntervalSinceReferenceDate / 0.26 * 2 * .pi
        return sin(turn + (phase ? .pi : 0)) * 1.8
    }
}
