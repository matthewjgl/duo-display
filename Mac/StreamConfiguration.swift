import Foundation

/// Capture-resolution / bitrate trade-off. The virtual display runs at the
/// receiver's size, capped at the Best stream (`canvasPixels`); presets only
/// scale the captured/encoded stream, so lower presets cut encode, transmit,
/// and decode work at the cost of sharpness.
enum StreamQuality: String, CaseIterable {
    case best, balanced, fast

    /// Away from Home needs readable text at full-screen scale. Leave the
    /// receiver's bitrate and FPS caps in place, including Low's data limit.
    static func remote(for preset: PhoneStreamingOptions.Quality?) -> Self {
        switch preset {
        case .low: return .fast
        case .auto, .high, .ultra, nil: return .best
        case .balanced, .custom: return .balanced
        }
    }

    var scale: Double {
        switch self {
        case .best: return 1.0
        case .balanced: return 0.75
        case .fast: return 0.5
        }
    }

    var bitrate: Int {
        switch self {
        case .best: return 18_000_000
        case .balanced: return 10_000_000
        case .fast: return 6_000_000
        }
    }

    static let directDesktopLimit = PhoneStreamingOptions.Quality.high.limits
        .map { $0.megabits * 1_000_000 } ?? StreamQuality.best.bitrate

    /// A high-density desktop needs more bits per frame to keep text legible
    /// while scrolling. Preserve Best's 1080p60 budget per pixel up to the
    /// phone's High preset. Only a healthy Direct link can use the extra room.
    fileprivate func bitrateLimit(size: PixelSize, fps: Int, localDesktop: Bool) -> Int {
        guard localDesktop, self == .best else { return bitrate }
        let pixelsPerSecond = Double(size.width) * Double(size.height) * Double(fps)
        let scaled = Double(bitrate) * pixelsPerSecond / (1920 * 1080 * 60)
        return max(bitrate, Int(min(scaled, Double(Self.directDesktopLimit))))
    }

    var label: String {
        switch self {
        case .best: return "Best"
        case .balanced: return "Balanced"
        case .fast: return "Fast"
        }
    }

    var explanation: String {
        switch self {
        case .best: return "Highest safe detail for this sender and display."
        case .balanced: return "Lower capture resolution for less latency and bandwidth."
        case .fast: return "Lowest latency and bandwidth, with a softer image. Good for WiFi."
        }
    }
}

/// User override for the video codec, for A/B-ing H.264 against HEVC on a
/// specific phone (Mac app: Codec picker; persisted under `codecOverride`).
/// `auto` keeps the upstream policy; the other two force a codec when the
/// receiver and this Mac can do it, and fall back to the policy otherwise.
enum CodecPreference: String, CaseIterable {
    case auto, hevc, h264

    static let defaultsKey = "codecOverride"

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .hevc: return "HEVC"
        case .h264: return "H.264"
        }
    }

    static var stored: CodecPreference {
        CodecPreference(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .auto
    }
}

struct PixelSize: Equatable {
    let width: Int
    let height: Int
}

/// One fully validated operating point for the selected codec.
/// Every capture/recovery path builds this through `make`, so dimensions and
/// frame rate cannot drift apart after a rotation or ScreenCaptureKit restart.
struct VideoStreamConfiguration: Equatable {
    static let h264Codec = "h264"
    static let hevcCodec = "hevc"
    static let defaultFramesPerSecond = 60
    // H.264 High@L5.2 MaxFS and MaxMBPS. Keeping these as codec constraints,
    // rather than a model/display special case, is what makes 5K and future
    // receiver sizes follow the same selection path.
    static let maxMacroblocksPerFrame = 36_864
    // H.264 High@L5.2 MaxMBPS. VideoToolbox silently rejects output when a
    // requested raster × rate crosses this boundary (issue #271).
    static let maxMacroblocksPerSecond = 2_073_600

    /// Aim for panel density in the visible crop while preserving the full
    /// source for panning. Bound the offscreen pixels for mismatched shapes.
    static func remotePresentationLimit(source: PixelSize, panel: PixelSize) -> PixelSize {
        guard source.width > 1, source.height > 1, panel.width > 1, panel.height > 1 else { return panel }
        let sourceArea = Double(source.width) * Double(source.height)
        let panelArea = Double(panel.width) * Double(panel.height)
        let cover = max(Double(panel.width) / Double(source.width),
                        Double(panel.height) / Double(source.height))
        let scale = min(cover, sqrt(1.35 * panelArea / sourceArea))
        guard scale < 1 else { return source }
        return PixelSize(width: max(2, Int(Double(source.width) * scale)),
                         height: max(2, Int(Double(source.height) * scale)))
    }

