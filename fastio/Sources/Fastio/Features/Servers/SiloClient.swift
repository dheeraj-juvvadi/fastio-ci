import Foundation

struct SiloSelection: Hashable, Sendable {
    let connectionID: UUID
    let itemID: String
    let fileID: String
}

struct SiloProfile: Hashable, Identifiable {
    let id: String
    let name: String
    let locked: Bool
}

struct SiloCredential: Codable, Sendable {
    var access: String
    var refresh: String
    var expiry: Date
    var profile: String?
    var profileToken: String?

    var headers: [String: String] {
        var result = ["Authorization": "Bearer \(access)"]
        result["X-Profile-Id"] = profile
        result["X-Profile-Token"] = profileToken
        return result
    }

    func encode() throws -> String { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
}

struct SiloSignIn {
    let base: String
    let name: String
    let user: String
    let credential: SiloCredential
    let profiles: [SiloProfile]
}

/// The catalog holds opaque content IDs and display metadata. Credentials stay in
/// Keychain; playback plans are requested only after the user selects a version.
struct SiloClient {
    typealias Object = [String: Any]
    let connection: MediaServerConnection
    let credential: SiloCredential

    init(connection: MediaServerConnection, token: String) throws {
        self.connection = connection
        credential = try JSONDecoder().decode(SiloCredential.self, from: Data(token.utf8))
    }

