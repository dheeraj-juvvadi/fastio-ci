import Foundation

// MARK: - MDBList client
//
// Port of upstream `features/mdblist/` auth, sync and library paths:
//   • device-code OAuth (`POST /oauth/device-authorization/`, poll
//     `POST /oauth/token/` with `grant_type=urn:ietf:params:oauth:grant-type:device_code`)
//     plus the plain API-key mode (`?apikey=…`) the source also supports;
//   • lists (`/lists/user`, `/lists/{id}/items`, `/lists/user/add`),
//     watchlist (`/watchlist/items`, `/watchlist/items/add` …);
//   • watched sync (`/sync/watched`, `/sync/watched/remove`);
//   • scrobbling (`/scrobble/{start,pause,stop}`, `/scrobble/clear`).

public struct MdbListDeviceSession: Sendable, Equatable {
    public var userCode: String
    public var verificationURL: String
    public var verificationURLComplete: String
    public var expiresAt: Date
    public var intervalSeconds: Int
    public var nextPollAt: Date
}

public enum MdbListPollResult: Sendable {
    case pending
    case authorized
    case denied
    case expired
}

public final class MdbListClient: ObservableObject {
    public static let shared = MdbListClient()

    public static let apiBase = "https://api.mdblist.com"
    public static let deviceAuthorizationPath = "/oauth/device-authorization/"
    public static let tokenPath = "/oauth/token/"
    public static let revokePath = "/oauth/revoke_token/"
    public static let verificationBase = "https://mdblist.com/oauth/device/"

    private let store = TrackingCredentialStore.shared
    private let lock = NSLock()
    private var pendingDeviceCode: String?
    private var pendingSession: MdbListDeviceSession?

    private init() {}

    private var clientID: String { store.credentials.mdblistClientID }

    public var hasRequiredCredentials: Bool { !clientID.isEmpty }

    public var isAuthenticated: Bool { store.state(for: .mdblist).isAuthenticated }

    public var accountLabel: String? { store.state(for: .mdblist).accountLabel }