    let codec: String
    let encodedSize: PixelSize
    let bitrate: Int
    let framesPerSecond: Int

    enum SelectionError: LocalizedError, Equatable {
        case invalidSource
        case noCompatibleCodec
        case noCompatibleConfiguration

        var errorDescription: String? {
            switch self {
            case .invalidSource:
                return "The display reported an invalid video size."
            case .noCompatibleCodec:
                return "The receiver does not support the selected video codec."
            case .noCompatibleConfiguration:
                return "The receiver did not advertise a usable video configuration."
            }
        }
    }

    /// Codec policy, no user switch: HEVC whenever the receiver offers it and
    /// this Mac has a hardware HEVC encoder, else H.264. At the same raster the
    /// two encode equally fast on Apple silicon, and HEVC is sharper after every
    /// change and on slow links; above H.264's level limit it is the only way
    /// to send a 5K panel 1:1 (research/hevc-m5-2026-09-29).
    static func preferredCodec(receiverCapabilities: [VideoCapability]?,
                               senderEncodesHEVC: Bool,
                               override: CodecPreference = .auto) -> String {
        // H.264 is the universal baseline: forcing it never needs a capability.
        if override == .h264 { return h264Codec }
        guard senderEncodesHEVC,
              receiverCapabilities?.contains(where: { $0.codec.lowercased() == hevcCodec }) == true
        else { return h264Codec }
        return hevcCodec
    }

    /// `presentable` is the receiver's physical panel (PROTOCOL.md 6.7): the
    /// source is fitted inside it before the quality preset scales it, so no
    /// stream is larger than the receiver can show 1:1.
    static func make(source: PixelSize,
                     quality: StreamQuality,
                     codec: String = h264Codec,
                     legacyCeiling: PixelSize? = nil,
                     receiverCapabilities: [VideoCapability]? = nil,
                     displayMaxFrameRate: Int? = nil,
                     presentable: PixelSize? = nil,
                     requestedFramesPerSecond: Int = defaultFramesPerSecond,
                     localDesktop: Bool = false) throws -> Self {
        guard source.width > 0, source.height > 0 else { throw SelectionError.invalidSource }

        let shown = fit(source, inside: presentable)
        let scaled = PixelSize(
            width: even(Int(Double(shown.width) * quality.scale)),
            height: even(Int(Double(shown.height) * quality.scale)))
        let targetFPS = max(1, min(requestedFramesPerSecond,
                                   displayMaxFrameRate.flatMap { $0 > 0 ? $0 : nil }
                                       ?? requestedFramesPerSecond))

        // Absence is the legacy H.264 contract. Never infer HEVC support from
        // an older receiver that did not advertise codec capabilities.
        let matchingCapabilities: [VideoCapability?]
        if let receiverCapabilities {
            let matches = receiverCapabilities.filter { $0.codec.lowercased() == codec }
            guard !matches.isEmpty else { throw SelectionError.noCompatibleCodec }
            matchingCapabilities = matches.map(Optional.some)
        } else {
            guard codec == h264Codec else { throw SelectionError.noCompatibleCodec }
            matchingCapabilities = [nil]
        }

        let candidates = matchingCapabilities.compactMap { capability -> Self? in
            if codec == h264Codec, let ceiling = legacyCeiling,
               ceiling.width < 2 || ceiling.height < 2 {
                return nil
            }
            if let capability,
               capability.maxWidth.map({ $0 < 2 }) == true
                || capability.maxHeight.map({ $0 < 2 }) == true
                || capability.maxFrameRate.map({ $0 < 1 }) == true
                || capability.maxPixelsPerSecond.map({ $0 < 4 }) == true {
                return nil
            }
            var size = fit(scaled, inside: codec == h264Codec ? legacyCeiling : nil)
            if let capability {
                size = fit(size, maxWidth: capability.maxWidth,
                           maxHeight: capability.maxHeight)
            }
            if codec == h264Codec { size = fitH264LevelFrame(size) }

            // Prefer detail and lower the rate first. If even one frame would
            // exceed the advertised throughput, reduce the raster as well.
            if let pixelsPerSecond = capability?.maxPixelsPerSecond,
               pixelsPerSecond > 0 {
                guard let fitted = fit(size, maxPixels: pixelsPerSecond) else {
                    return nil
                }
                size = fitted
            }

            var fps = targetFPS
            if let maximum = capability?.maxFrameRate, maximum > 0 {
                fps = min(fps, maximum)
            }
            if let pixelsPerSecond = capability?.maxPixelsPerSecond,
               pixelsPerSecond > 0 {
                let pixels = size.width * size.height
                fps = min(fps, pixelsPerSecond / pixels)
            }
            guard fps > 0 else { return nil }
            if codec == h264Codec {
                fps = safeH264FrameRate(width: size.width, height: size.height,
                                        requested: fps)
            }
            return Self(codec: codec, encodedSize: size,
                        bitrate: quality.bitrateLimit(size: size, fps: fps, localDesktop: localDesktop),
                        framesPerSecond: fps)
        }

        // Prefer the most detailed valid receiver constraint set, then the
        // higher rate when two alternatives produce the same raster.
        guard let selected = candidates.max(by: {
            let lhsPixels = $0.encodedSize.width * $0.encodedSize.height
            let rhsPixels = $1.encodedSize.width * $1.encodedSize.height
            return lhsPixels == rhsPixels
                ? $0.framesPerSecond < $1.framesPerSecond
                : lhsPixels < rhsPixels
        }) else {
            throw SelectionError.noCompatibleConfiguration
        }
        return selected
    }

