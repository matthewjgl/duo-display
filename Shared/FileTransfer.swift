// Send to Mac (PROTOCOL.md 6.15): one file at a time from the phone to the
// Mac over the session's existing authenticated control channel. Compiled
// into the Mac, iOS, share extension and test targets; Foundation only.
//
//   phone                                   Mac
//   fileOffer {id,name,size}         ->
//                                    <-     fileAccept {id,chunk} | fileReject {id,reason}
//   fileChunk {id,seq,offset,data}   ->     (only one chunk outstanding)
//                                    <-     fileAck {id,seq,received}
//   fileEnd {id,size,sha256}         ->
//                                    <-     fileDone {id,name} | fileReject {id,reason}
//   fileCancel {id}                  ->     partial file deleted
//
// The Mac offers the feature with `welcome.fileTransfer: true`. Older Macs
// never set it, so the phone never offers; older phones never send `fileOffer`.

import Foundation
import CryptoKit
#if os(macOS)
import CoreServices
#endif

enum FileTransferWire {
    static let capability = "fileTransfer"
    static let offer = "fileOffer"
    static let accept = "fileAccept"
    static let chunk = "fileChunk"
    static let ack = "fileAck"
    static let end = "fileEnd"
    static let done = "fileDone"
    static let reject = "fileReject"
    static let cancel = "fileCancel"

    /// Largest file either side accepts.
    static let maxBytes: Int64 = 100 << 20
    /// Raw bytes per chunk the Mac asks for. Smaller on Away from Home so one
    /// chunk never holds a click or key behind it for long on a slow uplink.
    static let localChunkBytes = 48 << 10
    static let remoteChunkBytes = 16 << 10
    static let chunkLimits = (4 << 10)...(64 << 10)

    /// The Mac owner opts in before this host accepts any incoming files.
    static let macEnabledKey = "sideextend.receiveFiles.v1"
    static func macAllows(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: macEnabledKey)
    }

    static func validID(_ value: Any?) -> String? {
        guard let id = value as? String, (1...64).contains(id.utf8.count),
              id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" })
        else { return nil }
        return id
    }
}

/// Why the Mac refused or stopped a transfer. Unknown reasons read as `invalid`.
enum FileTransferRefusal: String {
    case disabled, busy, tooLarge, invalid, storage, integrity, expired

    var message: String {
        switch self {
        case .disabled: return "This Mac isn’t accepting files. Turn on Receive files in SideExtend on the Mac."
        case .busy: return "The Mac is already receiving another file."
        case .tooLarge: return "The file is larger than 100 MB."
        case .invalid: return "The transfer was interrupted. Try again."
        case .storage: return "The Mac couldn’t save the file to Downloads."
        case .integrity: return "The file changed in transit and was discarded. Try again."
        case .expired: return "The file transfer timed out. Try again."
        }
    }
}

/// The file name the Mac may use: a single path component with no hidden,
/// control or separator characters, short enough to take a " 99" suffix.
enum FileTransferName {
    static let fallback = "Shared File"
    static let maxUTF8 = 200

    static func safe(_ raw: String) -> String {
        let last = (raw as NSString).lastPathComponent
        var scalars = String.UnicodeScalarView()
        for scalar in last.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.illegalCharacters.contains(scalar) { continue }
            scalars.append(scalar == "/" || scalar == ":" || scalar == "\\" ? "-" : scalar)
        }
        var name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return fallback }
        guard name.utf8.count > maxUTF8 else { return name }
        let ext = (name as NSString).pathExtension
        var base = (name as NSString).deletingPathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        if suffix.isEmpty { base = name }
        while !base.isEmpty, base.utf8.count + suffix.utf8.count > maxUTF8 { base.removeLast() }
        return base.isEmpty ? fallback : base + suffix
    }

    /// "name.ext", then "name 2.ext", "name 3.ext", …
    static func candidate(_ name: String, attempt: Int) -> String {
        guard attempt > 1 else { return name }
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        return ext.isEmpty ? "\(name) \(attempt)" : "\(base) \(attempt).\(ext)"
    }
}

private extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

// MARK: - Mac side

/// Receives at most one file at a time into a private temporary folder on
/// the Downloads volume, then moves it into Downloads without replacing
/// anything. Confined to the caller's serial queue.
final class FileTransferHost {
    struct Outcome {
        var replies: [[String: Any]] = []
        var saved: URL?
    }

    private struct Incoming {
        let id: String
        let name: String
        let size: Int64
        let chunkBytes: Int
        let folder: URL
        let partial: URL
        let handle: FileHandle
        var hasher = SHA256()
        var received: Int64 = 0
        var nextSequence = 0
    }

    private var incoming: Incoming?
    private var lastActivity: TimeInterval = 0
    private let maxBytes: Int64
    private let destination: () -> URL

    init(maxBytes: Int64 = FileTransferWire.maxBytes, destination: @escaping () -> URL) {
        self.maxBytes = maxBytes
        self.destination = destination
    }

    var isReceiving: Bool { incoming != nil }
    /// The partial file of the transfer in progress (tests).
    var partialFileURL: URL? { incoming?.partial }

    /// `allowed` is the session's current admission: authenticated input on a
    /// desktop session with the Mac setting on. Checked on every message, so
    /// turning the setting off stops a transfer at its next chunk.
    func handle(_ message: [String: Any], allowed: Bool, chunkBytes: Int) -> Outcome {
        guard let type = message["type"] as? String, let id = FileTransferWire.validID(message["id"]) else { return Outcome() }
        switch type {
        case FileTransferWire.offer:
            return offer(message, id: id, allowed: allowed, chunkBytes: chunkBytes)
        case FileTransferWire.chunk, FileTransferWire.end:
            // Anything for a transfer that already ended (cancelled, failed,
            // reset by a reconnect) is stale and dropped without a reply.
            guard let current = incoming, current.id == id else { return Outcome() }
            guard allowed else { return fail(.disabled) }
            return type == FileTransferWire.chunk ? chunk(message) : end(message)
        case FileTransferWire.cancel:
            if incoming?.id == id { discard() }
            return Outcome()
        default:
            return Outcome()
        }
    }

    /// Connection ended or changed: forget the transfer and delete its partial.
    func reset() { discard() }

