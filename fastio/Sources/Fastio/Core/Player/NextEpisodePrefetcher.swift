import Foundation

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
    var video: Video { remainingVideos.first ?? Video(id: videoID, season: season, episode: episode) }
    var item: MediaItem { MediaItem(id: itemID, type: .series, name: title, poster: poster, videos: remainingVideos) }
    var following: NextEpisodePlan? {
        Self.make(videos: remainingVideos, matchingID: videoID, season: season, episode: episode, item: item, manifests: addonManifests, otherProviders: otherProviders)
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
        guard item.type == .series, let season, let episode else { return nil }
        let ordered = videos
            .filter { ($0.season ?? 0) > 0 && $0.episode != nil }
            .sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }
        guard let index = ordered.firstIndex(where: {
            ($0.id == matchingID) || ($0.season == season && $0.episode == episode)
        }), let nextIndex = ordered.indices.dropFirst(index + 1).first(where: {
            ordered[$0].season != season || ordered[$0].episode != episode
        }) else { return nil }
        let next = ordered[nextIndex]
        guard !manifests.isEmpty || otherProviders else { return nil }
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

/// Uses the same live addon/plugin/server loader as the source picker. Only
/// catalogued source options are prefetched. Playback bytes belong to the movie.
@MainActor
final class NextEpisodePrefetcher {
    private struct Discovery {
        let plan: NextEpisodePlan
        let scope: PlaybackSourceAttempt.Scope
        let loader: StreamsLoader
        let began: ContinuousClock.Instant
        var finished = false
    }
    private var discovery: Discovery?
    private var loading: Task<Void, Never>?
    private var choosing = false
    private let memory: StreamSourceMemory
    private let zeroWait = ZeroWaitEpisodes()
    /// The settled pick's reason, recomputed only when the row list changes.
    private var reasonMemo: (version: Int, plan: String, group: EpisodeReleaseGroup?, reason: NextEpisodeReason?)?

    init(memory: StreamSourceMemory = .shared) { self.memory = memory }

    func reset() {
        zeroWait.reset()
        loading?.cancel()
        loading = nil
        discovery = nil
        choosing = false
        reasonMemo = nil
    }

    /// Returns the reason the settled next-episode pick would carry, once
    /// discovery has finished (nil before that).
    @discardableResult
    func update(identity: PlaybackIdentity, sample: PlaybackTelemetry) -> NextEpisodeReason? {
        guard !choosing else { return nil }
        let playback = Settings.shared.playback
        let wait = Settings.shared.streamSelection.discoveryWait
        guard playback.preloadNextEpisodeSources, !sample.paused, !sample.buffering,
              let plan = identity.nextEpisode,
              playback.upNext.shouldPreload(position: sample.position, duration: sample.duration, wait: wait) else {
            if discovery != nil { reset() }
            return nil
        }
        start(plan)
        // Zero-wait: once the next episode's sources are in, mint its link
        // (and the one after it) from the playing season pack and let nvp
        // prepare its head and seek index.
        if let lookup = discovery, lookup.finished, zeroWait.isDue(plan) {
            let row = rankedRows(plan, lookup: lookup, group: identity.releaseGroup).first
            zeroWait.prime(identity: identity, plan: plan, row: row)
        }
        guard let lookup = discovery, lookup.finished else { return nil }
        let version = lookup.loader.streamsVersion
        let group = identity.releaseGroup
        if let memo = reasonMemo, memo.version == version, memo.plan == plan.playbackKey, memo.group == group {
            return memo.reason
        }
        let reason = rankedRows(plan, lookup: lookup, group: group).first.map {
            Self.reason(for: $0, group: group, playback: playback)
        }
        reasonMemo = (version, plan.playbackKey, group, reason)
        return reason
    }

    nonisolated static func reason(for row: ScoredStream, group: EpisodeReleaseGroup?,
                                   playback: PlaybackSettings) -> NextEpisodeReason {
        playback.upNext.preferGroup && group?.matches(row) == true ? .sameRelease : .bestMatch
    }