    /// The desktop canvas to create for a receiver: its panel, capped at the
    /// best stream we can send it. When the stream must be smaller than the
    /// panel (a 5K receiver over H.264), a panel-sized canvas would be
    /// downscaled before encoding and upscaled again on the receiver, which
    /// visibly softens text. A canvas at the stream size is captured 1:1 and
    /// scaled once (#322). The cap always uses Best; `makeForCanvas` keeps the
    /// lower presets' raster relative to the panel.
    static func canvasPixels(forReceiver panel: PixelSize,
                             codec: String = h264Codec,
                             legacyCeiling: PixelSize? = nil,
                             presentable: PixelSize? = nil,
                             receiverCapabilities: [VideoCapability]? = nil,
                             displayMaxFrameRate: Int? = nil) -> PixelSize {
        guard let best = try? make(source: panel, quality: .best, codec: codec,
                                   legacyCeiling: legacyCeiling,
                                   receiverCapabilities: receiverCapabilities,
                                   displayMaxFrameRate: displayMaxFrameRate,
                                   presentable: presentable)
        else { return panel }
        return best.encodedSize
    }

    /// Stream for an extended desktop whose canvas may be capped below the
    /// receiver's panel. Quality presets still scale from the panel, as they
    /// did before the cap, and the result never exceeds the canvas: Best stays
    /// 1:1, and Balanced/Fast keep their raster instead of scaling the capped
    /// canvas down a second time.
    static func makeForCanvas(_ canvas: PixelSize,
                              panel: PixelSize,
                              quality: StreamQuality,
                              codec: String = h264Codec,
                              legacyCeiling: PixelSize? = nil,
                              receiverCapabilities: [VideoCapability]? = nil,
                              displayMaxFrameRate: Int? = nil,
                              presentable: PixelSize? = nil,
                              requestedFramesPerSecond: Int = defaultFramesPerSecond,
                              localDesktop: Bool = false) throws -> Self {
        let fromCanvas = try make(source: canvas, quality: quality, codec: codec,
                                  legacyCeiling: legacyCeiling,
                                  receiverCapabilities: receiverCapabilities,
                                  displayMaxFrameRate: displayMaxFrameRate,
                                  presentable: presentable,
                                  requestedFramesPerSecond: requestedFramesPerSecond,
                                  localDesktop: localDesktop)
        guard panel != canvas,
              let fromPanel = try? make(source: panel, quality: quality, codec: codec,
                                        legacyCeiling: legacyCeiling,
                                        receiverCapabilities: receiverCapabilities,
                                        displayMaxFrameRate: displayMaxFrameRate,
                                        presentable: presentable,
                                        requestedFramesPerSecond: requestedFramesPerSecond,
                                        localDesktop: localDesktop),
              fromPanel.encodedSize.width <= canvas.width,
              fromPanel.encodedSize.height <= canvas.height,
              fromPanel.encodedSize.width * fromPanel.encodedSize.height
                > fromCanvas.encodedSize.width * fromCanvas.encodedSize.height
        else { return fromCanvas }
        return fromPanel
    }

