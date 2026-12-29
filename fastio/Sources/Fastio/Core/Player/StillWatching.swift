import Foundation

/// "Are you still watching?" from NuvioDesktop 0.1.44 (`PlayerStillWatching.kt`).
/// After `threshold` consecutive automatic episode advances, the next
/// automatic advance pauses at the Up next threshold and asks first. Nothing
/// answers within 60 s: playback stops and the player closes.
enum StillWatching {
    static let defaultThreshold = 3
    static let thresholds = 2...6
    static let countdownSeconds = 60

    enum Outcome: Equatable, Sendable {
        /// The viewer resumed the current episode while asked. Up next is
        /// dismissed for this episode and the streak starts over.
        case kept
        /// Exit was chosen or the countdown ran out.
        case exited
    }

    static func clamp(_ threshold: Int) -> Int {
        min(thresholds.upperBound, max(thresholds.lowerBound, threshold))
    }

    /// `shouldEnterStillWatchingPrompt`. An unaired next episode never gets a
    /// plan in Fastio, so `hasNext` already implies it has aired.
    static func shouldPrompt(enabled: Bool, autoplayNext: Bool, hasNext: Bool,
                             consecutiveAutoPlays: Int, threshold: Int) -> Bool {
        enabled && autoplayNext && hasNext && consecutiveAutoPlays >= clamp(threshold)
    }

    static func shouldPrompt(_ playback: PlaybackSettings, hasNext: Bool, consecutiveAutoPlays: Int) -> Bool {
        shouldPrompt(enabled: playback.upNext.stillWatching, autoplayNext: playback.autoplayNextEpisode,
                     hasNext: hasNext, consecutiveAutoPlays: consecutiveAutoPlays,
                     threshold: playback.upNext.stillWatchingThreshold)
    }

    /// `nextConsecutiveAutoPlayCount`: any explicit advance starts over.
    static func nextCount(current: Int, automatic: Bool) -> Int {
        automatic ? current &+ 1 : 0
    }
}

/// Consecutive automatic advances, owned by `PlayerBridge` across sessions.
/// A count survives only a real advance to the episode it was armed for, or a
/// restart of the same episode inside one chain (source replacement, startup
/// fallback). Anything else, including a profile change, starts over.
struct StillWatchingStreak: Equatable, Sendable {
    struct Advance: Equatable, Sendable {
        let episode: String
        let automatic: Bool
    }

    private(set) var count = 0
    private(set) var episode: String?
    private(set) var pending: Advance?

    static func key(itemID: String?, season: Int?, episode: Int?) -> String? {
        guard let itemID, !itemID.isEmpty, season != nil || episode != nil else { return nil }
        return "\(itemID)|\(season ?? -1)|\(episode ?? -1)"
    }

    /// Up next is about to start `episode`.
    mutating func advancing(to episode: String?, automatic: Bool) {
        pending = episode.map { Advance(episode: $0, automatic: automatic) }
    }

    /// A play began. Returns the count this session should use.
    @discardableResult
    mutating func began(_ key: String?) -> Int {
        defer { pending = nil }
        if let key, let pending, pending.episode == key {
            count = StillWatching.nextCount(current: count, automatic: pending.automatic)
        } else if key == nil || key != episode {
            count = 0
        }
        episode = key
        return count
    }

    /// The viewer answered the prompt by staying.
    mutating func answered() {
        count = 0
        pending = nil
    }

    mutating func reset() {
        count = 0
        episode = nil
        pending = nil
    }
}

/// One session's prompt. Times are monotonic seconds (`systemUptime`).
/// It opens at most once per session and never reopens after an answer,
/// so a late OSC message or a stale timer cannot ask twice.
struct StillWatchingPrompt: Equatable, Sendable {
    private(set) var deadline: Double?
    private(set) var sawPause = false
    private(set) var resolved = false

    var isOpen: Bool { deadline != nil }

    /// `paused` is the player state when the prompt opens. Nuvio answers the
    /// prompt when playback resumes after a pause, so an already paused player
    /// counts as that pause.
    mutating func open(now: Double, paused: Bool,
                       seconds: Int = StillWatching.countdownSeconds) -> Bool {
        guard deadline == nil, !resolved, now.isFinite else { return false }
        deadline = now + Double(max(1, seconds))
        sawPause = paused
        return true
    }

    /// True when this change answers the prompt (resume after the pause).
    mutating func pauseChanged(_ paused: Bool) -> Bool {
        guard isOpen else { return false }
        if paused {
            sawPause = true
            return false
        }
        guard sawPause else { return false }
        close()
        return true
    }

    func remaining(now: Double) -> Int {
        guard let deadline else { return 0 }
        return max(0, Int((deadline - now).rounded(.up)))
    }

    func expired(now: Double) -> Bool {
        guard let deadline else { return false }
        return now >= deadline
    }

    mutating func close() {
        deadline = nil
        sawPause = false
        resolved = true
    }
}