    static func json(_ base: String, _ path: String, query: [String: String] = [:],
                     headers: [String: String] = [:], body: Object? = nil, method: String? = nil) async throws -> Object {
        var request = HTTP.request(url: try SourceHTTP.endpoint(base, path: "/api/v2/" + path, query: query))
        for (name, value) in headers {
            guard !value.contains("\r"), !value.contains("\n") else { throw SourceServiceError.invalidResponse }
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body {
            request.httpMethod = method ?? "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data = try await SourceHTTP.data(request)
        if data.isEmpty { return [:] }
        guard let result = try JSONSerialization.jsonObject(with: data) as? Object else { throw SourceServiceError.invalidResponse }
        return result
    }

    static func segment(_ raw: String) throws -> String {
        guard !raw.isEmpty, raw != ".", raw != "..", raw.utf8.count <= 512,
              raw.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?#%").union(.controlCharacters)) == nil else {
            throw SourceServiceError.invalidResponse
        }
        return raw
    }

    static func checkedAddress(_ address: String) async throws -> String {
        let base = try SourceHTTP.address(address).absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let info = try await json(base, "system/info")
        guard info["api_major"] as? Int == 2 else {
            throw SourceServiceError.unsupported("This address did not return a Silo v2 server.")
        }
        return base
    }

    struct Pairing {
        let base: String
        let deviceCode: String
        let userCode: String
        let verification: URL
        let expiry: Date
        let interval: Double
    }

    static func startCode(address: String) async throws -> Pairing {
        let base = try await checkedAddress(address)
        let row = try await json(base, "auth/device/start", body: ["device_name":"Fastio on macOS","device_platform":"macos"])
        guard let device = row["device_code"] as? String, !device.isEmpty,
              let code = row["user_code"] as? String, !code.isEmpty,
              let raw = row["verification_uri_complete"] as? String ?? row["verification_uri"] as? String,
              let link = URL(string: raw), link.host != nil, link.user == nil, link.password == nil,
              link.scheme == "https" || ((try? mediaURL(raw, base: base)) != nil && link.scheme == "http") else {
            throw SourceServiceError.invalidResponse
        }
        return Pairing(base: base, deviceCode: device, userCode: code, verification: link,
                       expiry: Date().addingTimeInterval(max(1, row["expires_in"] as? Double ?? 900)),
                       interval: max(1, row["interval"] as? Double ?? 3))
    }

    static func poll(_ code: Pairing, wait: (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) async throws -> SiloSignIn {
        var interval = code.interval
        while Date() < code.expiry {
            try await wait(min(interval, max(0, code.expiry.timeIntervalSinceNow)))
            try Task.checkCancellation()
            guard Date() < code.expiry else { break }
            let row = try await json(code.base, "auth/device/poll", body: ["device_code":code.deviceCode])
            switch row["status"] as? String {
            case "approved":
                guard let tokens = row["tokens"] as? Object else { throw SourceServiceError.authentication }
                return try await signIn(base: code.base, tokens: tokens)
            case "pending":
                interval = max(code.interval, row["poll_after"] as? Double ?? code.interval)
            case "denied", "canceled", "consumed", "expired":
                throw SourceServiceError.unsupported("This Silo sign-in code is no longer active. Request a new code.")
            default: throw SourceServiceError.invalidResponse
            }
        }
        throw SourceServiceError.unsupported("The Silo sign-in code expired. Request a new code.")
    }

    static func cancel(_ code: Pairing) async {
        _ = try? await json(code.base, "auth/device/cancel", body: ["device_code":code.deviceCode])
    }

    static func login(address: String, username: String, password: String) async throws -> SiloSignIn {
        let base = try await checkedAddress(address)
        let methods = try await json(base, "auth/providers")
        guard methods["password_login"] as? Bool == true || (methods["items"] as? [Object])?.contains(where: { $0["mode"] as? String == "credentials" }) == true else {
            throw SourceServiceError.unsupported("This Silo server requires device-code sign-in.")
        }
        let reply = try await json(base, "auth/login", body: ["username": username.trimmingCharacters(in: .whitespacesAndNewlines), "password": password])
        return try await signIn(base: base, tokens: reply)
    }

    static func signIn(base: String, tokens: Object) async throws -> SiloSignIn {
        guard let access = tokens["access_token"] as? String, !access.isEmpty,
              let refresh = tokens["refresh_token"] as? String, !refresh.isEmpty,
              let account = tokens["user"] as? Object, let user = account["id"] as? String, !user.isEmpty else { throw SourceServiceError.authentication }
        let credential = SiloCredential(access: access, refresh: refresh,
            expiry: Date().addingTimeInterval(tokens["expires_in"] as? Double ?? 0), profile: nil, profileToken: nil)
        do {
            guard account["password_change_required"] as? Bool != true else {
                throw SourceServiceError.unsupported("Change your temporary password in Silo, then sign in again.")
            }
            let response = try await json(base, "profiles", headers: credential.headers)
            guard let rows = response["items"] as? [Object] else { throw SourceServiceError.invalidResponse }
            let profiles = rows.compactMap { row -> SiloProfile? in
                guard let id = row["id"] as? String, !id.isEmpty else { return nil }
                return SiloProfile(id: id, name: row["name"] as? String ?? id, locked: row["has_pin"] as? Bool == true)
            }
            guard !profiles.isEmpty else { throw SourceServiceError.unsupported("This Silo account has no selectable profiles.") }
            return .init(base: base, name: URL(string: base)?.host ?? "Silo", user: user, credential: credential, profiles: profiles)
        } catch {
            await logout(base: base, access: access)
            throw error
        }
    }

    static func logout(base: String, access: String) async {
        _ = try? await json(base, "auth/logout", headers: ["Authorization":"Bearer " + access], body: [:])
    }

    static func abandon(_ session: SiloSignIn) async {
        await logout(base: session.base, access: session.credential.access)
    }

    static func finish(_ signIn: SiloSignIn, profile: SiloProfile, pin: String) async throws -> (MediaServerConnection, String) {
        guard signIn.profiles.contains(profile) else { throw SourceServiceError.authentication }
        var auth = signIn.credential
        if profile.locked {
            guard !pin.isEmpty else { throw SourceServiceError.authentication }
            let verified = try await json(signIn.base, "profiles/\(try segment(profile.id))/verify-pin",
                                          headers: auth.headers, body: ["pin": pin])
            guard verified["valid"] as? Bool == true, let token = verified["profile_token"] as? String, !token.isEmpty else {
                throw SourceServiceError.unsupported("Incorrect Silo profile PIN.")
            }
            auth.profileToken = token
        }
        auth.profile = profile.id
        var result = MediaServerConnection(provider: .silo, address: signIn.base, userID: "\(signIn.user)/\(profile.id)",
                                           name: "\(signIn.name) · \(profile.name)")
        let token = try auth.encode()
        result.libraries = try await SiloClient(connection: result, token: token).libraries()
        return (result, token)
    }

    var deviceHeaders: [String: String] {
        credential.headers.merging(["X-Device-ID":connection.id.uuidString, "X-Silo-Device-Id":connection.id.uuidString,
                                    "X-Client-Name":"Fastio", "X-Client-Version": AppVersion.display]) { old, _ in old }
    }

    func get(_ path: String, query: [String: String] = [:]) async throws -> Object {
        try await Self.json(connection.address, path, query: query, headers: deviceHeaders)
    }

    func libraries() async throws -> [MediaServerLibrary] {
        let result = try await get("user/libraries")
        guard let rows = result["items"] as? [Object] else { throw SourceServiceError.invalidResponse }
        return rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            let type: String
            switch row["type"] as? String {
            case "movies", "movie": type = "movie"
            case "tv", "series", "shows", "tvshows": type = "series"
            case "video", "mixed": type = "mixed"
            default: return nil
            }
            return MediaServerLibrary(id: id, name: row["name"] as? String ?? id, type: type)
        }
    }

    /// Signed artwork expires and may expose a viewing grant on disk. Cache
    /// only ordinary same-origin asset paths; addon metadata can still fill gaps.
    func artwork(_ raw: Any?) -> String? {
        guard let raw = raw as? String, let url = try? Self.mediaURL(raw, base: connection.address),
              url.query == nil, url.fragment == nil else { return nil }
        return url.absoluteString
    }

    func sync() async throws -> MediaServerCache {
        var cache = MediaServerCache()
        var index: [String: Int] = [:]
        for library in connection.libraries where library.selected {
            let key = "server:\(connection.id):\(library.id)"
            cache.snapshot.lists.append(.init(id: key, title: "\(connection.name) · \(library.name)"))
            var query = ["source":"query", "library_id":library.id, "limit":"200", "sort":"-added_at", "image_size":"medium"]
            if library.type != "mixed" { query["type"] = library.type }
            var seen = Set<String>()
            while true {
                try Task.checkCancellation()
                let page = try await get("catalog", query: query)
                guard let rows = page["items"] as? [Object] else { throw SourceServiceError.invalidResponse }
                for row in rows {
                    guard let remote = row["content_id"] as? String, let type = row["type"] as? String,
                          ["movie","series"].contains(type), let title = row["title"] as? String else { continue }
                    let imdb = (row["imdb_id"] as? String).flatMap(IDParser.imdb(from:))
                    let tmdb = (row["tmdb_id"] as? String).flatMap(Int.init) ?? row["tmdb_id"] as? Int
                    let item = LibraryItem(id: imdb ?? tmdb.map { "tmdb:\($0)" } ?? "srv1:\(connection.id):\(remote)",
                        type: type, name: title, poster: artwork(row["poster_url"]), banner: artwork(row["backdrop_url"]),
                        logo: artwork(row["logo_url"]), description: row["overview"] as? String,
                        releaseInfo: (row["year"] as? Int).map(String.init), rating: row["rating_imdb"] as? Double,
                        genres: row["genres"] as? [String] ?? [], listKeys: [key])
                    if let i = index[item.displayKey] { cache.snapshot.items[i].listKeys.insert(key) }
                    else {
                        index[item.displayKey] = cache.snapshot.items.count
                        cache.snapshot.items.append(item)
                    }
                    cache.references.append(.init(mediaKey: item.displayKey, itemID: remote, listKey: key))
                    if (row["user_state"] as? Object)?["played"] as? Bool == true { cache.snapshot.watchedKeys.insert(item.displayKey) }
                }
                let paging = page["page"] as? Object
                guard paging?["has_more"] as? Bool == true else { break }
                guard let next = paging?["next_cursor"] as? String, !next.isEmpty, seen.count < 100, seen.insert(next).inserted else {
                    throw SourceServiceError.unsupported("Silo returned a repeated or unsupported library page.")
                }
                query["cursor"] = next
            }
        }
        cache.snapshot.fetchedAt = Date()
        return cache
    }

    func episodes(series: String, season: Int) async throws -> [Object] {
        let root = try await get("catalog/series/\(try Self.segment(series))/seasons/\(season)/episodes", query: ["image_size":"small"])
        guard let rows = root["items"] as? [Object] else { throw SourceServiceError.invalidResponse }
        return rows
    }

    func metadata(_ item: MediaItem, remoteID: String) async throws -> MediaItem {
        let root = try await get("catalog/series/\(try Self.segment(remoteID))/seasons", query: ["include_artwork":"false"])
        guard let rows = root["items"] as? [Object] else { throw SourceServiceError.invalidResponse }
        var copy = item, videos: [Video] = []
        for season in Set(rows.compactMap { $0["season_number"] as? Int }).sorted() {
            try Task.checkCancellation()
            videos += try await episodes(series: remoteID, season: season).compactMap { row in
                guard let number = row["episode_number"] as? Int else { return nil }
                return Video(id: "\(item.id):\(season):\(number)", title: row["title"] as? String, season: season,
                             episode: number, released: row["air_date"] as? String, thumbnail: artwork(row["still_url"]), overview: row["overview"] as? String)
            }
        }
        copy.videos = videos
        return copy
    }

    func candidates(_ remoteID: String, video: Video?) async throws -> [ScoredStream] {
        var itemID = remoteID
        if let season = video?.season, let number = video?.episode {
            let list = try await episodes(series: remoteID, season: season)
            guard let id = list.first(where: { $0["episode_number"] as? Int == number })?["content_id"] as? String else { return [] }
            itemID = id
        }
        let result = try await get("watch/\(try Self.segment(itemID))")
        guard let versions = result["versions"] as? [Object] else { throw SourceServiceError.invalidResponse }
        return versions.compactMap { row in
            guard let id = row["file_id"] as? String, !id.isEmpty else { return nil }
            var hints = BehaviorHints()
            hints.videoSize = row["file_size"] as? Int64
            let label = [row["resolution"], row["codec_video"], row["codec_audio"]].compactMap { $0 as? String }.joined(separator: " · ")
            var stream = Stream(name: connection.name, title: label.isEmpty ? "Original" : label, behaviorHints: hints)
            stream.siloSelection = SiloSelection(connectionID: connection.id, itemID: itemID, fileID: id)
            return ScoredStream(stream: stream, addonName: connection.name, addonLogo: nil,
                                addonID: connection.id, sourceOrder: 4_000_000, providerKind: .server)
        }
    }
}

/// A token rotation belongs to one saved connection. Parallel catalog/playback
/// calls share it; removing the server while it runs cannot recreate its secret.
@MainActor
final class SiloAuthorization {
    static let shared = SiloAuthorization()
    private var pending: [UUID: Task<String, Error>] = [:]
    private let read: (String) -> String?
    private let save: (String, String) throws -> Void

