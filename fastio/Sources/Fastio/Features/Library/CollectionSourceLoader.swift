import Foundation
import Combine

struct CollectionSourcePage: Sendable {
    var items: [MediaItem]
    var next: Int?
}

@MainActor final class CollectionSourceLoader: ObservableObject {
    typealias Fetch = @MainActor (CollectionSourceDefinition, Int) async throws -> CollectionSourcePage
    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var hasMore = true
    private var next = 0
    private var duplicatePages = 0
    private var generation = UUID()
    private let fetch: Fetch
    init(fetch: @escaping Fetch = CollectionSourceResolver.fetch) { self.fetch = fetch }
    func reset() { generation = UUID(); items = []; next = 0; duplicatePages = 0; hasMore = true; loading = false; error = nil }
    func load(_ source: CollectionSourceDefinition) async {
        guard !Task.isCancelled, !loading, hasMore else { return }
        let run = generation
        loading = true; error = nil
        defer { if generation == run { loading = false } }
        do {
            let page = try await fetch(source, next)
            guard generation == run, !Task.isCancelled else { return }
            var seen = Set(items.map { "\($0.type.rawValue):\($0.id)" })
            let fresh = page.items.filter { seen.insert("\($0.type.rawValue):\($0.id)").inserted }
            items += fresh
            duplicatePages = fresh.isEmpty ? duplicatePages + 1 : 0
            hasMore = page.next != nil && duplicatePages < 3
            if let offset = page.next { next = offset }
        } catch {
            guard generation == run, !Task.isCancelled else { return }
            // Never show provider response bodies, URLs or credentials.
            self.error = (error as? CollectionDefinitionError)?.localizedDescription
                ?? (error as? TmdbError)?.localizedDescription
                ?? "Could not load this source. Check its connection or retry later."
        }
    }
}

@MainActor enum CollectionSourceResolver {
    static func fetch(_ source: CollectionSourceDefinition, offset: Int) async throws -> CollectionSourcePage {
        try source.validate()
        switch source.provider {
        case "addon": return try await addon(source, skip: offset)
        case "tmdb": return try await tmdb(source, page: max(1, offset))
        case "trakt":
            let clientID = TrackingCredentialStore.shared.credentials.traktClientID
            guard !clientID.isEmpty else { throw CollectionDefinitionError.invalid("Configure Trakt credentials in Tracking settings to load public lists.") }
            let page = max(1, offset)
            let url = try TrackingHTTP.url(TraktClient.apiBase, path: "/lists/\(source["traktListId"])/items/\(source.isTV ? "shows" : "movies")", query: [
                "extended": "full,images", "page": String(page), "limit": "50",
                "sort_by": ["rank", "added", "title", "released", "runtime", "popularity", "percentage", "votes"].contains(source["sortBy"]) ? source["sortBy"] : "rank", "sort_how": source["sortHow"] == "desc" ? "desc" : "asc"])
            let response = try RemoteLibraryClient.checked(await TrackingHTTP.request(url, headers: ["trakt-api-key": clientID, "trakt-api-version": "2"], body: nil))
            let rows = try response.jsonArray()
            let items = rows.compactMap { RemoteLibraryClient.normalized($0, listID: "", defaultType: source.isTV ? "series" : "movie")?.mediaItem }
            let count = response.headers.first { $0.key.lowercased() == "x-pagination-page-count" }.flatMap { Int($0.value) } ?? page
            return CollectionSourcePage(items: items, next: page < count && !rows.isEmpty ? page + 1 : nil)
        default: throw CollectionDefinitionError.invalid("Unsupported source.")
        }
    }

