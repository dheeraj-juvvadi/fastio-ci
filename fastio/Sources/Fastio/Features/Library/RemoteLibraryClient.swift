import Foundation

@MainActor enum RemoteLibraryClient {
    static func fetch(_ source: LibrarySource) async throws -> RemoteLibrarySnapshot {
        switch source {
        case .trakt: return try await trakt()
        case .simkl: return try await simkl()
        case .mdblist: return try await mdblist()
        default: throw TrackingError.invalidResponse("This library source is not available yet.")
        }
    }

    static func checked(_ response: TrackingHTTPResponse) throws -> TrackingHTTPResponse {
        try Task.checkCancellation()
        guard response.isSuccess else {
            throw TrackingError.invalidResponse("Library request failed (HTTP \(response.status)).")
        }
        return response
    }

    static func rows(_ response: TrackingHTTPResponse) throws -> [[String: Any]] {
        if let rows = try? response.jsonArray() { return rows }
        let object = try response.jsonObject()
        if let items = object["items"] as? [[String: Any]] { return items }
        var rows: [[String: Any]] = []
        for (key, type) in [("movies", "movie"), ("shows", "series"), ("anime", "series")] {
            rows += (object[key] as? [[String: Any]] ?? []).map { row in
                var result = row
                result["type"] = type
                return result
            }
        }
        guard !rows.isEmpty || object.keys.contains(where: { ["movies", "shows", "anime"].contains($0) }) else {
            throw TrackingError.invalidResponse("Unrecognized library response.")
        }
        return rows
    }

    static func normalized(_ row: [String: Any], listID: String, defaultType: String? = nil) -> LibraryItem? {
        let media = (row["movie"] ?? row["show"] ?? row["anime"]) as? [String: Any] ?? row
        let ids = media["ids"] as? [String: Any] ?? [:]
        let type = row["movie"] != nil ? "movie" : row["show"] != nil || row["anime"] != nil ? "series"
            : ((row["type"] as? String) ?? (row["mediatype"] as? String) ?? defaultType ?? "movie")
        guard ["movie", "show", "tv", "anime", "series"].contains(type) else { return nil }
        let imdb = (ids["imdb"] ?? media["imdb_id"]) as? String
        let tmdb = (ids["tmdb"] as? NSNumber)?.stringValue
            ?? (media["imdb_id"] != nil || media["mediatype"] != nil ? (media["id"] as? NSNumber)?.stringValue : nil)
        let id = imdb.flatMap { $0.hasPrefix("tt") ? $0 : nil } ?? tmdb.map { "tmdb:\($0)" }
        guard let id, let title = (media["title"] ?? media["name"]) as? String else { return nil }
        let added = (row["listed_at"] ?? row["collected_at"] ?? row["added_to_watchlist_at"]) as? String
        let timestamp = homeReleaseDate(added) ?? Date(timeIntervalSince1970: 0)
        let genres = media["genres"] as? [String] ?? []
        return LibraryItem(id: id, type: ["show", "tv", "anime", "series"].contains(type) ? "series" : "movie",
                           name: title, poster: media["poster"] as? String,
                           description: (media["overview"] ?? media["description"]) as? String,
                           releaseInfo: ((media["year"] ?? media["release_year"]) as? NSNumber)?.stringValue,
                           rating: media["rating"] as? Double, genres: genres, listKeys: [listID], savedAt: timestamp)
    }

    static func merge(_ item: LibraryItem, into snapshot: inout RemoteLibrarySnapshot) {
        if let index = snapshot.items.firstIndex(where: { $0.displayKey == item.displayKey }) {
            snapshot.items[index].listKeys.formUnion(item.listKeys)
            snapshot.items[index].savedAt = max(snapshot.items[index].savedAt, item.savedAt)
        } else { snapshot.items.append(item) }
    }

    static func traktPages(_ path: String) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        for page in 1...50 {
            try Task.checkCancellation()
            let response = try checked(await TraktClient.shared.authorizedRequest(
                path: path, query: ["extended": "full", "page": String(page), "limit": "100"]))
            let pageRows = try response.jsonArray()
            all += pageRows
            let count = response.headers.first { $0.key.lowercased() == "x-pagination-page-count" }.flatMap { Int($0.value) }
            if page >= (count ?? page) || pageRows.isEmpty { return all }
        }
        throw TrackingError.invalidResponse("This library exceeds the current 5,000-item limit per list.")
    }

    static func trakt() async throws -> RemoteLibrarySnapshot {
        var snapshot = RemoteLibrarySnapshot()
        for (name, path) in [("Watchlist", "/sync/watchlist"), ("Collection", "/sync/collection")] {
            let listID = "trakt:\(name.lowercased())"
            snapshot.lists.append(RemoteLibraryList(id: listID, title: name, privacy: "Private account list"))
            for type in ["movies", "shows"] {
                for row in try await traktPages("\(path)/\(type)") {
                    if let item = normalized(row, listID: listID) { merge(item, into: &snapshot) }
                }
            }
        }
        let lists = try await traktPages("/users/me/lists")
        guard lists.count <= 50 else { throw TrackingError.invalidResponse("This account exceeds the current 50-list limit.") }
        for list in lists {
            guard let ids = list["ids"] as? [String: Any], let id = ids["trakt"] as? Int else { continue }
            let listID = "trakt:list:\(id)"
            snapshot.lists.append(RemoteLibraryList(id: listID, title: list["name"] as? String ?? "List \(id)",
                                                    description: list["description"] as? String, privacy: list["privacy"] as? String))
            for row in try await traktPages("/users/me/lists/\(id)/items") {
                if let item = normalized(row, listID: listID) { merge(item, into: &snapshot) }
            }
        }
        for record in try await TraktClient.shared.pullWatched() {
            let type = record.season != nil ? "series" : record.contentType
            snapshot.watchedKeys.insert("\(type):\(record.contentId)")
        }
        return snapshot
    }
}
