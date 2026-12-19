import Foundation
import CoreFoundation

/// Only known helper reasons are surfaced. URLs and provider response bodies
/// must never appear in the player alert.
enum ProviderSourceIssue: Equatable, Sendable {
    case placeholder, transport

    init?(reason: String?) {
        switch reason {
        case "source size is below 1% of the hint and under 64 MiB; likely placeholder/error video":
            self = .placeholder
        case "origin transport failed": self = .transport
        default: return nil
        }
    }

    var message: String {
        switch self {
        case .placeholder:
            "The provider returned a small replacement file instead of the advertised movie or episode. Choose a different release in Sources."
        case .transport:
            "The source stopped responding before Fastio could read the video. Retry this release or choose another source."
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

    init(_ object: [String: Any]) {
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
        key = object["key"] as? String
        let origin = object["origin_down"]
        sourceIssue = ProviderSourceIssue(reason: (origin as? [String: Any])?["reason"] as? String ?? origin as? String)
        down = (origin as? Bool) == true || origin is [String: Any]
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
