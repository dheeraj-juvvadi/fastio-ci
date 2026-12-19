import Foundation

/// An immutable sample from the session that observed the transition.
struct PlaybackScrobbleEvent: Equatable, Sendable {
    let action: TrackingScrobbleAction
    let profileID: UUID?
    let entry: WatchHistoryEntry

    var percent: Double {
        guard entry.durationSeconds.isFinite, entry.durationSeconds > 0,
              entry.positionSeconds.isFinite else { return 0 }
        return min(100, max(0, entry.positionSeconds / entry.durationSeconds * 100))
    }
}

extension WatchHistoryEntry {
    /// Never turn a channel or a partially identified episode into a movie.
    var isScrobbleMedia: Bool {
        guard !itemID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch MediaType(rawValue: mediaType) {
        case .movie:
            return season == nil && episode == nil
        case .series, .tv:
            guard let season, let episode else { return false }
            return season >= 0 && episode >= 0
        default:
            return false
        }
    }
}

/// One instance per player session. The app's one-second display telemetry
/// cannot reliably report rapid pause/resume transitions or a backwards seek.
@MainActor
final class PlaybackScrobbleSession {
    private enum State { case waiting, playing, paused, stopped }

    private let identity: PlaybackIdentity
    private let profileID: UUID?
    private let now: () -> TimeInterval
    private let record: (WatchHistoryEntry, UUID?) -> Void
    private let send: (PlaybackScrobbleEvent) -> Void
    private weak var runtime: TrackingScrobbleRuntime?
    private var state = State.waiting
    private var seeking = false
    private var position: Double = 0
    private var duration: Double = 0
    private var lastReport = -Double.infinity
    private var lastReportedPosition: Double?
    private var ended = false

    init(identity: PlaybackIdentity, profileID: UUID?,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         record: @escaping (WatchHistoryEntry, UUID?) -> Void,
         send: @escaping (PlaybackScrobbleEvent) -> Void) {
        self.identity = identity
        self.profileID = profileID
        self.now = now
        self.record = record
        self.send = send
    }

    convenience init(identity: PlaybackIdentity, profileID: UUID?, sendToTrackers: Bool) {
        let enabled = sendToTrackers && !IsolatedRun.isActive && !SnapshotHarness.isActive
            && !OfflinePlaybackHarness.isActive
        let runtime = enabled ? TrackingScrobbleRuntime.shared : nil
        self.init(identity: identity, profileID: profileID, runtime: runtime, record: Self.recordLocally)
    }

    convenience init(identity: PlaybackIdentity, profileID: UUID?, runtime: TrackingScrobbleRuntime?,
                     record: @escaping (WatchHistoryEntry, UUID?) -> Void) {
        // Capture the connections once. Signing in to a different account
        // during playback must not give it the previous account's session.
        var targets: [ScrobbleTarget]?
        self.init(identity: identity, profileID: profileID, record: record) { [weak runtime] event in
            guard let runtime, let owner = event.profileID else { return }
            let recipients = targets ?? runtime.targets(for: owner)
            targets = recipients
            runtime.submit(event, to: recipients)
        }
        self.runtime = runtime
    }

    func observePosition(_ value: Double) {
        guard state != .stopped, !seeking, value.isFinite, value >= 0 else { return }
        position = value
    }

    func beginSeek() {
        guard state != .stopped else { return }
        seeking = true
    }

    func ready(position: Double, duration: Double, paused: Bool, reportSeek: Bool = true) {
        guard state != .stopped else { return }
        let first = state == .waiting
        let landed = seeking
        seeking = false
        observePosition(position)
        updateDuration(duration)
        let next: State = paused ? .paused : .playing
        let changed = next != state
        state = next
        if first { runtime?.attach(self) }
        if changed || (landed && reportSeek) {
            emit(paused ? .pause : .start)
        }
    }

    func pauseChanged(_ paused: Bool, duration: Double) {
        guard state == .playing || state == .paused else { return }
        let next: State = paused ? .paused : .playing
        guard next != state else { return }
        state = next
        updateDuration(duration)
        emit(paused ? .pause : .start)
    }

    func progress(duration: Double) {
        guard state == .playing, !seeking else { return }
        updateDuration(duration)
        guard position != lastReportedPosition, now() - lastReport >= 10 else { return }
        emit(.start)
    }

    func flush(duration: Double, isEnded: Bool) {
        guard state == .playing || state == .paused else { return }
        updateDuration(duration)
        ended = isEnded && !seeking
        if let sample = sample(isEnded: ended) { record(sample, profileID) }
    }

    func stop(duration: Double, isEnded: Bool) {
        let started = state == .playing || state == .paused
        state = .stopped
        guard started else { return }
        updateDuration(duration)
        emit(.stop, isEnded: isEnded && !seeking)
    }

    func terminate() {
        stop(duration: duration, isEnded: ended)
    }

    /// A late pause, heartbeat or teardown must not undo a deletion.
    func discard(profileID: UUID, entryKey: String?) {
        guard self.profileID == profileID, entryKey == nil || entryKey == identity.key else { return }
        state = .stopped
    }

    private func updateDuration(_ value: Double) {
        if value.isFinite, value > 0 { duration = value }
    }

    private func sample(isEnded: Bool) -> WatchHistoryEntry? {
        guard profileID != nil else { return nil }
        let entry = WatchHistoryEntry(
            id: identity.key, itemID: identity.itemID, mediaType: identity.mediaType.rawValue,
            title: identity.title, poster: identity.poster, positionSeconds: position,
            durationSeconds: duration, season: identity.season, episode: identity.episode,
            watched: WatchHistory.isProgressComplete(positionSeconds: position, durationSeconds: duration,
                                                      isEnded: isEnded)
        )
        return entry.isScrobbleMedia ? entry : nil
    }

    private func emit(_ action: TrackingScrobbleAction, isEnded: Bool = false) {
        guard let entry = sample(isEnded: isEnded) else { return }
        lastReport = now()
        lastReportedPosition = position
        record(entry, profileID)
        send(PlaybackScrobbleEvent(action: action, profileID: profileID, entry: entry))
    }

    private static func recordLocally(_ entry: WatchHistoryEntry, profileID: UUID?) {
        guard shouldRecord(entry, profileID: profileID, activeProfileID: Settings.shared.activeProfile?.id),
              let type = MediaType(rawValue: entry.mediaType) else { return }
        let history = WatchHistory.shared
        if let prior = history.entry(itemID: entry.itemID, season: entry.season, episode: entry.episode) {
            guard prior.updatedAt <= entry.updatedAt else { return }
            if prior.positionSeconds == entry.positionSeconds, prior.durationSeconds == entry.durationSeconds,
               prior.watched || !entry.watched { return }
        }
        history.recordPlayback(itemID: entry.itemID, mediaType: type, title: entry.title, poster: entry.poster,
                               position: entry.positionSeconds, duration: entry.durationSeconds,
                               season: entry.season, episode: entry.episode, isEnded: entry.watched)
    }

    static func shouldRecord(_ entry: WatchHistoryEntry, profileID: UUID?, activeProfileID: UUID?) -> Bool {
        guard let profileID, activeProfileID == profileID, entry.durationSeconds > 0 else { return false }
        return WatchHistory.shouldStoreProgress(positionSeconds: entry.positionSeconds,
                                                durationSeconds: entry.durationSeconds)
    }
}
