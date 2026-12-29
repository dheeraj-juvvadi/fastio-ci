import Foundation
import Combine

struct NextEpisodePlan: Equatable, Identifiable, Sendable {
    var id: String { playbackKey }
    var videoID: String
    var season: Int?
    var episode: Int?
    var title: String
    var itemID: String
    var mediaType: String
    var poster: String?
    var playbackKey: String
    var addonManifests: [String]
    var remainingVideos: [Video] = []
    var otherProviders = false
    var previousSeason: Int? = nil
    var previousEpisode: Int? = nil
    /// The full series is retained only while a profile is shuffling. The
    /// speculative reader walks the ordered tail without advancing the picker.
    var shuffleCatalog: [Video]? = nil
    var video: Video { remainingVideos.first ?? Video(id: videoID, season: season, episode: episode) }
    var item: MediaItem { MediaItem(id: itemID, type: .series, name: title, poster: poster, videos: shuffleCatalog ?? remainingVideos) }
    var following: NextEpisodePlan? {
        if let shuffleCatalog {
            return Self.shuffled(Array(remainingVideos.dropFirst()), catalog: shuffleCatalog, season: season,
                episode: episode, item: item, manifests: addonManifests, otherProviders: otherProviders)
        }
        return Self.make(videos: remainingVideos, matchingID: videoID, season: season, episode: episode,
                         item: item, manifests: addonManifests, otherProviders: otherProviders)
    }

    @MainActor func followingForPlayback(profileID: UUID?) -> Self? {
        guard let shuffleCatalog else { return following }
        guard let profileID, profileID == Settings.shared.activeProfileID else { return nil }
        return Self.forPlayback(videos: shuffleCatalog, matchingID: videoID, season: season, episode: episode,
                                item: item, manifests: addonManifests, otherProviders: otherProviders)
    }

    @MainActor static func forPlayback(
        videos: [Video], matchingID: String?, season: Int?, episode: Int?,
        item: MediaItem, manifests: [String], otherProviders: Bool = false
    ) -> Self? {
        guard item.type == .series, let season, let episode, !manifests.isEmpty || otherProviders else { return nil }
        switch NuvioShuffleSequence.playback(item: item, videos: videos, season: season, episode: episode) {
        case .sequential:
            return make(videos: videos, matchingID: matchingID, season: season, episode: episode,
                        item: item, manifests: manifests, otherProviders: otherProviders)
        case .shuffled(let picks):
            // An exhausted unwatched queue must not silently turn into sequential autoplay.
            return shuffled(picks, catalog: videos, season: season, episode: episode,
                            item: item, manifests: manifests, otherProviders: otherProviders)
        }
    }

    static func shuffled(_ picks: [Video], catalog: [Video], season: Int?, episode: Int?, item: MediaItem,
                         manifests: [String], otherProviders: Bool) -> Self? {
        guard item.type == .series, !manifests.isEmpty || otherProviders, let next = picks.first,
              let s = next.season, let e = next.episode, s > 0, e > 0, s != season || e != episode else { return nil }
        return Self(videoID: next.id, season: s, episode: e, title: item.name, itemID: item.id,
                    mediaType: item.type.rawValue, poster: item.poster,
                    playbackKey: WatchHistory.key(itemID: item.id, season: s, episode: e),
                    addonManifests: manifests, remainingVideos: picks, otherProviders: otherProviders,
                    previousSeason: season, previousEpisode: episode, shuffleCatalog: catalog)
    }
    func oscPayload(duration: Double, preferences: UpNextPreferences, session: UUID) -> String {
        guard let threshold = preferences.cardPosition(duration: duration) else { return "" }
        let code = [season.map { "S\($0)" }, episode.map { "E\($0)" }].compactMap { $0 }.joined()
        return "\(threshold / duration)\n\(code)\n\((video.title ?? title).replacingOccurrences(of: "\n", with: " "))\n\(session.uuidString)"
    }

