import Foundation

@MainActor enum PluginStreamSources {
    /// A single plugin never keeps the streams sheet spinning past this budget.
    static let perPluginTimeout: TimeInterval = 12
    /// WebKit gives every run its own web content process; two at a time keeps
    /// the app under the 250 MB hot-memory budget, even across overlapping loads.
    static let maxConcurrentPlugins = 2
    private static let slots = PluginSlots(limit: maxConcurrentPlugins)

    typealias Runner = @MainActor @Sendable (PluginExecutionSource, String) async throws -> [PluginStreamResult]

    static func load(
        item: MediaItem,
        video: Video?,
        store: PluginStore? = nil,
        allowedRepositories: Set<UUID>? = nil,
        onStreams: @MainActor ([ScoredStream]) -> Void,
        onPluginFinished: @escaping @MainActor () -> Void = {}
    ) async -> [String] {
        let store = store ?? .shared
        let type = item.type.rawValue
        let sources = store.sources(type: type).filter { allowedRepositories?.contains($0.repository.id) != false }
        let scope = store.scope
        return await load(sources: sources, item: item, isCurrent: { store.isCurrent(scope) }, runner: { source, identifier in
            try await PluginExecution(source: source, tmdbID: identifier, type: type, video: video).run()
        }, onStreams: onStreams, onPluginFinished: onPluginFinished)
    }

    /// The runner boundary keeps discovery, ordering and progress testable without WebKit.
    static func load(
        sources: [PluginExecutionSource],
        item: MediaItem,
        health: PluginHealthTracker = .shared,
        isCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
        runner: @escaping Runner,
        onStreams: @MainActor ([ScoredStream]) -> Void,
        onPluginFinished: @MainActor () -> Void = {}
    ) async -> [String] {
        var pending = sources.count
        // Cancellation, a profile switch or a missing identity can end discovery
        // before every source gets a child task.
        defer { for _ in 0..<pending { onPluginFinished() } }
        guard !sources.isEmpty, !Task.isCancelled, isCurrent() else { return [] }

        let plan = health.dispatchPlan(sources, now: health.now())
        var failures = plan.skipped
        for _ in plan.skipped {
            pending -= 1
            onPluginFinished()
        }
        func failureNames() -> [String] { failures.sorted().map { sources[$0].scraper.name } }
        guard !plan.ordered.isEmpty else { return failureNames() }

        var tmdbID = item.tmdbID
        if tmdbID == nil, let imdbID = item.imdbID, EnrichmentStore.shared.settings.isTMDBConfigured {
            // Scrapers need an identity even when all optional display modules are off.
            tmdbID = await TmdbClient.tmdbID(imdbID: imdbID, isSeries: item.type == .series || item.type == .tv,
                                             apiKey: EnrichmentStore.shared.settings.trimmedTMDBKey)
        }
        guard !Task.isCancelled, isCurrent() else { return [] }
        guard let tmdbID else {
            return failureNames() + ["Plugins need a TMDB identity. Connect TMDB enrichment in Settings."]
        }

        let identifier = String(tmdbID)
        await withTaskGroup(of: PluginOutcome.self) { group in
            defer { group.cancelAll() }
            var queue = plan.ordered.makeIterator()
            var active = 0
            while !Task.isCancelled && isCurrent() {
                // Refill one slot per completion. The group propagates parent
                // cancellation directly to every active run.
                while active < maxConcurrentPlugins, let index = queue.next() {
                    let source = sources[index]
                    group.addTask {
                        await run(source, index: index, identifier: identifier, health: health,
                                  isCurrent: isCurrent, runner: runner)
                    }
                    active += 1
                }
                guard let outcome = await group.next(), !Task.isCancelled, isCurrent() else { break }
                active -= 1
                if !outcome.streams.isEmpty { onStreams(outcome.streams) }
                if outcome.failed { failures.append(outcome.index) }
                pending -= 1
                onPluginFinished()
            }
        }
        return Task.isCancelled || !isCurrent() ? [] : failureNames()
    }

    private static func run(
        _ source: PluginExecutionSource, index: Int, identifier: String, health: PluginHealthTracker,
        isCurrent: @MainActor @Sendable () -> Bool, runner: Runner
    ) async -> PluginOutcome {
        var outcome = PluginOutcome(index: index)
        guard await slots.acquire() else { return outcome }
        defer { slots.release() }
        guard !Task.isCancelled, isCurrent() else { return outcome }
        guard let request = health.beginRequest(for: source.healthKey) else {
            outcome.failed = true
            return outcome
        }

        // Neither the runtime timeout nor EWMA latency includes time in the queue.
        let start = ContinuousClock.now
        do {
            let items = try await runner(source, identifier)
            guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
            let elapsedMS = (ContinuousClock.now - start) / Duration.milliseconds(1)
            health.record(.success(latencyMS: elapsedMS), for: request)
            outcome.streams = items.compactMap { item -> ScoredStream? in
                guard let raw = item.playableURL?.absoluteString else { return nil }
                var hints = BehaviorHints()
                hints.proxyHeaders = BehaviorHints.ProxyHeaders(request: item.headers)
                let stream = Stream(url: raw, name: item.name ?? source.scraper.name,
                                    title: [item.title, item.quality].compactMap { $0 }.joined(separator: " · "),
                                    behaviorHints: hints)
                return ScoredStream(stream: stream, addonName: source.repository.manifest.name,
                                    addonLogo: nil, addonID: source.repository.id, sourceOrder: 5_000_000 + index,
                                    providerKind: .plugin, pluginScraperID: source.scraper.id)
            }
        } catch {
            outcome.failed = !Task.isCancelled && isCurrent() && !PluginHealthTracker.isCancellation(error)
            health.record(.failure(outcome.failed ? error : CancellationError()), for: request)
        }
        return outcome
    }
}

/// FIFO across overlapping loads. A cancelled waiter can leave immediately,
/// even if both WebKit processes belong to a different, still-active load.
@MainActor final class PluginSlots {
    private let limit: Int
    private var inUse = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = max(1, limit) }

    @discardableResult
    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if inUse < limit {
            inUse += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard let index = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                self.waiters.remove(at: index).continuation.resume(returning: false)
            }
        }
    }

    func release() {
        if waiters.isEmpty {
            inUse = max(0, inUse - 1)
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }
}

private struct PluginOutcome: Sendable {
    let index: Int
    var streams: [ScoredStream] = []
    var failed = false
}
