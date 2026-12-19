import Foundation

/// Trakt scrobbles are limited to about one per second, and a 429 blocks the
/// whole tracker host — sync included — for at least 30 s. A pause/resume storm
/// must therefore collapse into the final state instead of one POST per toggle.
///
/// Inside the minimum interval only the latest state is kept: pause then resume
/// sends nothing extra, and a rapid seek/pause flurry costs one request.
@MainActor
final class ScrobbleCoalescer {
    struct Pending {
        var action: TrackingScrobbleAction
        var percent: Double
    }

    let minimumInterval: TimeInterval
    private let now: () -> Date
    private var lastSentAt = Date.distantPast
    private(set) var pending: Pending?
    private var flushTask: Task<Void, Never>?

    init(minimumInterval: TimeInterval = 1, now: @escaping () -> Date = Date.init) {
        self.minimumInterval = minimumInterval
        self.now = now
    }

    func submit(
        _ action: TrackingScrobbleAction,
        percent: Double,
        send: @escaping @MainActor (TrackingScrobbleAction, Double) -> Void
    ) {
        let timestamp = now()
        // A stop is rare (once per session) and the one event that must never
        // be dropped or delayed: without it the provider keeps the title in its
        // "watching" list. It always wins the window.
        if action == .stop {
            pending = nil
            flushTask?.cancel()
            flushTask = nil
            lastSentAt = timestamp
            send(action, percent)
            return
        }
        let earliest = lastSentAt.addingTimeInterval(minimumInterval)
        if timestamp >= earliest {
            pending = nil
            flushTask?.cancel()
            flushTask = nil
            lastSentAt = timestamp
            send(action, percent)
            return
        }
        pending = Pending(action: action, percent: percent)
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(earliest.timeIntervalSince(timestamp)))
            guard let self, !Task.isCancelled else { return }
            self.flushTask = nil
            guard let next = self.pending else { return }
            self.pending = nil
            self.lastSentAt = self.now()
            send(next.action, next.percent)
        }
    }

    /// A queued event belongs to the media it was captured for; drop it when
    /// the session moves on.
    func reset() {
        pending = nil
        flushTask?.cancel()
        flushTask = nil
    }

    /// Sends whatever is still queued right now. Session end and app
    /// termination use this so a queued event is never lost with the process.
    func flush(send: @escaping @MainActor (TrackingScrobbleAction, Double) -> Void) {
        flushTask?.cancel()
        flushTask = nil
        guard let next = pending else { return }
        pending = nil
        lastSentAt = now()
        send(next.action, next.percent)
    }
}
