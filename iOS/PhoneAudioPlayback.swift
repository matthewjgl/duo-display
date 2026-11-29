import AVFoundation
import Foundation

/// Runs on its own serial queue so a slow audio route cannot hold up video.
final class PhoneAudioPlayback {
    private let queue = DispatchQueue(label: "sideextend.phone.audio", qos: .userInitiated)
    private let inputSlots = DispatchSemaphore(value: 8)
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var converter: AVAudioConverter?
    private var configuration: Configuration?
    private var generation = UUID()
    private var pending = 0
    private var muted = false
    private var volume: Float = 1

    private struct Configuration: Equatable {
        let rate: Int, channels: Int
        let cookie: Data
    }

    func setMuted(_ muted: Bool) {
        queue.async {
            self.muted = muted
            if muted { self.stop() }
        }
    }

    /// Gain on this device's playback, 0...1.
    func setVolume(_ level: Double) {
        let volume = Float(min(1, max(0, level.isFinite ? level : 1)))
        queue.async {
            self.volume = volume
            self.player?.volume = volume
        }
    }

    func reset() { queue.async { self.stop() } }

    func receive(_ packet: PhoneAudioPacket, delay: Double) {
        guard inputSlots.wait(timeout: .now()) == .success else { return }
        let arrival = ProcessInfo.processInfo.systemUptime
        queue.async {
            defer { self.inputSlots.signal() }
            guard !self.muted, ProcessInfo.processInfo.systemUptime - arrival < 0.25 else { return }
            self.play(packet, delay: delay)
        }
    }

    private func stop() {
        generation = UUID()
        pending = 0
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        converter = nil
        configuration = nil
    }

    private func prepare(_ settings: Configuration) -> Bool {
        if configuration == settings, engine?.isRunning == true { return true }
        stop()
        guard let input = PhoneAudioPacket.format(sampleRate: settings.rate, channels: settings.channels),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: Double(settings.rate), channels: AVAudioChannelCount(settings.channels)),
              let converter = AVAudioConverter(from: input, to: pcm) else { return false }
        if !settings.cookie.isEmpty { converter.magicCookie = settings.cookie }
        converter.primeMethod = .none
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: pcm)
        player.volume = volume
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
        } catch { return false }
        self.engine = engine
        self.player = player
        self.converter = converter
        configuration = settings
        return true
    }

    private func play(_ packet: PhoneAudioPacket, delay: Double) {
        let settings = Configuration(rate: packet.sampleRate, channels: packet.channels, cookie: packet.cookie)
        guard prepare(settings), let player, let converter else { return }
        guard let pcm = decodePhoneAudio(packet, with: converter) else { return }
        let maxPending = max(4, Int(ceil(delay * Double(packet.sampleRate) / 1024)) + 4)
        guard pending < maxPending else { return }
        let isBeginning = pending == 0
        pending += 1
        let token = generation
        let start: AVAudioTime? = isBeginning && delay > 0
            ? AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: delay))
            : nil
        player.scheduleBuffer(pcm, at: start, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard self.generation == token else { return }
                self.pending -= 1
            }
        }
        if !player.isPlaying { player.play() }
    }
}