    func expireIfIdle(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Outcome {
        guard incoming != nil, now - lastActivity >= 30 else { return Outcome() }
        return fail(.expired)
    }

    private func offer(_ message: [String: Any], id: String, allowed: Bool, chunkBytes: Int) -> Outcome {
        guard allowed else { return refuse(id, .disabled) }
        guard incoming == nil else { return refuse(id, incoming?.id == id ? .invalid : .busy) }
        guard let rawName = message["name"] as? String, let size = (message["size"] as? NSNumber)?.int64Value,
              size >= 0 else { return refuse(id, .invalid) }
        guard size <= maxBytes else { return refuse(id, .tooLarge) }
        let chunk = min(max(chunkBytes, FileTransferWire.chunkLimits.lowerBound), FileTransferWire.chunkLimits.upperBound)
        let fm = FileManager.default
        do {
            let downloads = destination()
            try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
            let folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: downloads, create: true)
            let partial = folder.appendingPathComponent("SideExtend.partial")
            let fd = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { try? fm.removeItem(at: folder); return refuse(id, .storage) }
            incoming = Incoming(id: id, name: FileTransferName.safe(rawName), size: size, chunkBytes: chunk,
                                folder: folder, partial: partial,
                                handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
        } catch {
            return refuse(id, .storage)
        }
        lastActivity = ProcessInfo.processInfo.systemUptime
        return Outcome(replies: [["type": FileTransferWire.accept, "id": id, "chunk": chunk]])
    }

    private func chunk(_ message: [String: Any]) -> Outcome {
        guard var current = incoming,
              message["seq"] as? Int == current.nextSequence,
              (message["offset"] as? NSNumber)?.int64Value == current.received,
              let encoded = message["data"] as? String,
              encoded.utf8.count <= (current.chunkBytes + 2) / 3 * 4,
              let data = Data(base64Encoded: encoded), !data.isEmpty, data.count <= current.chunkBytes,
              current.received + Int64(data.count) <= current.size else { return fail(.invalid) }
        do { try current.handle.write(contentsOf: data) } catch { return fail(.storage) }
        current.hasher.update(data: data)
        current.received += Int64(data.count)
        current.nextSequence += 1
        incoming = current
        lastActivity = ProcessInfo.processInfo.systemUptime
        return Outcome(replies: [["type": FileTransferWire.ack, "id": current.id,
                                  "seq": current.nextSequence - 1, "received": current.received]])
    }

    private func end(_ message: [String: Any]) -> Outcome {
        guard let current = incoming else { return Outcome() }
        guard (message["size"] as? NSNumber)?.int64Value == current.size, current.received == current.size,
              let digest = message["sha256"] as? String,
              digest.lowercased() == current.hasher.finalize().hex else { return fail(.integrity) }
        do {
            try current.handle.synchronize()
            try current.handle.close()
        } catch { return fail(.storage) }
        Self.quarantine(current.partial)
        guard let saved = moveIntoPlace(current.partial, named: current.name) else { return fail(.storage) }
        try? FileManager.default.removeItem(at: current.folder)
        incoming = nil
        return Outcome(replies: [["type": FileTransferWire.done, "id": current.id, "name": saved.lastPathComponent]],
                       saved: saved)
    }

    /// Atomic and no-clobber: `RENAME_EXCL` fails instead of replacing a file
    /// that appeared since the name was chosen, so the next name is tried.
    private func moveIntoPlace(_ partial: URL, named name: String) -> URL? {
        let folder = destination()
        for attempt in 1...200 {
            let target = folder.appendingPathComponent(FileTransferName.candidate(name, attempt: attempt), isDirectory: false)
            if renamex_np(partial.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            guard errno == EEXIST else { return nil }
        }
        return nil
    }

    /// Files from the network get the same quarantine a browser download gets.
    private static func quarantine(_ url: URL) {
        #if os(macOS)
        var url = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "SideExtend",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        try? url.setResourceValues(values)
        #endif
    }

    private func refuse(_ id: String, _ reason: FileTransferRefusal) -> Outcome {
        Outcome(replies: [["type": FileTransferWire.reject, "id": id, "reason": reason.rawValue]])
    }

    private func fail(_ reason: FileTransferRefusal) -> Outcome {
        guard let id = incoming?.id else { return Outcome() }
        discard()
        return refuse(id, reason)
    }

    private func discard() {
        guard let current = incoming else { return }
        incoming = nil
        try? current.handle.close()
        try? FileManager.default.removeItem(at: current.folder)
    }
}

// MARK: - Phone side

/// Sends one file: offer, then one chunk per acknowledgement, then the
/// digest. Never more than one chunk outstanding, so the shared control
/// socket stays free for input. Confined to the caller's serial queue.
final class FileTransferSender {
    enum Phase: Equatable {
        case offering, sending, finishing
        case saved(String)
        case failed(String)
        case cancelled
    }

    struct Progress: Equatable {
        let id: String
        let name: String
        let size: Int64
        var acknowledged: Int64 = 0
        var phase: Phase = .offering

        var isActive: Bool {
            switch phase {
            case .offering, .sending, .finishing: return true
            default: return false
            }
        }
        var canCancel: Bool { phase == .offering || phase == .sending }
        var fraction: Double { size > 0 ? Double(acknowledged) / Double(size) : (isActive ? 0 : 1) }
    }

    enum StartError: LocalizedError {
        case busy, notAFile, tooLarge
        var errorDescription: String? {
            switch self {
            case .busy: return "Another file is still sending."
            case .notAFile: return "Only a single regular file can be sent."
            case .tooLarge: return FileTransferRefusal.tooLarge.message
            }
        }
    }

    private(set) var progress: Progress?
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var chunkBytes = FileTransferWire.localChunkBytes
    private var sequence = -1
    private var offset: Int64 = 0

    /// Starts a transfer and returns the offer to send.
    func start(file: URL, name: String, id: String) throws -> [String: Any] {
        guard progress?.isActive != true else { throw StartError.busy }
        guard let id = FileTransferWire.validID(id),
              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value else { throw StartError.notAFile }
        guard size <= FileTransferWire.maxBytes else { throw StartError.tooLarge }
        handle = try FileHandle(forReadingFrom: file)
        hasher = SHA256()
        sequence = -1
        offset = 0
        let safeName = FileTransferName.safe(name)
        progress = Progress(id: id, name: safeName, size: size)
        return ["type": FileTransferWire.offer, "id": id, "name": safeName, "size": size]
    }

    /// Applies a Mac reply; returns the next message to send, if any.
    func receive(_ message: [String: Any]) -> [String: Any]? {
        guard let current = progress, current.isActive, message["id"] as? String == current.id,
              let type = message["type"] as? String else { return nil }
        switch (type, current.phase) {
        case (FileTransferWire.accept, .offering):
            let asked = message["chunk"] as? Int ?? FileTransferWire.localChunkBytes
            chunkBytes = min(max(asked, FileTransferWire.chunkLimits.lowerBound), FileTransferWire.chunkLimits.upperBound)
            progress?.phase = .sending
            return next()
        case (FileTransferWire.ack, .sending):
            guard message["seq"] as? Int == sequence, (message["received"] as? NSNumber)?.int64Value == offset else {
                return fail(FileTransferRefusal.invalid.message)
            }
            progress?.acknowledged = offset
            return next()
        case (FileTransferWire.done, .finishing):
            finish(.saved(message["name"] as? String ?? current.name))
            return nil
        case (FileTransferWire.reject, _):
            let reason = (message["reason"] as? String).flatMap(FileTransferRefusal.init(rawValue:)) ?? .invalid
            finish(.failed(reason.message))
            return nil
        default:
            return nil
        }
    }

    /// User cancelled. Returns the cancel message for the Mac.
    func cancel() -> [String: Any]? {
        guard let current = progress, current.canCancel else { return nil }
        finish(.cancelled)
        return ["type": FileTransferWire.cancel, "id": current.id]
    }

    /// Stalled or disconnected. Returns the cancel message for the Mac.
    @discardableResult
    func fail(_ message: String) -> [String: Any]? {
        guard let current = progress, current.isActive else { return nil }
        finish(.failed(message))
        return ["type": FileTransferWire.cancel, "id": current.id]
    }

    private func next() -> [String: Any]? {
        guard let current = progress, let handle else { return nil }
        if offset == current.size {
            progress?.phase = .finishing
            return ["type": FileTransferWire.end, "id": current.id, "size": current.size,
                    "sha256": hasher.finalize().hex]
        }
        let wanted = Int(min(Int64(chunkBytes), current.size - offset))
        guard let data = try? handle.read(upToCount: wanted), data.count == wanted else {
            return fail("The file changed while sending. Share it again.")
        }
        hasher.update(data: data)
        sequence += 1
        let message: [String: Any] = ["type": FileTransferWire.chunk, "id": current.id, "seq": sequence,
                                      "offset": offset, "data": data.base64EncodedString()]
        offset += Int64(data.count)
        return message
    }

    private func finish(_ phase: Phase) {
        try? handle?.close()
        handle = nil
        progress?.phase = phase
        if case .saved = phase, let size = progress?.size { progress?.acknowledged = size }
    }
}
