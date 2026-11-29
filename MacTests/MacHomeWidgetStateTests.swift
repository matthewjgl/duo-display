import XCTest
import CoreGraphics
import ImageIO

final class MacHomeWidgetStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func state(_ peer: String = "paired", wifi: MacHomeWidgetState.Check? = nil,
                       relay: MacHomeWidgetState.Check? = nil, relaySetUp: Bool? = true,
                       preview: MacHomeWidgetState.Preview? = nil) -> MacHomeWidgetState {
        MacHomeWidgetState(peerID: peer, name: "Studio", token: UUID(), lastSeen: nil, route: nil,
                           wifi: wifi, relay: relay, relaySetUp: relaySetUp, screenPreviews: preview != nil, preview: preview)
    }

    // MARK: Stored value

    func testFirstReleaseValueStillDecodesAndReadsItsSighting() throws {
        let suite = "SideExtendWidgetTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let token = UUID()
        let seen = now.addingTimeInterval(-60)
        let v1 = #"{"peerID":"paired","name":"Studio","token":"\#(token.uuidString)","lastSeen":\#(seen.timeIntervalSinceReferenceDate),"route":"wifi"}"#
        defaults.set(Data(v1.utf8), forKey: "sideextend.widget.mac.v1")
        let stored = try XCTUnwrap(MacHomeWidgetState.load(from: defaults))
        XCTAssertEqual(stored.token, token)
        XCTAssertNil(stored.preview)
        XCTAssertNil(stored.previewFileName)
        XCTAssertEqual(stored.reading(.wifi, at: now), .ready(checked: seen))
        XCTAssertEqual(stored.reading(.awayFromHome, at: now), .notChecked)
        XCTAssertEqual(stored.status(at: now), .ready(checked: seen))
        XCTAssertEqual(stored.url(.connectBest).absoluteString, "sideextend-widget://connect/\(token.uuidString)",
                       "Already placed widgets keep their Connect link")
    }

    func testStateRoundTripsAndCanBeCleared() throws {
        let suite = "SideExtendWidgetTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mac = state(wifi: .init(ready: false, at: now), relay: .init(ready: true, at: now), preview: .init(capturedAt: now))
        MacHomeWidgetState.save(mac, to: defaults)
        XCTAssertEqual(MacHomeWidgetState.load(from: defaults), mac)
        MacHomeWidgetState.save(nil, to: defaults)
        XCTAssertNil(MacHomeWidgetState.load(from: defaults))
    }

    // MARK: Readings

    func testRouteReadingsExpireAndUSBIsNeverReady() {
        let mac = state(wifi: .init(ready: true, at: now), relay: .init(ready: false, at: now))
        XCTAssertEqual(mac.reading(.wifi, at: now.addingTimeInterval(299)), .ready(checked: now))
        XCTAssertEqual(mac.reading(.wifi, at: now.addingTimeInterval(300)), .stale)
        XCTAssertEqual(mac.reading(.wifi, at: now.addingTimeInterval(-1)), .stale, "A check from the future is not trusted")
        XCTAssertEqual(mac.reading(.awayFromHome, at: now), .notReady(checked: now))
        XCTAssertEqual(mac.reading(.usb, at: now), .checksOnTap)
        XCTAssertEqual(state(relay: .init(ready: true, at: now), relaySetUp: false).reading(.awayFromHome, at: now), .notSetUp)
        XCTAssertEqual(state().reading(.wifi, at: now), .notChecked)
    }

    func testMacStatusPrefersAnyFreshReadyRoute() {
        let later = now.addingTimeInterval(30)
        XCTAssertEqual(state(wifi: .init(ready: false, at: later), relay: .init(ready: true, at: now)).status(at: later),
                       .ready(checked: now))
        XCTAssertEqual(state(wifi: .init(ready: false, at: now), relay: .init(ready: false, at: later)).status(at: later),
                       .offline(checked: later))
        XCTAssertEqual(state(wifi: .init(ready: true, at: now)).status(at: now.addingTimeInterval(301)), .stale)
        XCTAssertEqual(state().status(at: now), .notChecked)
    }

    func testTimelineHasAnEntryAtEachFreshnessBoundaryAndMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let mac = state(wifi: .init(ready: true, at: now.addingTimeInterval(-100)), relay: .init(ready: false, at: now.addingTimeInterval(-400)))
        XCTAssertEqual(MacHomeWidgetState.timelineDates(for: mac, from: now, calendar: calendar),
                       [now, now.addingTimeInterval(200)], "The expired relay check adds nothing")
        let withPicture = state(wifi: .init(ready: true, at: now), preview: .init(capturedAt: now))
        let midnight = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)))
        XCTAssertEqual(MacHomeWidgetState.timelineDates(for: withPicture, from: now, calendar: calendar),
                       [now, now.addingTimeInterval(MacHomeWidgetState.freshness), midnight].sorted())
        XCTAssertEqual(MacHomeWidgetState.timelineDates(for: nil, from: now), [now])
    }

    func testScreenTimeComesFromTheEntryDateNotTheClock() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US")
        let captured = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 10, minute: 42)))
        let sameDay = captured.addingTimeInterval(3 * 3600)
        let nextDay = captured.addingTimeInterval(20 * 3600)
        XCTAssertEqual(MacWidgetText.screenTime(captured, now: sameDay, calendar: calendar, locale: locale)
                        .replacingOccurrences(of: "\u{202F}", with: " "), "10:42 AM")
        XCTAssertEqual(MacWidgetText.screenTime(captured, now: nextDay, calendar: calendar, locale: locale), "Nov 28")
    }

    // MARK: Writing

    func testNextStateThrottlesSameResultsAndWritesChangesAtOnce() throws {
        let first = try XCTUnwrap(MacHomeWidgetState.next(after: nil, macID: "paired", name: "Studio",
                                                         checks: [.wifi: .init(ready: true, at: now)],
                                                         relaySetUp: false, screenPreviews: false))
        XCTAssertEqual(first.wifi, .init(ready: true, at: now))
        let soon = now.addingTimeInterval(30)
        let same = MacHomeWidgetState.next(after: first, macID: "paired", name: "Studio",
                                           checks: [.wifi: .init(ready: true, at: soon)], relaySetUp: false, screenPreviews: false)
        XCTAssertEqual(same, first, "A repeat of the same result inside two minutes is not rewritten")
        let changed = try XCTUnwrap(MacHomeWidgetState.next(after: first, macID: "paired", name: "Studio",
                                                           checks: [.wifi: .init(ready: false, at: soon)],
                                                           relaySetUp: false, screenPreviews: false))
        XCTAssertEqual(changed.wifi, .init(ready: false, at: soon))
        XCTAssertEqual(changed.token, first.token)
        let relayLater = try XCTUnwrap(MacHomeWidgetState.next(after: first, macID: "paired", name: "Studio",
                                                              checks: [.relay: .init(ready: true, at: soon)],
                                                              relaySetUp: true, screenPreviews: false))
        XCTAssertEqual(relayLater.wifi, first.wifi, "A newer relay check never erases the Wi-Fi reading")
        XCTAssertEqual(relayLater.reading(.wifi, at: soon), .ready(checked: now))
    }

    func testSwitchingMacsDropsThePreviousPictureInTheSameWrite() throws {
        var current = state("mac-a", wifi: .init(ready: true, at: now), preview: .init(capturedAt: now))
        current.screenPreviews = true
        let kept = try XCTUnwrap(MacHomeWidgetState.next(after: current, macID: "mac-a", name: "Studio", checks: [:],
                                                        relaySetUp: true, screenPreviews: true))
        XCTAssertEqual(kept.preview, current.preview)
        XCTAssertEqual(kept.previewFileName, MacHomeWidgetState.previewFileName(for: "mac-a"))
        let switched = try XCTUnwrap(MacHomeWidgetState.next(after: current, macID: "mac-b", name: "Laptop", checks: [:],
                                                            relaySetUp: true, screenPreviews: true, newToken: { UUID() }))
        XCTAssertEqual(switched.peerID, "mac-b")
        XCTAssertNil(switched.preview)
        XCTAssertNil(switched.previewFileName)
        XCTAssertNil(switched.wifi)
        XCTAssertNotEqual(switched.token, current.token)
        let off = try XCTUnwrap(MacHomeWidgetState.next(after: current, macID: "mac-a", name: "Studio", checks: [:],
                                                       relaySetUp: true, screenPreviews: false))
        XCTAssertNil(off.preview, "Turning the setting off clears the picture")
        XCTAssertNil(MacHomeWidgetState.next(after: current, macID: nil, name: "", checks: [:], relaySetUp: false, screenPreviews: true),
                     "No selected Mac, for example after forgetting it, clears the state")
    }

    // MARK: Actions

    func testEveryActionURLRoundTripsOnlyForItsTokenAndMac() throws {
        let mac = state()
        let other = state()
        for action in MacWidgetAction.all {
            let url = mac.url(action)
            XCTAssertEqual(mac.action(for: url, selectedPeer: "paired"), action, url.absoluteString)
            XCTAssertNil(mac.action(for: url, selectedPeer: "newly selected"), "Another selected Mac rejects \(url)")
            XCTAssertFalse(url.absoluteString.contains(mac.peerID))
            if action != .open {
                XCTAssertNil(other.action(for: url, selectedPeer: "paired"), "Another token rejects \(url)")
            }
        }
        XCTAssertEqual(Set(MacWidgetAction.all.map { mac.url($0).absoluteString }).count, MacWidgetAction.all.count)
    }

    func testMalformedWidgetURLsDoNothing() throws {
        let mac = state()
        let token = mac.token.uuidString
        for text in ["sideextend-widget://connect/\(token)?host=other",
                     "sideextend-widget://connect/\(token)/",
                     "sideextend-widget://connect/\(token)/bluetooth",
                     "sideextend-widget://connect/\(token.lowercased())",
                     "sideextend-widget://connect/",
                     "sideextend-widget://trackpad",
                     "sideextend-widget://disconnect/\(token)",
                     "sideextend-widget://snapshot/\(token)?host=other",
                     "sideextend-widget://snapshot/\(token)/",
                     "https://connect/\(token)",
                     "sideextend-widget://second-display/\(token)#x"] {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertNil(mac.action(for: url, selectedPeer: "paired"), text)
        }
    }

    // MARK: Connect

    /// Runs the decision the way the app does: every 100 ms from the tap, with
    /// LAN proof arriving at `lanAt` seconds if ever, until it picks a route.
    private func connect(cable: Bool = false, charging: Bool = false, lanAt: TimeInterval? = nil, lan: MacHomeWidgetState.LANProof = .positive,
                         wifi: MacHomeWidgetState.Reading = .notChecked, relay: Bool = true,
                         phone: MacHomeWidgetState.PhonePath = .unknown) -> (route: DesktopConnectionRoute, after: TimeInterval) {
        for step in 0...40 {
            let elapsed = Double(step) / 10
            let proof = lanAt.map { elapsed >= $0 ? lan : .unknown } ?? .unknown
            if case .route(let route) = MacHomeWidgetState.connectBest(elapsed: elapsed, cableVerified: cable, mayHaveCable: charging,
                                                                       lanProof: proof, wifi: wifi, relayConfigured: relay, phone: phone) {
                return (route, elapsed)
            }
        }
        XCTFail("Connect never decided")
        return (.usb, .infinity)
    }

    func testConnectUsesTheCableFirstAndWaitsForItOnlyWhileCharging() {
        XCTAssertEqual(connect(cable: true, lanAt: 0).route, .usb)
        let charging = connect(charging: true, lanAt: 0, phone: .local)
        XCTAssertEqual(charging.route, .wifi)
        XCTAssertEqual(charging.after, MacHomeWidgetState.cableProofWait, accuracy: 0.05, "A possible cable gets its window first")
        XCTAssertEqual(connect(lanAt: 0, phone: .local).after, 0, "Not charging: no cable wait")
    }

    func testColdLaunchWaitsForALANAnswerThatArrivesInTime() {
        let fresh = MacHomeWidgetState.Reading.ready(checked: now)
        let result = connect(lanAt: 0.6, wifi: fresh, phone: .local)
        XCTAssertEqual(result.route, .wifi)
        XCTAssertEqual(result.after, 0.6, accuracy: 0.05)
    }

    func testColdLaunchGoesAwayFromHomeWhenNoLANAnswerComes() {
        let result = connect(lanAt: nil, wifi: .ready(checked: now), phone: .local)
        XCTAssertEqual(result.route, .awayFromHome)
        XCTAssertEqual(result.after, MacHomeWidgetState.lanProofWait, accuracy: 0.05)
        XCTAssertEqual(connect(lanAt: 0.3, lan: .negative, phone: .local).route, .awayFromHome, "The Mac is not on this network")
    }

    func testCellularOnlyGoesAwayFromHomeWithoutWaiting() {
        let result = connect(lanAt: nil, wifi: .ready(checked: now), phone: .cellularOnly)
        XCTAssertEqual(result.route, .awayFromHome)
        XCTAssertEqual(result.after, 0)
    }

    func testANewerRelayCheckDoesNotEraseAFreshWiFiReading() throws {
        let mac = state(wifi: .init(ready: true, at: now), relay: .init(ready: true, at: now.addingTimeInterval(60)))
        let wifi = mac.reading(.wifi, at: now.addingTimeInterval(90))
        XCTAssertEqual(wifi, .ready(checked: now))
        XCTAssertEqual(MacHomeWidgetState.connectBest(elapsed: 0, cableVerified: false, mayHaveCable: false, lanProof: .unknown,
                                                      wifi: wifi, relayConfigured: true, phone: .local), .wait,
                       "Wi-Fi stays a candidate while the LAN answer is pending")
        XCTAssertEqual(connect(lanAt: 0.4, wifi: wifi, phone: .local).route, .wifi)
    }

    func testAFreshFailedWiFiCheckOutranksAnOlderSighting() throws {
        var mac = state(wifi: .init(ready: false, at: now))
        mac.lastSeen = now.addingTimeInterval(-60)
        mac.route = .wifi
        let wifi = mac.reading(.wifi, at: now.addingTimeInterval(10))
        XCTAssertEqual(wifi, .notReady(checked: now), "The per-route reading wins over the first release's sighting")
        let result = connect(lanAt: nil, wifi: wifi, phone: .local)
        XCTAssertEqual(result.route, .awayFromHome)
        XCTAssertEqual(result.after, 0, "A known Wi-Fi failure does not wait")
        XCTAssertEqual(connect(lanAt: 0, wifi: wifi, phone: .local).route, .wifi, "A current LAN answer still wins")
    }

    func testAStaleWiFiReadingWaitsForTheLANThenGoesAwayFromHome() {
        // Rule 4: no answer yet, so wait up to the LAN window; rule 5: the
        // window ends without one, so Away from Home.
        let result = connect(lanAt: nil, wifi: .stale, phone: .local)
        XCTAssertEqual(result.route, .awayFromHome)
        XCTAssertEqual(result.after, MacHomeWidgetState.lanProofWait, accuracy: 0.05)
    }

    func testWithoutARelayConnectAlwaysUsesWiFi() {
        for wifi in [MacHomeWidgetState.Reading.notReady(checked: now), .stale, .notChecked, .ready(checked: now)] {
            for phone in [MacHomeWidgetState.PhonePath.unknown, .local, .cellularOnly] {
                XCTAssertEqual(connect(lanAt: nil, lan: .negative, wifi: wifi, relay: false, phone: phone).route, .wifi)
                XCTAssertEqual(connect(lanAt: nil, wifi: wifi, relay: false, phone: phone).after, 0)
            }
        }
    }

    func testAFirstReleaseStateRoutesFromItsSighting() throws {
        let v1 = MacHomeWidgetState(peerID: "paired", name: "Studio", token: UUID(), lastSeen: now, route: .wifi)
        XCTAssertEqual(v1.reading(.wifi, at: now.addingTimeInterval(30)), .ready(checked: now))
        XCTAssertEqual(connect(lanAt: 0.2, wifi: v1.reading(.wifi, at: now), phone: .local).route, .wifi)
        let viaRelay = MacHomeWidgetState(peerID: "paired", name: "Studio", token: UUID(), lastSeen: now, route: .relay)
        XCTAssertEqual(viaRelay.reading(.wifi, at: now), .notChecked)
        XCTAssertEqual(viaRelay.reading(.awayFromHome, at: now), .ready(checked: now))
    }

    func testExplicitRouteLinksNameExactlyOneRoute() {
        let mac = state(wifi: .init(ready: true, at: now), relay: .init(ready: true, at: now))
        for route in DesktopConnectionRoute.allCases {
            XCTAssertEqual(mac.action(for: mac.url(.connect(route)), selectedPeer: "paired"), .connect(route),
                           "The app hands this straight to the single-route connect; RemoteCoordinatorTests cover its failures")
        }
    }

    // MARK: Quick Action

    func testQuickActionsMapToWidgetActionsThatRoundTrip() {
        let mac = state(wifi: .init(ready: true, at: now), relay: .init(ready: true, at: now))
        let expected: [MacQuickAction: MacWidgetAction] = [.controlDesktop: .connectBest, .secondDisplay: .secondDisplay,
                                                            .trackpad: .trackpad, .awayFromHome: .connect(.awayFromHome)]
        for quick in MacQuickAction.allCases {
            XCTAssertEqual(quick.action, expected[quick])
            let tile = MacWidgetActionTile(quick, state: mac, now: now)
            XCTAssertEqual(mac.action(for: tile.url, selectedPeer: "paired"), quick.action)
            XCTAssertEqual(tile.tone, .ready)
        }
    }

    func testUnavailableModesExplainThemselvesAndStillOpenTheApp() {
        let noRelay = state(wifi: .init(ready: false, at: now), relaySetUp: false)
        let away = MacWidgetActionTile(.awayFromHome, state: noRelay, now: now)
        XCTAssertEqual(away.detail, "Not set up")
        XCTAssertEqual(away.tone, .unavailable)
        XCTAssertEqual(noRelay.action(for: away.url, selectedPeer: "paired"), .connect(.awayFromHome),
                       "The tap opens the app, which shows how to set up Away from Home")
        let trackpad = MacWidgetActionTile(.trackpad, state: noRelay, now: now)
        XCTAssertEqual(trackpad.detail, "Needs Wi-Fi")
        XCTAssertEqual(noRelay.action(for: trackpad.url, selectedPeer: "paired"), .trackpad)
        XCTAssertEqual(MacWidgetActionTile(.trackpad, state: state(), now: now).detail, "Wi-Fi only",
                       "Mac support for Trackpad is unknown until a tap, so the tile stays tappable")
        for quick in MacQuickAction.allCases {
            let unpaired = MacWidgetActionTile(quick, state: nil, now: now)
            XCTAssertEqual(unpaired.detail, "Pair a Mac")
            XCTAssertEqual(unpaired.url, MacHomeWidgetState.openURL)
        }
        let stale = MacWidgetActionTile(.controlDesktop, state: state(wifi: .init(ready: true, at: now)),
                                        now: now.addingTimeInterval(MacHomeWidgetState.freshness))
        XCTAssertEqual(stale.detail, "Check in app")
    }

    // MARK: Lock Screen

    func testLockScreenWidgetsHaveNoImageToShow() {
        let mac = state(wifi: .init(ready: true, at: now), preview: .init(capturedAt: now))
        let summary = MacLockScreenSummary(state: mac, now: now)
        XCTAssertEqual(Mirror(reflecting: summary).children.map(\.label), ["name", "status", "shortStatus", "checked", "tone"])
        let view = LockScreenWidgetView(summary: summary, layout: .rectangular)
        XCTAssertEqual(Mirror(reflecting: view).children.map(\.label), ["summary", "layout"])
        // `is CGImage` on Any always succeeds through CF bridging, so compare types.
        let types = Mirror(reflecting: summary).children.map { String(describing: type(of: $0.value)) }
        XCTAssertEqual(types, ["Optional<String>", "String", "String", "Optional<Date>", "Tone"])
    }

    // MARK: Screen preview files

    func testPreviewFileIsNamedFromThePeerAlone() {
        let a = MacHomeWidgetState.previewFileName(for: "mac-a")
        XCTAssertEqual(a, MacHomeWidgetState.previewFileName(for: "mac-a"))
        XCTAssertNotEqual(a, MacHomeWidgetState.previewFileName(for: "mac-b"))
        XCTAssertFalse(a.contains("mac-a"))
        XCTAssertTrue(a.hasSuffix(".jpg"))
    }

    func testWidgetLoadsOnlyTheStoredMacsPicture() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("widget-previews-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let small = try XCTUnwrap(MacScreenPreview.fixtureImage(width: 320, height: 200))
        let large = try XCTUnwrap(MacScreenPreview.fixtureImage(width: 640, height: 400))
        try MacScreenPreview.write(try XCTUnwrap(MacScreenPreview.jpeg(small)), for: "mac-a", in: folder)
        try MacScreenPreview.write(try XCTUnwrap(MacScreenPreview.jpeg(large)), for: "mac-b", in: folder)
        let b = state("mac-b", preview: .init(capturedAt: now))
        XCTAssertEqual(MacScreenPreview.picture(for: b, in: folder)?.image.width, 640)
        XCTAssertEqual(MacScreenPreview.picture(for: b, in: folder)?.capturedAt, now)
        XCTAssertNil(MacScreenPreview.picture(for: state("mac-b"), in: folder), "No preview in the state, no picture")
        XCTAssertNil(MacScreenPreview.picture(for: state("mac-c", preview: .init(capturedAt: now)), in: folder),
                     "A Mac without its own file never shows another Mac's")
        let excluded = try folder.appendingPathComponent(MacHomeWidgetState.previewFileName(for: "mac-b"))
            .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true)

        MacScreenPreview.prune(folder, keeping: b.previewFileName)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [b.previewFileName])
        MacScreenPreview.prune(folder, keeping: nil)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "Setting off or Mac forgotten: no picture left")
        MacScreenPreview.prune(folder, keeping: nil)
    }

    func testPreviewIsDownscaledToTheLongSideLimit() throws {
        let frame = try XCTUnwrap(MacScreenPreview.fixtureImage(width: 2560, height: 1600))
        let jpeg = try XCTUnwrap(MacScreenPreview.jpeg(frame))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 640)
        XCTAssertEqual(image.height, 400)
        XCTAssertLessThan(jpeg.count, 120_000)
    }
}
