import Foundation

/// mpv's keep-open path can restart with both streams at EOF and seek to
/// the exact duration to display a last frame. That second seek did not
/// come from the viewer. Keep it out of history and nvp's seek commits.
struct EmbeddedSeekRecovery {
    enum End: Equatable {
        case normal, waitForJump, checking, failed, retry(Double)
    }

    private struct Attempt {
        enum Phase { case seeking, emptyRestart, lastFrame, checking, retrying }
        let target: Double
        let duration: Double
        let started: TimeInterval
        var phase = Phase.seeking
    }

    private var attempt: Attempt?
    // A restart, another gesture or the retry's own seek cannot refill this.
    private var spent = false

    var awaitingLanding: Bool { attempt != nil }

    mutating func supersede() { attempt = nil }

    /// False for the internal final-frame jump and our own exact retry.
    /// A second ordinary seek, including a seek to the end, always wins.
    mutating func seek(to target: Double?, duration: Double, atEOF: Bool, now: TimeInterval) -> Bool {
        if let attempt, let target {
            // mpv notifies restart before keep-open seeks to the end. Two
            // rapid viewer seeks have no intervening restart at EOF.
            if attempt.phase != .seeking, atEOF, abs(target - attempt.duration) <= 0.001 {
                if attempt.phase == .emptyRestart { self.attempt?.phase = .lastFrame }
                return false
            }
            if attempt.phase == .retrying, abs(target - attempt.target) <= 0.001 { return false }
        }
        attempt = nil
        guard !atEOF, let target, target.isFinite, target >= 0, duration.isFinite,
              target < duration - 5 else { return true }
        attempt = Attempt(target: target, duration: duration, started: now)
        return true
    }

    func acceptsPosition(_ seconds: Double) -> Bool {
        guard let attempt else { return true }
        return attempt.phase == .seeking && seconds < attempt.duration - 5
    }

    /// A restart can be queued before the internal seek, but read back
    /// after it. Do not publish that position or mark the seek as landed.
    mutating func restart(at seconds: Double?, atEOF: Bool) -> Bool {
        guard let attempt else { return true }
        if atEOF {
            if attempt.phase == .seeking { self.attempt?.phase = .emptyRestart }
            return false
        }
        if attempt.phase != .seeking {
            guard let seconds, seconds.isFinite, seconds >= 0, seconds < attempt.duration - 5 else { return false }
        }
        self.attempt = nil
        return true
    }

    mutating func end(keepOpen: Bool, now: TimeInterval, canWait: Bool = true) -> End {
        guard let attempt else { return .normal }
        guard keepOpen else { return .failed }
        if attempt.phase == .checking { return .checking }
        // The failure and fallback occurred in the same playloop turn.
        // Never replay an old target after a long outage or ordinary EOF.
        guard !spent, (0...1).contains(now - attempt.started) else { return .failed }
        guard attempt.phase == .lastFrame else { return canWait ? .waitForJump : .failed }
        spent = true
        self.attempt?.phase = .checking
        return .retry(attempt.target)
    }

    mutating func beginRetry(now: TimeInterval) -> Bool {
        guard let attempt, attempt.phase == .checking, (0...1).contains(now - attempt.started) else { return false }
        self.attempt?.phase = .retrying
        return true
    }

    static func canRetry(_ health: NvpOriginHealth?, key: String) -> Bool {
        guard !key.isEmpty, let health, health.key == key, !health.down, health.sourceIssue == nil,
              health.budgetWaitSeconds == 0, health.throttleSeconds == 0 else { return false }
        return true
    }
}
