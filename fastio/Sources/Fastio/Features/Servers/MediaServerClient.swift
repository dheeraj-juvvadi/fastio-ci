import Foundation

enum MediaServerClient {
    static func request(_ connection: MediaServerConnection, token: String?, path: String,
                        query: [String: String] = [:], body: [String: String]? = nil) throws -> URLRequest {
        var base = connection.address
        if connection.provider == .emby, !base.lowercased().hasSuffix("/emby") { base += "/emby" }
        var request = HTTP.request(url: try SourceHTTP.endpoint(base, path: path, query: query))
        let safeToken = token?.filter { $0 != "\"" && $0 != "\r" && $0 != "\n" } ?? ""
        if connection.provider == .plex {
            request.setValue(safeToken, forHTTPHeaderField: "X-Plex-Token")
            request.setValue("fastio", forHTTPHeaderField: "X-Plex-Client-Identifier")
        } else {
            let value = "MediaBrowser Client=\"fastio\", Device=\"macOS\", DeviceId=\"fastio\", Version=\"0.1\""
                + (safeToken.isEmpty ? "" : ", Token=\"\(safeToken)\"")
            request.setValue(value, forHTTPHeaderField: connection.provider == .emby ? "X-Emby-Authorization" : "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        return request
    }

    static func connect(provider: MediaServerProvider, address: String, username: String,
                        secret: String) async throws -> (MediaServerConnection, String) {
        guard provider != .silo else { throw SourceServiceError.unsupported("Select a Silo profile to connect.") }
        let base = try SourceHTTP.address(address).absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var connection = MediaServerConnection(provider: provider, address: base, userID: "", name: provider.rawValue)
        let token: String
        if provider == .plex {
            guard !secret.isEmpty else { throw SourceServiceError.authentication }
            let response = try await SourceHTTP.json(request(connection, token: secret, path: "/"))
            guard let container = response["MediaContainer"] as? [String: Any] else { throw SourceServiceError.invalidResponse }
            connection.name = container["friendlyName"] as? String ?? "Plex"
            token = secret
        } else {
            let info = try await SourceHTTP.json(request(connection, token: nil, path: "/System/Info/Public"))
            let response = try await SourceHTTP.json(request(connection, token: nil, path: "/Users/AuthenticateByName",
                                                             body: ["Username": username, "Pw": secret]))
            guard let access = response["AccessToken"] as? String, !access.isEmpty,
                  let user = response["User"] as? [String: Any], let id = user["Id"] as? String else {
                throw SourceServiceError.authentication
            }
            connection = MediaServerConnection(provider: provider, address: base, userID: id,
                                                name: info["ServerName"] as? String ?? provider.rawValue)
            token = access
        }
        connection.libraries = try await libraries(connection, token: token)
        return (connection, token)
    }

    static func libraries(_ connection: MediaServerConnection, token: String) async throws -> [MediaServerLibrary] {
        if connection.provider == .silo { return try await SiloAuthorization.shared.client(connection, token: token).libraries() }
        if connection.provider == .plex {
            let response = try await SourceHTTP.json(request(connection, token: token, path: "/library/sections"))
            let container = response["MediaContainer"] as? [String: Any] ?? [:]
            guard let rows = container["Directory"] as? [[String: Any]] else { throw SourceServiceError.invalidResponse }
            return rows.compactMap { row in
                guard let id = row["key"] as? String, let type = row["type"] as? String,
                      ["movie", "show"].contains(type) else { return nil }
                return MediaServerLibrary(id: id, name: row["title"] as? String ?? "Library", type: type == "show" ? "series" : "movie")
            }
        }
        let path = connection.provider == .jellyfin ? "/UserViews" : "/Users/\(connection.userID)/Views"
        let object = try await SourceHTTP.json(request(connection, token: token, path: path, query: ["userId": connection.userID]))
        guard let rows = object["Items"] as? [[String: Any]] else { throw SourceServiceError.invalidResponse }
        return rows.compactMap { row in
            guard let id = row["Id"] as? String else { return nil }
            let kind = row["CollectionType"] as? String ?? "mixed"
            guard ["movies", "tvshows", "mixed", ""].contains(kind) else { return nil }
            return MediaServerLibrary(id: id, name: row["Name"] as? String ?? "Library",
                                      type: kind == "movies" ? "movie" : kind == "tvshows" ? "series" : "mixed")
        }
    }
}
