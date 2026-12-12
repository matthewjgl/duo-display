import XCTest
import SwiftUI

@MainActor final class PhoneHomeStudioTests: XCTestCase {
    func testLayoutIDsAreStableAndUnknownValuesFallBackToStudio() {
        XCTAssertEqual(PhoneHomeLayout.allCases.map(\.rawValue), ["studio", "classic"])
        XCTAssertEqual(PhoneHomeLayout.defaultsKey, "sideextend.home.layout")
        XCTAssertEqual(PhoneHomeLayout(stored: nil), .studio)
        XCTAssertEqual(PhoneHomeLayout(stored: ""), .studio)
        XCTAssertEqual(PhoneHomeLayout(stored: "classic"), .classic)
        XCTAssertEqual(PhoneHomeLayout(stored: "studio"), .studio)
        XCTAssertEqual(PhoneHomeLayout(stored: "retired-testflight-layout"), .studio)
    }

    private func expect(_ home: PhoneHomeSnapshot, _ text: String, _ tone: PhoneHomeStudioStatus.Tone,
                        line: UInt = #line) {
        let status = PhoneHomeStudioStatus(home)
        XCTAssertEqual(status.text, text, line: line)
        XCTAssertEqual(status.tone, tone, line: line)
    }

    func testStatusKeepsReachabilitySeparateFromTheSession() {
        let mac = PhoneHomeSnapshot.Mac(name: "Mac", presence: .online, latencyMs: 23.4)
        var home = PhoneHomeSnapshot(mac: mac, ready: [.wifi, .remoteAccess])
        expect(home, "Online · Wi-Fi / LAN", .online)
        XCTAssertEqual(PhoneHomeStudioStatus.latency(home), "23 ms")

        home.ready = [.remoteAccess]
        XCTAssertEqual(PhoneHomeStudioStatus(home).text, "Online · Remote Access")
        home.ready = [.secondDisplay]
        XCTAssertEqual(PhoneHomeStudioStatus(home).text, "Online")

        home.session = .connecting(.usb)
        expect(home, "Connecting · Wired / USB", .connecting)
        home.session = .connected(.wifi)
        expect(home, "Connected · Wi-Fi / LAN", .connected)
        home.session = .connected(nil)
        XCTAssertEqual(PhoneHomeStudioStatus(home).text, "Connected")

        home.session = nil
        home.mac?.presence = .checking
        XCTAssertEqual(PhoneHomeStudioStatus(home).tone, .checking)
        home.mac?.presence = .offline
        expect(home, "Offline", .offline)
        XCTAssertNil(PhoneHomeStudioStatus.latency(home), "An offline Mac shows no latency")
        home.mac?.presence = .online
        home.mac?.latencyMs = nil
        XCTAssertNil(PhoneHomeStudioStatus.latency(home), "Latency appears only once measured")
    }