    init(read: @escaping (String) -> String? = SourceCredentialVault.read,
         save: @escaping (String, String) throws -> Void = SourceCredentialVault.save) {
        self.read = read
        self.save = save
    }

    func client(_ connection: MediaServerConnection, token: String) async throws -> SiloClient {
        let current = try SiloClient(connection: connection, token: token)
        if current.credential.expiry.timeIntervalSinceNow > 60 { return current }
        if let task = pending[connection.id] {
            return try SiloClient(connection: connection, token: await task.value)
        }
        let task = Task { @MainActor in
            guard let saved = self.read(connection.id.uuidString) else { throw SourceServiceError.authentication }
            let stored = try SiloClient(connection: connection, token: saved)
            if stored.credential.expiry.timeIntervalSinceNow > 60 { return saved }
            var auth = stored.credential
            let reply = try await SiloClient.json(connection.address, "auth/refresh", body: ["refresh_token":auth.refresh])
            guard let access = reply["access_token"] as? String, !access.isEmpty else { throw SourceServiceError.authentication }
            auth.access = access
            if let refresh = reply["refresh_token"] as? String, !refresh.isEmpty { auth.refresh = refresh }
            auth.expiry = Date().addingTimeInterval(reply["expires_in"] as? Double ?? 0)
            guard self.read(connection.id.uuidString) == saved else { throw SourceServiceError.authentication }
            let value = try auth.encode()
            try self.save(value, connection.id.uuidString)
            return value
        }
        pending[connection.id] = task
        defer { pending[connection.id] = nil }
        return try SiloClient(connection: connection, token: await task.value)
    }
}
