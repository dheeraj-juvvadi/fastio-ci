import Foundation
import Combine
import os

// MARK: - Streams loader
//
// Discover sources concurrently and distinguish empty results from failures.
// Health only affects dispatch. The user's addon order still breaks score ties.

@MainActor
final class StreamsLoader: ObservableObject {
    private let health: AddonHealthTracker

    init(health: AddonHealthTracker = .shared) {
        self.health = health
    }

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
        guard forceRefresh || loadedKey != Self.key(item: item, video: video, settings: settings) else { return }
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
        guard forceRefresh || loadedKey != key else { return }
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

        let health = self.health
        let plan = Self.discoveryPlan(candidates, health: health, forceRefresh: forceRefresh)
        if !plan.skipped.isEmpty {
            addonOutcomes = plan.skipped
            failedAddons = plan.skipped.map(\.name)
            completedAddons = plan.skipped.count
        }
        var collected: [ScoredStream] = []
        var failed = !plan.skipped.isEmpty

        // Plugins run alongside the HTTP requests. Autoplay can stop waiting
        // on the first eligible plugin hit, even if another plugin stalls.
        let pluginReady = autoplayOnly && hasPlugins
            ? AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1)) : nil
        let pluginTask: Task<[String], Never>? = hasPlugins ? Task { [weak self] in
            defer { pluginReady?.continuation.finish() }
            return await PluginStreamSources.load(item: item, video: video, allowedRepositories: allowedPlugins) { [weak self] pluginStreams in
                guard let self, self.generation == requestGeneration, settings.activeProfileID == key.profile,
                      !Task.isCancelled else { return }
                collected.append(contentsOf: pluginStreams)
                self.publish(collected)
                if let pluginReady, pluginStreams.contains(where: { $0.canRecommendForPlayback && selection.includes($0) }) {
                    pluginReady.continuation.yield(())
                }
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
        let playable = await Self.discover(addons: plan.ordered, servers: servers, autoplayOnly: autoplayOnly,
                                           selection: selection, pluginReady: pluginReady?.stream, onWaitingForPlugins: {
            if generation == requestGeneration { isLoading = false }
        }, fetchAddon: { addon in
            await Self.fetch(addon, type: type, id: requestID, forceRefresh: forceRefresh, health: health)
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
                collected.append(contentsOf: result.scoredStreams(originalIndexByID: plan.originalIndexByID))
            }
            publish(collected)
            return true
        }

        guard generation == requestGeneration, settings.activeProfileID == key.profile, !Task.isCancelled else { return }

        // Addons (and media servers) are done: stop the main spinner and let
        // plugins trickle in behind a small "still loading" row.
        if isLoading { isLoading = false }
        if autoplayOnly && playable {
            pluginTask?.cancel()
            if pendingPlugins != 0 { pendingPlugins = 0 }
        } else if let pluginTask {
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
        if failed {
            let allFailed = !candidates.isEmpty && addonOutcomes.count == candidates.count
                && addonOutcomes.allSatisfy { $0.count == nil }
            errorMessage = allFailed ? "No addons could be reached." : "Some addons could not be reached."
        }
        if streams.isEmpty {
            emptyMessage = failed ? "Could not reach: \(failedAddons.joined(separator: ", ")). Check your connection."
                : "No streams found for this title."
        }
    }

    // HTTP only. PluginStreamSources separately limits WebKit to two runs.
    private static let maxConcurrent = 8

    static func discoveryPlan(_ candidates: [InstalledAddon], health: AddonHealthTracker, forceRefresh: Bool)
        -> (ordered: [InstalledAddon], skipped: [AddonOutcome], originalIndexByID: [UUID: Int]) {
        if forceRefresh { health.clearCooldowns(for: candidates.map(\.id)) }
        let now = health.now()
        var originalIndexByID: [UUID: Int] = [:]
        var ready: [InstalledAddon] = []
        var skipped: [AddonOutcome] = []
        for (index, addon) in candidates.enumerated() {
            if originalIndexByID[addon.id] == nil { originalIndexByID[addon.id] = index }
            if forceRefresh || health.snapshot(for: addon.id).canRequest(at: now) {
                ready.append(addon)
            } else {
                skipped.append(AddonOutcome(id: addon.id, name: addon.name, count: nil))
            }
        }
        return (health.prioritize(ready, now: now), skipped, originalIndexByID)
    }

    typealias ServerLookup = @MainActor @Sendable () async -> (streams: [ScoredStream], failures: [String])
    enum DiscoveryBatch: Sendable {
        case addon(FetchResult)
        case servers([ScoredStream], [String])

        func hasPlayableSource(for selection: StreamSelectionSettings) -> Bool {
            switch self {
            case .servers(let rows, _):
                return rows.contains { $0.canRecommendForPlayback && selection.includes($0) }
            case .addon(let result):
                return result.streams.indices.contains { index in
                    let row = result.scoredStream(at: index, addonIndex: 0)
                    return row.canRecommendForPlayback && selection.includes(row)
                }
            }
        }
    }

    private enum DiscoveryEvent: Sendable {
        case batch(DiscoveryBatch)
        case pluginsReady(playable: Bool)
        case graceElapsed
    }

    /// The server lookup runs beside all eight addon slots. Only an addon
    /// completion frees an addon slot. Autoplay returns true once an eligible
    /// result has arrived, allowing the caller to stop waiting for plugins.
    @discardableResult
    static func discover(addons: [InstalledAddon], servers: ServerLookup?,
                         autoplayOnly: Bool = false, selection: StreamSelectionSettings = .init(),
                         autoplaySoftGrace: Duration = .milliseconds(800), pluginReady: AsyncStream<Void>? = nil,
                         onWaitingForPlugins: @MainActor () -> Void = {},
                         fetchAddon: @escaping @Sendable (InstalledAddon) async -> FetchResult,
                         receive: @MainActor (DiscoveryBatch) -> Bool) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await withTaskGroup(of: DiscoveryEvent.self) { group in
            defer { group.cancelAll() }
            var remaining = addons.count + (servers == nil ? 0 : 1)
            var waitingForPlugin = autoplayOnly && pluginReady != nil
            var playable = false
            var iterator = addons.makeIterator()
            for _ in 0..<maxConcurrent {
                guard let addon = iterator.next() else { break }
                group.addTask { .batch(.addon(await fetchAddon(addon))) }
            }
            if let servers {
                group.addTask {
                    let result = await servers()
                    return .batch(.servers(result.streams, result.failures))
                }
            }
            if autoplayOnly, let pluginReady {
                group.addTask {
                    for await _ in pluginReady { return .pluginsReady(playable: true) }
                    return .pluginsReady(playable: false)
                }
            }
            while remaining > 0 || (waitingForPlugin && !playable) {
                if remaining == 0 { onWaitingForPlugins() }
                guard let event = await group.next(), !Task.isCancelled else { return false }
                let firstHit: Bool
                switch event {
                case .batch(let batch):
                    guard receive(batch) else { return false }
                    remaining -= 1
                    if case .addon = batch, let addon = iterator.next() {
                        group.addTask { .batch(.addon(await fetchAddon(addon))) }
                    }
                    firstHit = autoplayOnly && !playable && batch.hasPlayableSource(for: selection)
                case .pluginsReady(let hit):
                    waitingForPlugin = false
                    firstHit = !playable && hit
                case .graceElapsed:
                    return true
                }
                if firstHit {
                    playable = true
                    // Race the deadline even if none of the remaining addons
                    // ever publishes again. Later hits never restart the timer.
                    if remaining > 0 {
                        let deadline = ContinuousClock.now.advanced(by: autoplaySoftGrace)
                        group.addTask {
                            try? await Task.sleep(until: deadline, clock: .continuous)
                            return .graceElapsed
                        }
                    }
                }
            }
            return playable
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
        forceRefresh: Bool,
        health: AddonHealthTracker
    ) async -> FetchResult {
        let name = addon.name
        let logo = addon.manifest?.logo
        guard !Task.isCancelled, let client = AddonClient(urlString: addon.manifestURL),
              let request = health.beginRequest(for: addon.id, forceRefresh: forceRefresh) else {
            return FetchResult(addonID: addon.id, name: name, logo: logo, addonBase: nil, streams: [], failed: true)
        }
        let base = client.baseURL.absoluteString
        if forceRefresh, let host = client.baseURL.host { await RateLimiter.shared.allowManualRetry(host: host) }
        let start = ContinuousClock.now
        do {
            let response = try await client.streams(type: type, id: id, forceRefresh: forceRefresh)
            let elapsedMS = (ContinuousClock.now - start) / Duration.milliseconds(1)
            health.record(.success(latencyMS: elapsedMS), for: request)
            return FetchResult(addonID: addon.id, name: name, logo: logo, addonBase: base, streams: response.streams ?? [], failed: false)
        } catch {
            health.record(.failure(error), for: request)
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

        fileprivate func scoredStream(at index: Int, addonIndex: Int) -> ScoredStream {
            ScoredStream(stream: streams[index], addonName: name, addonLogo: logo,
                         addonBase: addonBase, addonID: addonID, sourceOrder: addonIndex * 100_000 + index)
        }

        func scoredStreams(originalIndexByID: [UUID: Int]) -> [ScoredStream] {
            let addonIndex = originalIndexByID[addonID] ?? 0
            return streams.indices.map { scoredStream(at: $0, addonIndex: addonIndex) }
        }
    }
}
