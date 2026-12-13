import Foundation
import XCTest

final class DailyUsageTests: XCTestCase {
    private let day = 20_000

    /// Wall time `seconds` after midnight UTC, `offset` days from `day`.
    private func at(_ seconds: TimeInterval, dayOffset offset: Int = 0) -> Date {
        Date(timeIntervalSince1970: TimeInterval(day + offset) * 86_400 + seconds)
    }

    private func relaunch(_ usage: DailyUsage, now: Date) throws -> DailyUsage {
        let data = try JSONEncoder().encode(usage.record)
        return DailyUsage(record: try JSONDecoder().decode(DailyUsage.Record.self, from: data), now: now)
    }

    func testOpeningAppDoesNotStart24HourWindowUntilFirstFreeConnection() throws {
        var usage = DailyUsage(now: at(10_000))
        XCTAssertEqual(usage.remaining, 600)
        XCTAssertNil(usage.record.windowStart)
        XCTAssertNil(usage.resetDate)

        // Idle updates and relaunches never start or shift a deadline.
        usage.update(now: at(12_000), uptime: 500, counting: false)
        usage = try relaunch(usage, now: at(20_000))
        XCTAssertNil(usage.record.windowStart)
        XCTAssertNil(usage.resetDate)

        // First successful free connection at 20:36 (74_160 s) anchors the 24-hour reset.
        let firstConnect = at(74_160)
        usage.update(now: firstConnect, uptime: 1_000, counting: true)
        XCTAssertEqual(usage.record.windowStart, firstConnect)
        XCTAssertEqual(usage.resetDate, at(74_160, dayOffset: 1))
        XCTAssertEqual(usage.remaining, 600)
    }

    func testReconnectingAndRelaunchingNeverShiftTheActiveDeadline() throws {
        let firstConnect = at(74_160) // 8:36 PM
        let expectedReset = at(74_160, dayOffset: 1) // 8:36 PM next day
        var usage = DailyUsage(now: at(70_000))

        // Session 1: 2 minutes
        usage.update(now: firstConnect, uptime: 100, counting: true)
        usage.update(now: at(74_280), uptime: 220, counting: false)
        XCTAssertEqual(usage.remaining, 480, accuracy: 1e-9)
        XCTAssertEqual(usage.resetDate, expectedReset)

        // Relaunch 3 hours later, reconnect for 1 minute: deadline stays 8:36 PM next day.
        usage = try relaunch(usage, now: at(85_000))
        XCTAssertEqual(usage.resetDate, expectedReset)
        usage.update(now: at(85_100), uptime: 11_000, counting: true)
        usage.update(now: at(85_160), uptime: 11_060, counting: false)
        XCTAssertEqual(usage.remaining, 420, accuracy: 1e-9)
        XCTAssertEqual(usage.resetDate, expectedReset)

        // Cross calendar midnight UTC into next day before 8:36 PM: still same window.
        usage = try relaunch(usage, now: at(3_600, dayOffset: 1))
        XCTAssertEqual(usage.remaining, 420, accuracy: 1e-9)
        XCTAssertEqual(usage.resetDate, expectedReset)

        // One second before 8:36 PM next day: still same window.
        usage.update(now: at(74_159, dayOffset: 1), uptime: 80_000, counting: false)
        XCTAssertEqual(usage.remaining, 420, accuracy: 1e-9)
        XCTAssertEqual(usage.resetDate, expectedReset)

        // Exactly at 8:36 PM next day while idle: full reset, no new window until next connect.
        usage.update(now: expectedReset, uptime: 80_001, counting: false)
        XCTAssertEqual(usage.remaining, 600)
        XCTAssertNil(usage.record.windowStart)
        XCTAssertNil(usage.resetDate)
    }

    func testSameWindowClockChangesDoNotAlterElapsedTime() {
        var usage = DailyUsage(now: at(100))
        usage.update(now: at(100), uptime: 20, counting: true)
        usage.update(now: at(40_000), uptime: 30, counting: true)
        usage.update(now: at(500), uptime: 40, counting: false)
        XCTAssertEqual(usage.remaining, 580)
        XCTAssertEqual(usage.resetDate, at(100, dayOffset: 1))
    }

