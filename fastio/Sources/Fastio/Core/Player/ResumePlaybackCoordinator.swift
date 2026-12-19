import Foundation
import Combine

@MainActor
final class ResumePlaybackCoordinator: ObservableObject {
    static let shared = ResumePlaybackCoordinator()
    @Published private(set) var startingKey: String?
    @Published private(set) var errorMessage: String?
    private var task: Task<Void, Never>?

    func play(_ entry: WatchHistoryEntry, startOver: Bool, item: MediaItem,
              onMissingSource: @escaping @MainActor () -> Void) {
        task?.cancel()
        if startingKey != entry.id { startingKey = entry.id }
        if errorMessage != nil { errorMessage = nil }
        let player = PlayerBridge.shared
        player.cancelPendingResume()
        let generation = player.playGeneration
        let timeline = player.beginTimeline(playbackKey: entry.id)
        let profileID = Settings.shared.activeProfileID
        let scope = PlaybackSourceAttempt.Scope.current
        let addons = Settings.shared.addons.filter(\.enabled)
        task = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled && startingKey == entry.id { startingKey = nil } }
            guard let profileID else { onMissingSource(); return }
            let saved = await StreamSourceMemory.shared.source(itemID: entry.itemID, mediaType: entry.mediaType, profileID: profileID)
            guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
            guard let memory = saved, let addon = addons.first(where: { $0.id == memory.addonID || $0.manifestURL == memory.addonManifest }) else {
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
            do {
                let cached: DebridLinkEntry?
                let directTorrent = Settings.shared.playback.torrent.enabled && TorrentSource.identity(stream) != nil
                if sameEpisode, !directTorrent, let hash = stream.infoHash {
                    cached = await DebridLinkCache.shared.entry(for: DebridResolveKey.make(hash: hash,
                        fileIdx: stream.debridFileIdx, season: entry.season, episode: entry.episode, account: scope.resolverAccount), playbackKey: entry.id)
                } else { cached = nil }
                guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
                let linkFresh = memory.linkAt.map {
                    Date().timeIntervalSince($0) < min(DebridLinkCache.linkLifetime, 2.25 * 3600)
                } ?? false
                if sameEpisode && directTorrent {
                    timeline.record("remembered peer source")
                } else if sameEpisode, let cached,
                   Date().timeIntervalSince(cached.mintedAt) < min(DebridLinkCache.linkLifetime, 2.25 * 3600) {
                    // Let the torrent resolver consume its cached link so
                    // playback retains the torrent ID and selected file ID.
                    stream.url = Settings.shared.makeDebridProvider() == nil ? cached.url : nil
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
                    guard PlaybackSourceAttempt.Scope.current == scope else { return }
                    let candidates = (response.streams ?? []).filter {
                        $0.availability.canStartAutomatically && !RejectedPlaybackSources.shared.excludes($0, scope: scope)
                            && memory.preferenceScore($0, sameEpisode: sameEpisode) != nil
                    }
                    guard let matched = StreamSelectionSettings().sorted(candidates.enumerated().map {
                        ScoredStream(stream: $0.element, addonName: addon.name, addonLogo: nil, sourceOrder: $0.offset)
                    }).first?.stream else { onMissingSource(); return }
                    stream = matched
                    linkMintedAt = Date()
                    timeline.record("streams ready (remembered addon)")
                }
                try Task.checkCancellation()
                guard PlaybackSourceAttempt.Scope.current == scope else { return }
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
                    repair.start(stream, mintedAt: linkMintedAt, repairUsed: false, player: player)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope, player.playGeneration == generation else { return }
                errorMessage = "The remembered source could not be reached. Try Continue again; choose another source from Details if it stays unavailable."
            }
        }
    }

    /// The remembered source of `item` with a link still fresh enough to play,
    /// built exactly as `play` builds it. Makes no network call: nil when the
    /// link would need the addon or the debrid service again.
    static func cachedSource(for item: MediaItem) async -> (Stream, PlayerBridge.PlaybackSource)? {
        let scope = PlaybackSourceAttempt.Scope.current
        let settings = Settings.shared
        guard let profileID = settings.activeProfileID else { return nil }
        let isSeries = item.type == .series || item.type == .tv
        let entry = WatchHistory.shared.entries.first {
            $0.itemID == item.id && (isSeries ? $0.season != nil : $0.season == nil)
        }
        guard let memory = await StreamSourceMemory.shared.source(itemID: item.id,
                mediaType: entry?.mediaType ?? item.type.rawValue, profileID: profileID),
              let addon = settings.addons.filter(\.enabled).first(where: {
                  $0.id == memory.addonID || $0.manifestURL == memory.addonManifest }) else { return nil }
        guard memory.stream.availability.canStartAutomatically else { return nil }
        let season = entry?.season ?? memory.season
        let episode = entry?.episode ?? memory.episode
        guard memory.season == season, memory.episode == episode else { return nil }
        let lifetime = min(DebridLinkCache.linkLifetime, 2.25 * 3600)
        var stream = memory.stream
        if settings.playback.torrent.enabled && TorrentSource.identity(stream) != nil { return nil }
        if let hash = stream.infoHash,
           let cached = await DebridLinkCache.shared.entry(for: DebridResolveKey.make(hash: hash,
               fileIdx: stream.debridFileIdx, season: season, episode: episode, account: scope.resolverAccount),
               playbackKey: WatchHistory.key(itemID: item.id, season: season, episode: episode)),
           Date().timeIntervalSince(cached.mintedAt) < lifetime {
            stream.url = cached.url
        } else if stream.url == nil || !(memory.linkAt.map { Date().timeIntervalSince($0) < lifetime } ?? false) {
            return nil
        }
        guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope,
              !RejectedPlaybackSources.shared.excludes(stream, scope: scope) else { return nil }
        let duration = (entry?.durationSeconds).flatMap { $0 > 0 ? $0 : nil }
            ?? DetailFormatting.runtimeMinutes(item.runtime).map { Double($0) * 60 }
        let source = PlayerBridge.PlaybackSource(addonBase: addon.manifestURL, type: entry?.mediaType ?? item.type.rawValue,
            id: item.id, season: season, episode: episode, matchToken: nil,
            matchName: stream.behaviorHints?.filename ?? stream.name, infoHash: stream.infoHash,
            fileIdx: stream.debridFileIdx, sizeBytes: stream.sizeBytes, nextEpisode: nil,
            durationSeconds: duration)
        return (stream, source)
    }

    /// Continue Watching can start an episode without opening Details, so the
    /// binge plan must be built here too, from the shared rule.
    private static func nextEpisodePlan(item: MediaItem, entry: WatchHistoryEntry) -> NextEpisodePlan? {
        guard let videos = item.videos else { return nil }
        let manifests = Settings.shared.addons.filter(\.enabled).map(\.manifestURL)
        return NextEpisodePlan.make(
            videos: videos, matchingID: nil,
            season: entry.season, episode: entry.episode,
            item: item, manifests: manifests, otherProviders: PluginStore.shared.offersStreams(type: "series") || !MediaServerStore.shared.matches(item).isEmpty
        )
    }
}
