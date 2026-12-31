import Foundation
import os

/// In-memory health for stream discovery. Only installation IDs and timings
/// survive a request, even when the transport error carries a configured URL.
final class AddonHealthTracker: Sendable {
    static let shared = AddonHealthTracker()
    private static let alpha = 0.30
    private static let failureThreshold = 3
    private static let cooldownSeconds: TimeInterval = 90
    private static let highLatencyMS = 2_000.0

    struct Health: Sendable {
        var ewmaMS: Double?
        var consecutiveFailures = 0
        var cooldownUntil: Date?
        fileprivate var probeInFlight = false
        fileprivate var generation: UInt64 = 0

        func canRequest(at now: Date) -> Bool {
            !probeInFlight && (cooldownUntil.map { now >= $0 } ?? true)
        }

        fileprivate mutating func clearCooldown() {
            consecutiveFailures = 0
            cooldownUntil = nil
            probeInFlight = false
            generation &+= 1
        }
    }

    struct Request: Sendable {
        fileprivate let id: UUID
        fileprivate let generation: UInt64
    }

    enum Outcome: Sendable {
        case success(latencyMS: Double)
        case failure(Error)
    }

    private let entries = OSAllocatedUnfairLock(initialState: [UUID: Health]())
    let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    func snapshot(for id: UUID) -> Health {
        entries.withLock { $0[id] ?? Health() }
    }

    func clearCooldowns(for ids: [UUID]) {
        entries.withLock { states in
            for id in ids where states[id]?.cooldownUntil != nil {
                states[id]?.clearCooldown()
            }
        }
    }

    /// Reserve a half-open probe only when a fetch gets a slot. A cancelled
    /// fan-out may never start some of the addons it originally queued.
    func beginRequest(for id: UUID, forceRefresh: Bool = false) -> Request? {
        let date = now()
        return entries.withLock { states in
            var state = states[id] ?? Health()
            if forceRefresh, state.cooldownUntil != nil { state.clearCooldown() }
            guard state.canRequest(at: date) else { return nil }
            if state.cooldownUntil != nil { state.probeInFlight = true }
            states[id] = state
            return Request(id: id, generation: state.generation)
        }
    }

    func record(_ outcome: Outcome, for request: Request) {
        let date = now()
        entries.withLock { states in
            // A late reply must not undo a trip or a manual retry.
            guard var state = states[request.id], state.generation == request.generation else { return }
            defer { states[request.id] = state }
            state.probeInFlight = false
            guard !Task.isCancelled else { return }
            switch outcome {
            case .success(let latencyMS):
                state.ewmaMS = state.ewmaMS.map { $0 + Self.alpha * (latencyMS - $0) } ?? latencyMS
                state.consecutiveFailures = 0
                state.cooldownUntil = nil
            case .failure(let error):
                guard Self.countsAsFailure(error) else { return }
                state.consecutiveFailures += 1
                guard state.consecutiveFailures >= Self.failureThreshold else { return }
                let delay = state.cooldownUntil == nil ? Self.cooldownSeconds : 180
                state.cooldownUntil = date.addingTimeInterval(delay)
                state.generation &+= 1
            }
        }
    }

    private static func countsAsFailure(_ error: Error) -> Bool {
        switch error {
        case AddonError.http(let status, _):
            return (500..<600).contains(status) || status == 408
        case AddonError.transport(let description, _):
            // AddonClient also uses .transport when a host is blocked before
            // sending anything. That includes a 429 or an active Retry-After.
            return description != "provider is temporarily unavailable"
        case let error as URLError:
            return [.timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(error.code)
        default:
            return false
        }
    }

    /// Take one consistent snapshot for the sort, without holding the lock
    /// while comparing addons. Ties (including all unknowns) keep user order.
    func prioritize(_ addons: [InstalledAddon], now: Date) -> [InstalledAddon] {
        let snapshot = entries.withLock { $0 }
        func priority(_ addon: InstalledAddon) -> (Int, Double) {
            guard let state = snapshot[addon.id] else { return (1, 0) }
            if !state.canRequest(at: now) { return (3, 0) }
            if state.consecutiveFailures > 0 || (state.ewmaMS ?? 0) >= Self.highLatencyMS {
                return (2, state.ewmaMS ?? .infinity)
            }
            guard let latency = state.ewmaMS else { return (1, 0) }
            return (0, latency)
        }
        return addons.sorted { priority($0) < priority($1) }
    }
}
