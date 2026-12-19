import FastioRecs
import FastioRecsBridge
import Foundation

/// A profile-scoped value for Home's final history and playback checks.
/// Exact keys only. Nothing is looked up by title text or bare number.
struct ForYouSpotlightIdentity: Sendable {
    private let resolved: [String: Int]

    init(_ resolved: [String: Int] = [:]) { self.resolved = resolved }

    func title(_ raw: String, type: MediaType) -> TitleID? {
        guard raw.utf8.count <= 64, type != .channel else { return nil }
        let media = RecsMedia(id: raw, kind: type == .movie ? .movie : .tv)
        guard let id = media.directID ?? (media.imdb == nil ? nil : resolved[media.key]), id > 0 else { return nil }
        return TitleID(media.kind, id)
    }

    func series(for card: RecsPage.Card, in known: [String: MediaItem]) -> MediaItem? {
        guard card.id.kind == .tv else { return nil }
        var keys = [String]()
        if let season = card.season, season > 0, let episode = card.episode, episode > 0,
           let video = card.episodeID, video.utf8.count <= 160 {
            let suffix = ":\(season):\(episode)"
            if video.hasSuffix(suffix) {
                let raw = String(video.dropLast(suffix.count))
                if title(raw, type: .series) == card.id, let imdb = RecsMedia(id: raw, kind: .tv).imdb {
                    keys = [raw, imdb, "imdb:" + imdb]
                }
            }
        }
        keys.append("tmdb:\(card.id.tmdb)")
        for key in keys {
            if let item = known[key], item.id == key, title(key, type: item.type) == card.id { return item }
        }
        return nil
    }
}

/// Copy-on-write snapshots captured together on the main actor. All sampling,
/// ID matching, date parsing and cache reads happen in the background.
struct ForYouSpotlight: Sendable {
    let series: [String: MediaItem]
    let library: [LibraryItem]
    let recent: [WatchHistoryEntry]
    let page: RecsPage?
    var shelfArt = [ShelfFilm]()

    static let titleLimit = 48
    static let lookupLimit = 24

    /// An unsaved film can already have artwork on this Mac. Retain only
    /// public artwork keys for the next normal recommendation pass. Never
    /// rank a film or count a viewing signal just because a row appeared.
    struct ShelfFilm: Sendable {
        let id: String
        let poster: String?
        let backdrop: String?
        let logo: String?

        init?(_ item: MediaItem) {
            guard item.type == .movie, item.id.utf8.count <= 64 else { return nil }
            let media = RecsMedia(id: item.id, kind: .movie)
            guard media.directID != nil || media.imdb != nil else { return nil }
            id = media.imdb ?? media.id
            poster = ForYouSpotlight.publicArt(item.poster, role: "poster", imdb: media.imdb)
            backdrop = ForYouSpotlight.publicArt(item.background, role: "background", imdb: media.imdb)
            logo = ForYouSpotlight.publicArt(item.logo, role: "logo", imdb: media.imdb)
            guard backdrop != nil || logo != nil else { return nil }
        }
    }

    struct ShelfArtwork: Sendable {
        private let owner: UUID?
        private var films = [ShelfFilm]()

        init(owner: UUID? = nil) { self.owner = owner }

        mutating func record(_ items: [MediaItem], profile: UUID) {
            guard profile == owner else { return }
            let current = items.prefix(18).compactMap(ShelfFilm.init)
            guard !current.isEmpty else { return }
            var seen = Set<String>()
            films = Array((current + films).filter { seen.insert($0.id).inserted }.prefix(36))
        }

        func snapshot(for profile: UUID) -> [ShelfFilm] { owner == profile ? films : [] }
    }

