import Foundation

/// A credit belongs to one of the results. Addons often have a name but no
/// person id. Such a credit can still open the title that supplied it.
struct SearchPerson: Identifiable, Hashable, Sendable {
    var tmdbID: Int?
    let name: String
    var role: String?
    var photo: URL?

    var id: String { tmdbID.map { "person:\($0)" } ?? "credit:\(SearchFactsLogic.folded(name))" }
    var initials: String {
        name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
    }
}

struct SearchTitleFacts: Equatable, Sendable {
    var runtimeMinutes: Int?
    var languageCode: String?
    var director: String?
    var music: String?
    var seasonCount: Int?
    var people: [SearchPerson] = []

    mutating func fillMissing(from other: Self) {
        runtimeMinutes = runtimeMinutes ?? other.runtimeMinutes
        languageCode = languageCode ?? other.languageCode
        director = director ?? other.director
        music = music ?? other.music
        seasonCount = seasonCount ?? other.seasonCount
        if people.isEmpty { people = other.people }
    }
}

enum SearchFactsLogic {
    static func key(_ item: MediaItem) -> String { "\(item.type.rawValue):\(item.id)" }
    static func folded(_ text: String) -> String {
        String(decoding: TitleMatcher.fold(text), as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
    static func isSeries(_ type: MediaType) -> Bool { type == .series || type == .tv }

    static func languageName(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code.uppercased()
    }

    static func chipLanguages(preferred: [String], counts: [String: Int], limit: Int = 5) -> [String] {
        var seen = Set<String>()
        let present = counts.filter { $0.value > 0 }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map(\.key)
        return (preferred.compactMap { TrackLanguage.canonical($0) } + present)
            .filter { seen.insert($0).inserted }
            .prefix(limit).map { $0 }
    }

    static func counts(_ items: [MediaItem], languages: [String: String]) -> [String: Int] {
        items.reduce(into: [:]) { result, item in
            if let code = languages[key(item)] { result[code, default: 0] += 1 }
        }
    }

    /// Use the same module switches as Details. Its normalized crew list
    /// deliberately drops composers, so read that credit from the wire row.
    static func facts(from details: TMDBDetailsResponse, modules: Set<TmdbModule>) -> SearchTitleFacts {
        var facts = SearchTitleFacts()
        if modules.contains(.details) {
            facts.runtimeMinutes = details.runtime ?? details.episodeRunTime?.first(where: { $0 > 0 })
            facts.languageCode = TrackLanguage.canonical(details.originalLanguage)
            facts.seasonCount = details.numberOfSeasons
        }
        guard modules.contains(.credits) else { return facts }
        let cast = TmdbMapping.cast(details.credits).prefix(8)
        let crew = details.credits?.crew ?? []
        let director = crew.first { $0.job == "Director" }
        let music = crew.first { ["Original Music Composer", "Music", "Music Director", "Composer"].contains($0.job ?? "") }
        facts.director = director?.name
        facts.music = music?.name
        let actors = cast.map { SearchPerson(tmdbID: $0.id, name: $0.name, role: $0.character, photo: $0.profileURL) }
        facts.people = Array(actors.prefix(2))
        for (member, role) in [(director, "Director"), (music, "Music")] {
            if let member, let name = member.name, !name.isEmpty {
                facts.people.append(SearchPerson(tmdbID: member.id, name: name, role: role))
            }
        }
        facts.people += actors.dropFirst(2)
        return facts
    }
}

/// Search never sends a second copy of a query to a metadata provider.
/// Recover facts omitted from MediaItem from the already-returned catalogue
/// page, then reuse Details' six-hour TMDB cache by exact typed id only.
struct SearchFactCache: Sendable {
    typealias Lookup = @Sendable (String) async -> Data?
    let settings: EnrichmentSettings
    var lookup: Lookup = { key in
        guard let entry = await ResponseCache.shared.lookup(key),
              entry.isFresh(ttl: 6 * 3600) else { return nil }
        return entry.data
    }

    func read(query: String, items: [MediaItem], sections: [DiscoverSearchSection]) async -> [String: SearchTitleFacts] {
        var result: [String: SearchTitleFacts] = [:]
        for section in sections {
            guard !Task.isCancelled else { return [:] }
            guard let client = AddonClient(urlString: section.manifestURL) else { continue }
            let (pathID, extra) = AddonClient.splitExtra(section.catalogID)
            let path = "catalog/\(AddonClient.percentEncodeSegment(section.type))/\(AddonClient.percentEncodeSegment(pathID))"
            var offset = 0
            while offset < section.items.count, !Task.isCancelled {
                let skip = offset == 0 ? "" : "&skip=\(offset)"
                let search = "search=\(AddonClient.percentEncodeQueryComponent(query))\(skip).json"
                guard let url = client.makeURL(path: "\(path)/\(search)", queryParts: extra),
                      let data = await lookup(url.absoluteString),
                      let rows = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["metas"] as? [[String: Any]],
                      !rows.isEmpty else { break }
                for row in rows {
                    guard let id = row["id"] as? String else { continue }
                    let key = "\(row["type"] as? String ?? section.type):\(id)"
                    let facts = Self.addonFacts(row)
                    if facts != SearchTitleFacts() { result[key, default: SearchTitleFacts()].fillMissing(from: facts) }
                }
                offset += rows.count
            }
        }

        guard settings.isTMDBConfigured, !settings.tmdbModules.isDisjoint(with: [.credits, .details]) else { return result }
        // Cap local disk misses for unusually large or paginated catalogues.
        for item in items.prefix(80) where item.type != .channel {
            guard !Task.isCancelled else { return [:] }
            guard var facts = await cachedDetails(for: item) else { continue }
            let key = SearchFactsLogic.key(item)
            if let addon = result[key] { facts.fillMissing(from: addon) }
            result[key] = facts
        }
        return result
    }

    static func addonFacts(_ row: [String: Any]) -> SearchTitleFacts {
        func names(_ field: String) -> [String] {
            let values = (row[field] as? [String]) ?? (row[field] as? String).map { [$0] } ?? []
            return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let language = names("original_language").first ?? names("originalLanguage").first
        let director = names("director").first
        var people = names("cast").prefix(4).map { SearchPerson(name: $0, role: "Cast") }
        if let director { people.append(SearchPerson(name: director, role: "Director")) }
        return SearchTitleFacts(languageCode: TrackLanguage.canonical(language), director: director, people: people)
    }

    private func cachedDetails(for item: MediaItem) async -> SearchTitleFacts? {
        let client = TmdbClient(settings: settings)
        let series = SearchFactsLogic.isSeries(item.type)
        let kind = series ? "tv" : "movie"
        func cacheKey(_ path: String, _ query: [URLQueryItem]) -> String {
            var items = query
            if !client.configuration.language.isEmpty {
                items.append(URLQueryItem(name: "language", value: client.configuration.language))
            }
            return "tmdb:v1:\(path)?" + items.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        }
        var id = item.tmdbID
        if id == nil, let imdbID = item.imdbID {
            let key = cacheKey("find/\(imdbID)", [URLQueryItem(name: "external_source", value: "imdb_id")])
            guard let data = await lookup(key), let found = try? JSONDecoder().decode(TMDBFindResponse.self, from: data) else { return nil }
            id = (series ? found.tvResults : found.movieResults)?.first?.id
        }
        guard let id, !Task.isCancelled,
              let data = await lookup(cacheKey("\(kind)/\(id)", client.enrichmentQuery(kind: kind))),
              let details = try? JSONDecoder().decode(TMDBDetailsResponse.self, from: data),
              details.id == id else { return nil }
        return SearchFactsLogic.facts(from: details, modules: settings.tmdbModules)
    }
}
