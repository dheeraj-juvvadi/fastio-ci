import Foundation

struct PlaybackTimeline: Sendable {
    let id: UUID
    let startedAt: ContinuousClock.Instant
    private let playbackKey: String?
    private let write: @Sendable (String) -> Void

    /// A handoff can re-enter source selection for the same intent. Only the
    /// caller knows whether this is a new tap, so reuse is explicitly scoped
    /// to its current timeline rather than a process-wide key cache.
    init(playbackKey: String? = nil, reusing previous: PlaybackTimeline? = nil,
         intentID: UUID? = nil, startedAt: ContinuousClock.Instant = .now,
         write: @escaping @Sendable (String) -> Void) {
        if let playbackKey, let previous, previous.playbackKey == playbackKey,
           intentID == nil || intentID == previous.id {
            self = previous
            return
        }
        id = intentID ?? UUID()
        self.startedAt = startedAt
        self.playbackKey = playbackKey
        self.write = write
        record("tap", at: startedAt)
    }

    func record(_ stage: String, at time: ContinuousClock.Instant = .now) {
        guard let label = Self.safeStage(stage) else { return }
        let components = max(.zero, startedAt.duration(to: time)).components
        let milliseconds = components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000
        write("play \(id.uuidString.prefix(8)) +\(milliseconds)ms \(label)")
    }

    // Only fixed stage names leave the player. Older callers append a source
    // fingerprint, a quality label or other data supplied by an addon.
    private static func safeStage(_ stage: String) -> String? {
        switch stage {
        case "tap", "streams ready", "streams ready (remembered addon)", "source selected",
             "remembered source", "remembered peer source", "resolve begin", "link requestdl",
             "link cached", "link cached / addon URL", "resolved link handoff", "season pack next",
             "mpv initialize begin", "mpv initialized", "player window presented", "renderer ready",
             "embedded direct", "nvp open", "daemon embedded acknowledged", "daemon open acknowledged",
             "proxy URL ready (not media bytes)", "collecting 2 s before playback (slow supply measured)",
             "loadfile submitted direct", "loadfile submitted proxy", "mpv file loaded (demux ready)",
             "mpv playback restart (decoder ready)", "first frame", "playback clock advancing (not display proof)",
             "quick start", "upgrade warming", "upgrade not ready in 90 s; staying on start source",
             "upgrade skipped: durations differ", "upgrade open failed; staying on start source",
             "switching to upgrade", "upgrade complete", "upgrade failed to decode; back to start source",
             "buffer recovery at current playhead":
            return stage
        default:
            if stage.hasPrefix("source selected id=") { return "source selected" }
            if stage.hasPrefix("quick start; upgrade to ") { return "quick start" }
            return nil
        }
    }
}

/// A resume timestamp or a single time-pos observation is not advancement.
/// This is a player-clock milestone; only display observation proves visibility.
struct PlaybackStartupProgress {
    private var baseline: Double?
    private var recorded = false

    mutating func observe(position: Double, playing: Bool, maximumStep: Double = 1) -> Bool {
        guard !recorded, position.isFinite, position >= 0 else { return false }
        guard playing else { baseline = nil; return false }
        guard let previous = baseline else { baseline = position; return false }
        baseline = position
        guard position > previous, position - previous < maximumStep else { return false }
        recorded = true
        return true
    }
}
