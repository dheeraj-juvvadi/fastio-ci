import Foundation
import os

/// Process-local health. Never retain a repository, its settings or a runtime error.
final class PluginHealthTracker: Sendable {
    static let shared = PluginHealthTracker()
    private static let alpha = 0.30
    private static let highLatencyMS = 4_000.0
    private static let failureThreshold = 3
    private static let cooldownSeconds: TimeInterval = 90
    private static let failedProbeSeconds: TimeInterval = 180

    struct Key: Hashable, Sendable {
        let repositoryID: UUID
        let scraperID: String
    }

    struct Health: Sendable {
        var ewmaMS: Double?
        var consecutiveFailures = 0
        var cooldownUntil: Date?
        fileprivate var probeInFlight = false
        fileprivate var generation: UInt64 = 0

        func canRequest(at now: Date) -> Bool {
            !probeInFlight && (cooldownUntil.map { now >= $0 } ?? true)
        }

        fileprivate var priority: (Int, Double) {
            if consecutiveFailures > 0 || (ewmaMS ?? 0) >= PluginHealthTracker.highLatencyMS {
                return (2, ewmaMS ?? .infinity)
            }
            guard let ewmaMS else { return (1, 0) }
            return (0, ewmaMS)
        }
    }

    struct Request: Sendable {
        fileprivate let key: Key
        fileprivate let generation: UInt64
    }

    enum Outcome: Sendable {
        case success(latencyMS: Double)
        case failure(Error)
    }

    private let entries = OSAllocatedUnfairLock(initialState: [Key: Health]())
    let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    func snapshot(for key: Key) -> Health {
        entries.withLock { $0[key] ?? Health() }
    }

    /// Only a scraper that owns a WebKit slot can reserve the half-open probe.
    func beginRequest(for key: Key) -> Request? {
        let date = now()
        return entries.withLock { states in
            var state = states[key] ?? Health()
            guard state.canRequest(at: date) else { return nil }
            if state.cooldownUntil != nil { state.probeInFlight = true }
            states[key] = state
            return Request(key: key, generation: state.generation)
        }
    }

    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    func record(_ outcome: Outcome, for request: Request) {
        let date = now()
        entries.withLock { states in
            guard var state = states[request.key], state.generation == request.generation else { return }
            defer { states[request.key] = state }
            let wasProbe = state.probeInFlight
            if wasProbe {
                // Even a cancelled probe must release its reservation. Its late
                // replies cannot settle a replacement probe in the same cooldown.
                state.probeInFlight = false
                state.generation &+= 1
            }
            guard !Task.isCancelled else { return }
            switch outcome {
            case .success(let latencyMS):
                state.ewmaMS = state.ewmaMS.map { $0 + Self.alpha * (latencyMS - $0) } ?? latencyMS
                state.consecutiveFailures = 0
                state.cooldownUntil = nil
            case .failure(let error):
                guard !Self.isCancellation(error) else { return }
                state.consecutiveFailures += 1
                guard state.consecutiveFailures >= Self.failureThreshold else { return }
                let delay = wasProbe ? Self.failedProbeSeconds : Self.cooldownSeconds
                state.cooldownUntil = date.addingTimeInterval(delay)
                // Fence off other requests started before the circuit opened.
                if !wasProbe { state.generation &+= 1 }
            }
        }
    }

    func prioritize(_ sources: [PluginExecutionSource], now: Date) -> [PluginExecutionSource] {
        dispatchPlan(sources, now: now).ordered.map { sources[$0] }
    }

    /// Keep original indices through scheduling and take just one snapshot.
    /// Stable sorting preserves user order for equal priorities, including unknowns.
    func dispatchPlan(_ sources: [PluginExecutionSource], now: Date) -> (ordered: [Int], skipped: [Int]) {
        let snapshot = entries.withLock { $0 }
        var ready: [(index: Int, priority: (Int, Double))] = []
        var skipped: [Int] = []
        for (index, source) in sources.enumerated() {
            let state = snapshot[source.healthKey] ?? Health()
            if state.canRequest(at: now) {
                ready.append((index, state.priority))
            } else {
                skipped.append(index)
            }
        }
        return (ready.sorted { $0.priority < $1.priority }.map { $0.index }, skipped)
    }
}

extension PluginExecutionSource {
    var healthKey: PluginHealthTracker.Key {
        .init(repositoryID: repository.id, scraperID: scraper.id)
    }
}
