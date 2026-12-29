import Foundation

/// Optional downloads yield first. Never change video quality, the display
/// clock, explicit seeks or playback demand in response to these signals.
@MainActor
final class PlaybackDeviceHeadroom {
    static let shared = PlaybackDeviceHeadroom()

    private let pressure = DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical], queue: .main)
    private var constrained = false

    private init() {
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let event = self.pressure.data
                self.constrained = !event.contains(.normal)
                    || event.contains(.warning) || event.contains(.critical)
            }
        }
        pressure.activate()
    }

    var allowsExtraWork: Bool {
        let info = ProcessInfo.processInfo
        return Self.permits(thermal: info.thermalState, lowPower: info.isLowPowerModeEnabled,
                            memoryPressure: constrained)
    }

    nonisolated static func permits(thermal: ProcessInfo.ThermalState, lowPower: Bool,
                                    memoryPressure: Bool) -> Bool {
        thermal == .nominal && !lowPower && !memoryPressure
    }
}

/// mpv keeps compressed packets in addition to nvp's hot and disk caches.
/// Limit that second copy per file, without changing decoder or GPU options.
struct EmbeddedPlaybackMemory: Equatable, Sendable {
    private static let readAheadSeconds = 10
    private static let mebibyte = 1_048_576.0
    fileprivate let forwardMiB: Int?
    fileprivate let backMiB: Int?
    private let bitsPerSecond: Double?

    init(sizeBytes: Int64?, durationSeconds: Double?) {
        guard let sizeBytes, sizeBytes > 0, let durationSeconds, durationSeconds.isFinite,
              durationSeconds > 0 else {
            forwardMiB = nil
            backMiB = nil
            bitsPerSecond = nil
            return
        }
        let bytesPerSecond = Double(sizeBytes) / durationSeconds
        bitsPerSecond = bytesPerSecond * 8
        // Follow the helper's 9 Mbps boundary. Allow more rewind history
        // than the 4 MiB experiment, which slowed short backward seeks.
        if bytesPerSecond >= 1 && bytesPerSecond <= 9_000_000 / 8 {
            forwardMiB = 12
            backMiB = 8
            return
        }
        // A fixed 24 MiB forward cache can hold less than four seconds
        // of a remux. Keep ten seconds ahead and four behind at its average
        // rate. Leave very high and untrustworthy rates at mpv's byte limits.
        let mibPerSecond = bytesPerSecond / Self.mebibyte
        guard bytesPerSecond >= 1, mibPerSecond <= 12 else {
            forwardMiB = nil
            backMiB = nil
            return
        }
        forwardMiB = max(24, Int(ceil(mibPerSecond * Double(Self.readAheadSeconds))))
        backMiB = max(20, Int(ceil(mibPerSecond * 4)))
    }

    private var options: [String] {
        // Small streams keep the default donation of unused capacity to rewinds.
        // With incomplete source hints, limit time only and retain headroom.
        var values = ["cache=yes", "cache-secs=\(Self.readAheadSeconds)"]
        if let forwardMiB, let backMiB {
            values.append("demuxer-max-bytes=\(forwardMiB)MiB")
            values.append("demuxer-max-back-bytes=\(backMiB)MiB")
        }
        return values
    }

    /// A resume on a connection that recently could not keep up with this
    /// bitrate collects two seconds first, instead of showing one picture and
    /// stalling. Without such a measurement nothing is delayed.
    static let slowSupplyReserve = ["cache-pause-initial=yes", "cache-pause-wait=2"]

    func needsStartingReserve(start: Double, supplyBps: Double?) -> Bool {
        guard start.isFinite, start >= 1, let bitsPerSecond, let supplyBps, supplyBps.isFinite, supplyBps > 0
        else { return false }
        return supplyBps < bitsPerSecond
    }

    static func loadCommand(url: String, start: Double, proxyMemory: Self?, supplyBps: Double? = nil) -> [String] {
        var options: [String] = []
        if start.isFinite, start >= 1 {
            options.append(String(format: "start=%.3f", locale: Locale(identifier: "en_US_POSIX"), start))
        }
        // Only the owning session supplies a policy. Also require the
        // exact endpoint emitted by nvp. Direct and authenticated streams
        // (including other loopback services) keep their existing defaults.
        if let proxyMemory, let port = URLComponents(string: url)?.port, (1...65535).contains(port),
           url == "http://127.0.0.1:\(port)/stream" {
            options += proxyMemory.options
            if proxyMemory.needsStartingReserve(start: start, supplyBps: supplyBps) { options += slowSupplyReserve }
        }
        var command = ["loadfile", url, "replace"]
        if !options.isEmpty { command += ["-1", options.joined(separator: ",")] }
        return command
    }
}

/// A local proxy and mpv should not both hold the whole playback window.
/// Start with the original per-file limits, then reduce the packet queue
/// only after the proxy has reported a *separate*, contiguous reserve.
/// No measurements are inferred from the connection speed or file name.
struct EmbeddedPacketBudget {
    struct Reserve: Equatable, Sendable {
        let ahead: Double
        let rewindOnDisk: Bool
        var measuredBytes: Int64? = nil
        var duration: Double? = nil
        var ramOnlyAhead = false
    }

