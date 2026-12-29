// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. EpisodeShuffle.kt, RandomEpisodePicker.kt,
// EpisodeShuffleRepository.kt, SeriesPlaybackResolver.kt and HomeEpisodeShuffle.kt.
import Foundation

struct NuvioShowShuffle: Codable, Hashable, Sendable {
    var enabled = false
    var includeWatched = false
}

enum NuvioShufflePlayback: Equatable, Sendable {
    case sequential
    /// First member is the chosen episode. A speculative fetch can inspect
    /// the tail without mutating the real session's picker.
    case shuffled([Video])
}

struct NuvioShufflePool: Equatable, Sendable {
    let all: [Video]
    let unwatched: [Video]
    let watched: Set<String>
    let inProgress: Set<String>
    let resume: DetailPlaybackSelection?

    init(id: String, videos: [Video], entries: [WatchHistoryEntry], marks: [WatchedItem], now: Date = Date()) {
        var watched = Set<DetailEpisodeKey>()
        for entry in entries where entry.itemID == id && entry.isEffectivelyCompleted {
            if let key = DetailEpisodeKey(entry.season, entry.episode) { watched.insert(key) }
        }
        for mark in marks where mark.itemID == id {
            if let key = DetailEpisodeKey(mark.season, mark.episode) { watched.insert(key) }
        }
        var premieres: [Int: Video] = [:]
        for video in videos {
            guard let season = video.season, season > 0, let number = video.episode else { continue }
            if let earlier = premieres[season], (earlier.episode ?? Int.max, earlier.released ?? "") <=
                (number, video.released ?? "") { continue }
            premieres[season] = video
        }
        func aired(_ video: Video) -> Bool {
            guard video.available != false else { return false }
            if let date = homeReleaseDate(video.released) { return date <= now }
            return true
        }
        let unavailable = Set(premieres.compactMap { aired($0.value) ? nil : $0.key })
        var coordinates = Set<DetailEpisodeKey>()
        var ids = Set<String>()
        var all: [Video] = []
        var fresh: [Video] = []
        for video in videos {
            guard let key = DetailEpisodeKey(video.season, video.episode), key.season > 0, key.episode > 0,
                  !unavailable.contains(key.season), aired(video),
                  !video.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !coordinates.contains(key), ids.insert(video.id).inserted else { continue }
            coordinates.insert(key)
            all.append(video)
            if !watched.contains(key) { fresh.append(video) }
        }
        self.all = all
        unwatched = fresh
        self.watched = ids.subtracting(fresh.map(\.id))
        let partial = entries.filter {
            $0.itemID == id && $0.season != nil && $0.episode != nil && !$0.isEffectivelyCompleted &&
                ($0.positionSeconds > 0 || $0.progress > 0)
        }
        let positions = Set(partial.compactMap { DetailEpisodeKey($0.season, $0.episode) })
        inProgress = Set(all.compactMap { video -> String? in
            guard let coordinate = DetailEpisodeKey(video.season, video.episode), positions.contains(coordinate) else { return nil }
            return video.id
        })
        if let entry = partial.max(by: { $0.updatedAt < $1.updatedAt }) {
            let video = all.first { $0.season == entry.season && $0.episode == entry.episode }
                ?? Video(id: entry.sourceVideoID ?? entry.id, season: entry.season, episode: entry.episode)
            resume = DetailPlaybackSelection(video: video, resumeEntry: entry)
        } else { resume = nil }
    }

    func videos(includeWatched: Bool) -> [Video] { includeWatched ? all : unwatched }
}

struct NuvioShuffleSequence: Sendable {
    enum Surface: Hashable, Sendable { case home, detail, playback }
    private struct Key: Hashable {
        let id: String
        let surface: Surface
        let includeWatched: Bool
    }
    @MainActor private static var owner: ContinueWatchingMetadata.Owner?
    @MainActor private static var sessions: [Key: Self] = [:]
    @MainActor private static var recency: [Key] = []

    private var shown = Set<String>()
    private var previous: String?
    private var current: DetailEpisodeKey?
    private var visit: UUID?
    private var queue: [String] = []
    private var queuedNext: DetailEpisodeKey?

