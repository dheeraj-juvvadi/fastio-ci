import Foundation

/// Where audio fingerprints and keyframe statistics come from. Production uses
/// mpv over nvp's local proxy in cache-only mode; tests inject fixtures.
struct LocalSkipSources: Sendable {
    var fingerprint: @Sendable (_ start: Double, _ length: Double) async -> AudioFingerprint?
    var keyframes: @Sendable (_ start: Double, _ length: Double) async -> [KeyframeStat]?

    static func nvp(mpv: String, proxy: @escaping @Sendable () async -> URL?) -> LocalSkipSources {
        LocalSkipSources(
            fingerprint: { start, length in
                guard let url = await proxy() else { return nil }
                return await LocalSkipDecoder.fingerprint(mpv: mpv, input: url.absoluteString,
                                                          start: start, length: length)
            },
            keyframes: { start, length in
                guard let url = await proxy() else { return nil }
                return await LocalSkipDecoder.keyframes(mpv: mpv, input: url.absoluteString,
                                                        start: start, length: length)
            })
    }

    /// mpv over nvp, or nil when mpv is not installed.
    static func standard() -> LocalSkipSources? {
        guard let mpv = LocalSkipDecoder.mpvPath() else { return nil }
        return .nvp(mpv: mpv, proxy: { await NvpDaemonClient.shared.proxyURL() })
    }
}

/// When the bytes a window needs should already be resident. nvp keeps the
/// file head on disk and reads about 120 s ahead; a wrong guess only costs a
/// cache-only miss, never a download.
enum LocalSkipPlan {
    static let headMax = 600.0, headShare = 0.35, tailSpan = 360.0, readAhead = 110.0
    static let minDuration = 300.0

    static func headWindow(duration: Double) -> (start: Double, length: Double) {
        (0, min(headMax, headShare * duration))
    }

    static func tailWindow(duration: Double) -> (start: Double, length: Double) {
        let start = max(0, duration - tailSpan)
        return (start, duration - start)
    }

    static func headReady(position: Double, duration: Double) -> Bool {
        duration >= minDuration && position >= headWindow(duration: duration).length + 5
    }

    static func tailReady(position: Double, duration: Double) -> Bool {
        duration >= minDuration && position >= duration - readAhead && position < duration - 15
    }
}

/// One per playback session. Merges online segments with on-device detection
/// and reports the result through `emit` whenever either side changes.
@MainActor
final class LocalSkipCoordinator {
    /// Others compared per intro search; bounds work as a season fills up.
    nonisolated static let maxComparisons = 8

    private enum Kind { case head, tail }

    private let series: String
    private let season: Int
    private let episode: Int
    private let store: LocalSkipStore
    private let sources: LocalSkipSources
    private let emit: @MainActor ([SkipSegment]) -> Void
    private var online: [SkipSegment] = []
    private var intro: (start: Double, end: Double)?
    private var creditsStart: Double?
    private var duration = 0.0
    private var headDone = false
    private var tailDone = false
    private var loading: Task<Void, Never>?
    private var job: (kind: Kind, generation: Int, task: Task<Void, Never>)?
    private var generation = 0
    private var stopped = false

    init(series: String, season: Int, episode: Int, store: LocalSkipStore = .shared,
         sources: LocalSkipSources, emit: @escaping @MainActor ([SkipSegment]) -> Void) {
        self.series = series; self.season = season; self.episode = episode
        self.store = store; self.sources = sources; self.emit = emit
    }

    /// Episodes only (intros are found by comparing episodes), when enabled
    /// and mpv is available.
    convenience init?(identity: PlaybackIdentity, settings: SkipSourceSettings,
                      emit: @escaping @MainActor ([SkipSegment]) -> Void) {
        guard settings.localDetection, let season = identity.season, let episode = identity.episode,
              let sources = LocalSkipSources.standard() else { return nil }
        self.init(series: identity.itemID, season: season, episode: episode, sources: sources, emit: emit)
    }

    var segments: [SkipSegment] {
        SkipSegment.merging(online: online,
                            local: SkipSegment.local(intro: intro, creditsStart: creditsStart, duration: duration))
    }

    func setOnline(_ segments: [SkipSegment]) {
        online = segments
        publish()
    }

    /// Call on every position update. `stalled` covers buffering and seeking:
    /// the side decoder never competes with a player that is waiting for data.
    func observe(position: Double, duration: Double, stalled: Bool) {
        guard !stopped, duration.isFinite, duration > 0, position.isFinite else { return }
        if self.duration == 0 {
            self.duration = duration
            loadStored()
            return
        }
        if stalled {
            if let job {
                job.task.cancel()
                if job.kind == .head { headDone = false } else { tailDone = false }
                self.job = nil
            }
            return
        }
        guard job == nil, loading == nil else { return }
        if !headDone, LocalSkipPlan.headReady(position: position, duration: duration) {
            headDone = true
            begin(.head)
        } else if !tailDone, LocalSkipPlan.tailReady(position: position, duration: duration) {
            tailDone = true
            begin(.tail)
        }
    }

