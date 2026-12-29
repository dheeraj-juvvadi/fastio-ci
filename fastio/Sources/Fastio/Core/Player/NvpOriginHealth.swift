import Foundation
import CoreFoundation

/// Only known helper reasons are surfaced. URLs and provider response bodies
/// must never appear in the player alert.
enum ProviderSourceIssue: Equatable, Sendable {
    case placeholder, transport, truncated

    init?(reason: String?) {
        switch reason {
        case "source size is below 1% of the hint and under 64 MiB; likely placeholder/error video":
            self = .placeholder
        case "origin transport failed", "origin preparation failed", "origin_down": self = .transport
        default: return nil
        }
    }

    /// What to tell the viewer. A connection fault from an hour ago, long since
    /// healed, must not hide what the helper reports now.
    static func explaining(current: Self?, remembered: Self?) -> Self? {
        remembered == .placeholder ? remembered : current ?? remembered
    }

    var message: String {
        switch self {
        case .placeholder:
            "The provider returned a small replacement file instead of the advertised movie or episode. Choose a different release in Sources."
        case .transport:
            "The source stopped responding before Fastio could read the video. Retry this release or choose another source."
        case .truncated:
            "This file is incomplete on the server, so its index or the part you were watching may be missing. Play it from the beginning or choose another source."
        }
    }
}

struct NvpOriginHealth: Sendable {
    let key: String?
    let sourceIssue: ProviderSourceIssue?
    let down: Bool
    let requests: Int64
    let successes: Int64
    let failures: Int64
    let fetchedBytes: Int64?
    let connections: Int64?
    let budgetWaitSeconds: Double?
    let throttleSeconds: Double?
    /// Seconds buffered ahead, the cache's enforced ahead target and the
    /// stream bitrate in bits/s, when the daemon reports them. Inputs for the
    /// passive throughput meter and the slow-server detector.
    let aheadSeconds: Double?
    let targetAheadSeconds: Double?
    let bitrateBps: Double?
    /// What the network delivered the last time playback had to wait for it.
    let recentSupplyBps: Double?

    init(_ object: [String: Any], fallbackKey: String? = nil) {
        func number(_ key: String) -> NSNumber? {
            guard let value = object[key] as? NSNumber,
                  CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite, value.doubleValue >= 0 else { return nil }
            return value
        }
        fetchedBytes = number("bytes_fetched")?.int64Value
        connections = number("origin_conns")?.int64Value
        let observed = (object["origin_waits_observed"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
        budgetWaitSeconds = number("origin_budget_wait_remaining_s")?.doubleValue ?? (observed && object["origin_budget_wait_remaining_s"] == nil ? 0 : nil)
        throttleSeconds = number("origin_throttle_remaining_s")?.doubleValue ?? (observed && object["origin_throttle_remaining_s"] == nil ? 0 : nil)
        aheadSeconds = number("ahead_s")?.doubleValue
        targetAheadSeconds = number("target_ahead_s")?.doubleValue
        bitrateBps = number("bitrate_bps")?.doubleValue.nonZero
        recentSupplyBps = number("recent_supply_bps")?.doubleValue.nonZero
        key = object["key"] as? String ?? fallbackKey
        // A failed prepare has no cache from which to read stats. Consume the
        // keyed event or the equivalent proxy/open reply on that same turn.
        let error = object["err"] as? String
        let detail = object["reason"] as? String
        let failedPreparation = object["state"] as? String == "failed" && detail != "superseded" && detail != "warm skipped"
        let failed = object["event"] as? String == "origin_down" || failedPreparation
            || error == "origin preparation failed" || error == "origin_down"
        let origin = object["origin_down"]
        let failureReason = failed ? (detail ?? error) : nil
        let reason = (origin as? [String: Any])?["reason"] as? String ?? origin as? String ?? failureReason
        // The helper reports missing bytes only when the file's own header
        // claims more than the server confirmed. A definite reason wins.
        sourceIssue = ProviderSourceIssue(reason: reason)
            ?? (number("source_truncated_bytes")?.doubleValue.nonZero == nil ? nil : .truncated)
        down = failed || (origin as? Bool) == true || origin is [String: Any]
            || (origin as? String).map { !$0.isEmpty } == true
        requests = (object["origin_requests"] as? NSNumber)?.int64Value ?? 0
        successes = (object["status_2xx"] as? NSNumber)?.int64Value ?? 0
        let clientErrors = (object["status_4xx"] as? NSNumber)?.int64Value ?? 0
        let serverErrors = (object["status_5xx"] as? NSNumber)?.int64Value ?? 0
        let transportErrors = max(0, requests - successes - clientErrors - serverErrors)
        failures = transportErrors + serverErrors
    }
}

struct NvpOriginFailureCounter: Sendable {
    private var previous: NvpOriginHealth?
    private var consecutive = 0

    mutating func record(_ health: NvpOriginHealth) -> Bool {
        defer { previous = health }
        guard let previous, previous.key == health.key, health.requests >= previous.requests else {
            consecutive = 0
            return health.down
        }
        let successes = health.successes - previous.successes
        let failures = max(0, health.failures - previous.failures)
        if successes > 0 { consecutive = 0 }
        else { consecutive += Int(min(failures, 3)) }
        return health.down || consecutive >= 3
    }
}

private extension Double {
    /// nvp reports 0 for an unknown bitrate.
    var nonZero: Double? { self > 0 ? self : nil }
}