    /// Eligibility is reevaluated even when the same destination is revisited.
    /// A date gate, a watched mark, or a catalog removal can invalidate a pick.
    mutating func order(_ eligible: [Video], current: DetailEpisodeKey? = nil, visit: UUID? = nil,
                        preferredID: String? = nil, consume: Bool = true) -> [Video] {
        var byID: [String: Video] = [:]
        for video in eligible {
            if let current, current == DetailEpisodeKey(video.season, video.episode) {
                shown.insert(video.id)
                continue
            }
            byID[video.id] = video
        }
        // Compare the previous head's coordinates, since its ID may already
        // be missing from the new pool after a completion was recorded.
        let advancing = !consume && current != nil && current == queuedNext && self.visit == visit
        let changed = self.current != current || self.visit != visit
        if advancing, let head = queue.first { shown.insert(head) }
        self.current = current
        self.visit = visit
        guard !byID.isEmpty else {
            queue.removeAll()
            queuedNext = nil
            return []
        }
        let retained: [String]
        if advancing {
            retained = queue.dropFirst().filter { byID[$0] != nil && !shown.contains($0) }
        } else {
            retained = changed ? [] : queue.filter { byID[$0] != nil }
        }
        var chosen = retained.first
        if chosen == nil, let preferredID, byID[preferredID] != nil { chosen = preferredID }
        let fresh = byID.keys.filter { !shown.contains($0) }
        if chosen == nil && fresh.isEmpty {
            if consume { shown.subtract(byID.keys) } else { shown.removeAll() }
            chosen = byID.keys.filter { $0 != previous }.randomElement() ?? byID.keys.first
        }
        guard let first = chosen ?? fresh.randomElement() else { return [] }
        if consume { shown.insert(first) }
        previous = first
        var ordered = [first]
        let existing = Set(retained)
        ordered += retained.filter { $0 != first && !shown.contains($0) }
        ordered += byID.keys.filter { $0 != first && !shown.contains($0) && !existing.contains($0) }.shuffled()
        queue = ordered
        queuedNext = byID[first].flatMap { DetailEpisodeKey($0.season, $0.episode) }
        return ordered.compactMap { byID[$0] }
    }

    mutating func next(_ eligible: [Video]) -> Video? {
        order(eligible, visit: UUID()).first
    }

    @MainActor static func clear(id: String) {
        for key in recency where key.id == id { sessions.removeValue(forKey: key) }
        recency.removeAll { $0.id == id }
    }

    @MainActor static func select(pool: NuvioShufflePool, id: String, settings: NuvioShowShuffle, surface: Surface,
                                  current: DetailEpisodeKey? = nil, visit: UUID? = nil,
                                  preferredID: String? = nil) -> [Video] {
        let currentOwner = ContinueWatchingMetadata.Owner.current
        if owner != currentOwner {
            owner = currentOwner
            sessions.removeAll()
            recency.removeAll()
        }
        guard settings.enabled, currentOwner.profile != nil else { return [] }
        let key = Key(id: id, surface: surface, includeWatched: settings.includeWatched)
        recency.removeAll { $0 == key }
        recency.append(key)
        while recency.count > 96 { sessions.removeValue(forKey: recency.removeFirst()) }
        var session = sessions.removeValue(forKey: key) ?? Self()
        let result = session.order(pool.videos(includeWatched: settings.includeWatched), current: current,
                                   visit: visit, preferredID: preferredID,
                                   consume: surface != .playback || current == nil)
        sessions[key] = session
        return result
    }

    @MainActor static func playback(item: MediaItem, videos: [Video], season: Int, episode: Int,
                                    profileID: UUID? = nil) -> NuvioShufflePlayback {
        let store = Settings.shared
        guard let profile = store.activeProfileID, profileID == nil || profileID == profile,
              store.appearance.interfaceTheme == .nuvio else { return .sequential }
        let selection = store.metaScreen.shuffle(for: item.id, type: item.type)
        guard selection.enabled else { return .sequential }
        let pool = NuvioShufflePool(id: item.id, videos: videos, entries: WatchHistory.shared.entries,
                                    marks: WatchedStore.shared.items)
        return .shuffled(select(pool: pool, id: item.id, settings: selection, surface: .playback,
                                current: DetailEpisodeKey(season, episode)))
    }
}