    /// The single binge-plan rule: seasons in order, specials (S0) and rows
    /// without an episode number skipped. Details and Continue Watching both
    /// call this so they can never drift apart.
    static func make(
        videos: [Video], matchingID: String?, season: Int?, episode: Int?,
        item: MediaItem, manifests: [String], otherProviders: Bool = false
    ) -> NextEpisodePlan? {
        guard item.type == .series, let season, let episode, !manifests.isEmpty || otherProviders else { return nil }
        // The tail stored in a running session is already filtered and
        // ordered. Avoid copying and sorting the full season on every Next.
        var ordered = videos
        let invalid: (Video) -> Bool = { ($0.season ?? 0) <= 0 || $0.episode == nil }
        if ordered.contains(where: invalid) { ordered.removeAll(where: invalid) }
        func precedes(_ lhs: Video, _ rhs: Video) -> Bool {
            (lhs.season ?? 0, lhs.episode ?? 0) < (rhs.season ?? 0, rhs.episode ?? 0)
        }
        if ordered.indices.dropFirst().contains(where: { precedes(ordered[$0], ordered[$0 - 1]) }) {
            ordered.sort(by: precedes)
        }
        guard let index = ordered.firstIndex(where: {
            ($0.id == matchingID) || ($0.season == season && $0.episode == episode)
        }), let nextIndex = ordered.indices.dropFirst(index + 1).first(where: {
            ordered[$0].season != season || ordered[$0].episode != episode
        }) else { return nil }
        let next = ordered[nextIndex]
        if let airDate = LibraryReleaseDates.parse(next.released, calendar: .current), airDate > Date() { return nil }
        return NextEpisodePlan(
            videoID: next.id,
            season: next.season,
            episode: next.episode,
            title: item.name,
            itemID: item.id,
            mediaType: item.type.rawValue,
            poster: item.poster,
            playbackKey: WatchHistory.key(itemID: item.id, season: next.season, episode: next.episode),
            addonManifests: manifests, remainingVideos: Array(ordered.suffix(from: nextIndex)), otherProviders: otherProviders,
            previousSeason: season, previousEpisode: episode
        )
    }
}

/// The next episode can be asked for twice: the viewer clicks near natural EOF
/// and a click sends the same request, and the property survives a reload. One
/// advance per plan, and never a second inside the spacing window — a stale
/// signal that lands just after the swap would otherwise start the episode
/// after the next one.
struct NextEpisodeAdvanceGate {
    static let minimumSpacing: TimeInterval = 2
    private var lastKey: String?
    private var lastAt = Date.distantPast

    mutating func allow(_ plan: NextEpisodePlan, now: Date) -> Bool {
        guard plan.playbackKey != lastKey else { return false }
        guard now.timeIntervalSince(lastAt) >= Self.minimumSpacing else { return false }
        lastKey = plan.playbackKey
        lastAt = now
        return true
    }
}

/// One discovery per playback target. A click observes that same loader,
/// including its already elapsed discovery window, and can adopt its ranking.
@MainActor
final class NextEpisodePrefetcher {
    struct Choice: Sendable {
        var row: ScoredStream
        var reason: NextEpisodeReason
    }

    private struct Ranking: Equatable, Sendable {
        let version: Int
        let liveRows: [ScoredStream]
        let group: EpisodeReleaseGroup?
        let selection: StreamSelectionSettings
        let playback: PlaybackSettings
    }

    @MainActor private final class Discovery {
        let plan: NextEpisodePlan
        let scope: PlaybackSourceAttempt.Scope
        let loader = StreamsLoader()
        let began = ContinuousClock.now
        let changed = PassthroughSubject<Void, Never>()
        var subscriptions = Set<AnyCancellable>()
        var finished = false
        var choosing = 0
        var preload: PlaybackIdentity?
        var memory: Task<EpisodeReleaseGroup?, Never>?
        var ranking: (input: Ranking, task: Task<Choice?, Never>)?
        var settled: (input: Ranking, choice: Choice?)?

