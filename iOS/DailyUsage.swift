import Foundation

/// Rolling 24-hour free allowance anchored to the first successful free connection.
///
/// Elapsed time is measured only with the caller's monotonic `uptime`, so wall-clock
/// changes never add or remove usage. Wall time (`now`) only starts and expires the
/// 24-hour window. Opening the app, relaunching or reconnecting never shifts an
/// active deadline. Only `record` is persisted; the open counting interval lives in
/// memory, so time between launches is never charged.
struct DailyUsage {
    struct Record: Codable, Equatable {
        /// Wall time of the first successful free connection in the active window,
        /// or `nil` when no 24-hour window is active yet. Never moves earlier or
        /// shifts on relaunch or reconnect once set.
        var windowStart: Date?
        /// Seconds used during the current window, fractions included, in `0...allowance`.
        var usedSeconds: TimeInterval

        private enum CodingKeys: String, CodingKey {
            case windowStart, usedSeconds, utcDay
        }

        init(windowStart: Date?, usedSeconds: TimeInterval) {
            self.windowStart = windowStart
            self.usedSeconds = usedSeconds
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            usedSeconds = try container.decode(TimeInterval.self, forKey: .usedSeconds)
            if container.contains(.windowStart) {
                windowStart = try container.decodeIfPresent(Date.self, forKey: .windowStart)
            } else if let legacyDay = try container.decodeIfPresent(Int.self, forKey: .utcDay),
                      usedSeconds > 0 || usedSeconds.isNaN {
                windowStart = Date(timeIntervalSince1970: TimeInterval(legacyDay) * DailyUsage.windowDuration)
            } else {
                windowStart = nil
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(windowStart, forKey: .windowStart)
            try container.encode(usedSeconds, forKey: .usedSeconds)
        }
    }

    static let allowance: TimeInterval = 600
    static let windowDuration: TimeInterval = 86_400

    private(set) var record: Record
    /// Uptime of the last update, set only while counting.
    private var countingSince: TimeInterval?

    init(record: Record? = nil, now: Date) {
        let saved = record ?? Record(windowStart: nil, usedSeconds: 0)
        let clampedUsed = Self.clamped(saved.usedSeconds)
        let start = saved.windowStart ?? (clampedUsed > 0 ? now : nil)
        self.record = Record(windowStart: start, usedSeconds: clampedUsed)
        update(now: now, uptime: 0, counting: false)
    }

    /// Settles the interval since the previous update if that update was counting,
    /// then starts a new interval when `counting` is true.
    mutating func update(now: Date, uptime: TimeInterval, counting: Bool) {
        let wasCounting = countingSince != nil
        var charge = max(0, uptime - (countingSince ?? uptime))
        if let start = record.windowStart {
            let expiry = start.addingTimeInterval(Self.windowDuration)
            if now >= expiry {
                let afterExpiry = now.timeIntervalSince(expiry)
                let postExpiryCharge = min(charge, afterExpiry)
                if counting || (wasCounting && postExpiryCharge > 0) {
                    charge = postExpiryCharge
                    let nextStart = afterExpiry < Self.windowDuration ? expiry : now
                    record = Record(windowStart: nextStart, usedSeconds: 0)
                } else {
                    charge = 0
                    record = Record(windowStart: nil, usedSeconds: 0)
                }
            }
        } else if counting {
            charge = 0
            record = Record(windowStart: now, usedSeconds: 0)
        } else {
            charge = 0
        }
        record.usedSeconds = Self.clamped(record.usedSeconds + charge)
        countingSince = counting ? uptime : nil
    }

    var remaining: TimeInterval { Self.allowance - record.usedSeconds }

    var resetDate: Date? {
        record.windowStart?.addingTimeInterval(Self.windowDuration)
    }

    /// Keeps usage in `0...allowance`; an unreadable value counts as used up.
    private static func clamped(_ seconds: TimeInterval) -> TimeInterval {
        seconds.isNaN ? allowance : min(max(seconds, 0), allowance)
    }
}
