import UIKit

@MainActor
enum PhoneClipboardSharing {
    static var active: Bool { UIApplication.shared.applicationState == .active }

    static func change(since previous: Int?) -> (count: Int, item: PhoneClipboardItem?) {
        let pasteboard = UIPasteboard.general
        let count = pasteboard.changeCount
        guard let previous, previous != count else { return (count, nil) }
        guard !pasteboard.types.contains(where: { PhoneClipboardItem.excludedTypes.contains($0) }) else { return (count, nil) }
        for kind in PhoneClipboardItem.Kind.allCases {
            let data = kind == .text ? pasteboard.string.map { Data($0.utf8) }
                : pasteboard.data(forPasteboardType: kind.rawValue)
            if let data,
               let item = PhoneClipboardItem(kind: kind, data: data) { return (count, item) }
        }
        return (count, nil)
    }

    static func apply(_ item: PhoneClipboardItem) -> Int {
        let pasteboard = UIPasteboard.general
        let value: Any
        if item.kind == .text, let text = String(data: item.data, encoding: .utf8) {
            value = text
        } else {
            value = item.data
        }
        pasteboard.setItems([[item.kind.rawValue: value]], options: [.localOnly: true])
        return pasteboard.changeCount
    }
}
