import Foundation
import Combine

// MARK: - Streams loader
//
// Mirrors StreamsRepository/StreamFetchSupport: every enabled addon that serves
// the `stream` resource for this type/id is queried concurrently, results are
// merged, and an empty state is distinguished from a fetch failure.

@MainActor
final class StreamsLoader: ObservableObject {
    @Published private(set) var streams: [ScoredStream] = [] { didSet { streamsVersion &+= 1 } }
    @Published private(set) var isLoading = false
    private(set) var streamsVersion = 0
    private var inFlight = 0
    private var bestMemo: (version: Int, selection: StreamSelectionSettings, best: ScoredStream?)?

    /// The top source under `selection`, recomputed only when the list or the
    /// selection changes. Details redraws on every watch-progress save while a
    /// title plays underneath it; sorting every source on each redraw starved
    /// the player's render loop (video froze, A/V desync).
    func best(for selection: StreamSelectionSettings) -> ScoredStream? {
        if let memo = bestMemo, memo.version == streamsVersion, memo.selection == selection {
            return memo.best
        }
        let visible = streams.filter { $0.canRecommendForPlayback && selection.includes($0) }
        let best = selection.usesScore
            ? selection.scoreProfile.ranked(visible).first
            : selection.sorted(visible).first
        bestMemo = (streamsVersion, selection, best)
        return best
    }
    private(set) var hasPlayableSource = false
    /// Plugins still running after the addon fan-out ended.
    @Published private(set) var pendingPlugins = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var emptyMessage: String?
    @Published private(set) var failedAddons: [String] = []
    @Published private(set) var completedAddons = 0
    @Published private(set) var totalAddons = 0

    #if DEBUG
    /// Batches a performance test publishes instead of asking any addon.
    static var fixtureBatches: [[ScoredStream]]?
    #endif

    private var loadedKey: String?
    private var generation = UUID()
    private var publication: Task<Void, Never>?

