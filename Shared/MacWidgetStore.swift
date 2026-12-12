import CoreGraphics
import Foundation

/// The one owner of what the widgets show: the stored state and the screen
/// picture. Every write leaves at most one picture on disk, the stored Mac's,
/// and only while the state shows it. Main thread.
///
/// A picture is committed only by `commit`, after its encoding job proves it
/// is still wanted: same generation (bumped on every opt-in change, Mac
/// change and forget, before anything is deleted), same Mac, and newer than
/// the picture already shown. A dropped job leaves nothing on disk.
@MainActor
final class MacWidgetStore {
    struct Job: Equatable {
        let peerID: String
        let token: UUID
        let generation: Int
        let capturedAt: Date
    }
    enum RefreshStart: Equatable {
        case ready(Job), cached, busy, unavailable
    }

    typealias Encoder = (CGImage, @escaping (Data?) -> Void) -> Void

    private let defaults: UserDefaults?
    private let directory: URL?
    private let settings: UserDefaults
    private let clock: () -> Date
    private let encode: Encoder
    private let reload: () -> Void
    private let reloadPicture: () -> Void
    private(set) var generation = 0
    private var refreshJob: Job?

    /// Downscales and encodes off the main queue, into memory only.
    static let backgroundEncoder: Encoder = { image, done in
        DispatchQueue.global(qos: .utility).async {
            let jpeg = MacScreenPreview.jpeg(image)
            DispatchQueue.main.async { done(jpeg) }
        }
    }

    init(defaults: UserDefaults?, directory: URL?, settings: UserDefaults = .standard,
         clock: @escaping () -> Date = Date.init, encode: Encoder? = nil, reloadPicture: (() -> Void)? = nil,
         reload: @escaping () -> Void) {
        self.defaults = defaults
        self.directory = directory
        self.settings = settings
        self.clock = clock
        self.encode = encode ?? Self.backgroundEncoder
        self.reload = reload
        self.reloadPicture = reloadPicture ?? reload
    }

    var screenPreviewsOn: Bool { settings.bool(forKey: MacHomeWidgetState.showScreenKey) }
    var stored: MacHomeWidgetState? { MacHomeWidgetState.load(from: defaults) }

    /// The stored screen picture, only while it belongs to `peer`.
    func picture(for peer: String?) -> MacScreenPicture? {
        guard let peer, let state = stored, state.peerID == peer else { return nil }
        return MacScreenPreview.picture(for: state, in: directory)
    }

    /// Saves `state` if it changed, deletes every picture it does not show,
    /// and reloads the widgets after a change. Safe to repeat.
    func write(_ state: MacHomeWidgetState?) {
        let current = stored
        if current?.peerID != state?.peerID || current?.token != state?.token {
            generation += 1
            refreshJob = nil
        }
        let changed = current != state
        if changed { MacHomeWidgetState.save(state, to: defaults) }
        if let directory { MacScreenPreview.prune(directory, keeping: state?.previewFileName) }
        if changed { reload() }
    }

    /// A forgotten Mac leaves the widgets along with its picture.
    func keep(onlyMacs remembered: Set<String>) {
        guard let state = stored, !remembered.contains(state.peerID) else { return }
        generation += 1
        write(nil)
    }

    func setScreenPreviews(_ on: Bool) {
        if on, stored?.screenPreviews == true { return }
        generation += 1
        refreshJob = nil
        guard var state = stored else { return write(nil) }
        state.screenPreviews = on
        if !on { state.preview = nil }
        write(state)
    }

    /// A job for the frame on screen, or nil before any pixel is touched:
    /// the person opted in, the widgets show a Mac, and the session is a
    /// Control Desktop session with that same Mac.
    func begin(sessionMac: @autoclosure () -> String?) -> Job? {
        guard refreshJob == nil, screenPreviewsOn, let state = stored, sessionMac() == state.peerID else { return nil }
        return Job(peerID: state.peerID, token: state.token, generation: generation, capturedAt: clock())
    }

    func beginRefresh(for peer: String, token: UUID) -> RefreshStart {
        guard screenPreviewsOn, let state = stored, state.screenPreviews == true,
              state.peerID == peer, state.token == token else { return .unavailable }
        guard refreshJob == nil else { return .busy }
        let now = clock()
        if let capturedAt = state.preview?.capturedAt, (0..<30).contains(now.timeIntervalSince(capturedAt)) {
            return .cached
        }
        let job = Job(peerID: peer, token: token, generation: generation, capturedAt: now)
        refreshJob = job
        return .ready(job)
    }

    @discardableResult
    func finishRefresh(_ job: Job, snapshot: MacWidgetSnapshot? = nil) -> Bool {
        guard refreshJob == job else { return false }
        refreshJob = nil
        guard let snapshot else { return false }
        return commit(snapshot.jpeg, for: .init(peerID: job.peerID, token: job.token, generation: job.generation,
                                                 capturedAt: snapshot.capturedAt))
    }

    func submit(_ frame: CGImage, for job: Job) {
        encode(frame) { [weak self] jpeg in
            guard let self, let jpeg else { return }
            self.commit(jpeg, for: job)
        }
    }

    /// Writes the picture and its time together, or nothing.
    @discardableResult
    func commit(_ jpeg: Data, for job: Job) -> Bool {
        guard job.generation == generation, screenPreviewsOn, let directory, var state = stored,
              state.peerID == job.peerID, state.token == job.token,
              job.capturedAt > (state.preview?.capturedAt ?? .distantPast),
              (try? MacScreenPreview.write(jpeg, for: job.peerID, in: directory)) != nil else { return false }
        state.preview = .init(capturedAt: job.capturedAt)
        MacHomeWidgetState.save(state, to: defaults)
        reloadPicture()
        return true
    }
}
