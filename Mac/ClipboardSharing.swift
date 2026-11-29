import AppKit

@MainActor
enum ClipboardSharing {
    private static var lastReceivedCount: Int?

    static func readNew(since previous: Int?) -> (count: Int, item: PhoneClipboardItem?) {
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        guard let previous, previous != count, count != lastReceivedCount else { return (count, nil) }
        guard !(pasteboard.types ?? []).contains(where: { PhoneClipboardItem.excludedTypes.contains($0.rawValue) }) else {
            return (count, nil)
        }
        for kind in PhoneClipboardItem.Kind.allCases {
            if let data = pasteboard.data(forType: NSPasteboard.PasteboardType(kind.rawValue)),
               let item = PhoneClipboardItem(kind: kind, data: data) { return (count, item) }
        }
        return (count, nil)
    }

    static func apply(_ item: PhoneClipboardItem) -> Int {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if item.kind == .text, let text = String(data: item.data, encoding: .utf8) {
            pasteboard.setString(text, forType: .string)
        } else {
            pasteboard.setData(item.data, forType: NSPasteboard.PasteboardType(item.kind.rawValue))
        }
        let count = pasteboard.changeCount
        lastReceivedCount = count
        return count
    }
}
