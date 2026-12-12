import AVFoundation
import Speech
import UIKit

/// Dictation for the Control Deck: speech becomes text on this device
/// (on-device recognition when available) and is typed on the Mac when the
/// person taps the mic again or stops speaking for two seconds.
@MainActor
final class DeckDictation: ObservableObject {
    enum State: Equatable {
        case idle
        /// Asking for permission or starting the microphone.
        case starting
        case listening(String)
        /// Stopped; waiting briefly for the final transcript.
        case finishing(String)
    }

    enum Problem: Identifiable, Equatable {
        case speechDenied, microphoneDenied, unavailable

        var id: Self { self }
        var title: String {
            switch self {
            case .speechDenied: return "Speech Recognition is off"
            case .microphoneDenied: return "Microphone access is off"
            case .unavailable: return "Dictation isn’t available"
            }
        }
        var message: String {
            switch self {
            case .speechDenied: return "Allow Speech Recognition for SideExtend in Settings to dictate to your Mac."
            case .microphoneDenied: return "Allow the microphone for SideExtend in Settings to dictate to your Mac."
            case .unavailable: return "Speech recognition isn’t available right now. Try again in a moment."
            }
        }
        var opensSettings: Bool { self != .unavailable }
    }

    @Published private(set) var state = State.idle
    @Published var problem: Problem?

    /// Types the final text on the Mac.
    var deliver: (String) -> Void = { _ in }
    /// true while listening: Mac sound playing on this device pauses, then resumes.
    var pauseMacAudio: (Bool) -> Void = { _ in }

    static var isSupported: Bool { SFSpeechRecognizer() != nil }
    static let silence: TimeInterval = 2
    static let firstWordGrace: TimeInterval = 4

    var isListening: Bool {
        switch state {
        case .idle: return false
        default: return true
        }
    }

    var transcript: String? {
        switch state {
        case .listening(let text), .finishing(let text): return text
        default: return nil
        }
    }

    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var generation = 0
    private var audioPaused = false

    func toggle() {
        switch state {
        case .idle: start()
        case .listening: stop()
        case .starting, .finishing: break
        }
    }

    func start() {
        guard state == .idle else { return }
        generation += 1
        let attempt = generation
        state = .starting
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard self.generation == attempt, self.state == .starting else { return }
                guard status == .authorized else { return self.fail(.speechDenied) }
                Self.requestMicrophone { granted in
                    guard self.generation == attempt, self.state == .starting else { return }
                    guard granted else { return self.fail(.microphoneDenied) }
                    self.begin(attempt)
                }
            }
        }
    }

    /// Tap again: stop listening and type what was heard.
    func stop() {
        guard case .listening(let text) = state else { return }
        state = .finishing(text)
        silenceTimer?.invalidate()
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        let attempt = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == attempt, case .finishing(let text) = self.state else { return }
            self.finish(text)
        }
    }

    /// Leaving the deck, the app or the session: nothing is typed.
    func cancel() {
        guard state != .idle else { return }
        generation += 1
        teardown()
    }

    private func begin(_ attempt: Int) {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { return fail(.unavailable) }
        audioPaused = true
        pauseMacAudio(true)
        let session = AVAudioSession.sharedInstance()
        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        do {
            try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { return fail(.unavailable) }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
            engine.prepare()
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            return fail(.unavailable)
        }
        self.engine = engine
        self.request = request
        state = .listening("")
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            DispatchQueue.main.async { self?.recognized(text, final: final, failed: error != nil, attempt: attempt) }
        }
        armSilence(Self.firstWordGrace)
    }

    private func recognized(_ text: String?, final: Bool, failed: Bool, attempt: Int) {
        guard generation == attempt else { return }
        switch state {
        case .listening(let current):
            if let text, text != current {
                state = .listening(text)
                armSilence(Self.silence)
            }
            if final || failed { finish(text ?? current) }
        case .finishing(let current):
            if final || failed { finish(text ?? current) }
            else if let text { state = .finishing(text) }
        default: break
        }
    }

    private func armSilence(_ interval: TimeInterval) {
        silenceTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            DispatchQueue.main.async { self?.stop() }
        }
        RunLoop.main.add(timer, forMode: .common)
        silenceTimer = timer
    }

    private func finish(_ text: String) {
        generation += 1
        teardown()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { deliver(trimmed) }
    }

    private func fail(_ problem: Problem) {
        generation += 1
        teardown()
        self.problem = problem
    }

    private func teardown() {
        silenceTimer?.invalidate(); silenceTimer = nil
        task?.cancel(); task = nil
        request?.endAudio(); request = nil
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if audioPaused {
            audioPaused = false
            pauseMacAudio(false)
        }
        state = .idle
    }

    private static func requestMicrophone(_ done: @escaping (Bool) -> Void) {
        if #available(iOS 17, *) {
            AVAudioApplication.requestRecordPermission { granted in DispatchQueue.main.async { done(granted) } }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { granted in DispatchQueue.main.async { done(granted) } }
        }
    }

    static func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
