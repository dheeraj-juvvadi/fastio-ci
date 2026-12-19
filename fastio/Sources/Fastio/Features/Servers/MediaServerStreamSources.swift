import Foundation

@MainActor enum MediaServerStreamSources {
    static func load(item: MediaItem, video: Video?) async -> (streams: [ScoredStream], failures: [String]) {
        var streams: [ScoredStream] = []
        var failures: [String] = []
        for (connection, remoteID) in MediaServerStore.shared.matches(item) {
            do {
                guard let token = SourceCredentialVault.read(connection.id.uuidString) else { throw SourceServiceError.authentication }
                streams += try await MediaServerClient.streams(connection, token: token, itemID: remoteID, video: video)
            } catch { if !Task.isCancelled { failures.append(connection.name) } }
        }
        return (streams, failures)
    }
}

extension MediaServerClient {
    static func streams(_ connection: MediaServerConnection, token: String,
                        itemID: String, video: Video?) async throws -> [ScoredStream] {
        if connection.provider == .silo { return try await SiloAuthorization.shared.client(connection, token: token).candidates(itemID, video: video) }
        var id = itemID
        if let video, let season = video.season, let episode = video.episode {
            let path = connection.provider == .plex ? "/library/metadata/\(id)/allLeaves" : "/Shows/\(id)/Episodes"
            let root = try await SourceHTTP.json(request(connection, token: token, path: path,
                query: ["userId": connection.userID, "Season": String(season)]))
            let rows = connection.provider == .plex ? (root["MediaContainer"] as? [String: Any])?["Metadata"] as? [[String: Any]]
                : root["Items"] as? [[String: Any]]
            let match = rows?.first {
                ($0[connection.provider == .plex ? "parentIndex" : "ParentIndexNumber"] as? Int) == season &&
                ($0[connection.provider == .plex ? "index" : "IndexNumber"] as? Int) == episode
            }
            guard let found = match?[connection.provider == .plex ? "ratingKey" : "Id"] as? String else { return [] }
            id = found
        }
        if connection.provider == .plex {
            let root = try await SourceHTTP.json(request(connection, token: token, path: "/library/metadata/\(id)"))
            let rows = (root["MediaContainer"] as? [String: Any])?["Metadata"] as? [[String: Any]] ?? []
            let media = rows.flatMap { $0["Media"] as? [[String: Any]] ?? [] }
            return try media.flatMap { version in
                try (version["Part"] as? [[String: Any]] ?? []).compactMap { part in
                    guard let key = part["key"] as? String else { return nil }
                    let req = try request(connection, token: token, path: key)
                    var sheet: ScenePreviewSheet?
                    if (part["indexes"] as? String)?.split(separator: ",").contains("sd") == true,
                       let partID = part["id"] as? Int, partID >= 0,
                       let index = try? request(connection, token: token, path: "/library/parts/\(partID)/indexes/sd") {
                        sheet = .bif(index)
                    }
                    return stream(req, connection: connection, label: version["videoResolution"] as? String ?? "Original", sheet: sheet)
                }
            }
        }
        let path = connection.provider == .jellyfin ? "/Items/\(id)" : "/Users/\(connection.userID)/Items/\(id)"
        var fields = ["userId": connection.userID]
        if connection.provider == .jellyfin { fields["fields"] = "MediaSources,Trickplay" }
        let details = try await SourceHTTP.json(request(connection, token: token, path: path, query: fields))
        let sources = details["MediaSources"] as? [[String: Any]] ?? []
        return try sources.compactMap { source in
            guard let sourceID = source["Id"] as? String else { return nil }
            let req = try request(connection, token: token, path: "/Videos/\(id)/stream",
                                  query: ["Static": "true", "MediaSourceId": sourceID])
            var sheet: ScenePreviewSheet?
            if connection.provider == .jellyfin, let all = details["Trickplay"] as? [String: [String: [String: Any]]],
               let versions = all[sourceID] ?? all.first(where: { $0.key.caseInsensitiveCompare(sourceID) == .orderedSame })?.value,
               let grid = versions.values.compactMap(ScenePreviewSheet.Grid.init).min(by: { $0.width < $1.width }),
               let tiles = try? request(connection, token: token, path: "/Videos/\(id)/Trickplay",
                                        query: ["MediaSourceId": sourceID]) {
                sheet = .jellyfin(tiles, grid)
            }
            return stream(req, connection: connection, label: source["Name"] as? String ?? "Original", sheet: sheet)
        }
    }

    private static func stream(_ request: URLRequest, connection: MediaServerConnection, label: String,
                               sheet: ScenePreviewSheet?) -> ScoredStream {
        var hints = BehaviorHints()
        hints.proxyHeaders = BehaviorHints.ProxyHeaders(request: request.allHTTPHeaderFields)
        var media = Stream(url: request.url?.absoluteString, name: connection.name, title: label, behaviorHints: hints)
        media.serverScenePreview = sheet
        return ScoredStream(stream: media,
                            addonName: connection.name, addonLogo: nil, addonID: connection.id, sourceOrder: 4_000_000, providerKind: .server)
    }
}
