import Foundation
import Combine
import os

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
    @Published private(set) var settledTarget: DetailSourceTarget?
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
    struct AddonOutcome: Identifiable {
        let id: UUID
        let name: String
        let count: Int?
    }
    @Published private(set) var addonOutcomes: [AddonOutcome] = []
    @Published private(set) var completedAddons = 0
    @Published private(set) var totalAddons = 0
    private var requestedAddons: [(UUID, String)] = []

    /// Only display names are needed while waiting. Do not put configured
    /// URLs or credentials into the loading view.
    var pendingAddonNames: [String] {
        guard isLoading, completedAddons < totalAddons else { return [] }
        let finished = Set(addonOutcomes.map(\.id))
        return requestedAddons.compactMap { finished.contains($0.0) ? nil : $0.1 }
    }

    /// A private capture must not fall through to live discovery, autoplay
    /// or provider diagnostics, even for a deliberately empty source list.
    func presentSnapshot(_ rows: [ScoredStream], target: DetailSourceTarget) {
        guard SnapshotHarness.isActive, loadedKey != target else { return }
        loadedKey = target
        streams = rows
        hasPlayableSource = rows.contains(where: \.canRecommendForPlayback)
        if rows.isEmpty { emptyMessage = "No streams found for this title." }
        settledTarget = target
    }

    #if DEBUG
    /// Batches a performance test publishes instead of asking any addon.
    static var fixtureBatches: [[ScoredStream]]?
    /// Ends a fixture load the way unreachable addons do.
    static var fixtureFailure: String?
    #endif

    private var loadedKey: DetailSourceTarget?
    private var generation = UUID()
    private var running: LoadToken?

    /// Whether the request that owns `loadedKey` was cancelled but has not
    /// finished unwinding.
    private final class LoadToken: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: false)
        var cancelled: Bool { state.withLock { $0 } }
        func cancel() { state.withLock { $0 = true } }
    }
    private var publication: Task<Void, Never>?

    func cancelPending() {
        guard loadedKey != nil, loadedKey != settledTarget else { return }
        generation = UUID()
        publication?.cancel()
        loadedKey = nil
        if isLoading { isLoading = false }
        if pendingPlugins != 0 { pendingPlugins = 0 }
    }

    func load(item: MediaItem, video: Video?, settings: Settings, forceRefresh: Bool = false, autoplayOnly: Bool = false) async {
        guard !Task.isCancelled else { return }
        // Leaving and returning at once: the old request still holds this key
        // and is about to clear it, so nobody would ask again.
        if running?.cancelled == true { cancelPending() }
        guard loadedKey != Self.key(item: item, video: video, settings: settings) else { return }
        let token = LoadToken()
        running = token
        await withTaskCancellationHandler {
            await fetch(item: item, video: video, settings: settings, forceRefresh: forceRefresh, autoplayOnly: autoplayOnly)
        } onCancel: { token.cancel() }
        if running === token { running = nil }
    }

    private func fetch(item: MediaItem, video: Video?, settings: Settings, forceRefresh: Bool, autoplayOnly: Bool) async {
        let type = item.type.rawValue
        let requestID = video?.id ?? item.id
        let key = Self.key(item: item, video: video, settings: settings)
        guard loadedKey != key else { return }
        loadedKey = key
        if settledTarget != nil { settledTarget = nil }
        let requestGeneration = UUID()
        generation = requestGeneration
        publication?.cancel()
        defer {
            if generation == requestGeneration {
                if Task.isCancelled || settings.activeProfileID != key.profile {
                    loadedKey = nil
                    publication?.cancel()
                    if isLoading { isLoading = false }
                    if pendingPlugins != 0 { pendingPlugins = 0 }
                } else if settledTarget != key {
                    settledTarget = key
                }
            }
        }

        if !isLoading { isLoading = true }
        if pendingPlugins != 0 { pendingPlugins = 0 }
        if errorMessage != nil { errorMessage = nil }
        if emptyMessage != nil { emptyMessage = nil }
        hasPlayableSource = false
        if !streams.isEmpty { streams = [] }
        if !failedAddons.isEmpty { failedAddons = [] }
        if !addonOutcomes.isEmpty { addonOutcomes = [] }
        if completedAddons != 0 { completedAddons = 0 }
        if totalAddons != 0 { totalAddons = 0 }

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
            if let failure = Self.fixtureFailure { errorMessage = failure }
            if streams.isEmpty { emptyMessage = "No streams found for this title." }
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
        requestedAddons = candidates.map { ($0.id, $0.name) }
        if totalAddons != candidates.count { totalAddons = candidates.count }
        let pluginCount = includePlugins ? PluginStore.shared.sources(type: type).filter { allowedPlugins?.contains($0.repository.id) != false }.count : 0
        let hasPlugins = pluginCount > 0
        if pendingPlugins != pluginCount { pendingPlugins = pluginCount }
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
                guard let self, self.generation == requestGeneration, settings.activeProfileID == key.profile,
                      !Task.isCancelled else { return }
                collected.append(contentsOf: pluginStreams)
                self.publish(collected)
            } onPluginFinished: { [weak self] in
                guard let self, self.generation == requestGeneration, settings.activeProfileID == key.profile,
                      !Task.isCancelled, self.pendingPlugins > 0 else { return }
                self.pendingPlugins -= 1
            }
        } : nil
        defer { pluginTask?.cancel() }

        let servers: ServerLookup?
        if hasServers {
            servers = { await MediaServerStreamSources.load(item: item, video: video) }
        } else { servers = nil }
        await Self.discover(addons: candidates, servers: servers, fetchAddon: { addon in
            await Self.fetch(addon, type: type, id: requestID, forceRefresh: forceRefresh)
        }) { batch in
            guard generation == requestGeneration, settings.activeProfileID == key.profile,
                  !Task.isCancelled else { return false }
            switch batch {
            case .servers(let rows, let failures):
                collected.append(contentsOf: rows)
                if !failures.isEmpty {
                    failedAddons.append(contentsOf: failures)
                    failed = true
                }
            case .addon(let result):
                completedAddons += 1
                addonOutcomes.append(AddonOutcome(id: result.addonID, name: result.name,
                                                  count: result.failed ? nil : result.streams.count))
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
            }
            publish(collected)
            return true
        }

        guard generation == requestGeneration, settings.activeProfileID == key.profile, !Task.isCancelled else { return }

        // Addons (and media servers) are done: stop the main spinner and let
        // plugins trickle in behind a small "still loading" row.
        isLoading = false
        if let pluginTask {
            let pluginFailures = await withTaskCancellationHandler { await pluginTask.value } onCancel: { pluginTask.cancel() }
            guard generation == requestGeneration, settings.activeProfileID == key.profile, !Task.isCancelled else { return }
            if !pluginFailures.isEmpty { failedAddons += pluginFailures }
            failed = failed || !pluginFailures.isEmpty
        }
        let proof = await Self.enrichCachedFacts(collected, settings: settings)
        let observedAt = Date()
        guard generation == requestGeneration, settings.activeProfileID == key.profile, !Task.isCancelled else { return }
        collected = proof.rows
        if pendingPlugins != 0 { pendingPlugins = 0 }
        publish(collected)
        await publication?.value
        guard generation == requestGeneration, settings.activeProfileID == key.profile, !Task.isCancelled else { return }
        if key == Self.key(item: item, video: video, settings: settings) {
            if !autoplayOnly, settings.debrid.providerID == "torbox" {
                IntegrationsDebridDiagnostics.shared.checked(proof.verified,
                    scope: CloudLibraryScope(profile: key.profile, settings: settings.debrid))
            }
            // Only a provider response can prove availability. An incomplete
            // search can prove a hit but cannot retire a previously known one.
            if !proof.verified.isEmpty, video == nil, item.type == .movie {
                ForYouHost.shared.observeAvailability(for: key, streams: collected, verified: proof.verified,
                                                      complete: !failed && !autoplayOnly, at: observedAt)
            }
            EpisodeAutomation.observe(target: key, rows: streams, verified: proof.verified, settings: settings)
        }
        if isLoading { isLoading = false }
        if failed { errorMessage = "Some addons could not be reached." }
        if streams.isEmpty {
            emptyMessage = failed ? "Could not reach: \(failedAddons.joined(separator: ", ")). Check your connection."
                : "No streams found for this title."
        }
    }

    // HTTP only. PluginStreamSources separately limits WebKit to two runs.
    private static let maxConcurrent = 8

    typealias ServerLookup = @MainActor @Sendable () async -> (streams: [ScoredStream], failures: [String])
    enum DiscoveryBatch: Sendable {
        case addon(FetchResult)
        case servers([ScoredStream], [String])
    }

    /// The server lookup runs beside all eight addon slots. Only an addon
    /// completion frees an addon slot. Both task types inherit cancellation
    /// and publish through the same generation check on the main actor.
    static func discover(addons: [InstalledAddon], servers: ServerLookup?,
                         fetchAddon: @escaping @Sendable (InstalledAddon) async -> FetchResult,
                         receive: @MainActor (DiscoveryBatch) -> Bool) async {
        guard !Task.isCancelled else { return }
        await withTaskGroup(of: DiscoveryBatch.self) { group in
            var iterator = addons.makeIterator()
            for _ in 0..<maxConcurrent {
                guard let addon = iterator.next() else { break }
                group.addTask { .addon(await fetchAddon(addon)) }
            }
            if let servers {
                group.addTask {
                    let result = await servers()
                    return .servers(result.streams, result.failures)
                }
            }
            for await batch in group {
                guard !Task.isCancelled, receive(batch) else {
                    group.cancelAll()
                    break
                }
                if case .addon = batch, let addon = iterator.next() {
                    group.addTask { .addon(await fetchAddon(addon)) }
                }
            }
        }
    }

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
            guard let self, let next, !Task.isCancelled, self.generation == request,
                  self.loadedKey?.profile == Settings.shared.activeProfileID else { return }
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
    ) async -> (rows: [ScoredStream], verified: [String: Bool]) {
        guard let provider = settings.makeDebridProvider() else { return (items, [:]) }
        var hashes: [String] = []
        for item in items {
            guard let hash = item.stream.infoHash?.lowercased(), !hashes.contains(hash) else { continue }
            hashes.append(hash)
            if hashes.count == 100 { break }
        }
        guard !hashes.isEmpty,
              let facts = try? await provider.checkCached(hashes: hashes) else { return (items, [:]) }
        let rows = items.map { item in
            guard let hash = item.stream.infoHash?.lowercased(),
                  let cached = facts[hash] else { return item }
            var updated = item
            var hints = updated.stream.behaviorHints ?? BehaviorHints()
            hints.cached = cached
            updated.stream.behaviorHints = hints
            return updated
        }
        return (rows, facts)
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
        if forceRefresh, let host = client.baseURL.host { await RateLimiter.shared.allowManualRetry(host: host) }
        do {
            let response = try await client.streams(type: type, id: id, forceRefresh: forceRefresh)
            return FetchResult(addonID: addon.id, name: name, logo: logo, addonBase: base, streams: response.streams ?? [], failed: false)
        } catch {
            return FetchResult(addonID: addon.id, name: name, logo: logo, addonBase: base, streams: [], failed: true)
        }
    }

    func hasRequested(item: MediaItem, video: Video?, settings: Settings) -> Bool {
        loadedKey == Self.key(item: item, video: video, settings: settings)
    }

    private static func key(item: MediaItem, video: Video?, settings: Settings) -> DetailSourceTarget {
        DetailSourceTarget(item: item, video: video, profile: settings.activeProfileID)
    }

    func retry(item: MediaItem, video: Video?, settings: Settings) async {
        guard !Task.isCancelled else { return }
        // Only a user retry may lift the provider's 5xx backoff. Background
        // link renewal also forces a fresh URL and must respect that backoff.
        if settings.debrid.enabled, settings.debrid.providerID == "torbox",
           let host = TorBoxClient.defaultBaseURL.host {
            await RateLimiter.shared.allowManualRetry(host: host)
        }
        guard !Task.isCancelled else { return }
        loadedKey = nil
        await load(item: item, video: video, settings: settings, forceRefresh: true)
    }

    struct FetchResult: Sendable {
        let addonID: UUID
        let name: String
        let logo: String?
        let addonBase: String?
        let streams: [Stream]
        let failed: Bool
    }
}
