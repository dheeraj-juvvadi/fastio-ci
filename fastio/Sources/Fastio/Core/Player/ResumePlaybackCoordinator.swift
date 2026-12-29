import Foundation
import Combine

@MainActor
final class ResumePlaybackCoordinator: ObservableObject {
    static let shared = ResumePlaybackCoordinator()
    @Published private(set) var startingKey: String?
    @Published private(set) var errorMessage: String?
    private var task: Task<Void, Never>?
    private var scopeObserver: AnyCancellable?
    private let playback: PlayerBridge?
    private let linkCache: DebridLinkCache
    typealias ReadSource = @Sendable (String, String, UUID) async -> RememberedStreamSource?
    private let readSource: ReadSource

    init(player: PlayerBridge? = nil, linkCache: DebridLinkCache = .shared,
         memory: StreamSourceMemory = .shared, readSource: ReadSource? = nil) {
        playback = player
        self.linkCache = linkCache
        self.readSource = readSource ?? { itemID, mediaType, profile in
            await memory.selectedSource(itemID: itemID, mediaType: mediaType, profileID: profile)
        }
        scopeObserver = PlaybackSourceAttempt.Scope.observeChanges { [weak self] in
            guard let self, startingKey != nil else { return }
            task?.cancel()
            task = nil
            startingKey = nil
        }
    }

    func play(_ entry: WatchHistoryEntry, startOver: Bool, item: MediaItem,
              onMissingSource: @escaping @MainActor () -> Void) {
        task?.cancel()
        if startingKey != entry.id { startingKey = entry.id }
        if errorMessage != nil { errorMessage = nil }
        let player = playback ?? PlayerBridge.shared
        player.cancelPendingResume()
        let generation = player.playGeneration
        let timeline = player.beginTimeline(playbackKey: entry.id)
        let profileID = Settings.shared.activeProfileID
        let scope = PlaybackSourceAttempt.Scope.current
        let addons = Settings.shared.addons
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled && startingKey == entry.id {
                    task = nil
                    startingKey = nil
                }
            }
            guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
            guard let profileID else { onMissingSource(); return }
            // Confirmation already writes remember(). Merely selecting a
            // resume row should never re-encode and fsync the whole profile.
            let saved = await readSource(entry.itemID, entry.mediaType, profileID)
            guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
            guard let memory = saved, let addon = addons.first(where: {
                $0.enabled && ($0.id == memory.addonID || $0.manifestURL == memory.addonManifest)
            }) else {
                onMissingSource()
                return
            }
            timeline.record("remembered source")
            let sameEpisode = memory.season == entry.season && memory.episode == entry.episode
            let knownEpisode = !entry.isEpisode ? nil : item.videos?.first { $0.season == entry.season && $0.episode == entry.episode }
            let actualVideoID = sameEpisode ? (memory.videoID ?? entry.sourceVideoID ?? knownEpisode?.id) : (entry.sourceVideoID ?? knownEpisode?.id)
            guard memory.stream.availability.canStartAutomatically else { onMissingSource(); return }
            var stream = memory.stream
            var linkMintedAt = memory.linkAt
            var prepared: PlayerBridge.PreparedLink?
            do {
                let cached: DebridLinkEntry?
                let directTorrent = Settings.shared.playback.torrent.enabled && TorrentSource.identity(stream) != nil
                let resolveKey = Self.resolveKey(for: stream, season: entry.season, episode: entry.episode, scope: scope)
                if sameEpisode, !directTorrent, let resolveKey {
                    cached = await linkCache.entry(for: resolveKey, playbackKey: entry.id)
                } else { cached = nil }
                guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
                let linkFresh = Self.fresh(memory.linkAt)
                if sameEpisode && directTorrent {
                    timeline.record("remembered peer source")
                } else if sameEpisode, let cached, let resolveKey,
                          Self.canReuse(cached, for: entry.id) {
                    // Let the torrent resolver consume its cached link so
                    // playback retains the torrent ID and selected file ID.
                    if Settings.shared.makeDebridProvider() != nil {
                        stream.url = nil
                        prepared = .init(resolveKey: resolveKey, playbackKey: entry.id, scope: scope,
                                         generation: generation, entry: cached, byteKeys: linkCache.byteKeys)
                    } else { stream.url = cached.url }
                    linkMintedAt = cached.mintedAt
                    timeline.record("link cached")
                } else if sameEpisode, stream.url != nil, linkFresh {
                    timeline.record("link cached")
                } else if sameEpisode && RejectedPlaybackSources.shared.excludes(memory.stream, scope: scope) {
                    // Keep the known slate available only through an explicit retry.
                    stream = memory.stream
                } else {
                    guard let client = addon.makeClient() else { onMissingSource(); return }
                    let videoID = actualVideoID ?? entry.season.flatMap { season in entry.episode.map { "\(entry.itemID):\(season):\($0)" } }
                        ?? entry.itemID
                    let response = try await client.streams(type: entry.mediaType, id: videoID, forceRefresh: true)
                    try Task.checkCancellation()
                    guard PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
                    let preferred = await Self.matching(response.streams ?? [], memory: memory, sameEpisode: sameEpisode)
                    try Task.checkCancellation()
                    guard PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
                    let candidates = preferred.filter {
                        !RejectedPlaybackSources.shared.excludes($0, scope: scope)
                    }
                    guard let matched = Self.refreshedSource(for: memory.stream, sameEpisode: sameEpisode,
                            preferred: candidates, available: response.streams ?? [], addon: addon,
                            selection: Settings.shared.streamSelection, rejected: {
                                RejectedPlaybackSources.shared.excludes($0, scope: scope)
                            }) else { onMissingSource(); return }
                    stream = matched
                    linkMintedAt = Date()
                    timeline.record("streams ready (remembered addon)")
                }
                try Task.checkCancellation()
                guard PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
                let video = entry.season.flatMap { season in entry.episode.map {
                    Video(id: actualVideoID ?? "\(entry.itemID):\(season):\($0)", season: season, episode: $0)
                } }
                let repair = ResumeSourceRepair(entry: entry, item: item, video: video, originalVideoID: actualVideoID,
                    startOver: startOver, addon: addon, nextEpisode: Self.nextEpisodePlan(item: item, entry: entry),
                    scope: scope, timeline: timeline)
                guard player.playGeneration == generation, repair.canRetry else { return }
                if RejectedPlaybackSources.shared.excludes(stream, scope: scope) {
                    player.offerResumeSources(ResumeRepairAttempt(context: repair, stream: stream, mintedAt: linkMintedAt, repairUsed: true))
                } else {
                    player.withPreparedLink(prepared) {
                        repair.start(stream, mintedAt: linkMintedAt, repairUsed: false, player: player)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
                onMissingSource()
            }
        }
    }

