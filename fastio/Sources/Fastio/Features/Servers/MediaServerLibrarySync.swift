import Foundation

extension MediaServerClient {
    static func sync(_ connection: MediaServerConnection, token: String) async throws -> MediaServerCache {
        if connection.provider == .silo { return try await SiloAuthorization.shared.client(connection, token: token).sync() }
        return try await assemble(connection) { library, offset in
            try await page(connection, token: token, library: library, offset: offset)
        }
    }

    static func assemble(_ connection: MediaServerConnection,
                         fetch: (MediaServerLibrary, Int) async throws -> ([[String: Any]], Int?)) async throws -> MediaServerCache {
        var cache = MediaServerCache()
        var itemIndices: [String: Int] = [:]
        for library in connection.libraries where library.selected {
            let listID = "server:\(connection.id):\(library.id)"
            cache.snapshot.lists.append(RemoteLibraryList(id: listID, title: "\(connection.name) · \(library.name)"))
            var libraryIDs = Set<String>()
            var offset = 0
            var finished = false
            for _ in 0..<100 {
                try Task.checkCancellation()
                let (rows, total) = try await fetch(library, offset)
                let before = libraryIDs.count
                for row in rows {
                    guard let mapped = map(row, connection: connection, listID: listID) else { continue }
                    libraryIDs.insert(mapped.1)
                    if let index = itemIndices[mapped.0.displayKey] {
                        cache.snapshot.items[index].listKeys.insert(listID)
                    } else {
                        itemIndices[mapped.0.displayKey] = cache.snapshot.items.count
                        cache.snapshot.items.append(mapped.0)
                    }
                    cache.references.append(MediaServerReference(mediaKey: mapped.0.displayKey, itemID: mapped.1, listKey: listID))
                    if mapped.2 { cache.snapshot.watchedKeys.insert(mapped.0.displayKey) }
                }
                offset += rows.count
                if rows.isEmpty || offset >= (total ?? Int.max) || (total == nil && rows.count < 200) {
                    finished = true; break
                }
                if libraryIDs.count == before && offset > 200 {
                    throw SourceServiceError.unsupported("The server repeated a library page. Refresh its index and retry.")
                }
            }
            guard finished else { throw SourceServiceError.unsupported("This library exceeds the 20,000-title sync limit.") }
        }
        return cache
    }

    private static func page(_ connection: MediaServerConnection, token: String,
                             library: MediaServerLibrary, offset: Int) async throws -> ([[String: Any]], Int?) {
        if connection.provider == .plex {
            let query = ["X-Plex-Container-Start": String(offset), "X-Plex-Container-Size": "200", "includeGuids": "1"]
            let root = try await SourceHTTP.json(request(connection, token: token, path: "/library/sections/\(library.id)/all", query: query))
            guard let container = root["MediaContainer"] as? [String: Any] else { throw SourceServiceError.invalidResponse }
            return (container["Metadata"] as? [[String: Any]] ?? [], container["totalSize"] as? Int)
        }
        let path = connection.provider == .jellyfin ? "/Items" : "/Users/\(connection.userID)/Items"
        let query = ["userId": connection.userID, "ParentId": library.id, "Recursive": "true",
            "IncludeItemTypes": "Movie,Series", "StartIndex": String(offset), "Limit": "200",
            "Fields": "ProviderIds,Overview,Genres,DateCreated", "EnableUserData": "true", "SortBy": "SortName"]
        let object = try await SourceHTTP.json(request(connection, token: token, path: path, query: query))
        guard let rows = object["Items"] as? [[String: Any]] else { throw SourceServiceError.invalidResponse }
        return (rows, object["TotalRecordCount"] as? Int)
    }

    private static func map(_ row: [String: Any], connection: MediaServerConnection,
                            listID: String) -> (LibraryItem, String, Bool)? {
        let plex = connection.provider == .plex
        guard let remoteID = row[plex ? "ratingKey" : "Id"] as? String,
              let name = row[plex ? "title" : "Name"] as? String else { return nil }
        let rawType = row[plex ? "type" : "Type"] as? String ?? "Movie"
        let type = ["series", "show"].contains(rawType.lowercased()) ? "series" : "movie"
        let ids = row["ProviderIds"] as? [String: String] ?? [:]
        let guids = (row["Guid"] as? [[String: String]] ?? []).compactMap { $0["id"] }
        let imdb = ids["Imdb"] ?? guids.first { $0.hasPrefix("imdb://") }.map { String($0.dropFirst(7)) }
        let tmdb = ids["Tmdb"] ?? guids.first { $0.hasPrefix("tmdb://") }.map { String($0.dropFirst(7)) }
        let id = imdb ?? tmdb.map { "tmdb:\($0)" } ?? "srv1:\(connection.id):\(remoteID)"
        let genres = plex ? (row["Genre"] as? [[String: String]] ?? []).compactMap { $0["tag"] } : row["Genres"] as? [String] ?? []
        let date = plex ? (row["addedAt"] as? Double).map(Date.init(timeIntervalSince1970:)) : homeReleaseDate(row["DateCreated"] as? String)
        let user = row["UserData"] as? [String: Any] ?? [:]
        let watched = plex ? (row["viewCount"] as? Int ?? 0) > 0 : user["Played"] as? Bool ?? false
        let item = LibraryItem(id: id, type: type, name: name,
            description: row[plex ? "summary" : "Overview"] as? String,
            releaseInfo: (row[plex ? "year" : "ProductionYear"] as? Int).map(String.init),
            rating: row[plex ? "rating" : "CommunityRating"] as? Double, genres: genres,
            listKeys: [listID], savedAt: date ?? .distantPast)
        return (item, remoteID, watched)
    }
}
