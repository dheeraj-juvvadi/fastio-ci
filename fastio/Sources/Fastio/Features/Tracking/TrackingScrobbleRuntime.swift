import Foundation
import Combine

// MARK: - Scrobble runtime
//
// One playback feed: the runtime mirrors `PlayerBridge`'s published `state`,
// `nowPlaying` and `telemetry` instead of polling mpv over IPC. A scrobble is
// emitted only on a transition — start when playback becomes `.playing`,
// pause/resume from the telemetry `paused` flag, stop when playback goes
// idle/failed or the session changes. Progress is `position / duration`.
//
// Provider dispatch mirrors `TrackingProviderRegistry`: every connected
// provider's scrobbler receives the event, and a failed one does not block the
// others.

@MainActor
public final class TrackingScrobbleRuntime {
    public static let shared = TrackingScrobbleRuntime()

    private var cancellables: [AnyCancellable] = []

    private var identity: PlaybackIdentity?
    private var media: TrackingMediaReference?
    private var lastTelemetry: PlaybackTelemetry?
    private var state: PlaybackState = .idle
    private var started = false
    private var paused = false
    private var lastPercent: Double = 0
    private let coalescer = ScrobbleCoalescer()
    /// Tracks how many providers still owe a stop attempt, so the persisted
    /// record outlives a success on one provider while another still retries.
    private let stopLedger = StopLedger()

    private init() {}

    deinit {
        cancellables.forEach { $0.cancel() }
    }

