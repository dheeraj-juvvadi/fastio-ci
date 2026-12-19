import Foundation

/// Read and command the same live session. No command can target its replacement.
struct PlaybackControlSample: Equatable {
    var sessionID: UUID
    var mediaKey: String
    var position: Double
    var duration: Double
    var paused: Bool
    var buffering: Bool
    var rate: Double
    var ready: Bool
}

struct PlaybackControlCommand: Equatable {
    var position: Double? = nil
    var paused: Bool? = nil
    var rate: Double? = nil
    /// Percent, 0 to 100.
    var volume: Double? = nil

    var isValid: Bool {
        (position.map { $0.isFinite && $0 >= 0 } ?? true) &&
        (rate.map { $0.isFinite && $0 >= 0.25 && $0 <= 4.2 } ?? true) &&
        (volume.map { $0.isFinite && $0 >= 0 && $0 <= 100 } ?? true)
    }
    /// mpv commands are shared by the embedded and IPC adapters.
    var mpvCommands: [[String]] {
        var result: [[String]] = []
        if let position { result.append(["seek", String(position), "absolute+exact"]) }
        if let rate { result.append(["set", "speed", String(rate)]) }
        if let volume { result.append(["set", "volume", String(volume)]) }
        if let paused { result.append(["set", "pause", paused ? "yes" : "no"]) }
        return result
    }
}

@MainActor
protocol PlaybackControlling: AnyObject {
    var playbackControlSample: PlaybackControlSample? { get }
    @discardableResult func applyPlaybackControl(_ command: PlaybackControlCommand, sessionID: UUID) -> Bool
}
