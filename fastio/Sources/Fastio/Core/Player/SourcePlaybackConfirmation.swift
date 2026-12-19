import Foundation

/// A picker click produces a candidate. Only an advancing, decoder-ready
/// session for that exact candidate may replace the last working source.
@MainActor struct SourcePlaybackConfirmation {
    let generation: UInt64
    let playbackKey: String
    let attempt: PlaybackSourceAttempt
    private var progress = PlaybackStartupProgress()
    private var accepted: (() -> Void)?

    init(generation: UInt64, playbackKey: String, attempt: PlaybackSourceAttempt, accepted: @escaping () -> Void) {
        self.generation = generation
        self.playbackKey = playbackKey
        self.attempt = attempt
        self.accepted = accepted
    }

    mutating func observe(_ sample: PlaybackTelemetry, generation active: UInt64, scope: PlaybackSourceAttempt.Scope) -> Bool {
        guard accepted != nil, generation == active, attempt.scope == scope,
              WatchHistory.key(itemID: sample.itemID, season: sample.season, episode: sample.episode) == playbackKey else { return false }
        let playing = sample.readySource == attempt && !sample.paused && !sample.buffering
        // Telemetry arrives once per second; allow ordinary 1×–4× playback while discarding large seeks.
        guard progress.observe(position: sample.position, playing: playing, maximumStep: 6) else { return false }
        let save = accepted
        accepted = nil
        save?()
        return true
    }
}