    /// Idempotent; called by the tracking settings surface and by the sync
    /// service bootstrap.
    @MainActor
    public func start() {
        guard cancellables.isEmpty else { return }

        cancellables.append(
            PlayerBridge.shared.$nowPlaying
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] identity in
                    // `receive(on: .main)` guarantees the queue; the closure
                    // itself is not actor-isolated.
                    MainActor.assumeIsolated { self?.handleNowPlaying(identity) }
                }
        )
        cancellables.append(
            PlayerBridge.shared.$state
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] state in
                    MainActor.assumeIsolated { self?.handleState(state) }
                }
        )
        cancellables.append(
            PlayerBridge.shared.telemetryPublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] telemetry in
                    MainActor.assumeIsolated { self?.handleTelemetry(telemetry) }
                }
        )
        resumePendingStop()
    }

    /// `NSApplication.willTerminate`: a stop must not be lost with the process.
    /// Sending it persists the record before the request, so a quit in the
    /// middle of the retry window leaves it to the next launch.
    @MainActor
    public func terminate() {
        coalescer.flush { [weak self] action, percent in
            guard let self, let media = self.media else { return }
            self.dispatch(action, percent: percent, media: media)
        }
        stop()
    }

    // MARK: Session lifecycle

    private func handleNowPlaying(_ newIdentity: PlaybackIdentity?) {
        guard newIdentity != nil || identity != nil else { return }
        guard newIdentity?.key != identity?.key else { return }

        // Events queued for the previous media are meaningless now.
        coalescer.reset()
        stop()
        identity = newIdentity
        lastTelemetry = nil
        lastPercent = 0
        if let newIdentity {
            media = TrackingMediaReference.from(entry: WatchHistoryEntry(
                id: newIdentity.key,
                itemID: newIdentity.itemID,
                mediaType: newIdentity.mediaType == .series || newIdentity.mediaType == .tv
                    ? MediaType.series.rawValue
                    : newIdentity.mediaType.rawValue,
                title: newIdentity.title,
                poster: newIdentity.poster,
                season: newIdentity.season,
                episode: newIdentity.episode
            ))
        } else {
            media = nil
        }
    }

    /// The history row a pending stop is persisted around, so it can be rebuilt
    /// into a `TrackingMediaReference` on the next launch.
    private var historyEntry: WatchHistoryEntry? {
        guard let identity else { return nil }
        return WatchHistoryEntry(
            id: identity.key,
            itemID: identity.itemID,
            mediaType: identity.mediaType == .series || identity.mediaType == .tv
                ? MediaType.series.rawValue
                : identity.mediaType.rawValue,
            title: identity.title,
            poster: identity.poster,
            season: identity.season,
            episode: identity.episode
        )
    }

    private func handleState(_ newState: PlaybackState) {
        state = newState
        switch newState {
        case .playing:
            guard media != nil else { return }
            if started {
                if paused {
                    paused = false
                    send(.start, percent: currentPercent())
                }
            } else {
                started = true
                paused = false
                send(.start, percent: currentPercent())
            }
        case .idle, .failed:
            stop()
        case .launching, .buffering, .switchingServer:
            break
        }
    }

    private func handleTelemetry(_ telemetry: PlaybackTelemetry?) {
        guard let telemetry, let identity, media != nil else { return }
        guard telemetry.itemID == identity.itemID,
              telemetry.season == identity.season,
              telemetry.episode == identity.episode else { return }

        lastTelemetry = telemetry
        guard started else { return }

        if telemetry.paused, !paused {
            paused = true
            send(.pause, percent: currentPercent())
        } else if !telemetry.paused, paused, state == .playing {
            paused = false
            send(.start, percent: currentPercent())
        }
    }

    // MARK: Emission

    private func stop() {
        guard started, media != nil else {
            started = false
            paused = false
            return
        }
        let percent = max(currentPercent(), lastPercent)
        started = false
        paused = false
        send(.stop, percent: percent)
    }

    private func currentPercent() -> Double {
        guard let lastTelemetry, lastTelemetry.duration > 0 else { return lastPercent }
        return min(max(lastTelemetry.position / lastTelemetry.duration * 100, 0), 100)
    }

    private func send(_ action: TrackingScrobbleAction, percent: Double) {
        guard media != nil else { return }
        let clamped = min(max(percent, 0), 100)
        lastPercent = clamped
        // A pause/resume storm collapses to the final state: Trakt allows about
        // one scrobble per second and blocks the host on a 429.
        coalescer.submit(action, percent: clamped) { [weak self] action, percent in
            guard let self, let media = self.media else { return }
            self.dispatch(action, percent: percent, media: media)
        }
    }

    private func dispatch(_ action: TrackingScrobbleAction, percent: Double,
                          media: TrackingMediaReference) {
        let clamped = min(max(percent, 0), 100)
        let store = TrackingCredentialStore.shared
        if action == .stop {
            dispatchStop(media: media, percent: clamped, store: store, attempt: 0)
            return
        }
        if store.isConnected(.trakt) {
            Task {
                do {
                    try await TraktClient.shared.scrobble(action: action, media: media, progressPercent: clamped)
                } catch {
                    print("[fastio] trakt scrobble \(action.rawValue) failed: \(error.localizedDescription)")
                }
            }
        }
        if store.isConnected(.simkl) {
            Task {
                do {
                    try await SimklClient.shared.scrobble(action: action, media: media, progressPercent: clamped)
                } catch {
                    print("[fastio] simkl scrobble \(action.rawValue) failed: \(error.localizedDescription)")
                }
            }
        }
        if store.hasWriteSession(.mdblist) {
            Task {
                do {
                    try await MdbListClient.shared.scrobble(action: action, media: media, progressPercent: clamped)
                } catch {
                    print("[fastio] mdblist scrobble \(action.rawValue) failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: Stop durability

    /// Sends the final stop to every connected provider. The record is written
    /// before the attempts, so a quit while the retry is pending keeps it for
    /// the next launch. `attempt` 0 means the first try (one retry owed),
    /// 1 means the retry itself (no further retry).
    private func dispatchStop(media: TrackingMediaReference, percent: Double,
                              store: TrackingCredentialStore, attempt: Int) {
        let providers = [
            store.isConnected(.trakt),
            store.isConnected(.simkl),
            store.hasWriteSession(.mdblist)
        ]
        guard providers.contains(true) else {
            PendingScrobbleStopStore.clear()
            return
        }
        if attempt == 0, let entry = historyEntry {
            PendingScrobbleStopStore.save(PendingScrobbleStop(entry: entry, percent: percent))
        }
        let attempts = providers.filter { $0 }.count
        stopLedger.begin(attempts: attempts)
        let sends: [(Bool, String, () async throws -> Void)] = [
            (providers[0], "trakt", { try await TraktClient.shared.scrobble(
                action: .stop, media: media, progressPercent: percent
            ) }),
            (providers[1], "simkl", { try await SimklClient.shared.scrobble(
                action: .stop, media: media, progressPercent: percent
            ) }),
            (providers[2], "mdblist", { try await MdbListClient.shared.scrobble(
                action: .stop, media: media, progressPercent: percent
            ) })
        ]
        for (enabled, provider, send) in sends where enabled {
            sendStop(attempt: attempt, send: send, provider: provider)
        }
    }

    private func sendStop(attempt: Int, send: @escaping () async throws -> Void,
                          provider: String) {
        Task { [weak self] in
            guard let self else { return }
            var delay: TimeInterval?
            do {
                try await send()
            } catch {
                delay = ScrobbleStopRetry.delay(action: .stop, attempts: attempt, error: error)
                if delay == nil {
                    print("[fastio] scrobble stop failed: \(provider) \(error.localizedDescription)")
                }
            }
            if delay != nil { stopLedger.retryScheduled() }
            if stopLedger.settled(needsRetry: delay != nil) {
                PendingScrobbleStopStore.clear()
            }
            guard let delay else { return }
            try? await Task.sleep(for: .seconds(delay))
            do {
                try await send()
            } catch {
                print("[fastio] scrobble stop retry failed: \(error.localizedDescription)")
            }
            if stopLedger.retryFinished() {
                PendingScrobbleStopStore.clear()
            }
        }
    }

    /// A stop that was still owed when the app quit is sent once, now, with no
    /// further retry.
    @MainActor
    private func resumePendingStop() {
        guard let record = PendingScrobbleStopStore.load() else { return }
        let media = TrackingMediaReference.from(entry: record.entry)
        dispatchStop(
            media: media,
            percent: min(max(record.percent, 0), 100),
            store: TrackingCredentialStore.shared,
            attempt: max(record.attempts, 1)
        )
    }
}

/// Tracks how many providers still owe a stop attempt. The persisted record is
/// written before any attempt and may only be cleared once nothing is left to
/// send, so a success on one provider cannot drop another provider's retry.
final class StopLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var outstanding = 0
    private var retryOwed = false
    private var retriesInFlight = 0

    func begin(attempts: Int) {
        lock.lock()
        defer { lock.unlock() }
        outstanding = attempts
        retryOwed = false
    }

    func retryScheduled() {
        lock.lock()
        defer { lock.unlock() }
        retriesInFlight += 1
    }

    /// True when the persisted record may be cleared.
    func settled(needsRetry: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if needsRetry { retryOwed = true }
        outstanding = max(outstanding - 1, 0)
        return outstanding == 0 && !retryOwed
    }

    func retryFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        retriesInFlight = max(retriesInFlight - 1, 0)
        if retriesInFlight == 0 {
            retryOwed = false
            outstanding = 0
        }
        return retriesInFlight == 0
    }
}
