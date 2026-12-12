// Files the share extension hands to the app for Send to Mac. The extension
// cannot reach the Mac (or open the app), so it copies one bounded, regular
// file into the shared app group; the app offers it the next time it opens.
//
// Layout: <group>/SendToMac/<millis>-<uuid>/<file name>. A copy is assembled
// under a dot-prefixed folder and renamed into place, so a listing never
// sees a half-copied file.

import Foundation

enum SendToMacOutbox {
    static let appGroup = "group.com.matthewjgl.duodisplay"
    static let maxItems = 8

    struct Item: Identifiable, Equatable {
        /// Also the transfer id on the wire.
        let id: String
        let name: String
        let url: URL
        let size: Int64
    }

    enum Failure: LocalizedError {
        case unavailable, notAFile, tooLarge, full, copyFailed
        var errorDescription: String? {
            switch self {
            case .unavailable: return "SideExtend’s shared storage isn’t available."
            case .notAFile: return "Only a single file can be sent. Folders and links aren’t supported."
            case .tooLarge: return FileTransferRefusal.tooLarge.message
            case .full: return "\(SendToMacOutbox.maxItems) files are already waiting. Send or remove some in SideExtend first."
            case .copyFailed: return "The file couldn’t be copied for SideExtend."
            }
        }
    }

    static var defaultRoot: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("SendToMac", isDirectory: true)
    }

    static func items(in root: URL? = defaultRoot) -> [Item] {
        let fm = FileManager.default
        guard let root, let folders = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        return folders.filter { !$0.hasPrefix(".") && FileTransferWire.validID($0) != nil }.sorted().compactMap { id in
            let folder = root.appendingPathComponent(id, isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: folder.path), names.count == 1 else { return nil }
            let url = folder.appendingPathComponent(names[0], isDirectory: false)
            guard let attributes = try? fm.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.int64Value else { return nil }
            return Item(id: id, name: names[0], url: url, size: size)
        }
    }

    /// Copies `source` (a regular file, never followed through a link) into the outbox.
    static func stage(_ source: URL, name: String, in root: URL? = defaultRoot,
                      maxBytes: Int64 = FileTransferWire.maxBytes, now: Date = Date()) throws -> Item {
        let fm = FileManager.default
        guard let root else { throw Failure.unavailable }
        guard let attributes = try? fm.attributesOfItem(atPath: source.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value else { throw Failure.notAFile }
        guard size <= maxBytes else { throw Failure.tooLarge }
        guard items(in: root).count < maxItems else { throw Failure.full }
        let id = "\(Int64(now.timeIntervalSince1970 * 1000))-\(UUID().uuidString)"
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let safeName = FileTransferName.safe(name)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let copy = staging.appendingPathComponent(safeName, isDirectory: false)
            try fm.copyItem(at: source, to: copy)
            let copied = try fm.attributesOfItem(atPath: copy.path)
            guard copied[.type] as? FileAttributeType == .typeRegular,
                  (copied[.size] as? NSNumber)?.int64Value == size else { throw Failure.copyFailed }
            let folder = root.appendingPathComponent(id, isDirectory: true)
            try fm.moveItem(at: staging, to: folder)
            return Item(id: id, name: safeName, url: folder.appendingPathComponent(safeName, isDirectory: false), size: size)
        } catch {
            try? fm.removeItem(at: staging)
            throw error as? Failure ?? .copyFailed
        }
    }

    static func remove(_ id: String, in root: URL? = defaultRoot) {
        guard let root, let id = FileTransferWire.validID(id) else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
    }
}
