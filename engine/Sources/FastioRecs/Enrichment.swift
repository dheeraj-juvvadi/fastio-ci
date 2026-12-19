import Foundation

struct CommunityResult {
    var titles: [Title] = []
    var communities: [Community] = []
    var trends: [Trend] = []
    var issues: [String] = []
    var twins: [TasteTwin]?
}

struct AniList {
    let http: CachedHTTP
    let tmdb: TMDB

    func collect(anchors: [Title], known: [Title], at now: Date) async throws -> CommunityResult {
        let details = """
            id title { romaji english native } format seasonYear genres
            tags { name rank isMediaSpoiler }
            recommendations(perPage: 6, sort: RATING_DESC) {
                nodes { mediaRecommendation { id title { romaji english native } format seasonYear } }
            }
            """
        let header = "query(" + anchors.indices.map { "$name\($0): String" }.joined(separator: ",") + ")"
        let fields = anchors.indices.map { "m\($0): Media(search: $name\($0), type: ANIME) { \(details) }" }.joined(separator: "\n")
        let trend = "Page(perPage: 25) { media(type: ANIME, sort: TRENDING_DESC) { \(details) trending } }"
        let query = (anchors.isEmpty ? "" : header) + "{ \(trend) \(fields) }"
        let variables = Dictionary(uniqueKeysWithValues: anchors.enumerated().map { ("name\($0.offset)", $0.element.name) })
        let payload = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables], options: .sortedKeys)
        let response = try json(await http.data(.anilist, url: providerURL("graphql.anilist.co", "/"), body: payload))
        guard let data = response["data"] as? JSON else { throw RecsError.input("Missing AniList GraphQL data") }
        var output = CommunityResult()
        let anime = known.filter(\.anime)
        var matches = [Int: Title]()
        func match(_ node: JSON) async -> Title? {
            guard let id = node["id"] as? Int, let labels = node["title"] as? JSON else { return nil }
            if let existing = matches[id] { return existing }
            let names = ["english", "romaji", "native"].compactMap { labels[$0] as? String }
            let kind: TitleID.Kind = node["format"] as? String == "MOVIE" ? .movie : .tv
            let alias = Set(names.map(TMDB.normalized))
            if let hit = anime.first(where: { $0.id.kind == kind && alias.contains(TMDB.normalized($0.name)) }) {
                matches[id] = hit
                return hit
            }
            guard let name = names.first else { return nil }
            if var hit = try? await tmdb.search(name, year: node["seasonYear"] as? Int, kind: kind, language: "ja"), hit.language == "ja" {
                hit.anime = true
                matches[id] = hit
                return hit
            }
            return nil
        }
        let popular = ((data["Page"] as? JSON)?["media"] as? [JSON] ?? []).map { (nil as Title?, $0) }
        let seeded = anchors.enumerated().compactMap { index, anchor in (data["m\(index)"] as? JSON).map { (Optional(anchor), $0) } }
        for (index, node) in (seeded + popular.prefix(18)).enumerated() {
            let (anchor, media) = node
            guard var title = await match(media), anchor.map({ $0.id == title.id }) ?? true else { continue }
            let tags = (media["tags"] as? [JSON] ?? []).filter {
                ($0["rank"] as? Int ?? 0) >= 68 && ($0["isMediaSpoiler"] as? Bool ?? false) == false
            }.compactMap { $0["name"] as? String }
            title.keywords = Array(Set(title.keywords + tags.prefix(12))).sorted()
            output.titles.append(title)
            if anchor == nil {
                output.trends.append(Trend(title: title.id, source: "anilist", date: now,
                    strength: log1p(Double(media["trending"] as? Int ?? 0)) / 6))
            }
            var neighboring = [TitleID]()
            let rows = (media["recommendations"] as? JSON)?["nodes"] as? [JSON] ?? []
            for row in rows.prefix(index < seeded.count ? 5 : 2) {
                if let recommendation = row["mediaRecommendation"] as? JSON, let related = await match(recommendation) {
                    output.titles.append(related)
                    neighboring.append(related.id)
                }
            }
            if !neighboring.isEmpty {
                output.communities.append(Community(id: "anilist:\(title.id)", source: .anilist, anchor: title.id, titles: neighboring))
            }
        }
        return output
    }

    func karma(titles: [Title], at now: Date) async throws -> [Trend] {
        let response = try json(await http.data(.reddit, url: providerURL("www.reddit.com", "/r/anime/search.json", [
            "q": "karma ranking", "restrict_sr": "1", "sort": "new", "limit": "12"
        ])))
        let rows = (response["data"] as? JSON)?["children"] as? [JSON] ?? []
        var result = [Trend]()
        for row in rows {
            guard let post = row["data"] as? JSON, let created = post["created_utc"] as? Double else { continue }
            let at = Date(timeIntervalSince1970: created)
            guard (0...9).contains(days(now, since: at)) else { continue }
            let body = TMDB.normalized((post["title"] as? String ?? "") + " " + (post["selftext"] as? String ?? ""))
            for title in titles {
                let normalized = TMDB.normalized(title.name)
                if normalized.count >= 5, (" " + body + " ").contains(" " + normalized + " ") {
                    result.append(Trend(title: title.id, source: "animeKarma", date: at,
                        strength: log1p(Double(max(0, post["score"] as? Int ?? 0))) / 8))
                }
            }
        }
        return result
    }
}
