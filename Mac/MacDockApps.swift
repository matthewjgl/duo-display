import AppKit
import Foundation

/// The apps pinned in this Mac's Dock, offered to the phone's Control Deck
/// as shortcuts (PROTOCOL.md 6.13). Reads the Dock's own preferences; the
/// app is not sandboxed.
enum MacDockApps {
    /// The first pinned apps, in Dock order, that resolve to an installed app.
    static func current(limit: Int = MacAppWire.limit) -> [(app: MacAppShortcut, url: URL)] {
        let pinned = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString)
        var result: [(MacAppShortcut, URL)] = []
        for id in MacAppWire.dockBundleIDs(pinned) where result.count < limit {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
            let name = FileManager.default.displayName(atPath: url.path)
            let trimmed = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
            result.append((MacAppShortcut(id: id, name: trimmed, icon: nil), url))
        }
        return result
    }

    /// The app's icon as a square PNG, or nil when it does not fit one control frame.
    static func iconPNG(for url: URL, pixels: Int = MacAppWire.iconPixels) -> Data? {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        bitmap.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        icon.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]), png.count <= MacAppWire.maxIconBytes else { return nil }
        return png
    }
}
