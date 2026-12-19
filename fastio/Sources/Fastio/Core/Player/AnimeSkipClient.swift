import Foundation

enum AnimeSkipClient {
    static func intervals(identity: PlaybackIdentity, clientID: String,
                          simklClientID: String) async throws -> [SkipSegment] {
        guard let episode = identity.episode else { return [] }
        let parts = identity.itemID.split(separator: ":").map(String.init)
        var anilist: String?
        var localEpisode = episode
        if parts.first == "anilist", parts.count >= 2, Int(parts[1]) != nil {
            anilist = parts[1]
        } else if !simklClientID.isEmpty {
            let source = IDParser.imdb(from: identity.itemID) != nil ? "imdb" : parts.first ?? ""
            let value = source == "imdb" ? IDParser.imdb(from: identity.itemID) ?? "" : parts.dropFirst().first ?? ""
            guard ["imdb", "mal", "kitsu"].contains(source), !value.isEmpty else { return [] }
            let url = try SourceHTTP.endpoint("https://api.simkl.com", path: "/search/id",
                query: [source: value, "client_id": simklClientID])
            let data = try await SourceHTTP.data(HTTP.request(url: url))
            let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
            guard let match = rows.first(where: { $0["type"] as? String == "anime" }),
                  let ids = match["ids"] as? [String: Any], let id = number(ids["simkl"]) else { return [] }
            var simkl = id
            var details = try await anime(simkl, clientID: simklClientID, extended: "full_anime_seasons")
            if let season = identity.season,
               let mapped = (details["mapped_tvdb_seasons"] as? [[String: Any]])?.first(where: { ($0["tvdb_season"] as? Int) == season }),
               let sibling = number(mapped["simkl_id"]) { simkl = sibling }
            details = try await anime(simkl, clientID: simklClientID, extended: "full")
            anilist = number((details["ids"] as? [String: Any])?["anilist"])
            if source == "imdb" {
                let mappingURL = try SourceHTTP.endpoint("https://api.simkl.com", path: "/anime/episodes/\(simkl)",
                    query: ["client_id": simklClientID])
                let data = try await SourceHTTP.data(HTTP.request(url: mappingURL))
                let episodes = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
                guard let mapped = episodes.first(where: { row in
                    guard let tvdb = row["tvdb"] as? [String: Any] else { return false }
                    return tvdb["season"] as? Int == identity.season && tvdb["episode"] as? Int == episode
                }), let mappedEpisode = mapped["episode"] as? Int else { return [] }
                localEpisode = mappedEpisode
            }
        }
        guard let anilist, Int(anilist) != nil else { return [] }
        let shows = try await query("{ findShowsByExternalId(service: ANILIST, serviceId: \"\(anilist)\") { id } }", clientID: clientID)
        for show in (shows["findShowsByExternalId"] as? [[String: Any]] ?? []).prefix(5) {
            guard let id = show["id"] as? String, UUID(uuidString: id) != nil else { continue }
            let data = try await query("{ findEpisodesByShowId(showId: \"\(id)\") { number timestamps { at type { name } } } }", clientID: clientID)
            let episodes = data["findEpisodesByShowId"] as? [[String: Any]] ?? []
            guard let row = episodes.first(where: { number($0["number"]).flatMap(Int.init) == localEpisode }) else { continue }
            let timestamps = (row["timestamps"] as? [[String: Any]] ?? []).sorted { ($0["at"] as? Double ?? 0) < ($1["at"] as? Double ?? 0) }
            return timestamps.enumerated().compactMap { index, value in
                guard index + 1 < timestamps.count, let start = value["at"] as? Double,
                      let end = timestamps[index + 1]["at"] as? Double,
                      let name = (value["type"] as? [String: Any])?["name"] as? String else { return nil }
                let kind: String
                switch name.lowercased() {
                case "intro", "new intro": kind = "intro"
                case "credits": kind = "outro"
                case "recap": kind = "recap"
                default: return nil
                }
                let segment = SkipSegment(start: start, end: end, kind: kind, provider: "AnimeSkip")
                return segment.isValid ? segment : nil
            }
        }
        return []
    }

    private static func number(_ value: Any?) -> String? {
        (value as? String) ?? (value as? NSNumber)?.stringValue
    }

    private static func anime(_ id: String, clientID: String, extended: String) async throws -> [String: Any] {
        let url = try SourceHTTP.endpoint("https://api.simkl.com", path: "/anime/\(id)",
            query: ["client_id": clientID, "extended": extended])
        return try await SourceHTTP.json(HTTP.request(url: url))
    }

    private static func query(_ query: String, clientID: String) async throws -> [String: Any] {
        var request = HTTP.request(url: URL(string: "https://api.anime-skip.com/graphql")!, method: "POST")
        request.setValue(clientID, forHTTPHeaderField: "X-Client-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["query": query])
        let root = try await SourceHTTP.json(request)
        guard root["errors"] == nil, let data = root["data"] as? [String: Any] else { throw SourceServiceError.invalidResponse }
        return data
    }
}