        init(plan: NextEpisodePlan, scope: PlaybackSourceAttempt.Scope, invalidate: @escaping @MainActor () -> Void) {
            self.plan = plan
            self.scope = scope
            // @Published sends just before the write. AsyncStream wakes the
            // waiting main-actor task after the new value has been installed.
            loader.$streams.dropFirst().sink { [weak self] _ in self?.changed.send() }.store(in: &subscriptions)
            Settings.shared.$perProfile.dropFirst().sink { [weak self] _ in self?.changed.send() }.store(in: &subscriptions)
            PlaybackSourceAttempt.Scope.observeChanges(invalidate).store(in: &subscriptions)
        }

        func cancel() {
            memory?.cancel()
            ranking?.task.cancel()
            loader.cancelPending()
            changed.send()
            subscriptions.removeAll()
        }

        /// A separate stream per caller allows simultaneous Next and EOF
        /// requests to wake on one publication without stealing each other's
        /// wake-up. Cancellation also terminates a wait-for-all discovery.
        func waitForChange(until deadline: ContinuousClock.Instant?) async {
            let (events, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observer = changed.sink { _ in _ = sink.yield(()) }
            var timer: Task<Void, Never>?
            if let deadline {
                timer = Task {
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    sink.yield(())
                }
            }
            defer { observer.cancel(); timer?.cancel(); sink.finish() }
            var iterator = events.makeAsyncIterator()
            _ = await iterator.next()
        }
    }

    private var discovery: Discovery?
    private var loading: Task<Void, Never>?
    private var priming: Task<Void, Never>?
    private let memory: StreamSourceMemory
    private let zeroWait: ZeroWaitEpisodes

    init(memory: StreamSourceMemory = .shared, zeroWait: ZeroWaitEpisodes? = nil) {
        self.memory = memory
        self.zeroWait = zeroWait ?? ZeroWaitEpisodes()
    }

    func reset() { reset(keeping: nil) }

    func reset(keeping playbackKey: String?) {
        zeroWait.reset(keeping: playbackKey)
        priming?.cancel()
        priming = nil
        loading?.cancel()
        loading = nil
        discovery?.cancel()
        discovery = nil
    }

    @discardableResult
    func update(identity: PlaybackIdentity, sample: PlaybackTelemetry) -> NextEpisodeReason? {
        guard (discovery?.choosing ?? 0) == 0 else { return nil }
        let playback = Settings.shared.playback
        let selection = Settings.shared.streamSelection
        guard playback.preloadNextEpisodeSources, let plan = identity.nextEpisode else {
            if discovery != nil { reset() }
            return nil
        }
        let inWindow = playback.upNext.shouldPreload(position: sample.position, duration: sample.duration,
                                                    wait: selection.discoveryWait)
        guard inWindow, !sample.paused, !sample.buffering else {
            // A stall or the last telemetry sample must not throw away a
            // settled list immediately before the Next/EOF handoff.
            if let discovery, discovery.finished, discovery.plan == plan, discovery.scope == .current,
               inWindow || (sample.duration > 0 && sample.position >= sample.duration) {
                discovery.preload = nil
                priming?.cancel()
                priming = nil
                zeroWait.suspend()
            } else if discovery != nil { reset() }
            return nil
        }
        let lookup = start(plan)
        lookup.preload = identity
        if identity.releaseGroup == nil { prepareGroup(for: lookup) }
        if lookup.finished { primeIfNeeded(lookup) }
        return lookup.settled?.choice?.reason
    }

    nonisolated static func reason(for row: ScoredStream, group: EpisodeReleaseGroup?,
                                   playback: PlaybackSettings) -> NextEpisodeReason {
        playback.upNext.preferGroup && group?.matches(row) == true ? .sameRelease : .bestMatch
    }