    static func addon(_ source: CollectionSourceDefinition, skip: Int) async throws -> CollectionSourcePage {
        let addons = Settings.shared.addons.filter(\.enabled)
        let candidates = addons.sorted { ($0.manifest?.id == source["addonId"] ? 0 : 1) < ($1.manifest?.id == source["addonId"] ? 0 : 1) }
        for addon in candidates {
            guard let catalog = addon.manifest?.catalogs.first(where: {
                $0.type == source["type"] && ($0.id == source["catalogId"] || (addon.manifest?.id == source["addonId"] && $0.id == source["catalogId"].components(separatedBy: ",")[0]))
            }), catalog.canDiscover, let client = addon.makeClient() else { continue }
            let id = addonCatalogID(source, catalog: catalog)
            let items = try await client.catalog(type: catalog.type, id: id, skip: skip == 0 ? nil : skip, limit: 60).metas
            return CollectionSourcePage(items: items, next: catalog.canPaginate && !items.isEmpty ? skip + items.count : nil)
        }
        throw CollectionDefinitionError.invalid("This catalog is unavailable. Enable its addon in Settings or edit the folder source.")
    }

    static func addonCatalogID(_ source: CollectionSourceDefinition, catalog: AddonCatalog) -> String {
        let options = catalog.genreExtra?.options ?? []
        var genre = source["genre"].trimmingCharacters(in: .whitespacesAndNewlines)
        if genre.lowercased() == "none" { genre = "" }
        if catalog.genreExtra?.isRequired == true && !options.contains(genre) { genre = options.first ?? "" }
        guard !genre.isEmpty else { return catalog.id }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return catalog.id + "?genre=\(genre.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
    }

    static func tmdb(_ source: CollectionSourceDefinition, page: Int) async throws -> CollectionSourcePage {
        let plan = try tmdbPlan(source, page: page)
        let response: CollectionTMDBResponse = try await TmdbClient(settings: EnrichmentStore.shared.settings).get(plan.path, query: plan.query.map { URLQueryItem(name: $0.key, value: $0.value) })
        var rows = response.results ?? response.items ?? response.parts ?? []
        if source.tmdbKind == "PERSON" { rows = (response.cast ?? []).filter { $0.media_type == (source.isTV ? "tv" : "movie") } }
        if source.tmdbKind == "DIRECTOR" { rows = (response.crew ?? []).filter { $0.job == "Director" && $0.media_type == (source.isTV ? "tv" : "movie") } }
        if !plan.paged {
            switch source["sortBy"] {
            case "vote_average.desc": rows.sort { ($0.vote_average ?? 0) > ($1.vote_average ?? 0) }
            case "vote_count.desc": rows.sort { ($0.vote_count ?? 0) > ($1.vote_count ?? 0) }
            case "primary_release_date.desc", "first_air_date.desc": rows.sort { ($0.release_date ?? $0.first_air_date ?? "") > ($1.release_date ?? $1.first_air_date ?? "") }
            default: break
            }
        }
        return CollectionSourcePage(items: rows.compactMap { $0.item(defaultTV: source.isTV || source.tmdbKind == "NETWORK") }, next: plan.paged && page < (response.total_pages ?? page) && !rows.isEmpty ? page + 1 : nil)
    }

    static func tmdbPlan(_ source: CollectionSourceDefinition, page: Int) throws -> (path: String, query: [String: String], paged: Bool) {
        try source.validate()
        let kind = source.tmdbKind
        let tv = source.isTV || kind == "NETWORK"
        let media = tv ? "tv" : "movie"
        let id = source["tmdbId"]
        switch kind {
        case "LIST": return ("list/\(id)", ["page": String(page)], true)
        case "COLLECTION": return ("collection/\(id)", [:], false)
        case "PERSON", "DIRECTOR": return ("person/\(id)/combined_credits", [:], false)
        default: break
        }
        var sort = source["sortBy"]
        if sort.isEmpty || sort == "original" { sort = "popularity.desc" }
        if tv && sort == "primary_release_date.desc" { sort = "first_air_date.desc" }
        if !tv && sort == "first_air_date.desc" { sort = "primary_release_date.desc" }
        var query = ["page": String(page), "sort_by": sort]
        let mappings = ["withGenres": "with_genres", "withoutGenres": "without_genres", "voteAverageGte": "vote_average.gte", "voteAverageLte": "vote_average.lte", "voteCountGte": "vote_count.gte", "withOriginalLanguage": "with_original_language", "withOriginCountry": "with_origin_country", "withKeywords": "with_keywords", "withoutKeywords": "without_keywords", "withCompanies": "with_companies", "withoutCompanies": "without_companies", "withNetworks": "with_networks", "withWatchProviders": "with_watch_providers", "withoutWatchProviders": "without_watch_providers", "watchRegion": "watch_region", "year": tv ? "first_air_date_year" : "year", "releaseDateGte": tv ? "first_air_date.gte" : "primary_release_date.gte", "releaseDateLte": tv ? "first_air_date.lte" : "primary_release_date.lte"]
        for (field, key) in mappings { if let value = source.filters[field]?.text, !value.isEmpty { query[key] = value } }
        if kind == "COMPANY" { query["with_companies"] = id }
        if kind == "NETWORK" { query["with_networks"] = id }
        if query["with_watch_providers"] != nil || query["without_watch_providers"] != nil {
            if query["watch_region"] == nil { query["watch_region"] = "US" }
            if query["with_watch_providers"] != nil { query["with_watch_monetization_types"] = "flatrate|free|ads|rent|buy" }
        }
        return ("discover/\(media)", query, true)
    }
}

