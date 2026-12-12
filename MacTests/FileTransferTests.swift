import XCTest
import Combine
import CoreServices
import CryptoKit
import Network
import AVFoundation

final class FileTransferTests: XCTestCase {
    private var scratch: URL!
    private var downloads: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("FileTransferTests-\(UUID().uuidString)")
        downloads = scratch.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func source(_ bytes: Int, name: String = "photo.jpg") throws -> (URL, Data) {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        let url = scratch.appendingPathComponent(name)
        try data.write(to: url)
        return (url, data)
    }

    /// Every message crosses the wire exactly as it would: JSON, then the
    /// 4-byte length framing the Mac's control parser reads.
    private func wire(_ message: [String: Any]) throws -> [String: Any] {
        let payload = try JSONSerialization.data(withJSONObject: message)
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(payload)
        var frames = InputControlFrames()
        let decoded = try frames.append(frame)
        XCTAssertEqual(decoded.count, 1)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: decoded[0]) as? [String: Any])
    }

    /// Drives sender and host until the sender has nothing more to say.
    /// Returns how many chunks crossed and the most a single reply produced.
    @discardableResult
    private func pump(_ sender: FileTransferSender, _ host: FileTransferHost, first: [String: Any],
                      allowed: Bool = true, chunk: Int = FileTransferWire.remoteChunkBytes,
                      stopAfterChunks: Int = .max) throws -> (chunks: Int, saved: URL?) {
        var outgoing: [String: Any]? = first
        var chunks = 0
        var saved: URL?
        while let message = outgoing {
            if message["type"] as? String == FileTransferWire.chunk {
                chunks += 1
                if chunks > stopAfterChunks { return (chunks - 1, saved) }
            }
            let outcome = host.handle(try wire(message), allowed: allowed, chunkBytes: chunk)
            saved = outcome.saved ?? saved
            XCTAssertLessThanOrEqual(outcome.replies.count, 1)
            outgoing = nil
            for reply in outcome.replies { outgoing = sender.receive(try wire(reply)) }
        }
        return (chunks, saved)
    }

    private func downloadsContents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: downloads.path).sorted()
    }

    func testRoundTripSavesExactBytesBesideExistingFileWithoutReplacingIt() throws {
        let existing = Data("keep me".utf8)
        try existing.write(to: downloads.appendingPathComponent("photo.jpg"))
        let (file, data) = try source(150_000)
        let sender = FileTransferSender(), host = FileTransferHost(destination: { self.downloads })
        let offer = try sender.start(file: file, name: "photo.jpg", id: "a1-B2")
        let result = try pump(sender, host, first: offer)

        XCTAssertEqual(result.chunks, Int((150_000 + FileTransferWire.remoteChunkBytes - 1) / FileTransferWire.remoteChunkBytes))
        XCTAssertEqual(sender.progress?.phase, .saved("photo 2.jpg"))
        XCTAssertEqual(sender.progress?.acknowledged, 150_000)
        XCTAssertEqual(result.saved?.lastPathComponent, "photo 2.jpg")
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("photo 2.jpg")), data)
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("photo.jpg")), existing)
        XCTAssertEqual(try downloadsContents(), ["photo 2.jpg", "photo.jpg"])
        XCTAssertFalse(host.isReceiving)
        let quarantine = try XCTUnwrap(result.saved).resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        XCTAssertEqual(quarantine?[kLSQuarantineAgentNameKey as String] as? String, "SideExtend")
    }

    func testEmptyFileCompletesWithoutChunks() throws {
        let (file, _) = try source(0, name: "empty.txt")
        let sender = FileTransferSender(), host = FileTransferHost(destination: { self.downloads })
        let result = try pump(sender, host, first: try sender.start(file: file, name: "empty.txt", id: "e"))
        XCTAssertEqual(result.chunks, 0)
        XCTAssertEqual(sender.progress?.phase, .saved("empty.txt"))
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("empty.txt")).count, 0)
    }

    func testCancelMidTransferDeletesPartialAndIgnoresLateChunks() throws {
        let (file, _) = try source(100_000)
        let sender = FileTransferSender(), host = FileTransferHost(destination: { self.downloads })
        try pump(sender, host, first: try sender.start(file: file, name: "photo.jpg", id: "c"), stopAfterChunks: 2)
        let partial = try XCTUnwrap(host.partialFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))

        let cancel = try XCTUnwrap(sender.cancel())
        XCTAssertTrue(host.handle(try wire(cancel), allowed: true, chunkBytes: 16_384).replies.isEmpty)
        XCTAssertEqual(sender.progress?.phase, .cancelled)
        XCTAssertFalse(host.isReceiving)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.deletingLastPathComponent().path))
        XCTAssertEqual(try downloadsContents(), [])
        // A chunk still in flight when the cancel crossed is dropped silently.
        let late: [String: Any] = ["type": FileTransferWire.chunk, "id": "c", "seq": 2, "offset": 32_768, "data": "AAAA"]
        XCTAssertTrue(host.handle(late, allowed: true, chunkBytes: 16_384).replies.isEmpty)
        XCTAssertEqual(try downloadsContents(), [])
    }

    func testDisconnectResetDeletesPartial() throws {
        let (file, _) = try source(100_000)
        let sender = FileTransferSender(), host = FileTransferHost(destination: { self.downloads })
        try pump(sender, host, first: try sender.start(file: file, name: "photo.jpg", id: "d"), stopAfterChunks: 1)
        let folder = try XCTUnwrap(host.partialFileURL).deletingLastPathComponent()
        host.reset()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try downloadsContents(), [])
        XCTAssertNotNil(sender.fail("gone"))
        XCTAssertEqual(sender.progress?.phase, .failed("gone"))
    }

    func testReceivingIsOptInAndAnIdlePartialDoesNotBlockRetry() throws {
        let domain = "SideExtend.FileTransferTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        XCTAssertFalse(FileTransferWire.macAllows(defaults))
        defaults.set(true, forKey: FileTransferWire.macEnabledKey)
        XCTAssertTrue(FileTransferWire.macAllows(defaults))

        let host = FileTransferHost(destination: { self.downloads })
        let offer: [String: Any] = ["type": FileTransferWire.offer, "id": "first", "name": "a", "size": 10]
        let chunk = FileTransferWire.localChunkBytes
        XCTAssertEqual(host.handle(offer, allowed: true, chunkBytes: chunk).replies.first?["type"] as? String,
                       FileTransferWire.accept)
        let partial = try XCTUnwrap(host.partialFileURL)
        let now = ProcessInfo.processInfo.systemUptime
        XCTAssertTrue(host.expireIfIdle(now: now + 5).replies.isEmpty)
        XCTAssertEqual(host.expireIfIdle(now: now + 31).replies.first?["reason"] as? String, "expired")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertEqual(host.handle(offer, allowed: true, chunkBytes: chunk).replies.first?["type"] as? String,
                       FileTransferWire.accept)
        host.reset()
    }

    func testDisabledOrOversizedOffersAreRefusedBeforeAnyFileIsCreated() throws {
        let host = FileTransferHost(maxBytes: 1_000, destination: { self.downloads })
        let offer: [String: Any] = ["type": FileTransferWire.offer, "id": "x", "name": "a.txt", "size": 10]
        XCTAssertEqual(host.handle(offer, allowed: false, chunkBytes: 16_384).replies.first?["reason"] as? String, "disabled")
        var big = offer; big["size"] = 1_001
        XCTAssertEqual(host.handle(big, allowed: true, chunkBytes: 16_384).replies.first?["reason"] as? String, "tooLarge")
        var negative = offer; negative["size"] = -1
        XCTAssertEqual(host.handle(negative, allowed: true, chunkBytes: 16_384).replies.first?["reason"] as? String, "invalid")
        XCTAssertFalse(host.isReceiving)
        XCTAssertEqual(try downloadsContents(), [])
    }

    func testDisablingMidTransferStopsAtNextChunk() throws {
        let (file, _) = try source(60_000)
        let sender = FileTransferSender(), host = FileTransferHost(destination: { self.downloads })
        let first = try sender.start(file: file, name: "photo.jpg", id: "off")
        let result = try pump(sender, host, first: first, stopAfterChunks: 1)
        XCTAssertEqual(result.chunks, 1)
        // Re-send the next chunk with admission revoked (setting turned off).
        let accept = host.handle(["type": FileTransferWire.offer, "id": "other", "name": "b", "size": 1], allowed: true, chunkBytes: 16_384)
        XCTAssertEqual(accept.replies.first?["reason"] as? String, "busy")
        let chunk: [String: Any] = ["type": FileTransferWire.chunk, "id": "off", "seq": 1, "offset": 16_384, "data": "AAAA"]
        XCTAssertEqual(host.handle(chunk, allowed: false, chunkBytes: 16_384).replies.first?["reason"] as? String, "disabled")
        XCTAssertFalse(host.isReceiving)
        XCTAssertEqual(try downloadsContents(), [])
    }

    func testOutOfOrderOversizedAndCorruptDataAreDiscarded() throws {
        func started(_ id: String) -> FileTransferHost {
            let host = FileTransferHost(destination: { self.downloads })
            _ = host.handle(["type": FileTransferWire.offer, "id": id, "name": "f.bin", "size": 6], allowed: true, chunkBytes: 4_096)
            XCTAssertTrue(host.isReceiving)
            return host
        }
        let six = Data([1, 2, 3, 4, 5, 6]).base64EncodedString()
        var host = started("seq")
        XCTAssertEqual(host.handle(["type": FileTransferWire.chunk, "id": "seq", "seq": 1, "offset": 0, "data": six],
                                   allowed: true, chunkBytes: 4_096).replies.first?["reason"] as? String, "invalid")
        XCTAssertFalse(host.isReceiving)

        host = started("over")
        let seven = Data([1, 2, 3, 4, 5, 6, 7]).base64EncodedString()
        XCTAssertEqual(host.handle(["type": FileTransferWire.chunk, "id": "over", "seq": 0, "offset": 0, "data": seven],
                                   allowed: true, chunkBytes: 4_096).replies.first?["reason"] as? String, "invalid")

        host = started("hash")
        XCTAssertEqual(host.handle(["type": FileTransferWire.chunk, "id": "hash", "seq": 0, "offset": 0, "data": six],
                                   allowed: true, chunkBytes: 4_096).replies.first?["type"] as? String, FileTransferWire.ack)
        let wrong = SHA256.hash(data: Data([9])).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(host.handle(["type": FileTransferWire.end, "id": "hash", "size": 6, "sha256": wrong],
                                   allowed: true, chunkBytes: 4_096).replies.first?["reason"] as? String, "integrity")
        XCTAssertFalse(host.isReceiving)
        XCTAssertEqual(try downloadsContents(), [])
    }

    func testSenderNeverHasMoreThanOneChunkOutstanding() throws {
        let (file, _) = try source(40_000)
        let sender = FileTransferSender()
        _ = try sender.start(file: file, name: "a", id: "one")
        let first = try XCTUnwrap(sender.receive(["type": FileTransferWire.accept, "id": "one", "chunk": 16_384]))
        XCTAssertEqual(first["seq"] as? Int, 0)
        // A duplicate accept, a stale ack or another id cannot release a second chunk.
        XCTAssertNil(sender.receive(["type": FileTransferWire.accept, "id": "one", "chunk": 16_384]))
        XCTAssertNil(sender.receive(["type": FileTransferWire.ack, "id": "two", "seq": 0, "received": 16_384]))
        XCTAssertNotNil(sender.receive(["type": FileTransferWire.ack, "id": "one", "seq": 0, "received": 16_384]))
        // An ack that skips ahead is a protocol error, not permission to continue.
        XCTAssertEqual(sender.receive(["type": FileTransferWire.ack, "id": "one", "seq": 0, "received": 16_384])?["type"] as? String,
                       FileTransferWire.cancel)
        XCTAssertEqual(sender.progress?.isActive, false)
    }

    func testSafeNamesStayInsideDownloads() {
        XCTAssertEqual(FileTransferName.safe("../../etc/passwd"), "passwd")
        XCTAssertEqual(FileTransferName.safe(".hidden"), "hidden")
        XCTAssertEqual(FileTransferName.safe(".."), FileTransferName.fallback)
        XCTAssertEqual(FileTransferName.safe(""), FileTransferName.fallback)
        XCTAssertEqual(FileTransferName.safe("a:b\u{0}\nc.txt"), "a-bc.txt")
        XCTAssertEqual(FileTransferName.safe("back\\slash.pdf"), "back-slash.pdf")
        let long = FileTransferName.safe(String(repeating: "é", count: 300) + ".pdf")
        XCTAssertLessThanOrEqual(long.utf8.count, FileTransferName.maxUTF8)
        XCTAssertTrue(long.hasSuffix(".pdf"))
        XCTAssertEqual(FileTransferName.candidate("a.tar", attempt: 3), "a 3.tar")
        XCTAssertNil(FileTransferWire.validID("../x"))
        XCTAssertNil(FileTransferWire.validID(String(repeating: "a", count: 65)))
    }

    func testOutboxStagesOnlyBoundedRegularFiles() throws {
        let root = scratch.appendingPathComponent("Outbox", isDirectory: true)
        let (file, data) = try source(2_000, name: "report.pdf")
        let item = try SendToMacOutbox.stage(file, name: "../report.pdf", in: root, now: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(item.name, "report.pdf")
        XCTAssertEqual(SendToMacOutbox.items(in: root), [item])
        XCTAssertEqual(try Data(contentsOf: item.url), data)

        XCTAssertThrowsError(try SendToMacOutbox.stage(scratch, name: "folder", in: root))
        let link = scratch.appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try SendToMacOutbox.stage(link, name: "link.pdf", in: root))
        XCTAssertThrowsError(try SendToMacOutbox.stage(file, name: "big", in: root, maxBytes: 1_999))
        for _ in 1..<SendToMacOutbox.maxItems { _ = try SendToMacOutbox.stage(file, name: "x", in: root) }
        XCTAssertThrowsError(try SendToMacOutbox.stage(file, name: "full", in: root)) {
            XCTAssertEqual($0 as? SendToMacOutbox.Failure, .full)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".") }, [])
        SendToMacOutbox.remove(item.id, in: root)
        XCTAssertEqual(SendToMacOutbox.items(in: root).count, SendToMacOutbox.maxItems - 1)
    }

    /// The real phone receiver sends a file over the paired TLS session to a
    /// Mac peer running the real host, through the shared control outbox.
    func testRealPairedSessionDeliversFileAndCancelClearsPartial() async throws {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPhone", fallbackServiceName: "Files QA")
        let key = SymmetricKey(size: .bits256)
        var port: NWEndpoint.Port?
        let ready = expectation(description: "listener ready")
        try receiver.startPairedStream(key: key, identity: "files", onReady: { port = $0; ready.fulfill() })
        await fulfillment(of: [ready], timeout: 5)

        let mac = FakeMac(host: FileTransferHost(destination: { self.downloads }))
        let hello = expectation(description: "hello")
        mac.onHello = { hello.fulfill() }
        mac.connect(port: try XCTUnwrap(port), key: key, identity: "files")
        await fulfillment(of: [hello], timeout: 5)
        mac.send(["type": WireMessage.welcome, "pv": WireProtocol.version, "min": 1, FileTransferWire.capability: true])

        let offered = expectation(description: "offered")
        let offeredSink = receiver.$macSupportsFileTransfer.sink { if $0 { offered.fulfill() } }
        await fulfillment(of: [offered], timeout: 5)
        offeredSink.cancel()

        let (file, data) = try source(200_000, name: "clip.mov")
        let saved = expectation(description: "saved")
        let savedSink = receiver.$fileTransfer.sink { if case .saved? = $0?.phase { saved.fulfill() } }
        receiver.sendFile(at: file, name: "clip.mov", id: "real-1")
        await fulfillment(of: [saved], timeout: 10)
        savedSink.cancel()
        XCTAssertEqual(receiver.fileTransfer?.id, "real-1")
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("clip.mov")), data)
        XCTAssertLessThanOrEqual(mac.maxChunksBetweenAcks, 1)

        // Cancel after the Mac has a partial: it is deleted, nothing lands in Downloads.
        mac.holdAfterChunks = 2
        let cancelled = expectation(description: "cancelled")
        let cancelSink = receiver.$fileTransfer.sink { if $0?.phase == .cancelled { cancelled.fulfill() } }
        mac.onHeld = { receiver.cancelFileTransfer() }
        receiver.sendFile(at: file, name: "second.mov", id: "real-2")
        await fulfillment(of: [cancelled], timeout: 10)
        cancelSink.cancel()
        let drained = expectation(description: "host idle")
        mac.whenIdle { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(try downloadsContents(), ["clip.mov"])

        mac.cancel()
        let stopped = expectation(description: "stopped"); receiver.stop { stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 5)
    }
}

