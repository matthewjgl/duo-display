import Foundation
import CoreGraphics
import ImageIO

/// The widget screen preview files in the App Group. The app writes them;
/// the widget extension only reads the file of the Mac its state names.
/// A screen picture and when it was taken. Widgets receive the two together,
/// so no thumbnail can be drawn without its capture time.
struct MacScreenPicture {
    let image: CGImage
    let capturedAt: Date
}

struct MacWidgetSnapshot: Equatable {
    static let maxBytes = 256 * 1024

    let jpeg: Data
    let capturedAt: Date

    init?(jpeg: Data, capturedAt: Date) {
        guard (1...Self.maxBytes).contains(jpeg.count),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              (1...MacScreenPreview.maxPixels).contains(width), (1...MacScreenPreview.maxPixels).contains(height),
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { return nil }
        self.jpeg = jpeg
        self.capturedAt = capturedAt
    }

    struct Failure: Error, Equatable {
        /// Where a refresh stopped. A message from the Mac is `.declined`.
        enum Kind: Equatable {
            case previewsOff, notSelected, privacyScreen, changed, unreachable, timedOut, unsupported, declined, failed

            /// A few words for a status badge; `message` has the full reason.
            var headline: String {
                switch self {
                case .previewsOff: return "Previews off"
                case .notSelected, .changed: return "Try again"
                case .privacyScreen: return "Privacy Screen on"
                case .unreachable: return "Not reachable"
                case .timedOut: return "Timed out"
                case .unsupported: return "Update Mac app"
                case .declined: return "Unavailable on Mac"
                case .failed: return "Couldn’t refresh"
                }
            }
        }

        let kind: Kind
        let message: String
        var isTransportFailure: Bool { kind == .unreachable || kind == .timedOut }

        init(_ message: String, kind: Kind = .declined) {
            self.message = message
            self.kind = kind
        }
    }
}

/// How one request for a new screen preview ended.
enum MacPreviewRefreshResult: Equatable {
    case updated
    /// The stored preview is under 30 seconds old.
    case current
    /// Another refresh for this Mac is already running.
    case busy
    case cancelled
    case failed(MacWidgetSnapshot.Failure)
}

enum MacScreenPreview {
    static let maxPixels = 640
    static let quality = 0.6

    static func directory(in container: URL) -> URL {
        container.appendingPathComponent(MacHomeWidgetState.previewFolder, isDirectory: true)
    }

    static var sharedDirectory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: MacHomeWidgetState.group)
            .map(directory(in:))
    }

    /// The picture a widget shows for `state`: that Mac's file, or nothing.
    static func picture(for state: MacHomeWidgetState?, in directory: URL?) -> MacScreenPicture? {
        guard let state, let preview = state.preview, let name = state.previewFileName, let directory,
              let source = CGImageSourceCreateWithURL(directory.appendingPathComponent(name) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return MacScreenPicture(image: image, capturedAt: preview.capturedAt)
    }

    /// A JPEG of `image` at most `maxPixels` on its long side.
    static func jpeg(_ image: CGImage) -> Data? {
        let scale = min(1, Double(maxPixels) / Double(max(image.width, image.height, 1)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let small = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, small, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Replaces the Mac's preview in one atomic write, kept out of backups.
    static func write(_ jpeg: Data, for peerID: String, in directory: URL) throws {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        try folder.setResourceValues(excluded)
        var file = folder.appendingPathComponent(MacHomeWidgetState.previewFileName(for: peerID))
        #if os(iOS)
        try jpeg.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try jpeg.write(to: file, options: .atomic)
        #endif
        try file.setResourceValues(excluded)
    }

    /// Deletes every preview file but `name`. Safe to repeat.
    static func prune(_ directory: URL, keeping name: String?) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent != name {
            try? FileManager.default.removeItem(at: file)
        }
    }

    #if DEBUG
    /// A drawn stand-in desktop for simulator fixtures and preview renders.
    /// It is not a capture of any screen.
    static func fixtureImage(width: Int = 640, height: Int = 400) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
            CGColor(colorSpace: space, components: [r, g, b, a])!
        }
        let wallpaper = CGGradient(colorsSpace: space, colors: [color(0.05, 0.13, 0.36), color(0.20, 0.42, 0.86),
                                                               color(0.06, 0.10, 0.30)] as CFArray,
                                   locations: [0, 0.55, 1])!
        context.drawLinearGradient(wallpaper, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
        context.setFillColor(color(0, 0, 0, 0.35))
        context.fill(CGRect(x: 0, y: h - 14, width: w, height: 14))
        func window(_ frame: CGRect, body: CGColor) {
            let path = CGPath(roundedRect: frame, cornerWidth: 8, cornerHeight: 8, transform: nil)
            context.addPath(path); context.setFillColor(body); context.fillPath()
            context.saveGState(); context.addPath(path); context.clip()
            context.setFillColor(color(0.86, 0.87, 0.90)); context.fill(CGRect(x: frame.minX, y: frame.maxY - 22, width: frame.width, height: 22))
            context.restoreGState()
            for (index, dot) in [color(1, 0.37, 0.34), color(1, 0.74, 0.18), color(0.16, 0.79, 0.25)].enumerated() {
                context.setFillColor(dot)
                context.fillEllipse(in: CGRect(x: frame.minX + 10 + CGFloat(index) * 14, y: frame.maxY - 15, width: 8, height: 8))
            }
            context.setFillColor(color(0.78, 0.80, 0.84))
            for line in 0..<5 {
                let y = frame.maxY - 46 - CGFloat(line) * 20
                guard y > frame.minY + 12 else { break }
                context.fill(CGRect(x: frame.minX + 16, y: y, width: frame.width * (line.isMultiple(of: 2) ? 0.62 : 0.44), height: 8))
            }
        }
        window(CGRect(x: w * 0.07, y: h * 0.26, width: w * 0.52, height: h * 0.58), body: color(0.97, 0.97, 0.98))
        window(CGRect(x: w * 0.47, y: h * 0.16, width: w * 0.44, height: h * 0.50), body: color(0.93, 0.95, 0.98))
        let dock = CGPath(roundedRect: CGRect(x: w * 0.27, y: 8, width: w * 0.46, height: 36), cornerWidth: 12, cornerHeight: 12, transform: nil)
        context.addPath(dock); context.setFillColor(color(1, 1, 1, 0.28)); context.fillPath()
        for index in 0..<7 {
            context.setFillColor(color(0.35 + CGFloat(index) * 0.08, 0.55, 0.95 - CGFloat(index) * 0.07))
            context.fill(CGRect(x: w * 0.29 + CGFloat(index) * (w * 0.062), y: 14, width: 24, height: 24))
        }
        return context.makeImage()
    }
    #endif
}