    /// Matching filenames and release fingerprints can scan hundreds of
    /// addon rows. Rejection, ranking policy and the final pick stay live.
    nonisolated private static func matching(_ streams: [Stream], memory: RememberedStreamSource,
                                             sameEpisode: Bool) async -> [Stream] {
        var matches: [Stream] = []
        for stream in streams {
            if Task.isCancelled { break }
            if stream.availability.canStartAutomatically, memory.preferenceScore(stream, sameEpisode: sameEpisode) != nil {
                matches.append(stream)
            }
        }
        return matches
    }

    private static func resolveKey(for stream: Stream, season: Int?, episode: Int?,
                                   scope: PlaybackSourceAttempt.Scope) -> String? {
        stream.debridSelection(season: season, episode: episode)?.resolveKey(account: scope.resolverAccount)
    }

    nonisolated private static func fresh(_ minted: Date?, now: Date = Date()) -> Bool {
        guard let minted else { return false }
        let age = now.timeIntervalSince(minted)
        return age >= 0 && age < min(DebridLinkCache.linkLifetime, 2.25 * 3600)
    }

    nonisolated static func canReuse(_ entry: DebridLinkEntry, for playbackKey: String, now: Date = Date()) -> Bool {
        guard entry.playbackKey == nil || entry.playbackKey == playbackKey,
              !entry.torrentID.isEmpty, entry.fileID.map({ $0 >= 0 }) != false,
              QuickStart.linkURL(Stream(url: entry.url)) != nil else { return false }
        return fresh(entry.mintedAt, now: now)
    }

