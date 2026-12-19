import Foundation

// MARK: - Tracking domain
//
// Port of upstream `features/tracking/TrackingProvider.kt` and
// `TrackingMedia.kt` reduced to what the desktop surfaces need: a provider id,
// a media reference resolved from the app's own `MediaItem`, and the scrobble
// action vocabulary.

public enum TrackingProviderId: String, CaseIterable, Codable, Sendable, Identifiable {
    case trakt, simkl, mdblist

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .trakt: return "Trakt"
        case .simkl: return "Simkl"
        case .mdblist: return "MDBList"
        }
    }

    public var storageId: String { rawValue }
}

public enum TrackingScrobbleAction: String, Codable, Sendable {
    case start, pause, stop

    public var wireValue: String { rawValue }
}

public enum TrackingMediaKind: String, Codable, Sendable {
    case movie, show, anime
}

public struct TrackingExternalIds: Codable, Hashable, Sendable {
    public var trakt: Int?
    public var simkl: Int?
    public var imdb: String?
    public var tmdb: Int?
    public var tvdb: Int?
    public var mal: Int?

    public init(
        trakt: Int? = nil,
        simkl: Int? = nil,
        imdb: String? = nil,
        tmdb: Int? = nil,
        tvdb: Int? = nil,
        mal: Int? = nil
    ) {
        self.trakt = trakt
        self.simkl = simkl
        self.imdb = imdb
        self.tmdb = tmdb
        self.tvdb = tvdb
        self.mal = mal
    }

    public var isEmpty: Bool {
        trakt == nil && simkl == nil && imdb == nil && tmdb == nil && tvdb == nil && mal == nil
    }

    /// Upstream `TrackingExternalIds.toSimklJsonObjectOrNull`.
    public var jsonObject: [String: Any] {
        var result: [String: Any] = [:]
        if let trakt { result["trakt"] = trakt }
        if let simkl { result["simkl"] = simkl }
        if let imdb, !imdb.isEmpty { result["imdb"] = imdb }
        if let tmdb { result["tmdb"] = tmdb }
        if let tvdb { result["tvdb"] = tvdb }
        if let mal { result["mal"] = mal }
        return result
    }
}

/// Resolved reference for one tracker call. Mirrors `TrackingMediaReference`:
/// the catalog coordinates come from the local `MediaItem`, ids are parsed from
/// the app's opaque media id (`tt…`, `tmdb:…`).
public struct TrackingMediaReference: Sendable {
    public var kind: TrackingMediaKind
    public var title: String
    public var year: Int?
    public var ids: TrackingExternalIds
    public var contentId: String
    public var contentType: String
    public var videoId: String?
    public var season: Int?
    public var episode: Int?
    public var episodeTitle: String?

    public init(
        kind: TrackingMediaKind,
        title: String,
        year: Int? = nil,
        ids: TrackingExternalIds = TrackingExternalIds(),
        contentId: String,
        contentType: String,
        videoId: String? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        episodeTitle: String? = nil
    ) {
        self.kind = kind
        self.title = title
        self.year = year
        self.ids = ids
        self.contentId = contentId
        self.contentType = contentType
        self.videoId = videoId
        self.season = season
        self.episode = episode
        self.episodeTitle = episodeTitle
    }

    public var isEpisode: Bool { season != nil && episode != nil }

    public var stableKey: String {
        let id = ids.imdb ?? ids.trakt.map(String.init) ?? ids.simkl.map(String.init)
            ?? contentId
        if let season, let episode {
            return "\(kind.rawValue):\(id):\(season):\(episode)"
        }
        return "\(kind.rawValue):\(id)"
    }

    /// Builds the reference from a watch-history row (the only place the
    /// desktop app knows the catalog identity of what is playing).
    public static func from(entry: WatchHistoryEntry) -> TrackingMediaReference {
        let type = MediaType(rawValue: entry.mediaType) ?? .movie
        let kind: TrackingMediaKind = entry.isEpisode ? .show : (type == .series ? .show : .movie)
        var ids = TrackingExternalIds()
        if let imdb = IDParser.imdb(from: entry.itemID) { ids.imdb = imdb }
        if let tmdb = IDParser.tmdb(from: entry.itemID) { ids.tmdb = tmdb }
        return TrackingMediaReference(
            kind: kind,
            title: entry.title,
            ids: ids,
            contentId: entry.itemID,
            contentType: entry.isEpisode ? "series" : "movie",
            videoId: entry.isEpisode ? "\(entry.itemID):\(entry.season ?? 0):\(entry.episode ?? 0)" : entry.itemID,
            season: entry.season,
            episode: entry.episode,
            episodeTitle: nil
        )
    }
}

