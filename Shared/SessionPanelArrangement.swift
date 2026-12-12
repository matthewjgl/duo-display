import Foundation

/// Where each session control sits in the panel. Every control appears exactly
/// once, in one group, and groups keep `SessionControl.Group.allCases` order.
/// Any control may live in any group; `SessionControl.group` is only where a
/// control starts. Saved as text, so `@AppStorage` stores it directly.
struct SessionPanelArrangement: Equatable, RawRepresentable {
    typealias Group = SessionControl.Group

    static let storageKey = "sessionPanelArrangement"

    static let standard = SessionPanelArrangement(
        slots: Dictionary(uniqueKeysWithValues: Group.allCases.map { group in
            (group, SessionControl.allCases.filter { $0.group == group })
        }))

    private var slots: [Group: [SessionControl]]

    private init(slots: [Group: [SessionControl]]) {
        self.slots = slots
    }

    /// Reads `session:disconnect,keyboard;view:...`. Unknown names are dropped,
    /// a repeated control keeps its first place, and a control the text does
    /// not mention (one added in a later build) joins its default group right
    /// after its nearest earlier default sibling found there, else at the
    /// group's start. Anything unreadable gives `standard`.
    init(rawValue: String) {
        var slots = Dictionary(uniqueKeysWithValues: Group.allCases.map { ($0, [SessionControl]()) })
        var placed = Set<SessionControl>()
        for segment in rawValue.split(separator: ";") {
            let parts = segment.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let group = Group(rawValue: String(parts[0])) else { continue }
            let names = parts.count > 1 ? parts[1].split(separator: ",") : []
            for name in names {
                guard let control = SessionControl(rawValue: String(name)), placed.insert(control).inserted else { continue }
                slots[group, default: []].append(control)
            }
        }
        let defaults = SessionControl.allCases
        for (index, control) in defaults.enumerated() where !placed.contains(control) {
            var list = slots[control.group, default: []]
            let sibling = defaults[..<index].reversed().first { $0.group == control.group && list.contains($0) }
            list.insert(control, at: sibling.flatMap { list.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
            slots[control.group] = list
            placed.insert(control)
        }
        self.slots = slots
    }

    var rawValue: String {
        Group.allCases
            .map { "\($0.rawValue):" + controls(in: $0).map(\.rawValue).joined(separator: ",") }
            .joined(separator: ";")
    }

    func controls(in group: Group) -> [SessionControl] { slots[group] ?? [] }

    var isStandard: Bool { self == .standard }

    /// `control` takes `target`'s slot. Within one group, a control that sat
    /// before the target lands after it; otherwise it lands before it.
    mutating func move(_ control: SessionControl, onto target: SessionControl) {
        guard control != target, let from = group(of: control), let to = group(of: target),
              var source = slots[from], let start = source.firstIndex(of: control) else { return }
        let landsAfter = from == to && start < (source.firstIndex(of: target) ?? 0)
        source.remove(at: start)
        slots[from] = source
        var destination = slots[to] ?? []
        guard let index = destination.firstIndex(of: target) else { return }
        destination.insert(control, at: landsAfter ? index + 1 : index)
        slots[to] = destination
    }

    /// One step through `visible`, the order the panel shows: onto the
    /// neighbour `offset` places away, if there is one.
    mutating func step(_ control: SessionControl, by offset: Int, among visible: [SessionControl]) {
        guard let index = visible.firstIndex(of: control), visible.indices.contains(index + offset) else { return }
        move(control, onto: visible[index + offset])
    }

    private func group(of control: SessionControl) -> Group? {
        Group.allCases.first { slots[$0]?.contains(control) == true }
    }
}