    static func refreshedSource(for remembered: Stream, sameEpisode: Bool, preferred: [Stream],
                                available: [Stream], addon: InstalledAddon, selection: StreamSelectionSettings,
                                rejected: (Stream) -> Bool) -> Stream? {
        // Prefer a rotated link for the same release before replaying the old URL.
        if sameEpisode, let refreshed = ResumeSourceRepair.replacement(for: remembered, in: preferred,
                addon: addon, selection: selection, rejected: rejected) { return refreshed }
        if let match = selection.sorted(preferred.enumerated().map {
            ScoredStream(stream: $0.element, addonName: addon.name, addonLogo: nil, sourceOrder: $0.offset)
        }).first { return match.stream }
        guard sameEpisode else { return nil }
        return ResumeSourceRepair.replacement(for: remembered, in: available, addon: addon,
                                              selection: selection, rejected: rejected)
    }

    /// The remembered source of `item` with a link still fresh enough to play,
    /// built exactly as `play` builds it. Makes no network call: nil when the
    /// link would need the addon or the debrid service again.
    static func cachedSource(for item: MediaItem, memory sourceMemory: StreamSourceMemory = .shared,
                             cache: DebridLinkCache = .shared, history: [WatchHistoryEntry]? = nil) async
        -> (Stream, PlayerBridge.PlaybackSource)? {
        let scope = PlaybackSourceAttempt.Scope.current
        let settings = Settings.shared
        guard let profileID = settings.activeProfileID else { return nil }
        let isSeries = item.type == .series || item.type == .tv
        let entry = (history ?? WatchHistory.shared.entries).first {
            $0.itemID == item.id && (isSeries ? ($0.isEpisode && ["series", "tv"].contains($0.mediaType))
                                              : (!$0.isEpisode && $0.mediaType == item.type.rawValue))
        }
        guard let memory = await sourceMemory.selectedSource(itemID: item.id,
                mediaType: entry?.mediaType ?? item.type.rawValue, profileID: profileID),
              !Task.isCancelled, scope == .current,
              let addon = settings.addons.first(where: {
                  $0.enabled && ($0.id == memory.addonID || $0.manifestURL == memory.addonManifest) }) else { return nil }
        guard memory.stream.availability.canStartAutomatically else { return nil }
        let season = entry?.season ?? memory.season
        let episode = entry?.episode ?? memory.episode
        guard memory.season == season, memory.episode == episode else { return nil }
        var stream = memory.stream
        var preparedWarm: PlaybackWarmTarget?
        if settings.playback.torrent.enabled && TorrentSource.identity(stream) != nil { return nil }
        let key = WatchHistory.key(itemID: item.id, season: season, episode: episode)
        // The primary Details action is explicit Resume. Like ResumeSourceRepair
        // it uses the stored position even when automatic resume is disabled.
        let at = entry.flatMap { row -> Double? in
            guard !row.isEffectivelyCompleted, row.positionSeconds.isFinite, row.positionSeconds > 0 else { return nil }
            return row.positionSeconds
        } ?? 0
        let duration = (entry?.durationSeconds).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            ?? DetailFormatting.runtimeMinutes(item.runtime).map { Double($0) * 60 }
        if let resolveKey = Self.resolveKey(for: stream, season: season, episode: episode, scope: scope),
           let cached = await cache.entry(for: resolveKey, playbackKey: key),
           canReuse(cached, for: key) {
            stream.url = cached.url
            if settings.makeDebridProvider() != nil, let hash = stream.infoHash {
                preparedWarm = PlaybackWarmTarget.resolved(kind: .details, scope: scope, entry: cached,
                    hash: hash, fileIdx: stream.debridFileIdx, season: season, episode: episode,
                    sizeBytes: stream.exactSizeBytes, playbackKey: key, at: at, durationSeconds: duration, keys: cache.byteKeys)
                guard preparedWarm != nil else { return nil }
            }
        } else if stream.url == nil || !fresh(memory.linkAt) {
            return nil
        }
        guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope,
              !RejectedPlaybackSources.shared.excludes(memory.stream, scope: scope),
              !RejectedPlaybackSources.shared.excludes(stream, scope: scope),
              let warm = preparedWarm ?? PlaybackWarmTarget.direct(kind: .details, scope: scope, stream: stream,
                  playbackKey: key, at: at, durationSeconds: duration) else { return nil }
        let source = PlayerBridge.PlaybackSource(addonBase: addon.manifestURL, type: entry?.mediaType ?? item.type.rawValue,
            id: item.id, season: season, episode: episode, matchToken: nil,
            matchName: stream.behaviorHints?.filename ?? stream.name, infoHash: stream.infoHash,
            fileIdx: stream.debridFileIdx, sizeBytes: stream.exactSizeBytes, nextEpisode: nil,
            durationSeconds: duration, preparedCacheKey: warm.key, preparedWarm: warm)
        return (stream, source)
    }

