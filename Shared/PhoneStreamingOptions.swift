import Foundation

struct PhoneStreamingOptions: Codable, Equatable {
    static let key = "sideextend.phoneStreamingOptions.v1"
    static let wireKey = "phoneStreamingOptions"

    enum Quality: String, Codable, CaseIterable {
        case auto, low, balanced, high, ultra, custom

        var limits: (megabits: Int, fps: Int)? {
            switch self {
            case .auto, .custom: return nil
            case .low: return (5, 30)
            case .balanced: return (15, 60)
            case .high: return (30, 60)
            case .ultra: return (50, 120)
            }
        }

        var title: String {
            guard let limits else { return rawValue.capitalized }
            return "\(rawValue.capitalized) · \(limits.megabits) Mbps · \(limits.fps) fps"
        }
    }

    enum Congestion: String, Codable, CaseIterable {
        case responsiveness, detail
        var title: String { self == .responsiveness ? "Responsiveness" : "Picture detail" }
    }

    var quality: Quality = .auto
    var customMegabits = 0
    var customFPS = 60
    var congestion: Congestion = .responsiveness
    var directPort = 0
    var preferTailscale = false
    var autoReconnect = true
    var autoKeyboard = true
    var autoClipboard = false
    var playAudio = true
    var captureAudio = false
    var capturePointer = false
    var channels = 2
    var audioKilobits = 128
    var audioSampleRate = 48000
    var audioDelayMS = 20
    var suppressSilence = true

    var bitrateCap: Int? {
        let cap = quality == .custom ? customMegabits : quality.limits?.megabits ?? 0
        return cap == 0 ? nil : min(50, max(1, cap)) * 1_000_000
    }

    var frameRateCap: Int? {
        let cap = quality == .custom ? customFPS : quality.limits?.fps
        return cap.map { min(120, max(15, $0)) }
    }

    var safeChannels: Int { channels == 1 ? 1 : 2 }
    var safeAudioSampleRate: Int { audioSampleRate == 24000 ? 24000 : 48000 }
    var safeAudioBitrate: Int { min(192, max(32, audioKilobits)) * 1000 }
    var safeAudioDelay: Double { Double(min(150, max(0, audioDelayMS))) / 1000 }
    var preferredPort: UInt16? { (1024...65535).contains(directPort) ? UInt16(directPort) : nil }

    /// The stream's sound level on this device, 0...1 (0 is silent). Kept
    /// outside the encoded options: it changes from the session panel and
    /// never goes to the Mac.
    static let volumeKey = "sideextend.phoneAudioVolume.v1"

    static func volume(from defaults: UserDefaults = .standard) -> Double {
        guard let level = defaults.object(forKey: volumeKey) as? Double, level.isFinite else { return 1 }
        return min(1, max(0, level))
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        decode(defaults.data(forKey: key)) ?? Self()
    }

    static func decode(_ data: Data?) -> Self? {
        guard let data, data.count <= 2048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    var encoded: Data { (try? JSONEncoder().encode(self)) ?? Data() }
}