    func testCaptionMarksStalePicturesAndDatesOlderOnes() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 16))!
        let earlier = now.addingTimeInterval(-25 * 60)
        let time = earlier.formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(PhoneHomeScreenPreview.caption(capturedAt: earlier, stale: false, now: now, calendar: calendar),
                       "Updated \(time)")
        XCTAssertEqual(PhoneHomeScreenPreview.caption(capturedAt: earlier, stale: true, now: now, calendar: calendar),
                       "Last updated \(time)")
        let yesterday = now.addingTimeInterval(-26 * 3600)
        XCTAssertEqual(PhoneHomeScreenPreview.caption(capturedAt: yesterday, stale: true, now: now, calendar: calendar),
                       "Last updated \(yesterday.formatted(date: .abbreviated, time: .shortened))")
    }

    func testFailureKindsHaveShortHeadlinesAndMacMessagesStayDeclined() {
        XCTAssertEqual(MacWidgetSnapshot.Failure("Wake and unlock your Mac.").kind, .declined)
        XCTAssertEqual(MacWidgetSnapshot.Failure.Kind.unreachable.headline, "Not reachable")
        XCTAssertEqual(MacWidgetSnapshot.Failure.Kind.timedOut.headline, "Timed out")
        XCTAssertEqual(MacWidgetSnapshot.Failure.Kind.unsupported.headline, "Update Mac app")
        XCTAssertEqual(MacWidgetSnapshot.Failure.Kind.previewsOff.headline, "Previews off")
        for kind in [MacWidgetSnapshot.Failure.Kind.previewsOff, .notSelected, .privacyScreen, .changed, .unreachable,
                     .timedOut, .unsupported, .declined, .failed] {
            XCTAssertLessThanOrEqual(kind.headline.count, 20, "\(kind) headline fits a badge")
        }
    }

    func testAMacWithSnapshotsOffGetsTheStepsOnTheMac() {
        // The Mac's own reply, from `RemoteAccessHost.widgetSnapshotUnavailable`.
        let off = MacWidgetSnapshot.Failure("On your Mac, turn on Remote Control and Allow widget snapshots in SideExtend.")
        XCTAssertTrue(off.isOffOnMac)
        XCTAssertEqual(off.kind, .declined, "The wire kind stays declined for the transport checks")
        XCTAssertEqual(off.studioHeadline, "Off on Mac")
        XCTAssertTrue(off.studioMessage.contains("choose Remote Control"))
        XCTAssertTrue(off.studioMessage.contains("Allow widget snapshots"))

        let locked = MacWidgetSnapshot.Failure("Wake and unlock your Mac before refreshing the widget preview.")
        XCTAssertFalse(locked.isOffOnMac)
        XCTAssertEqual(locked.studioHeadline, "Unavailable on Mac")
        XCTAssertEqual(locked.studioMessage, locked.message)
        let previewsOff = MacWidgetSnapshot.Failure("Turn on Allow widget snapshots", kind: .previewsOff)
        XCTAssertFalse(previewsOff.isOffOnMac, "Only the Mac's own decline counts")
    }

    func testTurningOnSaysWhereThePictureStaysAndHowToDeleteIt() {
        let message = PhoneHomeScreenPreview.optInMessage(macName: "Studio Mac")
        XCTAssertTrue(message.contains("Studio Mac"))
        XCTAssertTrue(message.contains("on this device"))
        XCTAssertTrue(message.contains("on Home and in your widgets"))
        XCTAssertTrue(message.contains("turn off Show Mac screen previews in Settings"))
    }

    // MARK: Snapshot store

    private var folder: URL!
    private var defaults: UserDefaults!
    private var settings: UserDefaults!
    private var suites: [String] = []

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("studio-\(UUID().uuidString)")
        let a = "studio-tests-\(UUID().uuidString)", b = "studio-tests-\(UUID().uuidString)"
        suites = [a, b]
        defaults = UserDefaults(suiteName: a)
        settings = UserDefaults(suiteName: b)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    private func makeStore(now: @escaping () -> Date = Date.init) -> MacWidgetStore {
        settings.set(true, forKey: MacHomeWidgetState.showScreenKey)
        return MacWidgetStore(defaults: defaults, directory: folder, settings: settings, clock: now, reload: {})
    }

    private func select(_ peer: String, in store: MacWidgetStore) {
        store.write(MacHomeWidgetState.next(after: store.stored, macID: peer, name: peer, checks: [:],
                                            relaySetUp: false, screenPreviews: store.screenPreviewsOn))
    }

    private func jpeg() throws -> Data {
        try XCTUnwrap(MacScreenPreview.fixtureImage().flatMap(MacScreenPreview.jpeg))
    }

    private func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    func testPictureBelongsOnlyToItsMacAndSwitchingMacsDeletesIt() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = makeStore { clock }
        select("mac-a", in: store)
        let job = try XCTUnwrap(store.begin(sessionMac: "mac-a"))
        XCTAssertTrue(store.commit(try jpeg(), for: job))
        XCTAssertNotNil(store.picture(for: "mac-a"))
        XCTAssertNil(store.picture(for: "mac-b"), "Another Mac never gets mac-a's picture")
        XCTAssertNil(store.picture(for: nil))

        clock += 60
        select("mac-b", in: store)
        XCTAssertNil(store.picture(for: "mac-b"), "A newly selected Mac starts with no picture")
        XCTAssertNil(store.picture(for: "mac-a"))
        XCTAssertEqual(files(), [], "Switching Macs deletes the previous picture")

        XCTAssertFalse(store.commit(try jpeg(), for: job), "A job for the previous Mac cannot land after a switch")
        XCTAssertNil(store.picture(for: "mac-b"))
    }

    func testForgettingTheMacClearsItsPicture() throws {
        let store = makeStore()
        select("mac-a", in: store)
        XCTAssertTrue(store.commit(try jpeg(), for: try XCTUnwrap(store.begin(sessionMac: "mac-a"))))
        XCTAssertEqual(files().count, 1)
        store.keep(onlyMacs: ["mac-other"])
        XCTAssertNil(store.stored)
        XCTAssertNil(store.picture(for: "mac-a"))
        XCTAssertEqual(files(), [])
    }

    func testTurningPreviewsOffDeletesThePictureAndRefusesRefresh() throws {
        let store = makeStore()
        select("mac-a", in: store)
        XCTAssertTrue(store.commit(try jpeg(), for: try XCTUnwrap(store.begin(sessionMac: "mac-a"))))
        settings.set(false, forKey: MacHomeWidgetState.showScreenKey)
        store.setScreenPreviews(false)
        XCTAssertNil(store.picture(for: "mac-a"))
        XCTAssertEqual(files(), [])
        let state = try XCTUnwrap(store.stored)
        XCTAssertEqual(store.beginRefresh(for: "mac-a", token: state.token), .unavailable)
    }

    func testRefreshAllowsOneRequestAndChangesThePictureOnlyOnSuccess() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = makeStore { clock }
        select("mac-a", in: store)
        XCTAssertTrue(store.commit(try jpeg(), for: try XCTUnwrap(store.begin(sessionMac: "mac-a"))))
        let first = try XCTUnwrap(store.picture(for: "mac-a")).capturedAt
        let token = try XCTUnwrap(store.stored).token

        clock += 10
        XCTAssertEqual(store.beginRefresh(for: "mac-a", token: token), .cached, "A picture under 30 s old is current")
        XCTAssertEqual(store.beginRefresh(for: "mac-b", token: token), .unavailable)

        clock += 60
        guard case .ready(let job) = store.beginRefresh(for: "mac-a", token: token) else { return XCTFail("expected a job") }
        XCTAssertEqual(store.beginRefresh(for: "mac-a", token: token), .busy, "No duplicate request while one runs")
        XCTAssertFalse(store.finishRefresh(job), "A failed refresh stores nothing")
        XCTAssertEqual(store.picture(for: "mac-a")?.capturedAt, first, "The last picture and its time stay")

        clock += 60
        guard case .ready(let next) = store.beginRefresh(for: "mac-a", token: token) else { return XCTFail("expected a job") }
        let snapshot = try XCTUnwrap(MacWidgetSnapshot(jpeg: try jpeg(), capturedAt: clock))
        XCTAssertTrue(store.finishRefresh(next, snapshot: snapshot))
        XCTAssertEqual(store.picture(for: "mac-a")?.capturedAt, clock)
    }

    func testTurningOnFromHomeAllowsOneRefreshForTheSelectedMac() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = makeStore { clock }
        settings.set(false, forKey: MacHomeWidgetState.showScreenKey)
        select("mac-a", in: store)
        let token = try XCTUnwrap(store.stored).token
        XCTAssertEqual(store.beginRefresh(for: "mac-a", token: token), .unavailable, "Off shares nothing")

        settings.set(true, forKey: MacHomeWidgetState.showScreenKey)
        store.setScreenPreviews(true)
        guard case .ready(let job) = store.beginRefresh(for: "mac-a", token: token) else { return XCTFail("expected a job") }
        store.setScreenPreviews(true)
        clock += 1
        let snapshot = try XCTUnwrap(MacWidgetSnapshot(jpeg: try jpeg(), capturedAt: clock))
        XCTAssertTrue(store.finishRefresh(job, snapshot: snapshot), "Settings repeating the change keeps Home's refresh")
        XCTAssertEqual(store.picture(for: "mac-a")?.capturedAt, clock)
        XCTAssertNil(store.picture(for: "mac-b"))
    }

    func testRefreshForAMacThatIsNoLongerSelectedIsDropped() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = makeStore { clock }
        select("mac-a", in: store)
        let token = try XCTUnwrap(store.stored).token
        guard case .ready(let job) = store.beginRefresh(for: "mac-a", token: token) else { return XCTFail("expected a job") }
        clock += 5
        select("mac-b", in: store)
        let snapshot = try XCTUnwrap(MacWidgetSnapshot(jpeg: try jpeg(), capturedAt: clock))
        XCTAssertFalse(store.finishRefresh(job, snapshot: snapshot))
        XCTAssertNil(store.picture(for: "mac-b"))
        XCTAssertEqual(files(), [])
    }
}