    /// Only the exact remembered row and its fresh, locally available link
    /// qualify. A title lookup could pick another release or a same-sized sibling.
    static func resumeWarm(for entry: WatchHistoryEntry, scope: PlaybackSourceAttempt.Scope,
                           memory: StreamSourceMemory = .shared, cache: DebridLinkCache = .shared) async -> PlaybackWarmTarget? {
        guard let profile = scope.profile, scope == .current, !Task.isCancelled,
              let target = ContinueWatchingPrefetcher.Target.make(entry), target.key == entry.id,
              let saved = await memory.selectedSource(itemID: entry.itemID, mediaType: entry.mediaType, profileID: profile),
              !Task.isCancelled, scope == .current, saved.season == entry.season, saved.episode == entry.episode,
              saved.stream.availability.canStartAutomatically,
              saved.stream.behaviorHints?.proxyHeaders?.request?.isEmpty != false,
              !(Settings.shared.playback.torrent.enabled && TorrentSource.identity(saved.stream) != nil)
        else { return nil }

        let selection = saved.stream.debridSelection(season: entry.season, episode: entry.episode)
        let link: DebridLinkEntry?
        if let selection {
            link = await cache.entry(for: selection.resolveKey(account: scope.resolverAccount), playbackKey: target.key)
        } else { link = nil }
        guard !Task.isCancelled, scope == .current, !Settings.shared.playback.externalPlayerEnabled,
              Settings.shared.addons.contains(where: {
                  $0.enabled && ($0.id == saved.addonID || $0.manifestURL == saved.addonManifest)
              }),
              !RejectedPlaybackSources.shared.excludes(saved.stream, scope: scope) else { return nil }

        let kind = PlaybackWarmTarget.Kind.resume(bytes: 2 * 1024 * 1024)
        var direct = saved.stream
        if let selection, let link, canReuse(link, for: target.key) {
            guard !RejectedPlaybackSources.shared.excludes(Stream(url: link.url), scope: scope) else { return nil }
            if Settings.shared.makeDebridProvider() != nil {
                return PlaybackWarmTarget.resolved(kind: kind, scope: scope, entry: link, hash: selection.hash,
                    fileIdx: selection.fileIdx, season: selection.season, episode: selection.episode,
                    sizeBytes: selection.sizeBytes, playbackKey: target.key, at: target.seconds,
                    durationSeconds: entry.durationSeconds, keys: cache.byteKeys)
            }
            direct.url = link.url
        } else if !fresh(saved.linkAt) { return nil }
        return PlaybackWarmTarget.direct(kind: kind, scope: scope, stream: direct, playbackKey: target.key,
                                         at: target.seconds, durationSeconds: entry.durationSeconds)
    }

    /// Continue Watching can start an episode without opening Details, so the
    /// binge plan must be built here too, from the shared rule.
    private static func nextEpisodePlan(item: MediaItem, entry: WatchHistoryEntry) -> NextEpisodePlan? {
        guard let videos = item.videos else { return nil }
        let manifests = Settings.shared.addons.filter(\.enabled).map(\.manifestURL)
        return NextEpisodePlan.forPlayback(
            videos: videos, matchingID: nil,
            season: entry.season, episode: entry.episode,
            item: item, manifests: manifests, otherProviders: PluginStore.shared.offersStreams(type: "series") || !MediaServerStore.shared.matches(item).isEmpty
        )
    }
}