    func load(item: MediaItem, video: Video?, settings: Settings, forceRefresh: Bool = false, autoplayOnly: Bool = false) async {
        let type = item.type.rawValue
        let requestID = video?.id ?? item.id
        let key = Self.key(item: item, video: video, settings: settings)
        guard loadedKey != key else { return }
        loadedKey = key
        inFlight += 1
        defer { inFlight -= 1 }
        let requestGeneration = UUID()
        generation = requestGeneration
        publication?.cancel()
        defer {
            if generation == requestGeneration && Task.isCancelled {
                loadedKey = nil
                publication?.cancel()
                isLoading = false
            }
        }

        isLoading = true
        pendingPlugins = 0
        errorMessage = nil
        emptyMessage = nil
        hasPlayableSource = false
        if !streams.isEmpty { streams = [] }
        failedAddons = []
        completedAddons = 0

        #if DEBUG
        if let batches = Self.fixtureBatches {
            var rows: [ScoredStream] = []
            for batch in batches {
                try? await Task.sleep(for: .milliseconds(60))
                guard generation == requestGeneration, !Task.isCancelled else { return }
                rows += batch
                publish(rows)
            }
            await publication?.value
            guard generation == requestGeneration, !Task.isCancelled else { return }
            isLoading = false
            return
        }
        #endif

        let selection = settings.streamSelection
        let allowedPlugins = autoplayOnly ? selection.autoplayPluginIDs : nil
        let includePlugins = !autoplayOnly || selection.sourceScope != .addons
        let includeServers = !autoplayOnly || selection.sourceScope == .all
        let candidates = DetailAddonCapability.candidates(
            settings: settings, resource: "stream", type: type, id: requestID
        ).filter { addon in
            !selection.excludedAddonIDs.contains(addon.id) && (!autoplayOnly || (selection.sourceScope != .plugins
                && selection.autoplayAddonIDs?.contains(addon.id) != false))
        }
        totalAddons = candidates.count
        let pluginCount = includePlugins ? PluginStore.shared.sources(type: type).filter { allowedPlugins?.contains($0.repository.id) != false }.count : 0
        let hasPlugins = pluginCount > 0
        pendingPlugins = pluginCount
        let hasServers = includeServers && !MediaServerStore.shared.matches(item).isEmpty
        guard !candidates.isEmpty || hasPlugins || hasServers else {
            isLoading = false
            emptyMessage = "No installed addon provides streams for this title."
            return
        }

        var collected: [ScoredStream] = []
        var failed = false

        // Plugins start alongside the addon fan-out: each plugin has its own
        // 12 s cap and its hits are published the moment that plugin lands, so
        // a slow scraper no longer holds the sheet open.
        let pluginTask: Task<[String], Never>? = hasPlugins ? Task { [weak self] in
            await PluginStreamSources.load(item: item, video: video, allowedRepositories: allowedPlugins) { [weak self] pluginStreams in
                guard let self, self.generation == requestGeneration, !Task.isCancelled else { return }
                collected.append(contentsOf: pluginStreams)
                self.publish(collected)
            } onPluginFinished: { [weak self] in
                guard let self, self.generation == requestGeneration else { return }
                self.pendingPlugins = max(0, self.pendingPlugins - 1)
            }
        } : nil
        defer { pluginTask?.cancel() }

        // Cap fan-out at 4 concurrent addon requests; publish as each lands.
        await withTaskGroup(of: FetchResult.self) { group in
            var iterator = candidates.makeIterator()
            var launched = 0
            while launched < StreamsLoader.maxConcurrent, let addon = iterator.next() {
                launched += 1
                group.addTask { await StreamsLoader.fetch(addon, type: type, id: requestID, forceRefresh: forceRefresh) }
            }
            for await result in group {
                guard generation == requestGeneration, !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                completedAddons += 1
                if result.failed {
                    failed = true
                    failedAddons.append(result.name)
                }
                let addonIndex = candidates.firstIndex { $0.id == result.addonID } ?? 0
                collected.append(contentsOf: result.streams.enumerated().map { index, stream in
                    ScoredStream(stream: stream, addonName: result.name, addonLogo: result.logo,
                                 addonBase: result.addonBase, addonID: result.addonID,
                                 sourceOrder: addonIndex * 100_000 + index)
                })
                publish(collected)
                if let addon = iterator.next() {
                    group.addTask { await StreamsLoader.fetch(addon, type: type, id: requestID, forceRefresh: forceRefresh) }
                }
            }
        }

        guard generation == requestGeneration, !Task.isCancelled else { return }
        if hasServers {
            let result = await MediaServerStreamSources.load(item: item, video: video)
            guard generation == requestGeneration, !Task.isCancelled else { return }
            collected += result.streams
            failedAddons += result.failures
            failed = failed || !result.failures.isEmpty
            publish(collected)
        }

        // Addons (and media servers) are done: stop the main spinner and let
        // plugins trickle in behind a small "still loading" row.
        isLoading = false
        if let pluginTask {
            let pluginFailures = await withTaskCancellationHandler { await pluginTask.value } onCancel: { pluginTask.cancel() }
            guard generation == requestGeneration, !Task.isCancelled else { return }
            failedAddons += pluginFailures
            failed = failed || !pluginFailures.isEmpty
        }
        collected = await Self.enrichCachedFacts(collected, settings: settings)
        guard generation == requestGeneration, !Task.isCancelled else { return }
        pendingPlugins = 0
        publish(collected)
        await publication?.value
        guard generation == requestGeneration, !Task.isCancelled else { return }
        isLoading = false
        if failed { errorMessage = "Some addons could not be reached." }
        if streams.isEmpty {
            emptyMessage = failed ? "Could not reach: \(failedAddons.joined(separator: ", ")). Check your connection."
                : "No streams found for this title."
        }
    }

