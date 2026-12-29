// Nuvio Desktop 0.1.44-beta, GPL-3.0. Swift adaptation by Fastio, 2026-12-21.
// PlayerScreenContent.kt, PlayerEpisodesPanel.kt. See fastio/Notices/NuvioDesktop.
import Foundation

enum PlaybackMenu: String, Sendable {
    case audio, subtitles, episodes, sources
}

/// A panel belongs to both the viewer and the playing instance. A late source
/// response must not affect a new instance, even one playing the same title.
struct PlaybackPanelRoute: Identifiable, Sendable {
    let id = UUID()
    let menu: PlaybackMenu
    let sessionID: UUID
    let profileID: UUID
    let identity: PlaybackIdentity
    let mediaKey: String

    init?(menu: PlaybackMenu, sessionID: UUID, profileID: UUID?, identity: PlaybackIdentity?,
          sample: PlaybackControlSample?) {
        guard let sample, sample.ready, sample.sessionID == sessionID,
              let profileID, let identity else { return nil }
        if menu == .episodes && identity.mediaType != .series { return nil }
        if menu == .episodes || menu == .sources {
            guard !identity.itemID.isEmpty, identity.mediaType == .movie || identity.mediaType == .series else { return nil }
            if identity.mediaType == .series, identity.season == nil || identity.episode == nil { return nil }
        }
        self.menu = menu
        self.sessionID = sessionID
        self.profileID = profileID
        self.identity = identity
        mediaKey = sample.mediaKey
    }

    func matches(_ sample: PlaybackControlSample?, profile: UUID?) -> Bool {
        guard let sample else { return false }
        return sample.ready && sample.sessionID == sessionID && sample.mediaKey == mediaKey && profile == profileID
    }

    @MainActor var current: Bool {
        matches(PlayerBridge.shared.playbackControlSample, profile: Settings.shared.activeProfileID)
    }

    var item: MediaItem {
        MediaItem(id: identity.itemID, type: identity.mediaType,
                  name: identity.nextEpisode?.title ?? identity.title, poster: identity.poster)
    }

    func isPlaying(_ video: Video?) -> Bool {
        if identity.mediaType == .movie { return video == nil }
        return video != nil && identity.season == video?.season && identity.episode == video?.episode
    }

    /// Resolve at click time. Playback can advance while the sources panel is open.
    func position(for video: Video?, sample: PlaybackControlSample?, profile: UUID?) -> Double? {
        guard let sample, matches(sample, profile: profile), isPlaying(video),
              sample.position.isFinite, sample.position >= 0 else { return nil }
        return sample.position
    }
}

extension PlayerBridge {
    @discardableResult
    func openPlaybackMenu(_ menu: PlaybackMenu, sessionID: UUID) -> Bool {
        guard let route = PlaybackPanelRoute(menu: menu, sessionID: sessionID,
                                             profileID: playingProfileID, identity: nowPlaying,
                                             sample: playbackControlSample),
              route.profileID == Settings.shared.activeProfileID else { return false }
        return EmbeddedPlayerWindowController.shared.openMenu(route)
    }
}

/// Build the season index once on a worker. Retain provider video identifiers
/// verbatim and place specials after the numbered seasons, as in Desktop.
struct PlayerEpisodeDirectory: Sendable {
    let item: MediaItem
    let seasons: [Int]
    let groups: [Int: [Video]]
    let current: Video?
    let currentIndex: Int
    let history: [DetailEpisodeKey: WatchHistoryEntry]

    init(item: MediaItem, playing: PlaybackIdentity, entries: [WatchHistoryEntry]) {
        self.item = item
        let rows = (item.videos ?? []).filter { $0.season != nil || $0.episode != nil }
        var indices = Dictionary(grouping: rows) { max(0, $0.season ?? 0) }
        for season in indices.keys {
            indices[season]?.sort { ($0.episode ?? Int.max) < ($1.episode ?? Int.max) }
        }
        groups = indices
        var ordered = indices.keys.filter { $0 > 0 }.sorted()
        if indices[0] != nil { ordered.append(0) }
        seasons = ordered
        let currentSeason = indices[max(0, playing.season ?? 0)] ?? []
        let index = currentSeason.firstIndex { $0.episode == playing.episode }
        currentIndex = index ?? 0
        current = index.map { currentSeason[$0] }
        history = DetailEpisodeState.latestEpisodes(DetailEpisodeState.entries(for: item, in: entries))
    }

    func initialSeason(_ preferred: Int?) -> Int {
        if let preferred, groups[preferred] != nil { return preferred }
        return seasons.first ?? 1
    }

    func progress(_ video: Video) -> WatchHistoryEntry? {
        DetailEpisodeKey(video.season, video.episode).flatMap { history[$0] }
    }
}