struct CollectionTMDBResponse: Decodable {
    var results: [CollectionTMDBItem]?, items: [CollectionTMDBItem]?, parts: [CollectionTMDBItem]?, cast: [CollectionTMDBItem]?, crew: [CollectionTMDBItem]?
    var total_pages: Int?
}
struct CollectionTMDBItem: Decodable {
    var id: Int
    var title: String?, name: String?, media_type: String?, poster_path: String?, backdrop_path: String?, overview: String?, release_date: String?, first_air_date: String?, job: String?
    var vote_average: Double?, vote_count: Int?
    func item(defaultTV: Bool) -> MediaItem? {
        guard let title = title ?? name else { return nil }
        let tv = media_type.map { $0 == "tv" } ?? defaultTV
        let date = tv ? first_air_date : release_date
        return MediaItem(id: "tmdb:\(id)", type: tv ? .series : .movie, name: title, year: date.flatMap { Int($0.prefix(4)) }, poster: (poster_path ?? backdrop_path).map { "https://image.tmdb.org/t/p/w500\($0)" }, background: backdrop_path.map { "https://image.tmdb.org/t/p/w1280\($0)" }, description: overview, rating: vote_average, releaseInfo: date)
    }
}

/// Upstream's All tab interleaves sources round-robin, deduplicating type + ID.
@MainActor final class CollectionFolderLoader: ObservableObject {
    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var hasMore = true
    private let sources: [CollectionSourceDefinition]
    private let loaders: [CollectionSourceLoader]
    private var generation = UUID()
    init(sources: [CollectionSourceDefinition], fetch: @escaping CollectionSourceLoader.Fetch = CollectionSourceResolver.fetch) {
        self.sources = sources; loaders = sources.map { _ in CollectionSourceLoader(fetch: fetch) }
    }
    static func merge(_ groups: [[MediaItem]]) -> [MediaItem] {
        var result: [MediaItem] = []; var seen = Set<String>()
        for offset in 0..<(groups.map(\.count).max() ?? 0) {
            for group in groups where group.indices.contains(offset) {
                let item = group[offset]
                if seen.insert("\(item.type.rawValue):\(item.id)").inserted { result.append(item) }
            }
        }
        return result
    }
    func reset() { generation = UUID(); loaders.forEach { $0.reset() }; items = []; loading = false; error = nil; hasMore = true }
    func load() async {
        guard !Task.isCancelled, !loading, hasMore else { return }
        let run = generation; loading = true
        defer { if generation == run { loading = false } }
        for (index, loader) in loaders.enumerated() where loader.hasMore {
            guard generation == run, !Task.isCancelled else { return }
            await loader.load(sources[index])
            guard generation == run, !Task.isCancelled else { return }
            items = Self.merge(loaders.map(\.items))
        }
        error = loaders.compactMap(\.error).first
        hasMore = loaders.contains(where: \.hasMore)
    }
}