    private static func safeH264FrameRate(width: Int, height: Int,
                                          requested: Int) -> Int {
        let macroblocksWide = (width + 15) / 16
        let macroblocksHigh = (height + 15) / 16
        let macroblocks = max(1, macroblocksWide * macroblocksHigh)
        let levelRate = max(1, maxMacroblocksPerSecond / macroblocks)
        guard levelRate < requested else { return requested }
        // Keep one frame per second of headroom below the nominal level limit.
        return max(1, levelRate - 1)
    }

    private static func fitH264LevelFrame(_ size: PixelSize) -> PixelSize {
        let macroblocks = ((size.width + 15) / 16) * ((size.height + 15) / 16)
        guard macroblocks > maxMacroblocksPerFrame else { return size }
        let scale = sqrt(Double(maxMacroblocksPerFrame) / Double(macroblocks))
        var fitted = PixelSize(width: even(Int(Double(size.width) * scale)),
                               height: even(Int(Double(size.height) * scale)))
        // Macroblocks round each axis up to 16. The area-derived scale can
        // therefore land a few blocks over the limit; trim while preserving
        // the aspect as closely as two-pixel dimensions permit.
        while ((fitted.width + 15) / 16) * ((fitted.height + 15) / 16)
                > maxMacroblocksPerFrame {
            if Double(fitted.width) / Double(size.width)
                >= Double(fitted.height) / Double(size.height) {
                fitted = PixelSize(width: max(2, fitted.width - 2), height: fitted.height)
            } else {
                fitted = PixelSize(width: fitted.width, height: max(2, fitted.height - 2))
            }
        }
        return fitted
    }

    static func fit(_ size: PixelSize, inside ceiling: PixelSize?) -> PixelSize {
        guard let ceiling else { return size }
        return fit(size, maxWidth: ceiling.width, maxHeight: ceiling.height)
    }

    /// Capability axes are independently optional on the wire. Respect the
    /// one that is present instead of silently requiring a complete rectangle.
    private static func fit(_ size: PixelSize, maxWidth: Int?, maxHeight: Int?) -> PixelSize {
        let widthScale = maxWidth.flatMap { $0 > 0 ? Double($0) / Double(size.width) : nil }
        let heightScale = maxHeight.flatMap { $0 > 0 ? Double($0) / Double(size.height) : nil }
        let scale = min(1, min(widthScale ?? 1, heightScale ?? 1))
        guard scale < 1 else { return size }
        return PixelSize(width: even(Int(Double(size.width) * scale)),
                         height: even(Int(Double(size.height) * scale)))
    }

    private static func fit(_ size: PixelSize, maxPixels: Int) -> PixelSize? {
        guard maxPixels >= 4 else { return nil }
        let pixels = size.width * size.height
        guard pixels > maxPixels else { return size }
        let scale = sqrt(Double(maxPixels) / Double(pixels))
        let fitted = PixelSize(width: even(Int(Double(size.width) * scale)),
                               height: even(Int(Double(size.height) * scale)))
        return fitted.width * fitted.height <= maxPixels ? fitted : nil
    }

    private static func even(_ value: Int) -> Int { max(2, value & ~1) }
}

/// Fractional frame admission shared by live capture, reconnect keyframes and
/// replay. Anchoring deadlines avoids turning a 60 Hz source into 30 FPS when
/// the target is 55 FPS.
struct FrameRateLimiter {
    let framesPerSecond: Int
    private var nextDeadline: Double?

    init(framesPerSecond: Int) {
        self.framesPerSecond = max(1, framesPerSecond)
    }

    mutating func shouldSubmit(at time: Double) -> Bool {
        guard time.isFinite else { return true }
        let interval = 1.0 / Double(framesPerSecond)
        if let next = nextDeadline {
            guard time + 0.0005 >= next else { return false }
            let steps = max(1, floor((time + 0.0005 - next) / interval) + 1)
            nextDeadline = next + steps * interval
        } else {
            nextDeadline = time + interval
        }
        return true
    }
}

/// A rate-controlled encoder may accept the final screen update but emit
/// nothing. Three more frame slots covered the longest run of skipped outputs
/// in the 60 Hz scrolling-text test. Never keep encoding an idle screen.
struct FinalFrameRetry {
    private(set) var capture: UInt64 = 0
    private var remaining = 0