    func stop() {
        stopped = true
        loading?.cancel(); loading = nil
        job?.task.cancel(); job = nil
    }

    private func publish() {
        guard !stopped else { return }
        emit(segments)
    }

    private func loadStored() {
        let (store, series, season, episode, duration) = (store, series, season, episode, duration)
        loading = Task { [weak self] in
            let all = await store.episodes(series: series, season: season)
            let mine = all[String(episode)].flatMap { $0.matches(duration: duration) ? $0 : nil }
            let found = mine?.head == nil ? nil
                : await Task.detached(priority: .background) { Self.intro(for: episode, in: all) }.value
            guard let self, !self.stopped, !Task.isCancelled else { return }
            self.loading = nil
            guard let mine else { return }
            self.headDone = mine.head != nil
            self.tailDone = mine.tail != nil || mine.creditsStart != nil
            self.creditsStart = mine.creditsStart
            self.intro = found ?? mine.intro.flatMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
            if self.intro != nil || self.creditsStart != nil { self.publish() }
        }
    }

    private func begin(_ kind: Kind) {
        generation += 1
        let generation = generation, duration = duration, sources = sources
        let task = Task { [weak self] in
            switch kind {
            case .head:
                let window = LocalSkipPlan.headWindow(duration: duration)
                if let fingerprint = await sources.fingerprint(window.start, window.length), !Task.isCancelled {
                    await self?.finishHead(fingerprint)
                }
            case .tail:
                // One side decoder at a time: audio first, then keyframes.
                let window = LocalSkipPlan.tailWindow(duration: duration)
                let fingerprint = await sources.fingerprint(window.start, window.length)
                let frames = Task.isCancelled ? nil : await sources.keyframes(window.start, window.length)
                if !Task.isCancelled, fingerprint != nil || frames != nil {
                    await self?.finishTail(fingerprint, frames ?? [])
                }
            }
            self?.ended(generation)
        }
        job = (kind, generation, task)
    }

    private func ended(_ generation: Int) {
        if job?.generation == generation { job = nil }
    }

    private func finishHead(_ fingerprint: AudioFingerprint) async {
        guard !stopped else { return }
        let encoded = fingerprint.encoded(), episode = episode
        let all = await store.update(series: series, season: season, episode: episode, duration: duration) {
            $0.head = encoded
        }
        let found = await Task.detached(priority: .background) { Self.intro(for: episode, in: all) }.value
        guard !stopped, let found else { return }
        // Publish with the state change; persisting can follow.
        intro = found
        publish()
        await store.update(series: series, season: season, episode: episode, duration: duration) {
            $0.intro = [found.start, found.end]
        }
    }

    private func finishTail(_ fingerprint: AudioFingerprint?, _ frames: [KeyframeStat]) async {
        guard !stopped else { return }
        let encoded = fingerprint?.encoded(), episode = episode, duration = duration
        let all = await store.update(series: series, season: season, episode: episode, duration: duration) {
            if let encoded { $0.tail = encoded }
        }
        let others = Self.recent(all, excluding: episode).compactMap(\.tailFingerprint)
        let start = await Task.detached(priority: .background) {
            LocalSkipAnalysis.creditsStart(tail: fingerprint, otherTails: others, keyframes: frames, duration: duration)
        }.value
        guard !stopped, let start else { return }
        creditsStart = start
        publish()
        await store.update(series: series, season: season, episode: episode, duration: duration) {
            $0.creditsStart = start
        }
    }

    nonisolated private static func recent(_ all: [String: LocalSkipStore.Episode], excluding episode: Int)
        -> [LocalSkipStore.Episode] {
        all.filter { $0.key != String(episode) }.map(\.value)
            .sorted { $0.updated > $1.updated }.prefix(maxComparisons).map { $0 }
    }

    nonisolated static func intro(for episode: Int, in all: [String: LocalSkipStore.Episode])
        -> (start: Double, end: Double)? {
        guard let mine = all[String(episode)]?.headFingerprint else { return nil }
        let others = recent(all, excluding: episode).compactMap(\.headFingerprint)
        guard !others.isEmpty, let range = LocalSkipAnalysis.intro(episode: mine, others: others) else { return nil }
        return (range.lowerBound, range.upperBound)
    }
}
