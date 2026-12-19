import Foundation

struct PlaybackTimeline: Sendable {
    let id = UUID()
    private let started = ContinuousClock.now
    private let write: @Sendable (String) -> Void

    init(write: @escaping @Sendable (String) -> Void) {
        self.write = write
        record("tap")
    }

    func record(_ stage: String) {
        let components = started.duration(to: .now).components
        let milliseconds = components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000
        write("play \(id.uuidString.prefix(8)) +\(milliseconds)ms \(stage)")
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
