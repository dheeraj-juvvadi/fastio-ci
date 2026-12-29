import Foundation

/// A stationary clock is only meaningful while mpv actually wants data.
/// The caller excludes startup, user pause, switches, EOF and local files.
struct EmbeddedBufferRecovery {
    enum Status: Equatable {
        case clear, waiting, receiving, reconnecting, finding, choices, retrying
        case providerWait(Int), requestWait(Int)

        var payload: String {
            switch self {
            case .clear: ""
            case .waiting: "buffer\nWaiting for stream data…"
            case .receiving: "buffer\nReceiving data · rebuilding buffer"
            case .reconnecting: "buffer\nReconnecting to this source…"
            case .finding: "buffer\nWaiting for the requested position…"
            case .choices: "retryable\nThis source is taking longer than usual"
            case .retrying: "buffer\nRetrying from this position…"
            case .requestWait(let seconds): "buffer\nNext stream request in \(seconds)s"
            case .providerWait(let seconds): "buffer\nWaiting for the provider · \(seconds)s"
            }
        }
    }

    // Each attempt gets its own quiet window. The daemon already gives a
    // silent body 8 s, so even the first automatic seek must wait longer.
    private static let retryDelays: [TimeInterval] = [12, 20, 30]
    private static let choiceDelay: TimeInterval = 10
    private static let cleanInterval: TimeInterval = 60
    private var start: TimeInterval?
    private var anchor: Double?
    private var lastSample: TimeInterval?
    private var previousBytes: Int64?
    private var idleSince: TimeInterval?
    private var receivedAt: TimeInterval?
    private var lowSupplySince: TimeInterval?
    private var retryIndex = 0
    private var lastRetry: TimeInterval?
    private var cleanSince: TimeInterval?
    private(set) var status = Status.clear

    /// Keep the usual three-second cadence except just before a deadline.
    /// Otherwise a heartbeat at 9 s skips the choices and lands on retry.
    var sampleInterval: TimeInterval {
        guard let start, let lastSample else { return 3 }
        var interval: TimeInterval = 3
        let choices = max(lastRetry ?? start, start) + Self.choiceDelay
        if choices > lastSample { interval = min(interval, choices - lastSample) }
        if let idleSince, retryIndex < Self.retryDelays.count {
            let retry = idleSince + Self.retryDelays[retryIndex]
            if retry > lastSample { interval = min(interval, retry - lastSample) }
        }
        return interval
    }

    /// mpv can clear buffering briefly during a retry. Keep the retry ladder
    /// until the playhead has actually advanced through a clean minute.
    mutating func reset() {
        start = nil
        anchor = nil
        lastSample = nil
        previousBytes = nil
        idleSince = nil
        receivedAt = nil
        lowSupplySince = nil
        cleanSince = nil
        status = .clear
    }

    /// The session can report playback directly, including pauses and seeks
    /// between stalls, without querying the daemon while playback is healthy.
    mutating func observePlayback(clean: Bool, at now: TimeInterval) {
        guard retryIndex > 0 else { return }
        if let cleanSince, now - cleanSince >= Self.cleanInterval {
            retryIndex = 0
            lastRetry = nil
            self.cleanSince = nil
        } else if !clean {
            cleanSince = nil
        } else if cleanSince == nil {
            cleanSince = now
        }
    }

    /// Returns true exactly when the currently loaded transport should seek back
    /// to its own playhead. Every retry (including a click) shares one cooldown.
    mutating func sample(now: TimeInterval, position: Double, seeking: Bool,
                         health: NvpOriginHealth?, playerIsReceiving: Bool = false) -> Bool {
        observePlayback(clean: false, at: now)
        if let lastSample, now < lastSample || now - lastSample > 8 { reset() }
        if let anchor, abs(position - anchor) >= 0.25 { reset() }
        let sampleTime = lastSample
        let sampleBytes = previousBytes
        lastSample = now
        if start == nil { start = now; anchor = position }
        let elapsed = now - (start ?? now)
        let bytes = health?.fetchedBytes
        if let bytes, let previousBytes, bytes > previousBytes { receivedAt = now }
        let didRead = previousBytes != nil && bytes != previousBytes
        previousBytes = bytes

        let wait = max(health?.budgetWaitSeconds ?? 0, health?.throttleSeconds ?? 0)
        let receiving = playerIsReceiving || (receivedAt.map { now - $0 < 10 } ?? false)
        let noActiveReader = health?.connections == 0 && bytes != nil && !didRead
            && health?.budgetWaitSeconds == 0 && health?.throttleSeconds == 0
            && health?.down == false && !receiving && !seeking
        if !noActiveReader { idleSince = nil }
        else if idleSince == nil { idleSince = now }

        // A few packets per second keep the socket alive, but they do not
        // necessarily refill the decoder. Leave the current video untouched
        // and expose the existing retry and change-source buttons if stuck.
        if !seeking, wait == 0, health?.down == false, health?.budgetWaitSeconds == 0,
           health?.throttleSeconds == 0, let ahead = health?.aheadSeconds, ahead < 0.5,
           let rate = health?.bitrateBps, rate > 0, let sampleTime, now > sampleTime,
           let sampleBytes, let bytes, bytes >= sampleBytes,
           Double(bytes - sampleBytes) * 8 < (now - sampleTime) * rate * 0.75 {
            if lowSupplySince == nil { lowSupplySince = sampleTime }
        } else {
            lowSupplySince = nil
        }
        guard elapsed >= 5 else { status = .clear; return false }
        if wait > 0 {
            let seconds = Int(min(86_400, ceil(wait)))
            status = wait == health?.throttleSeconds ? .providerWait(seconds) : .requestWait(seconds)
            return false
        }
        if seeking { status = .finding; return false }
        if health?.down == true { status = .reconnecting; return false }
        if let lastRetry, now - lastRetry < Self.choiceDelay { status = .waiting; return false }
        if receiving {
            status = lowSupplySince.map { now - $0 >= Self.choiceDelay } == true ? .choices : .receiving
            return false
        }
        // The helper owns connection backoff. Require two observed zero wait
        // fields and a quiet transport. Older helpers stay passive.
        if retryIndex < Self.retryDelays.count, let idleSince, now - idleSince >= Self.retryDelays[retryIndex] {
            return beginRetry(now: now)
        }
        status = elapsed >= Self.choiceDelay ? .choices : .waiting
        return false
    }

    mutating func requestRetry(now: TimeInterval) -> Bool {
        guard status == .choices, lastRetry.map({ now - $0 >= Self.choiceDelay }) ?? true else { return false }
        return beginRetry(now: now)
    }

    private mutating func beginRetry(now: TimeInterval) -> Bool {
        lastRetry = now
        retryIndex = min(retryIndex + 1, Self.retryDelays.count)
        if idleSince != nil { idleSince = now }
        cleanSince = nil
        status = .retrying
        return true
    }
}