/// A Mac peer for the integration test: authenticates with the pair key,
/// reads framed phone control messages and answers with the real host.
private final class FakeMac {
    private let queue = DispatchQueue(label: "fake-mac")
    private let host: FileTransferHost
    private var connection: NWConnection?
    private var frames = InputControlFrames()
    private var helloSeen = false
    private var unacked = 0
    private var held = false
    var onHello: (() -> Void)?
    var onHeld: (() -> Void)?
    var holdAfterChunks = Int.max
    private var chunksThisTransfer = 0
    private(set) var maxChunksBetweenAcks = 0

    init(host: FileTransferHost) { self.host = host }

    func connect(port: NWEndpoint.Port, key: SymmetricKey, identity: String) {
        let c = NWConnection(host: "127.0.0.1", port: port, using: PairedTransport.parameters(key: key, identity: identity))
        connection = c
        c.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.receive() }
        }
        c.start(queue: queue)
    }

    func send(_ message: [String: Any]) {
        queue.async {
            guard let payload = try? JSONSerialization.data(withJSONObject: message) else { return }
            var length = UInt32(payload.count).bigEndian
            var frame = Data(bytes: &length, count: 4)
            frame.append(payload)
            self.connection?.send(content: frame, completion: .idempotent)
        }
    }

    func whenIdle(_ body: @escaping () -> Void) {
        queue.async {
            func poll() { self.host.isReceiving ? self.queue.asyncAfter(deadline: .now() + 0.05, execute: poll) : body() }
            poll()
        }
    }

    func cancel() { queue.async { self.connection?.cancel() } }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, let payloads = try? self.frames.append(data) {
                for payload in payloads { self.handle(payload) }
            }
            if error == nil, !complete { self.receive() }
        }
    }

    private func handle(_ payload: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let type = obj["type"] as? String else { return }
        if type == "hello", !helloSeen { helloSeen = true; onHello?() }
        guard type.hasPrefix("file") else { return }
        if type == FileTransferWire.offer { chunksThisTransfer = 0; held = false }
        if type == FileTransferWire.chunk {
            unacked += 1
            maxChunksBetweenAcks = max(maxChunksBetweenAcks, unacked)
            chunksThisTransfer += 1
        }
        let outcome = host.handle(obj, allowed: true, chunkBytes: FileTransferWire.localChunkBytes)
        if type == FileTransferWire.chunk, chunksThisTransfer >= holdAfterChunks, !held {
            held = true
            XCTAssertNotNil(host.partialFileURL)
            onHeld?()
            return   // withhold the ack: the phone is stuck waiting, the user cancels
        }
        for reply in outcome.replies {
            if reply["type"] as? String == FileTransferWire.ack { unacked = 0 }
            send(reply)
        }
    }
}
