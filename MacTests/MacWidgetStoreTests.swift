import XCTest
import CoreGraphics
import ImageIO

/// The real commit logic, with an encoder the test finishes by hand.
@MainActor
final class MacWidgetStoreTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: UserDefaults!
    private var folder: URL!
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    private var pending: [(Data?) -> Void] = []
    private var reloads = 0
    private var store: MacWidgetStore!
    private var frame: CGImage!

    override func setUp() async throws {
        suite = "MacWidgetStoreTests-\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        settings = UserDefaults(suiteName: suite + ".settings")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        settings.set(true, forKey: MacHomeWidgetState.showScreenKey)
        store = MacWidgetStore(defaults: defaults, directory: folder, settings: settings,
                               clock: { [unowned self] in self.time },
                               encode: { [unowned self] _, done in self.pending.append(done) },
                               reload: { [unowned self] in self.reloads += 1 })
        frame = try XCTUnwrap(MacScreenPreview.fixtureImage(width: 64, height: 40))
        store.write(mac("mac-a"))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        settings.removePersistentDomain(forName: suite + ".settings")
        try? FileManager.default.removeItem(at: folder)
    }

    private func mac(_ peer: String) -> MacHomeWidgetState {
        MacHomeWidgetState(peerID: peer, name: peer, token: UUID(), lastSeen: nil, route: nil, screenPreviews: true)
    }

    private var files: [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    /// Starts a capture for `peer` and leaves it encoding.
    private func capture(_ peer: String) throws -> Int {
        let job = try XCTUnwrap(store.begin(sessionMac: peer))
        store.submit(frame, for: job)
        time = time.addingTimeInterval(1)
        return pending.count - 1
    }

    private func finish(_ index: Int, _ bytes: String = "jpeg") { pending[index](Data(bytes.utf8)) }

    func testAJobCommitsThePictureAndItsTimeTogether() throws {
        let captured = time
        finish(try capture("mac-a"))
        XCTAssertEqual(store.stored?.preview, .init(capturedAt: captured))
        XCTAssertEqual(files, [MacHomeWidgetState.previewFileName(for: "mac-a")])
    }

    func testWidgetRefreshUsesOneJobAndKeepsTheOriginalCaptureTime() throws {
        let token = try XCTUnwrap(store.stored?.token)
        XCTAssertEqual(store.beginRefresh(for: "mac-a", token: UUID()), .unavailable)
        guard case let .ready(job) = store.beginRefresh(for: "mac-a", token: token) else {
            return XCTFail("Expected a refresh job")
        }
        XCTAssertEqual(store.beginRefresh(for: "mac-a", token: token), .busy)
        XCTAssertNil(store.begin(sessionMac: "mac-a"), "Skip an automatic frame while refreshing")
        let capturedAt = time.addingTimeInterval(1)
        let jpeg = try XCTUnwrap(MacScreenPreview.jpeg(frame))
        let snapshot = try XCTUnwrap(MacWidgetSnapshot(jpeg: jpeg, capturedAt: capturedAt))
        time = time.addingTimeInterval(5)
        XCTAssertTrue(store.finishRefresh(job, snapshot: snapshot))
        XCTAssertEqual(store.stored?.preview?.capturedAt, capturedAt)
        XCTAssertEqual(store.beginRefresh(for: "mac-a", token: token), .cached)
        time = time.addingTimeInterval(30)
        guard case let .ready(retry) = store.beginRefresh(for: "mac-a", token: token) else {
            return XCTFail("Expected to refresh after expiration")
        }
        XCTAssertFalse(store.finishRefresh(retry), "A failed refresh leaves the last picture untouched")
        XCTAssertEqual(store.stored?.preview?.capturedAt, capturedAt)
        let file = folder.appendingPathComponent(MacHomeWidgetState.previewFileName(for: "mac-a"))
        XCTAssertEqual(try Data(contentsOf: file), jpeg)
    }

    func testSwitchingMacsDropsRefreshAndOffDoesNotPermitAnotherJob() throws {
        let token = try XCTUnwrap(store.stored?.token)
        guard case let .ready(job) = store.beginRefresh(for: "mac-a", token: token) else {
            return XCTFail("Expected a refresh job")
        }
        store.write(mac("mac-b"))
        let newToken = try XCTUnwrap(store.stored?.token)
        let jpeg = try XCTUnwrap(MacScreenPreview.jpeg(frame))
        let snapshot = try XCTUnwrap(MacWidgetSnapshot(jpeg: jpeg, capturedAt: time))
        XCTAssertFalse(store.finishRefresh(job, snapshot: snapshot))
        XCTAssertNil(store.stored?.preview)
        settings.set(false, forKey: MacHomeWidgetState.showScreenKey)
        store.setScreenPreviews(false)
        XCTAssertEqual(store.beginRefresh(for: "mac-b", token: newToken), .unavailable)
    }

    func testWidgetSnapshotRejectsOversizedAndInvalidImages() throws {
        let oversized = try XCTUnwrap(MacScreenPreview.fixtureImage(width: 641, height: 40))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, oversized, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertNil(MacWidgetSnapshot(jpeg: data as Data, capturedAt: time), "A small compressed file can exceed the pixel limit")
        XCTAssertNil(MacWidgetSnapshot(jpeg: Data(count: MacWidgetSnapshot.maxBytes + 1), capturedAt: time))
        XCTAssertNil(MacWidgetSnapshot(jpeg: Data("not a JPEG".utf8), capturedAt: time))
    }

    func testNoFrameIsAskedForWithoutOptInOrForAnotherMac() {
        XCTAssertNil(store.begin(sessionMac: "mac-b"), "The session is with a Mac the widgets do not show")
        XCTAssertNil(store.begin(sessionMac: nil), "No Control Desktop session")
        settings.set(false, forKey: MacHomeWidgetState.showScreenKey)
        var asked = false
        XCTAssertNil(store.begin(sessionMac: { asked = true; return "mac-a" }()))
        XCTAssertFalse(asked, "With the setting off the session is not even looked at")
    }

    func testTurningTheSettingOffWhileEncodingWritesNothing() throws {
        let job = try capture("mac-a")
        settings.set(false, forKey: MacHomeWidgetState.showScreenKey)
        store.setScreenPreviews(false)
        finish(job)
        XCTAssertEqual(files, [])
        XCTAssertNil(store.stored?.preview)
    }

    func testOffThenOnAgainStillDropsTheOldJob() throws {
        let job = try capture("mac-a")
        settings.set(false, forKey: MacHomeWidgetState.showScreenKey)
        store.setScreenPreviews(false)
        settings.set(true, forKey: MacHomeWidgetState.showScreenKey)
        store.setScreenPreviews(true)
        finish(job)
        XCTAssertEqual(files, [])
        XCTAssertNil(store.stored?.preview)
    }

    func testTurningOnAgainKeepsTheRunningRefreshButOffDropsIt() throws {
        let token = try XCTUnwrap(store.stored?.token)
        let snapshot = try XCTUnwrap(MacWidgetSnapshot(jpeg: try XCTUnwrap(MacScreenPreview.jpeg(frame)), capturedAt: time))
        guard case let .ready(job) = store.beginRefresh(for: "mac-a", token: token) else {
            return XCTFail("Expected a refresh job")
        }
        let before = store.generation
        store.setScreenPreviews(true)
        XCTAssertEqual(store.generation, before, "Already on: nothing to invalidate")
        XCTAssertTrue(store.finishRefresh(job, snapshot: snapshot))

        time = time.addingTimeInterval(60)
        guard case let .ready(next) = store.beginRefresh(for: "mac-a", token: token) else {
            return XCTFail("Expected a refresh job")
        }
        settings.set(false, forKey: MacHomeWidgetState.showScreenKey)
        store.setScreenPreviews(false)
        settings.set(true, forKey: MacHomeWidgetState.showScreenKey)
        store.setScreenPreviews(true)
        let later = try XCTUnwrap(MacWidgetSnapshot(jpeg: try XCTUnwrap(MacScreenPreview.jpeg(frame)), capturedAt: time))
        guard case let .ready(fresh) = store.beginRefresh(for: "mac-a", token: token) else {
            return XCTFail("Opting in again should allow an immediate refresh")
        }
        XCTAssertFalse(store.finishRefresh(next, snapshot: later), "A refresh from before an opt-out never lands")
        XCTAssertNil(store.stored?.preview)
        XCTAssertEqual(files, [])
        XCTAssertTrue(store.finishRefresh(fresh, snapshot: later))
    }

    func testSwitchingMacsWhileEncodingNeverShowsTheOldMacsPicture() throws {
        let job = try capture("mac-a")
        store.write(mac("mac-b"))
        finish(job)
        XCTAssertEqual(files, [])
        XCTAssertEqual(store.stored?.peerID, "mac-b")
        XCTAssertNil(store.stored?.preview)
        XCTAssertNil(MacScreenPreview.picture(for: store.stored, in: folder))
    }

    func testSwitchingAwayAndBackStillDropsTheFirstJob() throws {
        let job = try capture("mac-a")
        store.write(mac("mac-b"))
        store.write(mac("mac-a"))
        finish(job)
        XCTAssertEqual(files, [])
        XCTAssertNil(store.stored?.preview)
    }

    func testForgettingTheMacWhileEncodingWritesNothing() throws {
        let job = try capture("mac-a")
        store.keep(onlyMacs: ["mac-b"])
        XCTAssertNil(store.stored)
        finish(job)
        XCTAssertEqual(files, [])
        XCTAssertNil(store.stored)
    }

    func testANewerCaptureWinsWhenJobsFinishOutOfOrder() throws {
        let older = try capture("mac-a")
        let newerTime = time
        let newer = try capture("mac-a")
        finish(newer, "newer")
        finish(older, "older")
        XCTAssertEqual(store.stored?.preview, .init(capturedAt: newerTime))
        let file = folder.appendingPathComponent(MacHomeWidgetState.previewFileName(for: "mac-a"))
        XCTAssertEqual(try Data(contentsOf: file), Data("newer".utf8))
    }

    func testDeletePathsBumpTheGenerationAndRemoveThePicture() throws {
        finish(try capture("mac-a"))
        XCTAssertEqual(files.count, 1)
        let before = store.generation
        store.setScreenPreviews(false)
        XCTAssertGreaterThan(store.generation, before)
        XCTAssertEqual(files, [], "Off deletes every picture")

        settings.set(true, forKey: MacHomeWidgetState.showScreenKey)
        store.setScreenPreviews(true)
        finish(try capture("mac-a"))
        let beforeForget = store.generation
        store.keep(onlyMacs: [])
        XCTAssertGreaterThan(store.generation, beforeForget)
        XCTAssertEqual(files, [], "Forget deletes the picture and the state")
        XCTAssertNil(store.stored)
    }
}
