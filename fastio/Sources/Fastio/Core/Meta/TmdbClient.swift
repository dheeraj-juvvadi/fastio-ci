import Foundation

// MARK: - TMDB client
//
// Enrichment only: the app never depends on TMDB to browse or play. A title is
// resolved by TMDB id when the addon supplied one, otherwise by IMDB id through
// `/find`. Responses are cached for six hours through the shared response cache.
// v3 keys travel as `api_key` on the request but are stripped from cache keys;
// v4 JWTs travel in the Authorization header. Keys are never logged.

enum TmdbError: Error, LocalizedError, Sendable {
    case notConfigured
    case noMatch
    case http(Int)
    case decoding

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "TMDB is not configured."
        case .noMatch: return "TMDB could not match this title."
        case .http(let status): return "TMDB returned HTTP \(status)."
        case .decoding: return "TMDB returned an unexpected response."
        }
    }
}

struct TmdbConfiguration: Sendable, Hashable {
    var apiKey: String
    var language: String
    var modules: Set<TmdbModule>
    var enabled: Bool

    init(settings: EnrichmentSettings) {
        apiKey = settings.trimmedTMDBKey
        language = settings.tmdbLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        modules = settings.tmdbModules
        enabled = settings.tmdbEnabled
    }

    var isConfigured: Bool { enabled && !apiKey.isEmpty }

}

/// The next announced episode for a series, used by the episode-release
/// notification scheduler. `airDate` is local noon on the announced day;
/// the scheduler shifts it to a friendly hour before showing it.
struct UpcomingEpisode: Sendable, Equatable {
    var airDate: Date
    var seasonNumber: Int?
    var episodeNumber: Int?
    var episodeName: String?
    var showName: String?
}

struct TmdbClient: Sendable {
    var configuration: TmdbConfiguration

    static let base = "https://api.themoviedb.org/3"

    init(settings: EnrichmentSettings) {
        configuration = TmdbConfiguration(settings: settings)
    }

    func testConnection() async throws -> String {
        struct Configuration: Decodable {
            var images: Images?
            struct Images: Decodable {
                var secureBaseURL: String?
                enum CodingKeys: String, CodingKey {
                    case secureBaseURL = "secure_base_url"
                }
            }
        }
        let response: Configuration = try await sharedGet("configuration")
        return response.images?.secureBaseURL ?? "Connected"
    }

    private struct EnrichmentKey: Hashable, Sendable {
        let configuration: TmdbConfiguration
        let type: MediaType
        let id: Int
        let forceRefresh: Bool
        let session = HTTP.sessionOverride.map { ObjectIdentifier($0) }
    }

    func enrichment(
        imdbID: String?,
        tmdbID: Int?,
        mediaType: MediaType,
        forceRefresh: Bool = false
    ) async throws -> MetaEnrichment {
        guard configuration.isConfigured else { throw TmdbError.notConfigured }
        let kind = (mediaType == .series || mediaType == .tv) ? "tv" : "movie"
        let modules = kind == "tv"
            ? configuration.modules.subtracting([.collections])
            : configuration.modules.subtracting([.episodes, .seasonPosters, .networks])
        guard !modules.isEmpty else { return MetaEnrichment() }
        let id = try await resolveID(imdbID: imdbID, tmdbID: tmdbID, kind: kind, forceRefresh: forceRefresh)
        if modules == [.episodes] {
            var result = MetaEnrichment()
            result.tmdbID = id
            return result
        }
        // A hero and its details sheet may arrive through different IDs.
        // Once resolved they can share the collection lookup and mapping too.
        let key = EnrichmentKey(configuration: configuration, type: mediaType, id: id, forceRefresh: forceRefresh)
        return try await SingleFlight.shared.value(for: key) {
            let details: TMDBDetailsResponse = try await sharedGet(
                "\(kind)/\(id)",
                query: enrichmentQuery(kind: kind),
                forceRefresh: forceRefresh
            )
            var collection: TMDBCollectionResponse?
            if modules.contains(.collections), let collectionID = details.belongsToCollection?.id {
                collection = try? await sharedGet("collection/\(collectionID)", forceRefresh: forceRefresh)
            }
            try Task.checkCancellation()
            return TmdbMapping.enrichment(
                details: details,
                collection: collection,
                mediaType: mediaType,
                tmdbID: id, modules: modules, language: configuration.language
            )
        }
    }