    /// The rows `choose` would pick from, filtered to providers still enabled.
    private func rankedRows(_ plan: NextEpisodePlan, lookup: Discovery, group: EpisodeReleaseGroup?) -> [ScoredStream] {
        let settings = Settings.shared
        let liveRows = lookup.loader.streams.filter { row in
            switch row.providerKind {
            case .addon: return settings.addons.contains { $0.enabled && $0.id == row.addonID }
            case .plugin: return PluginStore.shared.offersStreams(type: plan.mediaType, repositoryID: row.addonID, scraperID: row.pluginScraperID)
            case .server: return MediaServerStore.shared.connections.contains { $0.enabled && $0.id == row.addonID }
            }
        }
        return Self.candidates(liveRows, selection: settings.streamSelection, playback: settings.playback, release: group) {
            RejectedPlaybackSources.shared.excludes($0, scope: lookup.scope)
        }
    }

    private func start(_ plan: NextEpisodePlan) {
        let scope = PlaybackSourceAttempt.Scope.current
        if discovery?.plan == plan, discovery?.scope == scope { return }
        loading?.cancel()
        let loader = StreamsLoader()
        discovery = Discovery(plan: plan, scope: scope, loader: loader, began: .now)
        loading = Task { [weak self] in
            await loader.load(item: plan.item, video: plan.video, settings: Settings.shared, autoplayOnly: true)
            if self?.discovery?.loader === loader { self?.discovery?.finished = true }
        }
    }

    static func candidates(_ streams: [ScoredStream], selection: StreamSelectionSettings,
                           playback: PlaybackSettings, release: EpisodeReleaseGroup?,
                           rejects: (Stream) -> Bool) -> [ScoredStream] {
        var selection = selection
        let manual = selection.autoplayMode == .manual
        if manual { selection.autoplayMode = .firstStream }
        let eligible = streams.filter { !rejects($0.stream) }
        let ranked = StreamSelectionProjection.autoplayCandidates(eligible, selection: selection)
        let matching = playback.upNext.preferGroup ? StreamSelectionProjection.autoplayCandidates(eligible.filter { release?.matches($0) == true }, selection: selection) : []
        if manual, !playback.autoplayNextEpisode { return [] }
        if manual, !playback.upNext.allowManualFallback { return matching }
        return matching + ranked.filter { row in !matching.contains(where: { $0.id == row.id }) }
    }

    struct Choice {
        var row: ScoredStream
        var reason: NextEpisodeReason
    }

    func choose(_ plan: NextEpisodePlan, prior: EpisodeReleaseGroup?) async -> ScoredStream? {
        await choice(plan, prior: prior)?.row
    }

    /// `choose` plus why the row won, for the Up next card.
    func choice(_ plan: NextEpisodePlan, prior: EpisodeReleaseGroup?) async -> Choice? {
        if Settings.shared.streamSelection.autoplayMode == .manual, !Settings.shared.playback.autoplayNextEpisode { return nil }
        start(plan)
        choosing = true
        guard let lookup = discovery else { return nil }
        var group = prior
        let settings = Settings.shared
        if group == nil, settings.playback.upNext.preferGroup, settings.playback.upNext.reuseGroup,
           let profile = lookup.scope.profile,
           let memory = await memory.source(itemID: plan.itemID, mediaType: plan.mediaType, profileID: profile),
           memory.season == plan.previousSeason, memory.episode == plan.previousEpisode {
            group = EpisodeReleaseGroup(stream: memory.stream, provider: memory.addonID?.uuidString ?? memory.addonManifest)
        }
        while !Task.isCancelled, PlaybackSourceAttempt.Scope.current == lookup.scope,
              discovery?.loader === lookup.loader {
            let selection = settings.streamSelection
            let ready = discovery?.finished == true
            let elapsed = selection.discoveryWait >= 0 && ContinuousClock.now >= lookup.began.advanced(by: .seconds(selection.discoveryWait))
            if ready || elapsed {
                let rows = rankedRows(plan, lookup: lookup, group: group)
                if ready || selection.discoveryWait > 0 || !rows.isEmpty {
                    return rows.first.map { Choice(row: $0, reason: Self.reason(for: $0, group: group, playback: settings.playback)) }
                }
            }
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return nil }
        }
        return nil
    }
}
