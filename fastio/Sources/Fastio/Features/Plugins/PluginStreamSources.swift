import Foundation

@MainActor enum PluginStreamSources {
    /// A single plugin never keeps the streams sheet spinning past this budget.
    static let perPluginTimeout: TimeInterval = 12
    /// WebKit gives every run its own web content process; two at a time keeps
    /// the app under the 250 MB hot-memory budget.
    static let maxConcurrentPlugins = 2

    /// Runs up to two plugins at a time and hands each plugin's hits to
    /// `onStreams` as soon as they land, so the caller can publish them while
    /// the addon fan-out is still in flight.
    static func load(
        item: MediaItem,
        video: Video?,
        store: PluginStore? = nil,
        allowedRepositories: Set<UUID>? = nil,
        onStreams: @MainActor ([ScoredStream]) -> Void,
        onPluginFinished: @escaping @MainActor () -> Void = {}
    ) async -> [String] {
        let store = store ?? .shared
        let sources = store.sources(type: item.type.rawValue).filter { allowedRepositories?.contains($0.repository.id) != false }
        let scope = store.scope
        guard !sources.isEmpty else { return [] }
        var tmdbID = item.tmdbID
        if tmdbID == nil, let imdbID = item.imdbID, EnrichmentStore.shared.settings.isTMDBConfigured {
            // Scrapers need an identity even when all optional display modules are off.
            tmdbID = await TmdbClient.tmdbID(imdbID: imdbID, isSeries: item.type == .series || item.type == .tv,
                                             apiKey: EnrichmentStore.shared.settings.trimmedTMDBKey)
        }
        guard let tmdbID else {
            for _ in sources { onPluginFinished() }
            return ["Plugins need a TMDB identity. Connect TMDB enrichment in Settings."]
        }

        let slots = PluginSlots(limit: Self.maxConcurrentPlugins)
        var jobs: [Task<PluginOutcome, Never>] = []
        for (index, source) in sources.enumerated() {
            let identifier = String(tmdbID)
            let type = item.type.rawValue
            let job = Task { @MainActor in
                // The 12 s clock starts once this plugin owns a slot, so queued
                // plugins are never cut off before they have run.
                await slots.acquire()
                var outcome = PluginOutcome(streams: [], failure: nil)
                if !Task.isCancelled && store.isCurrent(scope) {
                    do {
                        let executor = PluginExecution(source: source, tmdbID: identifier, type: type, video: video)
                        let items = try await executor.run()
                        let streams = items.compactMap { item -> ScoredStream? in
                            guard let raw = item.playableURL?.absoluteString else { return nil }
                            var hints = BehaviorHints()
                            hints.proxyHeaders = BehaviorHints.ProxyHeaders(request: item.headers)
                            let stream = Stream(url: raw, name: item.name ?? source.scraper.name,
                                                title: [item.title, item.quality].compactMap { $0 }.joined(separator: " · "),
                                                behaviorHints: hints)
                            return ScoredStream(stream: stream, addonName: source.repository.manifest.name,
                                                addonLogo: nil, addonID: source.repository.id, sourceOrder: 5_000_000 + index, providerKind: .plugin, pluginScraperID: source.scraper.id)
                        }
                        outcome = PluginOutcome(streams: streams, failure: nil)
                    } catch {
                        outcome = PluginOutcome(streams: [], failure: Task.isCancelled ? nil : source.scraper.name)
                    }
                }
                onPluginFinished()
                await slots.release()
                return outcome
            }
            jobs.append(job)
        }

        var failures: [String] = []
        for job in jobs {
            let outcome = await job.value
            guard !Task.isCancelled, store.isCurrent(scope) else { continue }
            if !outcome.streams.isEmpty { onStreams(outcome.streams) }
            if let failure = outcome.failure { failures.append(failure) }
        }
        return failures
    }
}

/// Bounds how many plugin web views exist at once. `release` hands the slot
/// straight to the oldest waiter, so no plugin waits for a slot to be freed by
/// a poll loop.
actor PluginSlots {
    private let limit: Int
    private var inUse = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func acquire() async {
        if inUse < limit {
            inUse += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            inUse = max(0, inUse - 1)
        } else {
            waiters.removeFirst().resume()
        }
    }
}

private struct PluginOutcome: Sendable {
    let streams: [ScoredStream]
    let failure: String?
}