    func testForwardJumpPast24HoursChargesOnlyTheActiveInterval() {
        var usage = DailyUsage(now: at(300))
        usage.update(now: at(300), uptime: 100, counting: true)
        usage.update(now: at(9_000, dayOffset: 1), uptime: 105, counting: false)
        XCTAssertEqual(usage.remaining, 595)
        XCTAssertEqual(usage.record.windowStart, at(300, dayOffset: 1))
        XCTAssertEqual(usage.resetDate, at(300, dayOffset: 2))
    }

    func testChargesOnlyIntervalsThatStartedWhileCounting() {
        var usage = DailyUsage(now: at(100))
        usage.update(now: at(100), uptime: 1_000, counting: true)
        usage.update(now: at(130), uptime: 1_030, counting: true)   // +30
        usage.update(now: at(150), uptime: 1_050, counting: false)  // +20, then paused
        usage.update(now: at(400), uptime: 1_300, counting: false)  // paused: +0
        usage.update(now: at(500), uptime: 1_400, counting: true)   // resume, +0
        usage.update(now: at(510), uptime: 1_410, counting: false)  // +10
        XCTAssertEqual(usage.remaining, 540, accuracy: 1e-9)
        XCTAssertEqual(usage.resetDate, at(100, dayOffset: 1))
    }

    func testRepeatedUpdatesWithSameUptimeDoNotDoubleCount() {
        var usage = DailyUsage(now: at(0))
        usage.update(now: at(0), uptime: 50, counting: true)
        usage.update(now: at(10), uptime: 60, counting: true)
        usage.update(now: at(10), uptime: 60, counting: true)
        usage.update(now: at(10), uptime: 60, counting: false)
        XCTAssertEqual(usage.remaining, 590, accuracy: 1e-9)
    }

    func testSubsecondSessionsAccumulateAcrossRelaunches() throws {
        var usage = DailyUsage(now: at(0))
        for session in 0..<4 {
            let start = TimeInterval(session) * 10
            usage.update(now: at(start), uptime: start, counting: true)
            usage.update(now: at(start + 0.25), uptime: start + 0.25, counting: false)
            usage = try relaunch(usage, now: at(start + 1))
        }
        XCTAssertEqual(usage.record.usedSeconds, 1, accuracy: 1e-9)
        XCTAssertEqual(usage.remaining, 599, accuracy: 1e-9)
        XCTAssertEqual(usage.resetDate, at(0, dayOffset: 1))
    }

    func testTimeBetweenLaunchesIsNeverCharged() throws {
        var usage = DailyUsage(now: at(0))
        usage.update(now: at(0), uptime: 100, counting: true)
        usage.update(now: at(5), uptime: 105, counting: true)  // killed while counting
        // Same boot, an hour later: uptime kept running while the app was gone.
        var next = try relaunch(usage, now: at(3_605))
        next.update(now: at(3_605), uptime: 3_705, counting: true)
        next.update(now: at(3_607), uptime: 3_707, counting: false)
        XCTAssertEqual(next.remaining, 593, accuracy: 1e-9)
        XCTAssertEqual(next.resetDate, at(0, dayOffset: 1))
    }

    func testExhaustionStopsAtZero() {
        var usage = DailyUsage(now: at(0))
        usage.update(now: at(0), uptime: 0, counting: true)
        usage.update(now: at(599.5), uptime: 599.5, counting: true)
        XCTAssertEqual(usage.remaining, 0.5, accuracy: 1e-9)
        usage.update(now: at(2_000), uptime: 2_000, counting: true)
        XCTAssertEqual(usage.remaining, 0)
        XCTAssertEqual(usage.record.usedSeconds, DailyUsage.allowance)
    }

    func testUptimeGoingBackwardsNeverRefills() {
        var usage = DailyUsage(now: at(0))
        usage.update(now: at(0), uptime: 500, counting: true)
        usage.update(now: at(60), uptime: 560, counting: true)
        usage.update(now: at(61), uptime: 10, counting: false)
        XCTAssertEqual(usage.remaining, 540, accuracy: 1e-9)
    }

