import Foundation

// MARK: - Rate limiting
//
// One per-host token bucket plus the shared TorBox budgets from the policy:
// 240/min total (headroom under 300), requestdl 20/min, uncached creates 60/h.
// A 429/5xx blocks the whole host until Retry-After, or for a default that
// depends on the host and status, with exponential backoff and jitter so
// retries never storm.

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

    private var buckets: [String: Bucket] = [:]
    private var blockedUntil: [String: Date] = [:]
    /// Hosts blocked by our own backoff after a 5xx, with no delay requested.
    private var guessedBlocks: Set<String> = []
    private var failures: [String: Int] = [:]
    private var torboxMinute = Budget(start: .distantPast, count: 0)
    private var torboxHour = Budget(start: .distantPast, count: 0)
    private var requestDLMinute = Budget(start: .distantPast, count: 0)

    private let torboxPerMinute = 240
    private let requestDLPerMinute = 20
    private let uncachedCreatesPerHour = 60

    /// A caller that cannot get a token within this window fails instead of
    /// spinning; loaders turn that into a visible error well under 15 s.
    private var waitLimit: TimeInterval = 10

    public func acquire(host: String, kind: Kind = .general) async throws {
        let key = "\(host)|\(kind.rawValue)"
        let deadline = Date().addingTimeInterval(waitLimit)
        while true {
            try Task.checkCancellation()
            guard Date() < deadline else { throw WaitError.exceeded }
            let now = Date()
            if let until = blockedUntil[host], until > now {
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
            guard consumeBudgets(kind: kind, now: now) else {
                try await pause(1, deadline: deadline)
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
        let attempt = min((failures[host] ?? 0) + 1, 6)
        failures[host] = attempt

        let isTorBox = kind.isTorBox
        let base: TimeInterval
        if status == 429 {
            base = retryAfter ?? (isTorBox ? 300 : 30)
        } else {
            base = retryAfter ?? 5
        }
        let cap: TimeInterval = isTorBox ? (status == 429 ? 1800 : 300) : 300
        let exponential = min(base * pow(2, Double(attempt - 1)), cap)
        let jitter = Double.random(in: 0...min(15, exponential * 0.15))
        blockedUntil[host] = Date().addingTimeInterval(exponential + jitter)
        if status != 429, retryAfter == nil, !isTorBox { guessedBlocks.insert(host) } else { guessedBlocks.remove(host) }
    }

    /// Someone pressed Refresh. Our own backoff after a server error must not
    /// answer for the server; a 429 or a requested delay still stands.
    public func allowManualRetry(host: String) {
        if guessedBlocks.remove(host) != nil { blockedUntil[host] = nil }
    }

    public func recordSuccess(host: String) {
        failures[host] = nil
        blockedUntil[host] = nil
        guessedBlocks.remove(host)
    }

    /// Test-only: shortens the wait before acquire throws.
    func setWaitLimitForTests(_ seconds: TimeInterval) {
        waitLimit = max(0.05, seconds)
    }

    /// Test-only: clears buckets and budgets between isolated scenarios.
    func resetForTests() {
        waitLimit = 10
        buckets = [:]
        blockedUntil = [:]
        guessedBlocks = []
        failures = [:]
        torboxMinute = Budget(start: .distantPast, count: 0)
        torboxHour = Budget(start: .distantPast, count: 0)
        requestDLMinute = Budget(start: .distantPast, count: 0)
    }

    public func isBlocked(host: String) -> Bool {
        guard let until = blockedUntil[host] else { return false }
        return until > Date()
    }

    public func blockedFor(host: String) -> TimeInterval {
        guard let until = blockedUntil[host] else { return 0 }
        return max(0, until.timeIntervalSinceNow)
    }

    private func pause(_ seconds: TimeInterval, deadline: Date) async throws {
        let remaining = deadline.timeIntervalSinceNow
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

    private func consumeBudgets(kind: Kind, now: Date) -> Bool {
        guard kind.isTorBox else { return true }
        roll(&torboxMinute, window: 60, now: now)
        guard torboxMinute.count < torboxPerMinute else { return false }

        if kind == .torboxRequestDL {
            roll(&requestDLMinute, window: 60, now: now)
            guard requestDLMinute.count < requestDLPerMinute else { return false }
        }
        if kind == .torboxCreateTorrentUncached {
            roll(&torboxHour, window: 3600, now: now)
            guard torboxHour.count < uncachedCreatesPerHour else { return false }
        }

        torboxMinute.count += 1
        if kind == .torboxRequestDL { requestDLMinute.count += 1 }
        if kind == .torboxCreateTorrentUncached { torboxHour.count += 1 }
        return true
    }

    private func roll(_ budget: inout Budget, window: TimeInterval, now: Date) {
        if now.timeIntervalSince(budget.start) >= window {
            budget.start = now
            budget.count = 0
        }
    }
}
