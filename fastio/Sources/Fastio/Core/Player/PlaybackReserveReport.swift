import Foundation

/// The demuxer's contiguous seconds available to the active decoder. A missing
/// reading and a measured empty buffer have different meanings to the helper.
struct PlaybackReserveReport: Sendable {
    private(set) var seconds: Double?
    private(set) var seeking = false
    // Separate from the heartbeat. An increasing reserve over at least half
    // a second allows one low-priority preview sooner during a cold start.
    private var baseline: (time: Double, seconds: Double)?
    private var growingUntil = -Double.infinity
    func growing(at now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        now < growingUntil
    }
    private var lastSent = -Double.infinity
    private var lastAlert: (time: Double, threshold: Double)?

    // Match nvp's inclusive decoder thresholds and strict preview cutoffs.
    // A single large drop reports only the most urgent new level.
    private static func alertThreshold(_ seconds: Double) -> Double {
        if seconds <= 0.5 { return 0.5 }  // decoder starvation
        if seconds < 0.75 { return 0.75 } // minimum player reserve for previews
        if seconds <= 3 { return 3 }      // assist the decoder
        if seconds < 4 { return 4 }       // suspend optional network previews
        if seconds < 6 { return 6 }       // falling reserve
        return .infinity
    }

    /// True only on a downward crossing while playing. Require both a real
    /// refill and half a second before repeating an alert at the same level.
    /// A more urgent crossing never waits for the debounce or the heartbeat.
    mutating func observe(_ value: Double?, playing: Bool,
                          now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        let previous = seconds
        observe(value, now: now)
        guard playing, let seconds, let previous else {
            lastAlert = nil
            return false
        }
        if let prior = lastAlert, max(seconds, previous) >= prior.threshold + 0.5, now - prior.time >= 0.5 {
            lastAlert = nil
        }
        guard seconds < previous else { return false }
        let threshold = Self.alertThreshold(seconds)
        guard threshold < Self.alertThreshold(previous), threshold < (lastAlert?.threshold ?? .infinity) else {
            return false
        }
        lastAlert = (now, threshold)
        return true
    }

    mutating func observe(_ value: Double?, now: Double = ProcessInfo.processInfo.systemUptime) {
        seconds = value.flatMap { !seeking && $0.isFinite && $0 >= 0 ? $0 : nil }
        guard let seconds else {
            baseline = nil
            growingUntil = -.infinity
            return
        }
        if let previous = baseline {
            if seconds < previous.seconds { growingUntil = -.infinity }
            guard now - previous.time >= 0.5 else { return }
            if now - previous.time < 2, seconds - previous.seconds > 0.25 {
                growingUntil = now + 1.25
            }
        }
        baseline = (now, seconds)
    }

    mutating func seek(_ active: Bool) {
        if seeking != active {
            seconds = nil
            baseline = nil
            growingUntil = -.infinity
            lastAlert = nil
        }
        seeking = active
    }

    mutating func line(position: Double, duration: Double, paused: Bool, buffering: Bool,
                       frame: Bool, force: Bool = false, now: Double = ProcessInfo.processInfo.systemUptime) -> String? {
        guard position.isFinite, position >= 0, duration.isFinite, duration >= 0,
              force || now - lastSent >= 2 else { return nil }
        lastSent = now
        let locale = Locale(identifier: "en_US_POSIX")
        var output = String(format: "position=%.3f duration=%.3f paused=%d buffering=%d frame=%d seeking=%d",
            locale: locale, position, duration, paused ? 1 : 0, buffering ? 1 : 0, frame ? 1 : 0, seeking ? 1 : 0)
        if let seconds, frame, !seeking {
            output += String(format: " buffer_ahead_s=%.3f", locale: locale, seconds)
        }
        return output
    }
}