    private func start(_ plan: NextEpisodePlan) -> Discovery {
        let scope = PlaybackSourceAttempt.Scope.current
        if let discovery, discovery.plan == plan, discovery.scope == scope { return discovery }
        reset()
        let lookup = Discovery(plan: plan, scope: scope) { [weak self] in self?.reset() }
        discovery = lookup
        loading = Task { [weak self] in
            guard !Task.isCancelled, lookup.scope == .current else { return }
            await lookup.loader.load(item: plan.item, video: plan.video, settings: Settings.shared, autoplayOnly: true)
            guard !Task.isCancelled, let self, discovery === lookup else { return }
            lookup.finished = true
            lookup.changed.send()
            // Prime immediately on completion. Waiting for the next telemetry
            // tick would lose up to a second of the preload window.
            primeIfNeeded(lookup)
        }
        return lookup
    }

    private func prepareGroup(for lookup: Discovery) {
        let upNext = Settings.shared.playback.upNext
        guard lookup.memory == nil, upNext.preferGroup, upNext.reuseGroup,
              let profile = lookup.scope.profile else { return }
        let plan = lookup.plan
        lookup.memory = Task { [memory] () -> EpisodeReleaseGroup? in
            guard !Task.isCancelled, let saved = await memory.selectedSource(itemID: plan.itemID,
                mediaType: plan.mediaType, profileID: profile), !Task.isCancelled,
                saved.season == plan.previousSeason, saved.episode == plan.previousEpisode else { return nil }
            return EpisodeReleaseGroup(stream: saved.stream, provider: saved.addonID?.uuidString ?? saved.addonManifest)
        }
    }

    private func releaseGroup(for lookup: Discovery, prior: EpisodeReleaseGroup?) async -> EpisodeReleaseGroup? {
        let upNext = Settings.shared.playback.upNext
        guard prior == nil, upNext.preferGroup, upNext.reuseGroup else { return prior }
        prepareGroup(for: lookup)
        return await lookup.memory?.value
    }