    /// When a source omitted its size or runtime, use the normal opening
    /// range and container header. The existing keyed heartbeat returns
    /// both values. Do not start a probe or reuse a previous file's facts.
    struct Calibration {
        private let size: Int64?
        private(set) var remaining = 12

        init?(size: Int64?, duration: Double?) {
            guard size == nil || duration == nil,
                  size.map({ $0 > 0 }) ?? true,
                  duration.map({ $0.isFinite && $0 > 0 }) ?? true else { return nil }
            self.size = size
        }

        mutating func receive(_ reserve: Reserve?) -> EmbeddedPacketBudget? {
            guard remaining > 0 else { return nil }
            remaining -= 1
            guard let reserve, let length = reserve.measuredBytes ?? size, length > 0,
                  let runtime = reserve.duration, runtime.isFinite, runtime > 0 else { return nil }
            remaining = 0
            guard size == nil || size == length else { return nil }
            // An opening with incomplete metadata used mpv's byte defaults.
            // A later restore must not accidentally substitute smaller limits.
            return EmbeddedPacketBudget(sizeBytes: length, duration: runtime,
                                        opening: .init(sizeBytes: nil, durationSeconds: nil))
        }
    }

    struct Limits: Equatable {
        let seconds: Int
        let forwardMiB: Int
        let backMiB: Int
    }

    private let mibPerSecond: Double
    let original: Limits
    private(set) var current: Limits
    private var candidate: (seconds: Int, since: Double)?
    private var observed: (at: Double, ahead: Double)?
    private var holdUntil = -Double.infinity

    init?(sizeBytes: Int64?, duration: Double?, opening: EmbeddedPlaybackMemory? = nil) {
        guard let sizeBytes, sizeBytes > 0, let duration, duration.isFinite, duration > 0 else { return nil }
        let rate = Double(sizeBytes) / duration / 1_048_576
        // Below this rate there is little duplication to remove. An
        // implausible hint must never cause us to cut the opening reserve.
        guard rate >= 2, rate <= 40 else { return nil }
        mibPerSecond = rate
        let base = opening ?? EmbeddedPlaybackMemory(sizeBytes: sizeBytes, durationSeconds: duration)
        original = Limits(seconds: 10, forwardMiB: base.forwardMiB ?? 150,
                          backMiB: base.backMiB ?? 50)
        current = original
    }

    /// Two distinct heartbeats are required for a reduction. A low, stale,
    /// missing or interrupted reading restores capacity immediately.
    mutating func observe(_ reserve: Reserve?, packets: Double?, now: Double) -> Limits? {
        guard let reserve, reserve.ahead.isFinite, reserve.ahead >= 0, let packets, packets.isFinite,
              packets >= 1.5, now.isFinite else { return restore(now: now) }
        observed = (now, reserve.ahead)
        let ahead = reserve.ahead
        guard now >= holdUntil else { return nil }
        // On long remuxes the whole RAM ring can hold just 3–4 seconds.
        // When the disk stops accepting new bytes, keep the full decoder
        // allowance unless the helper *alone* covers the normal horizon
        // plus a second for jitter. The byte caps do not change.
        if reserve.ramOnlyAhead && ahead < Double(original.seconds + 1) {
            return restore(now: now)
        }
        let goal = ahead >= 8 ? 3 : ahead >= 6 ? 5 : ahead >= 4 ? 7 : 10
        let full = current.seconds == original.seconds
        if !full && (packets + ahead < 8 || ahead + Double(current.seconds) < 8.5) {
            return restore(now: now)
        }
        var seconds = current.seconds
        if goal < seconds && packets + ahead >= 11 {
            if let pending = candidate, pending.seconds == goal, now - pending.since >= 1.5,
               now - pending.since <= 3.5 {
                seconds = goal
                candidate = nil
            } else if candidate?.seconds != goal || now - (candidate?.since ?? now) > 3.5 {
                candidate = (goal, now)
            }
        } else {
            candidate = nil
        }
        let forward = seconds == 10 ? original.forwardMiB :
            min(original.forwardMiB, max(16, Int(ceil(Double(seconds + 1) * mibPerSecond))))
        let compactBack = reserve.rewindOnDisk && packets >= 2
        let back = compactBack ? min(original.backMiB, max(12, Int(ceil(mibPerSecond * 1.5)))) : original.backMiB
        return commit(Limits(seconds: seconds, forwardMiB: forward, backMiB: back))
    }

    mutating func restore(now: Double) -> Limits? {
        observed = nil
        candidate = nil
        if current != original { holdUntil = now + 8 }
        return commit(original)
    }

    func expired(now: Double) -> Bool {
        guard let observed else { return false }
        return now - observed.at > 4
    }

    /// Background previews still need eight seconds of combined protection.
    /// Never use a proxy reading as decoder health or during a seek.
    func availableForPreviews(packets: Double?, now: Double) -> Double? {
        guard current.seconds < original.seconds, let packets, packets.isFinite, packets >= 2,
              let observed, now >= observed.at, now - observed.at <= 3 else { return packets }
        return packets + max(0, observed.ahead - (now - observed.at))
    }

    private mutating func commit(_ next: Limits) -> Limits? {
        guard next != current else { return nil }
        current = next
        return next
    }
}
