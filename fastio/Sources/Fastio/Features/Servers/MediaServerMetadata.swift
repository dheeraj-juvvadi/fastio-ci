import Foundation

extension MediaServerClient {
    /// Episode IDs keep the catalog identity so progress and stream lookup agree.
    static func metadata(_ item: MediaItem, connection: MediaServerConnection,
                         remoteID: String, token: String) async throws -> MediaItem {
        guard item.type == .series || item.type == .tv else { return item }
        if connection.provider == .silo { return try await SiloAuthorization.shared.client(connection, token: token).metadata(item, remoteID: remoteID) }
        var result = item
        var videos: [Video] = []
        var offset = 0
        for _ in 0..<100 {
            try Task.checkCancellation()
            let plex = connection.provider == .plex
            let path = plex ? "/library/metadata/\(remoteID)/allLeaves" : "/Shows/\(remoteID)/Episodes"
            let query = plex
                ? ["X-Plex-Container-Start": String(offset), "X-Plex-Container-Size": "200"]
                : ["userId": connection.userID, "StartIndex": String(offset), "Limit": "200",
                   "Fields": "Overview,PremiereDate", "SortBy": "ParentIndexNumber,IndexNumber"]
            let root = try await SourceHTTP.json(request(connection, token: token, path: path, query: query))
            let container = plex ? root["MediaContainer"] as? [String: Any] ?? [:] : root
            guard let rows = container[plex ? "Metadata" : "Items"] as? [[String: Any]] else {
                throw SourceServiceError.invalidResponse
            }
            videos += rows.compactMap { row in
                guard let season = row[plex ? "parentIndex" : "ParentIndexNumber"] as? Int,
                      let episode = row[plex ? "index" : "IndexNumber"] as? Int else { return nil }
                return Video(id: "\(item.id):\(season):\(episode)",
                             title: row[plex ? "title" : "Name"] as? String,
                             season: season, episode: episode,
                             released: row[plex ? "originallyAvailableAt" : "PremiereDate"] as? String,
                             overview: row[plex ? "summary" : "Overview"] as? String)
            }
            offset += rows.count
            let total = container[plex ? "totalSize" : "TotalRecordCount"] as? Int
            if rows.isEmpty || offset >= (total ?? Int.max) || (total == nil && rows.count < 200) {
                var seen: Set<String> = []
                result.videos = videos.filter { seen.insert($0.id).inserted }.sorted {
                    ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0)
                }
                return result
            }
        }
        throw SourceServiceError.unsupported("This series exceeds the 20,000-episode limit.")
    }
}