    private static let maxConcurrent = 4

    private func publish(_ rows: [ScoredStream]) {
        publication?.cancel()
        let request = generation
        let previous = streams
        publication = Task { [weak self] in
            let ordering = Task.detached(priority: .utility) { () -> (rows: [ScoredStream], hasPlayableSource: Bool)? in
                guard !Task.isCancelled else { return nil }
                var identities = Set<String>()
                let next = rows.sorted { $0.sourceOrder < $1.sourceOrder }
                    .filter { identities.insert($0.id).inserted }
                guard next != previous, !Task.isCancelled else { return nil }
                return (next, next.contains(where: \.canRecommendForPlayback))
            }
            let next = await withTaskCancellationHandler {
                await ordering.value
            } onCancel: {
                ordering.cancel()
            }
            guard let self, let next, !Task.isCancelled, self.generation == request else { return }
            self.hasPlayableSource = next.hasPlayableSource
            self.streams = next.rows
        }
    }

    /// A5: details-screen open does one batched checkcached (<= 100 hashes,
    /// cached for an hour) and no requestdl. Addon-advertised flags stay when
    /// the provider cannot answer.
    private static func enrichCachedFacts(
        _ items: [ScoredStream],
        settings: Settings
    ) async -> [ScoredStream] {
        guard let provider = settings.makeDebridProvider() else { return items }
        var hashes: [String] = []
        for item in items {
            guard let hash = item.stream.infoHash?.lowercased(), !hashes.contains(hash) else { continue }
            hashes.append(hash)
            if hashes.count == 100 { break }
        }
        guard !hashes.isEmpty,
              let facts = try? await provider.checkCached(hashes: hashes) else { return items }
        return items.map { item in
            guard let hash = item.stream.infoHash?.lowercased(),
                  let cached = facts[hash] else { return item }
            var updated = item
            var hints = updated.stream.behaviorHints ?? BehaviorHints()
            hints.cached = cached
            updated.stream.behaviorHints = hints
            return updated
        }
    }

    private nonisolated static func fetch(
        _ addon: InstalledAddon,
        type: String,
        id: String,
        forceRefresh: Bool
    ) async -> FetchResult {
        let name = addon.name
        let logo = addon.manifest?.logo
        guard let client = AddonClient(urlString: addon.manifestURL) else {
            return FetchResult(addonID: addon.id, name: name, logo: logo, addonBase: nil, streams: [], failed: true)
        }
        let base = client.baseURL.absoluteString
        do {
            let response = try await client.streams(type: type, id: id, forceRefresh: forceRefresh)
            return FetchResult(addonID: addon.id, name: name, logo: logo, addonBase: base, streams: response.streams ?? [], failed: false)
        } catch {
            return FetchResult(addonID: addon.id, name: name, logo: logo, addonBase: base, streams: [], failed: true)
        }
    }

    /// A picker showing the page's list waits for the page's request rather
    /// than making its own.
    func settle(item: MediaItem, video: Video?, settings: Settings) async {
        let key = Self.key(item: item, video: video, settings: settings)
        while !Task.isCancelled, loadedKey != key || inFlight > 0 {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func hasRequested(item: MediaItem, video: Video?, settings: Settings) -> Bool {
        loadedKey == Self.key(item: item, video: video, settings: settings)
    }

    private static func key(item: MediaItem, video: Video?, settings: Settings) -> String {
        "\(settings.activeProfileID?.uuidString ?? "")/\(item.type.rawValue)/\(video?.id ?? item.id)"
    }

    func retry(item: MediaItem, video: Video?, settings: Settings) async {
        loadedKey = nil
        await load(item: item, video: video, settings: settings, forceRefresh: true)
    }

    private struct FetchResult: Sendable {
        let addonID: UUID
        let name: String
        let logo: String?
        let addonBase: String?
        let streams: [Stream]
        let failed: Bool
    }
}
