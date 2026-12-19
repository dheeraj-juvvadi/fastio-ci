import Foundation

// Connection health: passive CDN throughput, the slow-server detector and the
// measured choice between two freshly minted links for the same file.
// Everything here works on HOSTS only. A link (which carries the account key)
// never enters these types, so it cannot be stored, compared or shown.
// Nothing here opens a connection: samples come from the daemon's existing
// stats counters.

// MARK: - TorBox media hosts

enum CDNRegion {
    static let suffix = ".tb-cdn.pw"

    /// Same rule as the daemon's `origin::is_torbox_media_host`.
    static func isTorBoxMediaHost(_ host: String?) -> Bool {
        guard var h = host?.lowercased(), !h.isEmpty else { return false }
        if h.hasSuffix(".") { h.removeLast() }
        guard h.hasSuffix(suffix), !h.contains("/"), !h.contains("?"), !h.contains("@") else { return false }
        return h.count > suffix.count
    }

    /// `nexus-170.apac.tb-cdn.pw` -> `apac`. Anything else returns nil.
    static func of(host: String) -> String? {
        guard isTorBoxMediaHost(host) else { return nil }
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        let labels = h.dropLast(suffix.count).split(separator: ".")
        guard labels.count >= 2, let region = labels.last,
              region.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        return String(region)
    }

    /// Lowercased host without a trailing dot, or nil for an empty host.
    static func normalized(_ host: String?) -> String? {
        guard var h = host?.lowercased(), !h.isEmpty else { return nil }
        if h.hasSuffix(".") { h.removeLast() }
        return h.isEmpty ? nil : h
    }
}

// MARK: - Throughput meter

/// Turns the daemon's cumulative `bytes_fetched` into Mbps. It reports only
/// while the cache is actually pulling: a full window fetches nothing, and
/// that idle time is not a slow CDN.
struct CDNThroughputMeter: Sendable {
    private var last: (bytes: Int64, at: TimeInterval)?

    mutating func observe(bytes: Int64?, connections: Int64?, aheadSeconds: Double?,
                          targetAheadSeconds: Double?, at now: TimeInterval, active: Bool) -> Double? {
        guard let bytes else { last = nil; return nil }
        let previous = last
        last = (bytes, now)
        guard active, (connections ?? 0) > 0, let previous, bytes >= previous.bytes else { return nil }
        let dt = now - previous.at
        guard dt >= 0.5, dt <= 30 else { return nil }
        if let ahead = aheadSeconds, let target = targetAheadSeconds, target > 0, ahead >= target * 0.9 { return nil }
        return Double(bytes - previous.bytes) * 8 / dt / 1_000_000
    }

    mutating func reset() { last = nil }
}

// MARK: - Degradation detector

/// Fires when the server cannot keep up AND the buffer is draining, over three
/// 5 s windows. Budget waits, throttles, seeks and pauses are excused: they
/// are not the server's fault, and switching would not help. At most one
/// firing per minute, so a uniformly slow network cannot cause churn.
struct CDNDegradationDetector: Sendable {
    static let window: TimeInterval = 5
    static let windowsNeeded = 3
    static let rateFactor = 1.1
    static let lowAheadSeconds = 45.0
    static let cooldown: TimeInterval = 60

    private struct Bucket: Sendable { var start: TimeInterval; var startAhead: Double; var sum: Double; var count: Int }
    private var bucket: Bucket?
    private var badWindows = 0
    private var lastFire: TimeInterval?

    mutating func observe(mbps: Double?, bitrateMbps: Double?, aheadSeconds: Double?,
                          now: TimeInterval, excused: Bool) -> Bool {
        if excused { bucket = nil; badWindows = 0; return false }
        guard let mbps, mbps.isFinite, let bitrateMbps, bitrateMbps > 0, let ahead = aheadSeconds else { return false }
        if let lastFire, now - lastFire < Self.cooldown { return false }
        var current = bucket ?? Bucket(start: now, startAhead: ahead, sum: 0, count: 0)
        current.sum += mbps
        current.count += 1
        guard now - current.start >= Self.window else { bucket = current; return false }
        bucket = nil
        let average = current.sum / Double(current.count)
        let bad = average < bitrateMbps * Self.rateFactor && ahead < current.startAhead && ahead < Self.lowAheadSeconds
        badWindows = bad ? badWindows + 1 : 0
        guard badWindows >= Self.windowsNeeded else { return false }
        badWindows = 0
        lastFire = now
        return true
    }

    /// After a switch the new server starts with a clean slate (the cooldown
    /// stays, so a switch cannot immediately trigger another).
    mutating func clearWindows() { bucket = nil; badWindows = 0 }
}

// MARK: - Measured hosts

/// In-memory throughput per media host for this app run. No disk writes, no
/// URLs, hard caps. Fed only by passive samples from active playback.
@MainActor
final class CDNHostMeasurements {
    static let shared = CDNHostMeasurements()
    static let maxHosts = 16
    static let maxSamplesPerHost = 60

    private var samples: [String: [Double]] = [:]
    private var order: [String] = []

    func record(host: String?, mbps: Double) {
        guard mbps.isFinite, mbps >= 0, CDNRegion.isTorBoxMediaHost(host),
              let host = CDNRegion.normalized(host) else { return }
        var values = samples[host] ?? []
        values.append(mbps)
        if values.count > Self.maxSamplesPerHost { values.removeFirst(values.count - Self.maxSamplesPerHost) }
        samples[host] = values
        order.removeAll { $0 == host }
        order.append(host)
        while order.count > Self.maxHosts { samples[order.removeFirst()] = nil }
    }

    /// Median Mbps once a host has at least `minimum` samples.
    func median(host: String?, minimum: Int = CDNHostChoice.minSamples) -> Double? {
        guard let host = CDNRegion.normalized(host), let values = samples[host], values.count >= minimum else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }

    func sampleCount(host: String?) -> Int {
        CDNRegion.normalized(host).flatMap { samples[$0]?.count } ?? 0
    }
}

// MARK: - Measured choice of a freshly minted link

/// TorBox picks the server when a link is minted; Fastio cannot ask for one.
/// What it can do is judge the answer: a fresh host that measured too slow
/// for this stream (or clearly slower than the one in use) is sent back once.
/// Unmeasured hosts are accepted: no probe traffic is spent to find out.
@MainActor
enum CDNHostChoice {
    nonisolated static let minSamples = 3
    nonisolated static let margin = 1.25

    static func accept(fresh: String?, current: String?, bitrateMbps: Double?,
                       measurements: CDNHostMeasurements) -> Bool {
        guard let fresh = CDNRegion.normalized(fresh) else { return false }
        if fresh == CDNRegion.normalized(current) { return true }
        guard let freshMedian = measurements.median(host: fresh) else { return true }
        if let bitrateMbps, bitrateMbps > 0, freshMedian < bitrateMbps * CDNDegradationDetector.rateFactor {
            // Too slow for this file. Keep it only if the current server is no better.
            guard let currentMedian = measurements.median(host: current) else { return false }
            return currentMedian < bitrateMbps * CDNDegradationDetector.rateFactor && freshMedian * margin >= currentMedian
        }
        if let currentMedian = measurements.median(host: current), freshMedian * margin < currentMedian { return false }
        return true
    }
}
