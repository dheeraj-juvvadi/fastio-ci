import Combine
import Foundation

/// A cache status request may still be unwinding when the budget expires.
/// Resume the caller immediately. The cancelled worker has no player handle
/// or persistence side effects, so it cannot apply a late result.
@MainActor
final class ResumeMatchDeadline<Value: Sendable> {
    private var result: CheckedContinuation<Value?, Never>?
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    func run(for duration: Duration, work: @escaping @Sendable () async -> Value?) async -> Value? {
        guard result == nil, !Task.isCancelled else { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                result = continuation
                timer = Task { [weak self] in
                    do { try await Task.sleep(for: duration) } catch { return }
                    self?.cancel()
                }
                worker = Task(priority: .background) { [weak self] in
                    guard !Task.isCancelled else { return }
                    let value = await work()
                    if !Task.isCancelled { self?.finish(value) }
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    func cancel() { finish(nil) }

    private func finish(_ value: Value?) {
        guard let result else { return }
        self.result = nil
        timer?.cancel()
        timer = nil
        worker?.cancel()
        worker = nil
        result.resume(returning: value)
    }
}

/// One per playback. It may return a different start time before loadfile.
/// It never opens a source, changes player state or seeks a running player.
@MainActor
final class ResumeMatchSession {
    private let key: ResumeMatchKey
    private let durationHint: Double?
    private let store: ResumeMatchStore
    private let read: ResumeMatchAudio.Read
    private let current: @MainActor () -> Bool
    private let history: @MainActor () -> WatchHistoryEntry?
    private let lookup = ResumeMatchDeadline<Double>()
    private var subscription: AnyCancellable?
    private var retired = false
    private var checked = false
    private var capture: Task<Void, Never>?
    private var captureID: UUID?
    private var capturing: ResumeMatchProgress?
    private var saved: ResumeMatchProgress?
    private var attempts = 0
    private var lastAttempt = -Double.infinity

    convenience init?(identity: PlaybackIdentity, profileID: UUID?, source: SeekAudioInput?) {
        guard let source, let profileID, Settings.shared.activeProfileID == profileID,
              !IsolatedRun.isActive, !SnapshotHarness.isActive, !OfflinePlaybackHarness.isActive,
              let key = ResumeMatchKey(profile: profileID, item: identity.itemID, type: identity.mediaType,
                                       season: identity.season, episode: identity.episode, input: source) else { return nil }
        let item = identity.itemID, type = identity.mediaType.rawValue
        let season = identity.season, episode = identity.episode
        self.init(key: key, durationHint: identity.durationSeconds, store: .shared, read: ResumeMatchAudio.reader(source),
                  current: { Settings.shared.activeProfileID == profileID && Settings.shared.profiles.contains { $0.id == profileID } },
                  history: {
            guard let row = WatchHistory.shared.entry(itemID: item, season: season, episode: episode),
                  row.itemID == item, row.mediaType == type, row.season == season, row.episode == episode else { return nil }
            return row
        })
        subscription = Settings.shared.$activeProfileID.removeDuplicates().dropFirst().sink { [weak self] next in
            if next != profileID { self?.retire() }
        }
    }

    init(key: ResumeMatchKey, durationHint: Double?, store: ResumeMatchStore,
         read: @escaping ResumeMatchAudio.Read, current: @escaping @MainActor () -> Bool,
         history: @escaping @MainActor () -> WatchHistoryEntry?) {
        self.key = key
        self.durationHint = durationHint
        self.store = store
        self.read = read
        self.current = current
        self.history = history
    }

    private func progress(_ position: Double) -> ResumeMatchProgress? {
        guard !retired, current(), let entry = history() else { return nil }
        return ResumeMatchProgress(entry: entry, requested: position)
    }

    func retire() {
        retired = true
        subscription = nil
        lookup.cancel()
        cancelCheckpoint()
    }

    private func cancelCheckpoint() {
        capture?.cancel()
        capture = nil
        captureID = nil
        capturing = nil
    }

    /// Call after the existing pause or stop progress write. A quick pause
    /// and resume cancels before any decoding. No per-frame or periodic job.
    func checkpoint(position: Double, duration: Double, ready: Bool, stopping: Bool = false,
                    excluding segments: [SkipSegment] = []) {
        guard ready, duration.isFinite, let point = progress(position),
              abs(point.duration - duration) < 0.25,
              ResumeMatchProgress.interior(point.position, duration: duration, excluding: segments) else {
            cancelCheckpoint()
            return
        }
        guard point != saved, point != capturing else { return }
        cancelCheckpoint()
        let now = ProcessInfo.processInfo.systemUptime
        guard attempts < 6, stopping || now - lastAttempt >= 15 else { return }
        let id = UUID()
        captureID = id
        capturing = point
        // A normal close can release the owning player immediately. Keep only
        // this small session alive until the bounded capture has drained.
        capture = Task(priority: .background) { [self] in
            defer {
                if captureID == id { captureID = nil; capture = nil; capturing = nil }
            }
            if !stopping {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            }
            guard captureID == id, !Task.isCancelled, progress(position) == point else { return }
            attempts += 1
            lastAttempt = ProcessInfo.processInfo.systemUptime
            let deadline = ResumeMatchDeadline<ResumeMatchPrint>()
            let print = await deadline.run(for: .seconds(2)) { [read] in
                await ResumeMatchAudio.capture(at: point.position, read: read)
            }
            guard let print, captureID == id, !Task.isCancelled, progress(position) == point else { return }
            if await store.save(print, for: key, progress: point), captureID == id { saved = point }
        }
    }

    /// A nil selection covers autoplay, remembered-source retries and starts
    /// from the beginning. This is one shot, regardless of the result.
    func adjusted(_ position: Double, explicitlySelectedBy profile: UUID?,
                  excluding segments: [SkipSegment] = []) async -> Double {
        guard !checked else { return position }
        checked = true
        guard profile == key.profile, !Task.isCancelled, let point = progress(position),
              ResumeMatchProgress.interior(position, duration: point.duration, excluding: segments) else { return position }
        var hint: Double?
        if let durationHint, durationHint.isFinite, durationHint > 0 {
            let difference = durationHint - point.duration
            guard abs(difference) <= min(120, point.duration * 0.1) else { return position }
            hint = difference
        }
        let delta = await lookup.run(for: .milliseconds(400)) { [key, store, read, hint] in
            guard let print = await store.previous(for: key, progress: point), !Task.isCancelled else { return nil }
            return await ResumeMatchAudio.offset(print, at: point.position, durationHint: hint, read: read)
        }
        guard let delta, !Task.isCancelled, progress(position) == point,
              ResumeMatchProgress.interior(position + delta, duration: point.duration + (hint ?? 0),
                                           excluding: segments) else { return position }
        return position + delta
    }
}