    func enrichmentQuery(kind: String) -> [URLQueryItem] {
        let modules = configuration.modules
        var parts: [String] = []
        if modules.contains(.artwork) { parts.append("images") }
        if modules.contains(.credits) { parts.append("credits") }
        if modules.contains(.trailers) { parts.append("videos") }
        if modules.contains(.recommendations) { parts += ["recommendations", "similar"] }
        if modules.contains(.details) { parts += [kind == "tv" ? "content_ratings" : "release_dates", "external_ids"] }
        var query = parts.isEmpty ? [] : [URLQueryItem(name: "append_to_response", value: parts.joined(separator: ","))]
        if modules.contains(.artwork), let language = configuration.language.split(separator: "-").first {
            query.append(URLQueryItem(name: "include_image_language", value: language == "en" ? "en,null" : "\(language),en,null"))
        }
        return query
    }

    func episodeMetadata(seriesID: Int, season: Int) async throws -> [Int: TMDBSeasonEpisodes.Episode] {
        guard configuration.isConfigured, configuration.modules.contains(.episodes), season >= 0 else { return [:] }
        let response: TMDBSeasonEpisodes = try await sharedGet("tv/\(seriesID)/season/\(season)")
        return Dictionary(response.episodes.lazy.map { ($0.episodeNumber, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func bannerTrailerKey(for item: MediaItem) async throws -> String? {
        guard configuration.modules.contains(.trailers) else { return nil }
        let kind = item.type == .series || item.type == .tv ? "tv" : "movie"
        let id = try await resolveID(imdbID: item.imdbID, tmdbID: item.tmdbID, kind: kind, forceRefresh: false)
        let list: TMDBDetailsResponse.VideoList = try await sharedGet("\(kind)/\(id)/videos")
        return MetaTrailer.ranked(TmdbMapping.trailers(list)).lazy
            .filter { ["trailer", "teaser"].contains($0.category.lowercased()) }
            .compactMap { HomeBannerTrailer.videoKey($0.key) }.first
    }

    func person(id: Int) async throws -> PersonProfile {
        guard configuration.isConfigured else { throw TmdbError.notConfigured }
        let response: TMDBPersonResponse = try await sharedGet(
            "person/\(id)",
            query: [URLQueryItem(name: "append_to_response", value: "combined_credits")]
        )
        let rows = (response.combinedCredits?.cast ?? []) + (response.combinedCredits?.crew ?? [])
        let today = Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        return PersonProfile(
            id: response.id,
            name: response.name ?? "Unknown",
            biography: response.biography,
            birthday: response.birthday,
            deathday: response.deathday,
            placeOfBirth: response.placeOfBirth,
            profilePath: TMDBImage.profile(response.profilePath),
            credits: PersonCreditOrder.sections(rows, today: today)
        )
    }

    /// Next scheduled episode for a series. Resolution mirrors enrichment: the
    /// TMDB id is used when the caller has one, otherwise the IMDB id goes
    /// through `/find`. Returns nil when no next episode is announced.
    func nextEpisodeToAir(
        imdbID: String?,
        tmdbID: Int?,
        forceRefresh: Bool = false
    ) async throws -> UpcomingEpisode? {
        guard configuration.isConfigured else { throw TmdbError.notConfigured }
        let id = try await resolveID(imdbID: imdbID, tmdbID: tmdbID, kind: "tv", forceRefresh: forceRefresh)
        let details: TMDBDetailsResponse = try await sharedGet("tv/\(id)", forceRefresh: forceRefresh)
        guard let air = details.nextEpisodeToAir,
              let raw = air.airDate,
              let date = TmdbClient.airDate(from: raw) else { return nil }
        return UpcomingEpisode(
            airDate: date,
            seasonNumber: air.seasonNumber,
            episodeNumber: air.episodeNumber,
            episodeName: air.name,
            showName: details.name ?? details.originalName
        )
    }

    /// TMDB air dates are plain calendar days; they are anchored to local noon
    /// so timezone drift can never move the reminder to the previous day.
    static func airDate(from value: String) -> Date? {
        guard let day = MetaFormat.calendarDay(from: value) else { return nil }
        return Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: day)
    }

    // MARK: Resolve + transport

    // ID resolution is on both the poster and details paths. Skip the
    // localized names, overviews, image paths and ratings in /find results.
    private struct Matches: Decodable, Sendable {
        struct Hit: Decodable, Sendable { let id: Int }
        let movie_results: [Hit]?
        let tv_results: [Hit]?
    }

    private func resolveID(
        imdbID: String?,
        tmdbID: Int?,
        kind: String,
        forceRefresh: Bool
    ) async throws -> Int {
        if let tmdbID { return tmdbID }
        guard let imdbID, !imdbID.isEmpty else { throw TmdbError.noMatch }
        let response: Matches = try await sharedGet(
            "find/\(imdbID)",
            query: [URLQueryItem(name: "external_source", value: "imdb_id")],
            forceRefresh: forceRefresh
        )
        let candidates = kind == "tv" ? response.tv_results : response.movie_results
        guard let first = candidates?.first else { throw TmdbError.noMatch }
        return first.id
    }

    // Credentials separate in-flight work only. The persisted key remains
    // the same ordered, credential-free v1 key used by Search and Spotlight.
    struct RequestKey: Hashable, Sendable {
        let path: String
        let query: [URLQueryItem]
        let language: String
        let credential: String
        let forceRefresh: Bool
        let session = HTTP.sessionOverride.map { ObjectIdentifier($0) }
    }

    private func sharedGet<T: Decodable & Sendable>(
        _ path: String, query: [URLQueryItem] = [], forceRefresh: Bool = false
    ) async throws -> T {
        guard configuration.isConfigured else { throw TmdbError.notConfigured }
        let key = RequestKey(path: path, query: query, language: configuration.language,
                             credential: configuration.apiKey, forceRefresh: forceRefresh)
        return try await SingleFlight.shared.value(for: key) {
            try await get(path, query: query, forceRefresh: forceRefresh)
        }
    }

    // Keep this entry point usable by callers with arbitrary Decodable models.
    func get<T: Decodable>(
        _ path: String,
        query: [URLQueryItem] = [],
        forceRefresh: Bool = false
    ) async throws -> T {
        guard configuration.isConfigured else { throw TmdbError.notConfigured }
        try Task.checkCancellation()
        var items = query
        if !configuration.language.isEmpty {
            items.append(URLQueryItem(name: "language", value: configuration.language))
        }
        var cacheKey = "tmdb:v1:\(path)?"
        for (index, item) in items.enumerated() {
            if index != 0 { cacheKey.append("&") }
            cacheKey += item.name + "=" + (item.value ?? "")
        }
        if !forceRefresh, let entry = await ResponseCache.shared.lookup(cacheKey),
           entry.isFresh(ttl: 6 * 3600) {
            try Task.checkCancellation()
            if let cached = try? JSONDecoder().decode(T.self, from: entry.data) { return cached }
        }

        // Do not build, encode and reparse a credential-bearing URL on hits.
        let bearer = configuration.apiKey.hasPrefix("eyJ")
        if !bearer { items.append(URLQueryItem(name: "api_key", value: configuration.apiKey)) }
        var components = URLComponents(string: "\(Self.base)/\(path)")
        components?.queryItems = items
        guard let url = components?.url else { throw TmdbError.decoding }
        var request = HTTP.request(url: url, timeout: 12)
        if bearer { request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization") }
        // The six-hour response cache owns freshness. Once a lookup misses,
        // a manual refresh and an ordinary request can share the same GET.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, http) = try await HTTP.data(for: request, kind: .general)
        guard (200..<300).contains(http.statusCode) else { throw TmdbError.http(http.statusCode) }
        try Task.checkCancellation()
        guard let decoded = try? JSONDecoder().decode(T.self, from: data) else { throw TmdbError.decoding }
        try Task.checkCancellation()
        await ResponseCache.shared.store(cacheKey, data: data)
        return decoded
    }
}

extension TmdbClient {
    /// IMDb id to TMDB id with only a key. Cinemeta items carry IMDb ids, and
    /// Pictorium needs the TMDB one even when metadata enrichment is off.
    /// The find response is cached for six hours like every TMDB call.
    static func tmdbID(imdbID: String, isSeries: Bool, apiKey: String) async -> Int? {
        if case .found(let id) = await tmdbLookup(imdbID: imdbID, isSeries: isSeries, apiKey: apiKey) {
            return id
        }
        return nil
    }

    enum Lookup: Sendable, Equatable {
        case found(Int)
        /// TMDB answered and has no such title; safe to remember.
        case noMatch
        /// Network, rate-limit, cancellation or HTTP error; worth a retry.
        case failed(String)
    }

    static func tmdbLookup(imdbID: String, isSeries: Bool, apiKey: String) async -> Lookup {
        var client = TmdbClient(settings: EnrichmentStore.shared.settings)
        client.configuration.apiKey = apiKey
        client.configuration.enabled = true
        do {
            return .found(try await client.resolveID(
                imdbID: imdbID, tmdbID: nil, kind: isSeries ? "tv" : "movie", forceRefresh: false))
        } catch TmdbError.noMatch {
            return .noMatch
        } catch TmdbError.http(let status) {
            return .failed("http \(status)")
        } catch let error as URLError {
            return .failed("url \(error.code.rawValue)")
        } catch {
            let detail = String(String(describing: error).prefix(60))
            return .failed("\(type(of: error)) \(detail)")
        }
    }
}