    func testIdleResetAfter24HoursAndAcrossSeveralDays() throws {
        var usage = DailyUsage(now: at(500))
        usage.update(now: at(500), uptime: 0, counting: true)
        usage.update(now: at(1_100), uptime: 600, counting: false)
        XCTAssertEqual(usage.remaining, 0)
        XCTAssertEqual(usage.resetDate, at(500, dayOffset: 1))

        usage.update(now: at(501, dayOffset: 1), uptime: 90_000, counting: false)
        XCTAssertEqual(usage.remaining, 600)
        XCTAssertNil(usage.resetDate)

        // New connection starts a fresh 24-hour window at the new connect time.
        usage.update(now: at(9_000, dayOffset: 1), uptime: 90_000, counting: true)
        usage.update(now: at(9_600, dayOffset: 1), uptime: 90_600, counting: false)
        XCTAssertEqual(usage.resetDate, at(9_000, dayOffset: 2))

        let later = try relaunch(usage, now: at(30, dayOffset: 4))
        XCTAssertEqual(later.remaining, 600)
        XCTAssertNil(later.record.windowStart)
        XCTAssertNil(later.resetDate)
    }

    func testCountingThroughWindowExpiryChargesOnlyThePortionAfterExpiry() {
        var usage = DailyUsage(now: at(1_000))
        usage.update(now: at(1_000), uptime: 10, counting: true)
        usage.update(now: at(1_100), uptime: 110, counting: false)
        // Reconnect 10 s before expiry and stream 2.75 s past it.
        usage.update(now: at(990, dayOffset: 1), uptime: 1_000, counting: true)
        usage.update(now: at(1_002.75, dayOffset: 1), uptime: 1_012.75, counting: true)
        XCTAssertEqual(usage.record.windowStart, at(1_000, dayOffset: 1))
        XCTAssertEqual(usage.record.usedSeconds, 2.75, accuracy: 1e-9)
        usage.update(now: at(1_003, dayOffset: 1), uptime: 1_013, counting: false)
        XCTAssertEqual(usage.remaining, 597, accuracy: 1e-9)
        XCTAssertEqual(usage.resetDate, at(1_000, dayOffset: 2))
    }

    func testWallClockMovingBackDoesNotRefillOrShiftDeadline() throws {
        var usage = DailyUsage(now: at(100, dayOffset: 1))
        usage.update(now: at(100, dayOffset: 1), uptime: 0, counting: true)
        usage.update(now: at(400, dayOffset: 1), uptime: 300, counting: false)

        // Clock set back a day, then restored; also across a relaunch.
        usage.update(now: at(80_000), uptime: 310, counting: true)
        usage.update(now: at(80_010), uptime: 320, counting: false)  // still charged: +10
        XCTAssertEqual(usage.record.windowStart, at(100, dayOffset: 1))
        var back = try relaunch(usage, now: at(80_020))
        back.update(now: at(500, dayOffset: 1), uptime: 330, counting: false)

        XCTAssertEqual(back.remaining, 290, accuracy: 1e-9)
        XCTAssertEqual(back.resetDate, at(100, dayOffset: 2))
    }

    func testLegacyUTCDayRecordMigratesCleanly() throws {
        let usedLegacy = Data(#"{"utcDay":20000,"usedSeconds":120}"#.utf8)
        let decodedUsed = try JSONDecoder().decode(DailyUsage.Record.self, from: usedLegacy)
        let usage = DailyUsage(record: decodedUsed, now: at(3_600))
        XCTAssertEqual(usage.remaining, 480, accuracy: 1e-9)
        XCTAssertEqual(usage.resetDate, at(0, dayOffset: 1))

        let unusedLegacy = Data(#"{"utcDay":20000,"usedSeconds":0}"#.utf8)
        let decodedUnused = try JSONDecoder().decode(DailyUsage.Record.self, from: unusedLegacy)
        let fresh = DailyUsage(record: decodedUnused, now: at(3_600))
        XCTAssertEqual(fresh.remaining, 600)
        XCTAssertNil(fresh.resetDate)
    }

    func testOutOfRangeSavedUsageIsClamped() {
        let negative = DailyUsage(record: .init(windowStart: at(0), usedSeconds: -50), now: at(10))
        XCTAssertEqual(negative.remaining, 600)
        let excess = DailyUsage(record: .init(windowStart: at(0), usedSeconds: 9_999), now: at(10))
        XCTAssertEqual(excess.remaining, 0)
        let corrupt = DailyUsage(record: .init(windowStart: at(0), usedSeconds: .nan), now: at(10))
        XCTAssertEqual(corrupt.remaining, 0)
    }
}