    mutating func captured() {
        capture &+= 1
        remaining = 3
    }

    mutating func retryDroppedOutput(for frame: UInt64) -> Bool {
        guard frame == capture, remaining > 0 else { return false }
        remaining -= 1
        return true
    }
}

/// Local queue pressure and the phone's frame age both matter. A remote
/// carrier can buffer video after the Mac's loopback writer has accepted it.
/// Direct LAN starts no higher than its long-standing rate and climbs to a
/// higher base only after sustained, clearly healthy receiver reports.
struct RemoteBitrateRecovery {
    private static let directStartRate = StreamQuality.best.bitrate
    private let needsReceiverFeedback: Bool
    private let direct: Bool
    private var step: Int
    private var boosted = false
    private var boostHold = 6.0   // two normal recovery intervals at the initial ceiling
    private var lastDrop = -Double.infinity
    private var lastPressure = -Double.infinity
    private var nextReduction = -Double.infinity
    private var nextRecovery = -Double.infinity
    private var lastFeedback = -Double.infinity
    private var healthySince: Double?
    private var clearSince: Double?

    init(needsReceiverFeedback: Bool = false, localDesktop: Bool = false) {
        self.needsReceiverFeedback = needsReceiverFeedback
        direct = needsReceiverFeedback && localDesktop
        step = needsReceiverFeedback && !localDesktop ? 2 : 0
    }

    func target(_ base: Int) -> Int {
        if boosted { return min(base, StreamQuality.directDesktopLimit) }
        let ceiling = direct ? min(base, Self.directStartRate) : base
        return min(ceiling, max(500_000, ceiling >> step))
    }

    mutating func backpressure(base: Int, now: Double) -> Int? {
        let clustered = now - lastDrop < 0.5
        lastDrop = now
        guard clustered else { return nil }
        return reduce(base: base, now: now)
    }

    /// The established receiver reports about once a second. A single slow
    /// tail with a normal median is a hitch, not a reason to cut quality.
    mutating func receiverFeedback(median: Double, p95: Double?, base: Int, now: Double) -> Int? {
        guard median.isFinite, median >= 0 else { return nil }
        let tail = max(median, p95 ?? median)
        let restart = now - lastFeedback > 2.5
        lastFeedback = now
        if median >= 250 || (median >= 160 && tail >= 250) {
            return reduce(base: base, now: now)
        }
        let clear = median <= 120 && tail <= 200
        // Allow modest Wi-Fi jitter while restoring the normal rate. Going
        // higher needs an actual p95 reading and a tighter latency bound.
        let healthy = clear || (direct && median <= 120 && tail < 250)
        if restart || !healthy { healthySince = nil }
        if healthy && healthySince == nil { healthySince = now }
        if restart || !clear || p95 == nil { clearSince = nil }
        if clear && p95 != nil && clearSince == nil { clearSince = now }
        // If the higher rate starts adding lag, drop just the extra detail
        // before the normal congestion threshold is crossed.
        if boosted && median > 120 {
            endBoost()
            return target(base)
        }
        return nil
    }

    mutating func recover(base: Int, now: Double) -> Int? {
        guard now - lastDrop >= 3, now - lastPressure >= 3, now >= nextRecovery else { return nil }
        if needsReceiverFeedback {
            guard let healthySince, now - healthySince >= 3, now - lastFeedback <= 2.5 else { return nil }
        }
        if step > 0 {
            step -= 1
            // A boost needs clear reports at the rate it climbs from.
            if clearSince != nil { clearSince = now }
        } else if direct, !boosted, base > Self.directStartRate, let clearSince, now - clearSince >= boostHold {
            boosted = true
        } else {
            return nil
        }
        nextRecovery = now + 3
        return target(base)
    }

    private mutating func reduce(base: Int, now: Double) -> Int? {
        lastPressure = now
        healthySince = nil
        clearSince = nil
        guard now >= nextReduction, step < 5 else { return nil }
        if boosted { endBoost() }
        step += 1
        nextReduction = now + 0.75
        return target(base)
    }

    private mutating func endBoost() {
        boosted = false
        // Avoid repeatedly overloading a marginal link. Give a recovered
        // network another chance after at most a minute of clear reports.
        boostHold = min(60, boostHold * 2)
    }
}