public enum TrackingError: LocalizedError, Sendable {
    case missingCredentials(String)
    case notAuthenticated(String)
    case invalidResponse(String)
    case http(status: Int, body: String, provider: String)
    case transport(String)
    /// 429 with the parsed `Retry-After`, so a caller can honour it instead of
    /// guessing.
    case rateLimited(retryAfter: TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials(let provider):
            return "\(provider) client credentials are not configured."
        case .notAuthenticated(let provider):
            return "\(provider) is not connected."
        case .invalidResponse(let detail):
            return "Invalid response: \(detail)"
        case .http(let status, let body, let provider):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(provider) returned HTTP \(status)\(trimmed.isEmpty ? "" : ": \(trimmed.prefix(160))")"
        case .transport(let detail):
            return detail
        case .rateLimited(let retryAfter):
            return "Rate limited; retry in \(Int(retryAfter.rounded())) s."
        }
    }
}

// MARK: - Sync wire shapes

/// Progress row shared by the Supabase adapter and the trackers.
public struct TrackingProgressRecord: Codable, Sendable, Equatable {
    public var contentId: String
    public var contentType: String
    public var videoId: String
    public var season: Int?
    public var episode: Int?
    public var position: Int64
    public var duration: Int64
    public var lastWatched: Int64
    public var progressKey: String
    /// Resume percentage reported by tracker playback endpoints, which do not
    /// expose absolute positions.
    public var progressPercent: Double?
    public var title: String?

    public init(
        contentId: String,
        contentType: String,
        videoId: String,
        season: Int? = nil,
        episode: Int? = nil,
        position: Int64 = 0,
        duration: Int64 = 0,
        lastWatched: Int64 = 0,
        progressKey: String = "",
        progressPercent: Double? = nil,
        title: String? = nil
    ) {
        self.contentId = contentId
        self.contentType = contentType
        self.videoId = videoId
        self.season = season
        self.episode = episode
        self.position = position
        self.duration = duration
        self.lastWatched = lastWatched
        self.progressKey = progressKey
        self.progressPercent = progressPercent
        self.title = title
    }

    public var resolvedProgressKey: String {
        if !progressKey.isEmpty { return progressKey }
        if let season, let episode { return "\(contentId)_s\(season)e\(episode)" }
        return contentId
    }

    public static func from(entry: WatchHistoryEntry) -> TrackingProgressRecord {
        TrackingProgressRecord(
            contentId: entry.itemID,
            contentType: entry.isEpisode ? "series" : entry.mediaType,
            videoId: entry.isEpisode
                ? "\(entry.itemID):\(entry.season ?? 0):\(entry.episode ?? 0)"
                : entry.itemID,
            season: entry.season,
            episode: entry.episode,
            position: Int64((entry.positionSeconds * 1000).rounded()),
            duration: Int64((entry.durationSeconds * 1000).rounded()),
            lastWatched: Int64((entry.updatedAt.timeIntervalSince1970 * 1000).rounded()),
            progressKey: WatchHistory.syncKey(
                itemID: entry.itemID,
                season: entry.season,
                episode: entry.episode
            )
        )
    }
}

public struct TrackingWatchedRecord: Codable, Sendable, Equatable {
    public var contentId: String
    public var contentType: String
    public var title: String
    public var season: Int?
    public var episode: Int?
    public var watchedAt: Int64

    public init(
        contentId: String,
        contentType: String,
        title: String = "",
        season: Int? = nil,
        episode: Int? = nil,
        watchedAt: Int64 = 0
    ) {
        self.contentId = contentId
        self.contentType = contentType
        self.title = title
        self.season = season
        self.episode = episode
        self.watchedAt = watchedAt
    }

    public var deleteKey: [String: Any] {
        var result: [String: Any] = ["content_id": contentId]
        if let season { result["season"] = season }
        if let episode { result["episode"] = episode }
        return result
    }
}
