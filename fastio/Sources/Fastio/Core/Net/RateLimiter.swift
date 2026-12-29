import Foundation

// MARK: - Rate limiting
//
// One per-host token bucket plus the shared TorBox budgets from the policy:
// 240/min total (headroom under 300), requestdl 20/min, uncached creates 60/h.
// A 429 and a server error on the same host have independent deadlines.
// Refreshing a failed request must never lift an API rate limit.

/// Short recovery delays shared by the transport and urgent link renewal.
enum TransientBackoff {
    private static let delays: [TimeInterval] = [2, 5, 15, 30]

    static func delay(after failures: Int) -> TimeInterval {
        delays[max(1, min(failures, delays.count)) - 1]
    }
}

public actor RateLimiter {
    public static let shared = RateLimiter()

    public enum WaitError: Error, Sendable {
        case exceeded
    }

    public enum Kind: String, Sendable {
        case general
        case addon
        case tracking
        case torbox
        case torboxRequestDL
        case torboxCreateTorrentCached
        case torboxCreateTorrentUncached

        var isTorBox: Bool {
            switch self {
            case .torbox, .torboxRequestDL,
                 .torboxCreateTorrentCached, .torboxCreateTorrentUncached:
                return true
            default:
                return false
            }
        }

        var ratePerSecond: Double {
            switch self {
            case .addon: return 10.0
            case .tracking: return 2.0
            case .general: return 10.0
            default: return 4.0
            }
        }

        var burst: Double {
            switch self {
            case .addon: return 40
            case .tracking: return 10
            case .general: return 40
            default: return 30
            }
        }
    }

    private struct Bucket {
        var tokens: Double
        var updatedAt: Date
    }

    private struct Budget {
        var start: Date
        var count: Int
    }

    static let torboxRateLimit: TimeInterval = 300
    private struct Cooldown {
        var until = Date.distantPast
        var lastStrike = Date.distantPast
        var strikes = 0
        var allowsRefresh = false
        var progressive = false

        mutating func record(at now: Date, status: Int, retryAfter: TimeInterval?, kind: Kind) {
            let requested = retryAfter.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            // Concurrent replies from one fan-out count as one strike. A
            // trailing Retry-After can still impose a longer deadline.
            if now < until {
                if let requested {
                    until = max(until, now.addingTimeInterval(requested))
                    allowsRefresh = status != 429 && kind.isTorBox
                }
                return
            }
            if now.timeIntervalSince(lastStrike) >= 60 { strikes = 0 }
            strikes = min(strikes + 1, 6)
            lastStrike = now
            allowsRefresh = status != 429 && (kind.isTorBox || requested == nil)
            progressive = status == 429 ? kind == .addon : kind.isTorBox
            let delay: TimeInterval
            if let requested {
                delay = requested
            } else if progressive {
                delay = TransientBackoff.delay(after: strikes)
            } else if kind.isTorBox {
                delay = RateLimiter.torboxRateLimit
            } else {
                let base: TimeInterval = status == 429 ? 30 : 5
                let exponential = min(base * pow(2, Double(strikes - 1)), 300)
                delay = exponential + Double.random(in: 0...min(15, exponential * 0.15))
            }
            until = now.addingTimeInterval(delay)
        }

        func needsHistory(at now: Date) -> Bool {
            progressive && (now < until || now.timeIntervalSince(lastStrike) < 60)
        }
    }

    private let clock: @Sendable () -> Date
    private var buckets: [String: Bucket] = [:]
    private var rateLimits: [String: Cooldown] = [:]
    private var serverErrors: [String: Cooldown] = [:]
    private var torboxMinute = Budget(start: .distantPast, count: 0)
    private var torboxHour = Budget(start: .distantPast, count: 0)
    private var requestDLMinute = Budget(start: .distantPast, count: 0)

    private let torboxPerMinute = 240
    private let requestDLPerMinute = 20
    private let uncachedCreatesPerHour = 60

    /// A caller that cannot get a token within this window fails instead of
    /// spinning; loaders turn that into a visible error well under 15 s.
    private var waitLimit: TimeInterval = 10

    init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
    }

    private func blockedUntil(_ host: String) -> Date {
        max(rateLimits[host]?.until ?? .distantPast, serverErrors[host]?.until ?? .distantPast)
    }

    public func acquire(host: String, kind: Kind = .general) async throws {
        let key = "\(host)|\(kind.rawValue)"
        let deadline = clock().addingTimeInterval(waitLimit)
        while true {
            try Task.checkCancellation()
            let now = clock()
            guard now < deadline else { throw WaitError.exceeded }
            let until = blockedUntil(host)
            if until > now {
                guard until <= deadline else { throw WaitError.exceeded }
                try await pause(min(until.timeIntervalSince(now), 5), deadline: deadline)
                continue
            }

            refill(key: key, kind: kind, now: now)
            guard var bucket = buckets[key] else { continue }
            guard bucket.tokens >= 1 else {
                let wait = max((1 - bucket.tokens) / kind.ratePerSecond, 0.05)
                try await pause(min(wait, 2), deadline: deadline)
                continue
            }
            if let until = consumeBudgets(kind: kind, now: now) {
                guard until <= deadline else { throw WaitError.exceeded }
                try await pause(until.timeIntervalSince(now), deadline: deadline)
                continue
            }
            bucket.tokens -= 1
            buckets[key] = bucket
            return
        }
    }

    public func recordFailure(
        host: String,
        status: Int,
        retryAfter: TimeInterval?,
        kind: Kind = .general
    ) {
        let now = clock()
        if status == 429 {
            rateLimits[host, default: Cooldown()].record(at: now, status: status, retryAfter: retryAfter, kind: kind)
        } else {
            serverErrors[host, default: Cooldown()].record(at: now, status: status, retryAfter: retryAfter, kind: kind)
        }
    }

    /// An explicit Refresh can retry a TorBox server error or a locally
    /// estimated addon delay. Never override a 429 or an addon Retry-After.
    public func allowManualRetry(host: String) {
        guard serverErrors[host]?.allowsRefresh == true else { return }
        serverErrors[host]?.until = .distantPast
    }

    public func recordSuccess(host: String) {
        // A success can arrive from an older parallel request. Keep active
        // limits and the progressive strike history until a full clean minute.
        let now = clock()
        if let limit = rateLimits[host], now >= limit.until, !limit.needsHistory(at: now) {
            rateLimits[host] = nil
        }
        if let error = serverErrors[host], !error.needsHistory(at: now) {
            serverErrors[host] = nil
        }
    }

    /// Test-only: shortens the wait before acquire throws.
    func setWaitLimitForTests(_ seconds: TimeInterval) {
        waitLimit = max(0.05, seconds)
    }

    /// Test-only: clears buckets and budgets between isolated scenarios.
    func resetForTests() {
        waitLimit = 10
        buckets = [:]
        rateLimits = [:]
        serverErrors = [:]
        torboxMinute = Budget(start: .distantPast, count: 0)
        torboxHour = Budget(start: .distantPast, count: 0)
        requestDLMinute = Budget(start: .distantPast, count: 0)
    }

    public func isBlocked(host: String) -> Bool {
        blockedUntil(host) > clock()
    }

    public func blockedFor(host: String) -> TimeInterval {
        max(0, blockedUntil(host).timeIntervalSince(clock()))
    }

    private func pause(_ seconds: TimeInterval, deadline: Date) async throws {
        let remaining = deadline.timeIntervalSince(clock())
        guard remaining > 0 else { throw WaitError.exceeded }
        let slice = max(0.01, min(seconds, remaining))
        try await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
    }

    private func refill(key: String, kind: Kind, now: Date) {
        var bucket = buckets[key] ?? Bucket(tokens: kind.burst, updatedAt: now)
        let elapsed = max(0, now.timeIntervalSince(bucket.updatedAt))
        bucket.tokens = min(kind.burst, bucket.tokens + elapsed * kind.ratePerSecond)
        bucket.updatedAt = now
        buckets[key] = bucket
    }

    /// Returns the next possible admission time when a budget is exhausted.
    private func consumeBudgets(kind: Kind, now: Date) -> Date? {
        guard kind.isTorBox else { return nil }
        roll(&torboxMinute, window: 60, now: now)
        guard torboxMinute.count < torboxPerMinute else { return torboxMinute.start.addingTimeInterval(60) }

        if kind == .torboxRequestDL {
            roll(&requestDLMinute, window: 60, now: now)
            guard requestDLMinute.count < requestDLPerMinute else { return requestDLMinute.start.addingTimeInterval(60) }
        }
        if kind == .torboxCreateTorrentUncached {
            roll(&torboxHour, window: 3600, now: now)
            guard torboxHour.count < uncachedCreatesPerHour else { return torboxHour.start.addingTimeInterval(3600) }
        }

        torboxMinute.count += 1
        if kind == .torboxRequestDL { requestDLMinute.count += 1 }
        if kind == .torboxCreateTorrentUncached { torboxHour.count += 1 }
        return nil
    }

    private func roll(_ budget: inout Budget, window: TimeInterval, now: Date) {
        if now.timeIntervalSince(budget.start) >= window {
            budget.start = now
            budget.count = 0
        }
    }
}