    public var apiKey: String? {
        let value = store.state(for: .mdblist).apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty ?? true) ? nil : value
    }

    public var isConnectedWithAPIKey: Bool { apiKey != nil }

    // MARK: API key

    public func setAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        store.update(.mdblist) { state in
            state.apiKey = trimmed.isEmpty ? nil : trimmed
            if !trimmed.isEmpty { state.enabled = true }
        }
    }

    public func disconnect() async {
        let profile = store.activeProfileID
        let token = store.state(for: .mdblist).token
        store.clear(.mdblist, profileID: profile)
        pendingDeviceCode = nil
        pendingSession = nil
        if let refresh = token?.refreshToken, !refresh.isEmpty, hasRequiredCredentials {
            _ = try? await TrackingHTTP.form(
                try TrackingHTTP.url(Self.apiBase, path: Self.revokePath),
                fields: [
                    "client_id": clientID,
                    "token": refresh,
                    "token_type_hint": "refresh_token",
                ]
            )
        }
    }

    // MARK: Device authorization

    public func startDeviceAuthorization() async throws -> MdbListDeviceSession {
        guard hasRequiredCredentials else {
            throw TrackingError.missingCredentials("MDBList")
        }
        let response = try await TrackingHTTP.form(
            try TrackingHTTP.url(Self.apiBase, path: Self.deviceAuthorizationPath),
            fields: ["client_id": clientID, "scope": "write"]
        )
        guard response.isSuccess, let object = try? response.jsonObject() else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
        guard let deviceCode = object["device_code"] as? String, !deviceCode.isEmpty,
              let userCode = object["user_code"] as? String, !userCode.isEmpty else {
            throw TrackingError.invalidResponse("MDBList device authorization")
        }
        let expiresIn = (object["expires_in"] as? Double) ?? (object["expires_in"] as? Int).map(Double.init) ?? 900
        let interval = (object["interval"] as? Int) ?? 5
        let verification = (object["verification_uri"] as? String) ?? "\(Self.verificationBase)"
        let complete = (object["verification_uri_complete"] as? String)
            ?? "\(verification)?user_code=\(userCode)"
        let session = MdbListDeviceSession(
            userCode: userCode,
            verificationURL: verification,
            verificationURLComplete: complete,
            expiresAt: Date().addingTimeInterval(expiresIn),
            intervalSeconds: max(interval, 1),
            nextPollAt: Date().addingTimeInterval(Double(max(interval, 1)))
        )
        lock.withLock {
            pendingDeviceCode = deviceCode
            pendingSession = session
        }
        return session
    }

    public func pollDeviceAuthorization() async throws -> MdbListPollResult {
        let (session, deviceCode) = lock.withLock { (pendingSession, pendingDeviceCode) }
        guard let session, let deviceCode else {
            return .expired
        }
        if Date() >= session.expiresAt {
            cancelDeviceAuthorization()
            return .expired
        }
        if Date() < session.nextPollAt { return .pending }

        let response = try await TrackingHTTP.form(
            try TrackingHTTP.url(Self.apiBase, path: Self.tokenPath),
            fields: [
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                "device_code": deviceCode,
                "client_id": clientID,
                "scope": "write",
            ]
        )
        if response.isSuccess, let object = try? response.jsonObject() {
            let token = try Self.parseToken(object)
            store.update(.mdblist) { state in
                state.token = token
                state.enabled = true
            }
            pendingDeviceCode = nil
            pendingSession = nil
            return .authorized
        }

        let errorCode = (try? response.jsonObject())?["error"] as? String
        switch errorCode {
        case "authorization_pending":
            bumpSession(interval: session.intervalSeconds)
            return .pending
        case "slow_down":
            bumpSession(interval: min(session.intervalSeconds + 5, 3600))
            return .pending
        case "access_denied":
            cancelDeviceAuthorization()
            return .denied
        case "expired_token":
            cancelDeviceAuthorization()
            return .expired
        default:
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
    }

    public func cancelDeviceAuthorization() {
        lock.withLock {
            pendingDeviceCode = nil
            pendingSession = nil
        }
    }

    private func bumpSession(interval: Int) {
        lock.withLock {
            if var session = pendingSession {
                session.intervalSeconds = interval
                session.nextPollAt = Date().addingTimeInterval(Double(interval))
                pendingSession = session
            }
        }
    }

    // MARK: Authorized API

    /// Refreshes an expired OAuth token. Returns nil only when the client is
    /// running in API-key mode (no OAuth session at all).
    @MainActor
    private func validToken(profileID: String?, grant: String?) async throws -> String? {
        let profile = profileID ?? store.activeProfileID ?? ""
        guard let token = store.state(for: .mdblist, profileID: profile).token else {
            if profileID == nil, grant == nil, apiKey != nil { return nil }
            throw TrackingError.notAuthenticated("MDBList")
        }
        guard grant == nil || token.scrobbleGrant == grant else { throw CancellationError() }
        if let expires = token.expiresAt, expires.timeIntervalSinceNow > 60 {
            return token.accessToken
        }
        guard let refresh = token.refreshToken, !refresh.isEmpty, hasRequiredCredentials else {
            throw TrackingError.notAuthenticated("MDBList")
        }
        let response = try await TrackingHTTP.form(
            try TrackingHTTP.url(Self.apiBase, path: Self.tokenPath),
            fields: [
                "grant_type": "refresh_token",
                "refresh_token": refresh,
                "client_id": clientID,
            ]
        )
        try Task.checkCancellation()
        guard profileID != nil || profile == (store.activeProfileID ?? ""),
              store.state(for: .mdblist, profileID: profile).token?.accessToken == token.accessToken
        else { throw CancellationError() }
        guard response.isSuccess, let object = try? response.jsonObject() else {
            if response.status == 400 || response.status == 401 {
                store.clear(.mdblist, profileID: profile)
            }
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
        let replacement = token.refreshed(with: try Self.parseToken(object, previousRefresh: refresh))
        store.update(.mdblist, profileID: profile) { $0.token = replacement }
        return replacement.accessToken
    }

    @MainActor
    public func request(
        path: String,
        method: String = "GET",
        query: [String: String] = [:],
        json: Any? = nil,
        profileID: String? = nil,
        grant: String? = nil
    ) async throws -> TrackingHTTPResponse {
        try Task.checkCancellation()
        var params = query
        var headers: [String: String] = ["Accept": "application/json"]
        if let token = try await validToken(profileID: profileID, grant: grant) {
            headers["Authorization"] = "Bearer \(token)"
        } else if profileID == nil, grant == nil, let key = apiKey {
            params["apikey"] = key
        } else {
            throw TrackingError.notAuthenticated("MDBList")
        }
        let url = try TrackingHTTP.url(Self.apiBase, path: path, query: params)
        var body: Data?
        if let json {
            body = try JSONSerialization.data(withJSONObject: json)
            headers["Content-Type"] = "application/json"
        }
        return try await TrackingHTTP.request(url, method: method, headers: headers, body: body)
    }

    // MARK: Account

    @discardableResult
    public func refreshUser() async throws -> String? {
        let response = try await request(path: "/user")
        guard response.isSuccess, let object = try? response.jsonObject() else { return nil }
        let username = object["username"] as? String
        let id = (object["id"] as? Int) ?? (object["id"] as? Double).map(Int.init)
        store.update(.mdblist) { state in
            state.token?.username = username
            state.token?.accountID = id
        }
        return username
    }

    // MARK: Lists / watchlist

    public struct ListSummary: Sendable, Identifiable, Hashable {
        public var id: Int
        public var name: String
        public var slug: String?
        public var itemCount: Int?
    }

    public func userLists() async throws -> [ListSummary] {
        let response = try await request(path: "/lists/user", query: ["unified": "false", "sort": "ranked"])
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
        let rows = (try? response.jsonArray()) ?? []
        return rows.compactMap { row in
            guard let id = (row["id"] as? Int) ?? (row["id"] as? Double).map(Int.init) else { return nil }
            return ListSummary(
                id: id,
                name: row["name"] as? String ?? "List \(id)",
                slug: row["slug"] as? String,
                itemCount: (row["items"] as? Int) ?? (row["item_count"] as? Int)
            )
        }
    }

    public func addList(name: String, isPrivate: Bool = true) async throws -> Int? {
        let response = try await request(
            path: "/lists/user/add",
            method: "POST",
            json: ["name": name, "private": isPrivate]
        )
        guard response.isSuccess, let object = try? response.jsonObject() else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
        return (object["id"] as? Int) ?? (object["id"] as? Double).map(Int.init)
    }

    public func watchlistItems() async throws -> [[String: Any]] {
        let response = try await request(
            path: "/watchlist/items",
            query: ["limit": "1000", "unified": "true"]
        )
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
        if let rows = try? response.jsonArray() { return rows }
        if let object = try? response.jsonObject() {
            if let rows = object["items"] as? [[String: Any]] { return rows }
            if let rows = object["results"] as? [[String: Any]] { return rows }
        }
        return []
    }

    /// `POST /watchlist/items/{add,remove}`. Payload mirrors
    /// `MdbListLibraryItem.membershipBody`: movie ids nested under
    /// `movies[].ids`, show ids flat under `shows[]`.
    public func mutateWatchlist(_ records: [TrackingWatchedRecord], add: Bool) async throws {
        guard !records.isEmpty else { return }
        var movies: [[String: Any]] = []
        var shows: [[String: Any]] = []
        for record in records {
            var ids: [String: Any] = [:]
            if let imdb = IDParser.imdb(from: record.contentId) { ids["imdb"] = imdb }
            if let tmdb = IDParser.tmdb(from: record.contentId) { ids["tmdb"] = tmdb }
            guard !ids.isEmpty else { continue }
            if record.season != nil {
                shows.append(ids)
            } else {
                movies.append(["ids": ids])
            }
        }
        var body: [String: Any] = [:]
        if !movies.isEmpty { body["movies"] = movies }
        if !shows.isEmpty { body["shows"] = shows }
        guard !body.isEmpty else { return }
        let response = try await request(
            path: add ? "/watchlist/items/add" : "/watchlist/items/remove",
            method: "POST",
            json: body
        )
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
    }

    /// Adds a title to one of the user's own lists (`POST /lists/{id}/items/add`).
    public func addToList(listID: Int, records: [TrackingWatchedRecord]) async throws {
        guard !records.isEmpty else { return }
        var movies: [[String: Any]] = []
        var shows: [[String: Any]] = []
        for record in records {
            var ids: [String: Any] = [:]
            if let imdb = IDParser.imdb(from: record.contentId) { ids["imdb"] = imdb }
            if let tmdb = IDParser.tmdb(from: record.contentId) { ids["tmdb"] = tmdb }
            guard !ids.isEmpty else { continue }
            if record.season != nil { shows.append(ids) } else { movies.append(["ids": ids]) }
        }
        var body: [String: Any] = [:]
        if !movies.isEmpty { body["movies"] = movies }
        if !shows.isEmpty { body["shows"] = shows }
        guard !body.isEmpty else { return }
        let response = try await request(
            path: "/lists/\(listID)/items/add",
            method: "POST",
            json: body
        )
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
    }

    // MARK: Watched sync

    public func addToWatched(_ records: [TrackingWatchedRecord]) async throws {
        guard !records.isEmpty else { return }
        let body = Self.watchedPayload(records)
        guard !body.isEmpty else { return }
        let response = try await request(
            path: "/sync/watched",
            method: "POST",
            query: ["report_added": "true"],
            json: body
        )
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
    }

    public func removeFromWatched(_ records: [TrackingWatchedRecord]) async throws {
        guard !records.isEmpty else { return }
        let body = Self.watchedPayload(records)
        guard !body.isEmpty else { return }
        let response = try await request(path: "/sync/watched/remove", method: "POST", json: body)
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
    }

    /// `GET /sync/watched` — the source's watched snapshot pull.
    public func pullWatched() async throws -> [TrackingWatchedRecord] {
        let response = try await request(
            path: "/sync/watched",
            query: ["append_to_response": "poster", "limit": "1000"]
        )
        guard response.isSuccess, let object = try? response.jsonObject() else { return [] }
        var result: [TrackingWatchedRecord] = []
        if let movies = object["movies"] as? [[String: Any]] {
            for row in movies {
                guard let ids = (row["ids"] as? [String: Any]) ?? (row["movie"] as? [String: Any])?["ids"] as? [String: Any] else { continue }
                let contentId = Self.contentID(ids)
                guard !contentId.isEmpty else { continue }
                result.append(TrackingWatchedRecord(
                    contentId: contentId,
                    contentType: "movie",
                    title: row["title"] as? String ?? "",
                    watchedAt: TrackingTime.parseISO8601(row["watched_at"] as? String).map { TrackingTime.epochMs($0) } ?? 0
                ))
            }
        }
        // Top-level `seasons` / `episodes` rows carry their own show parent.
        for (key, type) in [("seasons", "season"), ("episodes", "episode")] {
            for row in object[key] as? [[String: Any]] ?? [] {
                guard let target = row[type] as? [String: Any],
                      let show = (row["show"] as? [String: Any]) ?? (target["show"] as? [String: Any]),
                      let ids = show["ids"] as? [String: Any] else { continue }
                let contentId = Self.contentID(ids)
                guard !contentId.isEmpty else { continue }
                let season = (target["number"] as? Int) ?? (target["season"] as? Int)
                let episode = type == "episode" ? ((target["number"] as? Int) ?? (target["episode"] as? Int)) : nil
                if type == "episode", episode == nil { continue }
                result.append(TrackingWatchedRecord(
                    contentId: contentId,
                    contentType: "series",
                    title: show["title"] as? String ?? "",
                    season: season,
                    episode: episode,
                    watchedAt: TrackingTime.parseISO8601(
                        (row["last_watched_at"] as? String) ?? (row["watched_at"] as? String)
                    ).map { TrackingTime.epochMs($0) } ?? 0
                ))
            }
        }
        if let shows = object["shows"] as? [[String: Any]] {
            for row in shows {
                guard let ids = (row["ids"] as? [String: Any]) ?? (row["show"] as? [String: Any])?["ids"] as? [String: Any] else { continue }
                let contentId = Self.contentID(ids)
                guard !contentId.isEmpty else { continue }
                for season in row["seasons"] as? [[String: Any]] ?? [] {
                    let number = season["number"] as? Int
                    for episode in season["episodes"] as? [[String: Any]] ?? [] {
                        guard let episodeNumber = episode["number"] as? Int else { continue }
                        result.append(TrackingWatchedRecord(
                            contentId: contentId,
                            contentType: "series",
                            title: row["title"] as? String ?? "",
                            season: number,
                            episode: episodeNumber,
                            watchedAt: TrackingTime.parseISO8601(episode["watched_at"] as? String).map { TrackingTime.epochMs($0) } ?? 0
                        ))
                    }
                }
            }
        }
        return result
    }

    /// `GET /sync/playback` — resume points, decoded from
    /// `MdbListSyncDecoders.decodeMdbListPlayback`.
    public func pullPlayback() async throws -> [TrackingProgressRecord] {
        let response = try await request(path: "/sync/playback")
        guard response.isSuccess, let rows = try? response.jsonArray() else { return [] }
        return rows.compactMap { row in
            let progress = (row["progress"] as? Double) ?? (row["progress"] as? String).flatMap(Double.init) ?? 0
            guard progress > 0 else { return nil }
            let type = row["type"] as? String ?? "movie"
            let paused = TrackingTime.parseISO8601(row["paused_at"] as? String)
                ?? TrackingTime.parseISO8601(row["updated_at"] as? String)
            if type == "episode" {
                let episode = row["episode"] as? [String: Any]
                let show = (row["show"] as? [String: Any]) ?? (episode?["show"] as? [String: Any])
                guard let ids = show?["ids"] as? [String: Any],
                      let season = episode?["season"] as? Int,
                      let number = (episode?["number"] as? Int) ?? (episode?["episode"] as? Int) else {
                    return nil
                }
                let contentId = Self.contentID(ids)
                guard !contentId.isEmpty else { return nil }
                return TrackingProgressRecord(
                    contentId: contentId,
                    contentType: "series",
                    videoId: "\(contentId):\(season):\(number)",
                    season: season,
                    episode: number,
                    lastWatched: paused.map { TrackingTime.epochMs($0) } ?? 0,
                    progressPercent: progress
                )
            }
            guard let ids = (row["movie"] as? [String: Any])?["ids"] as? [String: Any] else { return nil }
            let contentId = Self.contentID(ids)
            guard !contentId.isEmpty else { return nil }
            return TrackingProgressRecord(
                contentId: contentId,
                contentType: "movie",
                videoId: contentId,
                lastWatched: paused.map { TrackingTime.epochMs($0) } ?? 0,
                progressPercent: progress
            )
        }
    }

    // MARK: Scrobble

    public func scrobble(
        action: TrackingScrobbleAction,
        media: TrackingMediaReference,
        progressPercent: Double?,
        profileID: String? = nil,
        grant: String? = nil
    ) async throws {
        var body: [String: Any] = [:]
        var ids: [String: Any] = [:]
        if let imdb = media.ids.imdb { ids["imdb"] = imdb }
        if let tmdb = media.ids.tmdb { ids["tmdb"] = tmdb }
        if let tvdb = media.ids.tvdb { ids["tvdb"] = tvdb }
        guard !ids.isEmpty else {
            throw TrackingError.invalidResponse("MDBList scrobble needs an id")
        }
        if media.isEpisode, let season = media.season, let episode = media.episode {
            body["show"] = ["ids": ids, "season": season, "episode": episode]
        } else {
            body["movie"] = ["ids": ids]
        }
        if let progressPercent {
            let clamped = min(max(progressPercent, 0), 100)
            body["progress"] = clamped < 0.01 ? 0 : (clamped * 100).rounded() / 100
        }
        let response = try await request(
            path: "/scrobble/\(action.wireValue)",
            method: "POST",
            json: body,
            profileID: profileID,
            grant: grant
        )
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "MDBList")
        }
    }

    public func clearScrobble(_ media: TrackingMediaReference) async throws {
        var ids: [String: Any] = [:]
        if let imdb = media.ids.imdb { ids["imdb"] = imdb }
        if let tmdb = media.ids.tmdb { ids["tmdb"] = tmdb }
        guard !ids.isEmpty else { return }
        var body: [String: Any] = [:]
        if media.isEpisode, let season = media.season, let episode = media.episode {
            body["show"] = ["ids": ids, "season": season, "episode": episode]
        } else {
            body["movie"] = ["ids": ids]
        }
        _ = try? await request(path: "/scrobble/clear", method: "POST", json: body)
    }

    // MARK: Helpers

    private static func parseToken(_ object: [String: Any], previousRefresh: String? = nil) throws -> TrackerToken {
        guard let access = object["access_token"] as? String, !access.isEmpty else {
            throw TrackingError.invalidResponse("MDBList token response")
        }
        let refresh = (object["refresh_token"] as? String) ?? previousRefresh
        let expiresIn = (object["expires_in"] as? Double) ?? (object["expires_in"] as? Int).map(Double.init)
        let scope = object["scope"] as? String
        return TrackerToken(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: expiresIn.map { Date().addingTimeInterval($0) },
            scope: scope
        )
    }

    private static func watchedPayload(_ records: [TrackingWatchedRecord]) -> [String: Any] {
        var movies: [[String: Any]] = []
        var shows: [String: [String: Any]] = [:]
        var showOrder: [String] = []

        for record in records {
            var ids: [String: Any] = [:]
            if let imdb = IDParser.imdb(from: record.contentId) { ids["imdb"] = imdb }
            if let tmdb = IDParser.tmdb(from: record.contentId) { ids["tmdb"] = tmdb }
            if ids.isEmpty { continue }
            let watchedAt = record.watchedAt > 0
                ? TrackingTime.iso8601(TrackingTime.date(epochMs: record.watchedAt))
                : nil

            if let season = record.season, let episode = record.episode {
                var show = shows[record.contentId] ?? [
                    "ids": ids,
                    "seasons": [[String: Any]](),
                ]
                var seasons = show["seasons"] as? [[String: Any]] ?? []
                var payload: [String: Any] = ["number": episode]
                if let watchedAt { payload["watched_at"] = watchedAt }
                if let index = seasons.firstIndex(where: { ($0["number"] as? Int) == season }) {
                    var row = seasons[index]
                    var episodes = row["episodes"] as? [[String: Any]] ?? []
                    episodes.append(payload)
                    row["episodes"] = episodes
                    seasons[index] = row
                } else {
                    seasons.append(["number": season, "episodes": [payload]])
                }
                show["seasons"] = seasons
                if shows[record.contentId] == nil { showOrder.append(record.contentId) }
                shows[record.contentId] = show
            } else {
                var payload: [String: Any] = ["ids": ids]
                if let watchedAt { payload["watched_at"] = watchedAt }
                movies.append(payload)
            }
        }

        var body: [String: Any] = [:]
        if !movies.isEmpty { body["movies"] = movies }
        if !shows.isEmpty { body["shows"] = showOrder.compactMap { shows[$0] } }
        return body
    }

    private static func contentID(_ ids: [String: Any]) -> String {
        if let imdb = ids["imdb"] as? String, !imdb.isEmpty { return imdb }
        if let tmdb = ids["tmdb"] as? Int { return "tmdb:\(tmdb)" }
        return ""
    }
}
