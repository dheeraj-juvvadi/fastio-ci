import Foundation

// MARK: - Watched state (port of features/watched/WatchedModels.kt)
//
// Explicit "mark watched" records, kept separate from watch *progress* (which
// lives in `WatchHistory`). A record with no season/episode is a poster-level
// mark ("this whole title is watched"); a record with both is one episode.
// `WatchedStore` persists the list; `WatchingState` unions it with completed
// progress so the library badges and filters match the source.

public struct WatchedItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String              // "type:id:season:episode" (-1 for none)
    public var itemID: String          // media id
    public var type: String            // "movie" / "series"
    public var name: String
    public var poster: String?
    public var season: Int?
    public var episode: Int?
    public var markedAt: Date

    public init(
        id: String,
        itemID: String,
        type: String,
        name: String,
        poster: String? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        markedAt: Date = Date()
    ) {
        self.id = id
        self.itemID = itemID
        self.type = type
        self.name = name
        self.poster = poster
        self.season = season
        self.episode = episode
        self.markedAt = markedAt
    }

    public var isEpisode: Bool { season != nil && episode != nil }

    public var mediaItem: MediaItem {
        MediaItem(
            id: itemID,
            type: MediaType(rawValue: type) ?? .movie,
            name: name,
            poster: poster
        )
    }

    enum CodingKeys: String, CodingKey {
        case id, itemID, type, name, poster, season, episode, markedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemID = (try? c.decode(String.self, forKey: .itemID)) ?? ""
        id = (try? c.decode(String.self, forKey: .id)) ?? itemID
        type = (try? c.decode(String.self, forKey: .type)) ?? "movie"
        name = (try? c.decode(String.self, forKey: .name)) ?? itemID
        poster = try? c.decodeIfPresent(String.self, forKey: .poster)
        season = try? c.decodeIfPresent(Int.self, forKey: .season)
        episode = try? c.decodeIfPresent(Int.self, forKey: .episode)
        markedAt = (try? c.decode(Date.self, forKey: .markedAt)) ?? Date()
    }
}

/// `watchedKey(content, season, episode)` — season/episode default to -1.
public func watchedKey(type: String, id: String, season: Int? = nil, episode: Int? = nil) -> String {
    "\(type.trimmingCharacters(in: .whitespaces).lowercased()):\(id.trimmingCharacters(in: .whitespaces)):\(season ?? -1):\(episode ?? -1)"
}

/// `watchedItemTypeAliases`: movie/film and series/show/tv/tvshow/anime are
/// treated as equivalent so a provider's type spelling still matches.
public func watchedTypeAliases(_ type: String) -> Set<String> {
    switch type.trimmingCharacters(in: .whitespaces).lowercased() {
    case "movie", "film": return ["movie", "film"]
    case "series", "show", "tv", "tvshow", "anime": return ["series", "show", "tv", "tvshow", "anime"]
    default: return [type.trimmingCharacters(in: .whitespaces).lowercased()]
    }
}

public func watchedKeySet(type: String, id: String, season: Int? = nil, episode: Int? = nil) -> Set<String> {
    var result = Set<String>()
    for alias in watchedTypeAliases(type) {
        result.insert(watchedKey(type: alias, id: id, season: season, episode: episode))
    }
    return result
}