    func metadata(resolved: [String: Int], cache: ForYouSpotlightCache, now: Date = .now,
                  lookup: @Sendable (String) async -> Data?) async -> [RecsSpotlightMetadata] {
        let identities = ForYouSpotlightIdentity(resolved)
        var order = [TitleID]()
        var seen = Set<TitleID>()
        var items = [TitleID: MediaItem]()
        func include(_ id: TitleID) {
            if id.tmdb > 0, order.count < Self.titleLimit, seen.insert(id).inserted { order.append(id) }
        }
        func add(_ item: MediaItem) {
            guard let id = identities.title(item.id, type: item.type) else { return }
            include(id)
            guard seen.contains(id) else { return }
            if var existing = items[id] {
                existing.logo = existing.logo ?? item.logo
                existing.poster = existing.poster ?? item.poster
                existing.background = existing.background ?? item.background
                if existing.videos?.isEmpty != false { existing.videos = item.videos }
                items[id] = existing
            } else {
                items[id] = item
            }
        }

        // Recent series need episode facts. Films from the previous page can
        // have cached title art even when the viewer never saved the film.
        for row in recent.prefix(64) where order.count < 8 && row.itemID.utf8.count <= 64 {
            guard row.isEpisode, let item = series[row.itemID], item.id == row.itemID,
                  item.type == .series || item.type == .tv else { continue }
            add(item)
        }
        if let page {
            for card in page.spotlights { include(card.id) }
            for card in [page.hero, page.premium].compactMap({ $0 }) { include(card.id) }
            for row in page.rows.prefix(4) {
                for card in row.cards.prefix(5) where order.count < 20 && card.id.kind == .movie { include(card.id) }
            }
        }
        for (key, item) in series.prefix(48) where order.count < 32 {
            guard item.id.utf8.count <= 64, key == item.id else { continue }
            add(item)
        }
        for row in library.prefix(96) {
            guard row.type == "movie" || row.type == "series" || row.type == "tv" else { continue }
            add(row.mediaItem)
        }

        let existingCount = order.count
        var shelves = [TitleID: ShelfFilm]()
        for film in shelfArt {
            guard let id = identities.title(film.id, type: .movie), shelves[id] == nil else { continue }
            include(id)
            if seen.contains(id) { shelves[id] = film }
        }
        var output = [RecsSpotlightMetadata]()
        var remainingBytes = 1_024 * 1_024
        for (index, id) in order.enumerated() {
            guard !Task.isCancelled else { return [] }
            let item = items[id]
            var details: ForYouSpotlightCache.Details?
            if index < existingCount, index < Self.lookupLimit, remainingBytes > 0, let key = cache.key(for: id),
               let data = await lookup(key) {
                guard !Task.isCancelled else { return [] }
                remainingBytes -= data.count
                if remainingBytes >= 0, data.count <= 256 * 1_024,
                   let value = try? JSONDecoder().decode(ForYouSpotlightCache.Details.self, from: data),
                   value.id == id.tmdb { details = value }
            }
            let imdb = item.flatMap { RecsMedia(id: $0.id, kind: id.kind).imdb }
            let film = shelves[id]
            let poster = Self.publicArt(item?.poster, role: "poster", imdb: imdb)
                ?? Self.publicArt(TMDBImage.poster(details?.poster_path))
                ?? film?.poster
            let backdrop = Self.publicArt(item?.background, role: "background", imdb: imdb)
                ?? Self.publicArt(TMDBImage.backdrop(details?.backdrop_path))
                ?? film?.backdrop
            let logo = Self.publicArt(cache.logo(in: details)) ?? Self.publicArt(item?.logo, role: "logo", imdb: imdb)
                ?? film?.logo
            let episodes = id.kind == .tv ? Self.episodes(item?.videos ?? [], for: id, imdb: imdb,
                identities: identities, details: details, now: now) : []
            guard poster != nil || backdrop != nil || logo != nil || !episodes.isEmpty else { continue }
            output.append(RecsSpotlightMetadata(id: id, poster: poster, backdrop: backdrop, logo: logo, episodes: episodes))
        }
        return output
    }

    /// Do not forward addon addresses, credentials, server paths or queries.
    /// The worker validates actual image bytes and alternate cached TMDB sizes.
    private static func publicArt(_ raw: String?, role: String? = nil, imdb: String? = nil) -> String? {
        guard let raw, raw.utf8.count <= 300, let url = URL(string: raw), url.absoluteString == raw else { return nil }
        if ImageURLSizer.isPublicTMDBAsset(url) { return raw }
        guard let role, let imdb else { return nil }
        for size in ["small", "medium", "large"] {
            if raw == "https://images.metahub.space/\(role)/\(size)/\(imdb)/img" { return raw }
        }
        return nil
    }

    private static func episodes(_ videos: [Video], for title: TitleID, imdb: String?,
                                 identities: ForYouSpotlightIdentity, details: ForYouSpotlightCache.Details?,
                                 now: Date) -> [SpotlightEpisode] {
        // Addons use both newest-first and oldest-first ordering.
        var sample = Array(videos.prefix(32))
        sample.append(contentsOf: videos.dropFirst(32).suffix(32))
        var unique = [String: SpotlightEpisode]()
        var ambiguous = Set<String>()
        for video in sample {
            guard !Task.isCancelled else { return [] }
            guard let season = video.season, season > 0, let episode = video.episode, episode > 0,
                  let released = airDate(video.released), video.id.utf8.count <= 160 else { continue }
            let suffix = ":\(season):\(episode)"
            guard video.id.hasSuffix(suffix),
                  identities.title(String(video.id.dropLast(suffix.count)), type: .series) == title else { continue }
            var still = publicArt(video.thumbnail)
            if let imdb, let raw = video.thumbnail, raw.utf8.count <= 300,
               raw == "https://episodes.metahub.space/\(imdb)/\(season)/\(episode)/w780.jpg" { still = raw }
            let fact = SpotlightEpisode(season: season, episode: episode, released: released, id: video.id, still: still,
                previousSeasonCount: episode == 1 ? details?.seasonCount(season - 1) : nil)
            if let other = unique[suffix], other != fact { ambiguous.insert(suffix) }
            unique[suffix] = fact
        }
        let recent = unique.compactMap { key, fact -> SpotlightEpisode? in
            guard !ambiguous.contains(key),
                  (0.0...(14.0 * 86_400)).contains(now.timeIntervalSince(fact.released)) else { return nil }
            return fact
        }
        return Array(recent.sorted { ($0.season, $0.episode) < ($1.season, $1.episode) }.prefix(16))
    }

    private static func airDate(_ raw: String?) -> Date? {
        guard let raw, raw.utf8.count <= 40 else { return nil }
        if raw.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil { return homeReleaseDate(raw) }
        // Parsing just the day of a timestamp could release tonight's episode early.
        guard raw.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:?[0-9]{2})/#) != nil
        else { return nil }
        return (try? Date(raw, strategy: .iso8601))
            ?? (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}