    private func primeIfNeeded(_ lookup: Discovery) {
        guard let identity = lookup.preload, lookup.choosing == 0, priming == nil,
              lookup.scope == .current, Settings.shared.playback.preloadNextEpisodeSources else { return }
        if let settled = lookup.settled, settled.input.version == lookup.loader.streamsVersion,
           identity.releaseGroup == nil || identity.releaseGroup == settled.input.group,
           settled.input.selection == Settings.shared.streamSelection,
           settled.input.playback == Settings.shared.playback, !zeroWait.isDue(lookup.plan) { return }
        priming = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled, discovery === lookup { priming = nil } }
            let group = await releaseGroup(for: lookup, prior: identity.releaseGroup)
            guard !Task.isCancelled, discovery === lookup, lookup.scope == .current else { return }
            let previous = lookup.settled?.choice?.row
            let result = await rankedChoice(lookup, group: group)
            guard !Task.isCancelled, discovery === lookup, lookup.scope == .current, lookup.choosing == 0,
                  lookup.preload != nil, Settings.shared.playback.preloadNextEpisodeSources else { return }
            if previous != result?.row { zeroWait.reset() }
            zeroWait.prime(identity: identity, plan: lookup.plan, row: result?.row)
        }
    }

    /// The loader can finish before the viewer changes an addon, rejection
    /// or ranking preference. Only reuse a result with identical live inputs.
    private func ranking(_ lookup: Discovery, group: EpisodeReleaseGroup?) -> Ranking {
        let settings = Settings.shared
        let addons = Set(settings.addons.lazy.filter(\.enabled).map(\.id))
        let rows = lookup.loader.streams.filter { row in
            guard !RejectedPlaybackSources.shared.excludes(row.stream, scope: lookup.scope) else { return false }
            switch row.providerKind {
            case .addon: return row.addonID.map(addons.contains) ?? false
            case .plugin: return PluginStore.shared.offersStreams(type: lookup.plan.mediaType,
                repositoryID: row.addonID, scraperID: row.pluginScraperID)
            case .server: return MediaServerStore.shared.connections.contains { $0.enabled && $0.id == row.addonID }
            }
        }
        return Ranking(version: lookup.loader.streamsVersion, liveRows: rows, group: group,
                       selection: settings.streamSelection, playback: settings.playback)
    }

    private func rankedChoice(_ lookup: Discovery, group: EpisodeReleaseGroup?) async -> Choice? {
        while !Task.isCancelled, discovery === lookup, lookup.scope == .current {
            let input = ranking(lookup, group: group)
            if let settled = lookup.settled, settled.input == input { return settled.choice }
            let task: Task<Choice?, Never>
            if let active = lookup.ranking, active.input == input {
                task = active.task
            } else {
                // Two consumers with different release preferences cannot
                // cancel each other's rankings in a retry loop.
                if lookup.ranking?.input.group == group { lookup.ranking?.task.cancel() }
                task = Task.detached(priority: lookup.choosing == 0 ? .utility : .userInitiated) { () -> Choice? in
                    guard !Task.isCancelled else { return nil }
                    let row = Self.candidates(input.liveRows, selection: input.selection, playback: input.playback,
                                              release: input.group, rejects: { _ in false }).first
                    return row.map { Choice(row: $0, reason: Self.reason(for: $0, group: input.group, playback: input.playback)) }
                }
                lookup.ranking = (input, task)
            }
            let result = await task.value
            guard !Task.isCancelled, discovery === lookup, lookup.scope == .current else { return nil }
            guard !task.isCancelled, ranking(lookup, group: group) == input else { continue }
            if lookup.ranking?.input == input {
                lookup.ranking = nil
                lookup.settled = (input, result)
            }
            return result
        }
        return nil
    }

    nonisolated static func candidates(_ streams: [ScoredStream], selection: StreamSelectionSettings,
                                       playback: PlaybackSettings, release: EpisodeReleaseGroup?,
                                       rejects: (Stream) -> Bool) -> [ScoredStream] {
        var selection = selection
        let manual = selection.autoplayMode == .manual
        if manual, !playback.autoplayNextEpisode { return [] }
        if manual { selection.autoplayMode = .firstStream }
        let eligible = streams.filter { !rejects($0.stream) }
        let matching: [ScoredStream]
        if playback.upNext.preferGroup, let release {
            matching = StreamSelectionProjection.autoplayCandidates(eligible.filter(release.matches), selection: selection)
        } else { matching = [] }
        if manual, !playback.upNext.allowManualFallback { return matching }
        let ranked = StreamSelectionProjection.autoplayCandidates(eligible, selection: selection)
        guard !matching.isEmpty else { return ranked }
        let ids = Set(matching.map(\.id))
        return matching + ranked.filter { !ids.contains($0.id) }
    }

    func choose(_ plan: NextEpisodePlan, prior: EpisodeReleaseGroup?) async -> ScoredStream? {
        await choice(plan, prior: prior)?.row
    }

    func choice(_ plan: NextEpisodePlan, prior: EpisodeReleaseGroup?) async -> Choice? {
        let settings = Settings.shared
        guard !Task.isCancelled, settings.streamSelection.autoplayMode != .manual || settings.playback.autoplayNextEpisode
        else { return nil }
        let lookup = start(plan)
        lookup.choosing += 1
        defer { lookup.choosing -= 1 }
        let group = await releaseGroup(for: lookup, prior: prior)
        while !Task.isCancelled, discovery === lookup, lookup.scope == .current {
            let wait = settings.streamSelection.discoveryWait
            let deadline = wait > 0 ? lookup.began.advanced(by: .seconds(wait)) : nil
            let elapsed = deadline.map { ContinuousClock.now >= $0 } ?? false
            if lookup.finished || elapsed || wait == 0 {
                let ready = lookup.finished
                let choice = await rankedChoice(lookup, group: group)
                guard !Task.isCancelled, discovery === lookup, lookup.scope == .current else { return nil }
                if ready || elapsed || choice != nil { return choice }
                if lookup.finished { continue }
            }
            await lookup.waitForChange(until: deadline)
        }
        return nil
    }
}
