import Foundation

// MARK: - Trakt client
//
// Port of upstream `features/trakt/TraktAuthRepository.kt`,
// `TraktScrobbleRepository.kt` and the watched/history paths of
// `watching/sync/TraktWatchedSyncAdapter.kt`.
//
// Auth is the authorization-code flow: open
// `https://trakt.tv/oauth/authorize?response_type=code&client_id=…&redirect_uri=…&state=…`,
// then paste the callback URL (`nuvio://auth/trakt?code=…&state=…`) back into
// the app. Tokens are exchanged at `https://api.trakt.tv/oauth/token`, refreshed
// with `grant_type=refresh_token` and revoked at `/oauth/revoke`.
//
// Upstream has no device-code flow for Trakt (`onCancelDeviceFlow` is an alias
// for cancelling the pending authorization), so neither does this port.

public final class TraktClient: ObservableObject {
    public static let shared = TraktClient()

    public static let apiBase = "https://api.trakt.tv"
    public static let authorizeURL = "https://trakt.tv/oauth/authorize"
    public static let redirectURI = "nuvio://auth/trakt"
    public static let apiVersion = "2"
    public static let appVersion =
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

    private let store = TrackingCredentialStore.shared
    private let lock = NSLock()

    private init() {}

    // MARK: Credentials

    private var clientID: String { store.credentials.traktClientID }
    private var clientSecret: String { store.credentials.traktClientSecret }

    public var hasRequiredCredentials: Bool {
        !clientID.isEmpty && !clientSecret.isEmpty
    }

    public var isAuthenticated: Bool {
        store.state(for: .trakt).token != nil
    }

    public var accountLabel: String? {
        store.state(for: .trakt).accountLabel
    }

    // MARK: Authorization

    /// Builds the authorize URL and records the CSRF state, matching
    /// `onConnectRequested`.
    public func authorizationURL() throws -> URL {
        guard hasRequiredCredentials else {
            throw TrackingError.missingCredentials("Trakt")
        }
        let state = Self.randomState()
        store.update(.trakt) { state_ in
            state_.pendingState = state
            state_.pendingStartedAt = Date()
        }
        var components = URLComponents(string: Self.authorizeURL)
        components?.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "state", value: state),
        ]
        guard let url = components?.url else {
            throw TrackingError.invalidResponse("Trakt authorize URL")
        }
        return url
    }

    /// Completes the flow from a pasted callback URL. Accepts the full
    /// `nuvio://auth/trakt?code=…&state=…` string or a bare code.
    public func completeAuthorization(callback: String) async throws {
        let trimmed = callback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TrackingError.invalidResponse("empty callback")
        }
        let pending = store.state(for: .trakt)
        var code = trimmed
        if let components = URLComponents(string: trimmed), components.scheme != nil {
            let items = components.queryItems ?? []
            if let error = items.first(where: { $0.name == "error" })?.value {
                let description = items.first(where: { $0.name == "error_description" })?.value
                throw TrackingError.invalidResponse(description ?? "Trakt authorization denied (\(error))")
            }
            guard let value = items.first(where: { $0.name == "code" })?.value, !value.isEmpty else {
                throw TrackingError.invalidResponse("callback has no code")
            }
            if let state = items.first(where: { $0.name == "state" })?.value,
               let expected = pending.pendingState, !expected.isEmpty, state != expected {
                throw TrackingError.invalidResponse("callback state mismatch")
            }
            code = value
        }

        let body: [String: Any] = [
            "code": code,
            "client_id": clientID,
            "client_secret": clientSecret,
            "redirect_uri": Self.redirectURI,
            "grant_type": "authorization_code",
        ]
        let response = try await TrackingHTTP.request(
            try TrackingHTTP.url(Self.apiBase, path: "/oauth/token"),
            method: "POST",
            json: body
        )
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "Trakt")
        }
        let token = try Self.parseToken(response, previousRefresh: nil)
        store.update(.trakt) { state in
            state.token = token
            state.pendingState = nil
            state.pendingStartedAt = nil
            state.enabled = true
        }
        _ = try? await refreshUserSettings()
    }

    public func cancelAuthorization() {
        store.update(.trakt) { state in
            state.pendingState = nil
            state.pendingStartedAt = nil
        }
    }

    public func disconnect() async {
        let profile = store.activeProfileID
        let token = store.state(for: .trakt).token
        store.clear(.trakt, profileID: profile)
        if let access = token?.accessToken, !access.isEmpty, hasRequiredCredentials {
            _ = try? await TrackingHTTP.request(
                try TrackingHTTP.url(Self.apiBase, path: "/oauth/revoke"),
                method: "POST",
                json: [
                    "token": access,
                    "client_id": clientID,
                    "client_secret": clientSecret,
                ]
            )
        }
    }

    // MARK: User settings

    @discardableResult
    public func refreshUserSettings() async throws -> String? {
        let response = try await authorizedRequest(path: "/users/settings")
        guard response.isSuccess, let object = try? response.jsonObject() else { return nil }
        let user = object["user"] as? [String: Any]
        let username = user?["username"] as? String
        let slug = (user?["ids"] as? [String: Any])?["slug"] as? String
        store.update(.trakt) { state in
            state.token?.username = username ?? slug
        }
        return username
    }

    // MARK: Authorized requests

    /// Refreshes when the access token is within 60 s of expiry, mirroring
    /// `refreshTokenIfNeeded`.
    @MainActor
    public func validToken(profileID: String? = nil, grant: String? = nil) async throws -> TrackerToken {
        let profile = profileID ?? store.activeProfileID ?? ""
        guard let token = store.state(for: .trakt, profileID: profile).token else {
            throw TrackingError.notAuthenticated("Trakt")
        }
        guard grant == nil || token.scrobbleGrant == grant else { throw CancellationError() }
        guard token.isExpired else { return token }
        guard hasRequiredCredentials, let refresh = token.refreshToken, !refresh.isEmpty else {
            throw TrackingError.notAuthenticated("Trakt")
        }
        let response = try await TrackingHTTP.request(
            try TrackingHTTP.url(Self.apiBase, path: "/oauth/token"),
            method: "POST",
            json: [
                "refresh_token": refresh,
                "client_id": clientID,
                "client_secret": clientSecret,
                "redirect_uri": Self.redirectURI,
                "grant_type": "refresh_token",
            ]
        )
        try Task.checkCancellation()
        // A logout, profile deletion or another refresh may have won while
        // the request was in flight. Its result must never be overwritten.
        guard profileID != nil || profile == (store.activeProfileID ?? ""),
              store.state(for: .trakt, profileID: profile).token?.accessToken == token.accessToken
        else { throw CancellationError() }
        guard response.isSuccess else {
            if response.status == 400 || response.status == 401 {
                store.clear(.trakt, profileID: profile)
            }
            throw TrackingError.http(status: response.status, body: response.body, provider: "Trakt")
        }
        let replacement = token.refreshed(with: try Self.parseToken(response, previousRefresh: refresh))
        store.update(.trakt, profileID: profile) { $0.token = replacement }
        return replacement
    }

    @MainActor
    public func authorizedRequest(
        path: String,
        method: String = "GET",
        query: [String: String] = [:],
        json: [String: Any]? = nil,
        profileID: String? = nil,
        grant: String? = nil
    ) async throws -> TrackingHTTPResponse {
        try Task.checkCancellation()
        let token = try await validToken(profileID: profileID, grant: grant)
        let url = try TrackingHTTP.url(Self.apiBase, path: path, query: query)
        return try await TrackingHTTP.request(
            url,
            method: method,
            headers: [
                "trakt-api-version": Self.apiVersion,
                "trakt-api-key": clientID,
                "Authorization": "Bearer \(token.accessToken)",
            ],
            json: json
        )
    }

    // MARK: Scrobble

    public func scrobble(
        action: TrackingScrobbleAction,
        media: TrackingMediaReference,
        progressPercent: Double,
        profileID: String? = nil,
        grant: String? = nil
    ) async throws {
        let clamped = min(max(progressPercent, 0), 100)
        var body: [String: Any] = [
            "progress": clamped,
            "app_version": Self.appVersion,
        ]
        var ids: [String: Any] = [:]
        if let imdb = media.ids.imdb { ids["imdb"] = imdb }
        if let tmdb = media.ids.tmdb { ids["tmdb"] = tmdb }
        if let trakt = media.ids.trakt { ids["trakt"] = trakt }
        let mediaBody: [String: Any] = [
            "title": media.title,
            "ids": ids,
        ]
        if media.isEpisode, let season = media.season, let episode = media.episode {
            body["show"] = mediaBody
            body["episode"] = [
                "season": season,
                "number": episode,
            ]
        } else {
            body["movie"] = mediaBody
        }
        let response = try await authorizedRequest(
            path: "/scrobble/\(action.wireValue)",
            method: "POST",
            json: body,
            profileID: profileID,
            grant: grant
        )
        // 409 is treated as success by the source (duplicate scrobble).
        guard response.isSuccess || response.status == 409 else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "Trakt")
        }
    }

    // MARK: Watched history

    /// `POST /sync/history` — the source's watched write-through.
    public func addToHistory(_ items: [TrackingWatchedRecord]) async throws {
        guard !items.isEmpty else { return }
        var movies: [[String: Any]] = []
        var shows: [String: [String: Any]] = [:]
        var showOrder: [String] = []

        for item in items {
            var ids: [String: Any] = [:]
            if let imdb = IDParser.imdb(from: item.contentId) { ids["imdb"] = imdb }
            if let tmdb = IDParser.tmdb(from: item.contentId) { ids["tmdb"] = tmdb }
            if ids.isEmpty { continue }
            let watchedAt = item.watchedAt > 0 ? TrackingTime.iso8601(TrackingTime.date(epochMs: item.watchedAt)) : nil

            if let season = item.season, let episode = item.episode {
                let key = "\(item.contentId)"
                var show = shows[key] ?? [
                    "title": item.title,
                    "ids": ids,
                    "seasons": [[String: Any]](),
                ]
                var seasons = show["seasons"] as? [[String: Any]] ?? []
                if let index = seasons.firstIndex(where: { ($0["number"] as? Int) == season }) {
                    var row = seasons[index]
                    var episodes = row["episodes"] as? [[String: Any]] ?? []
                    var payload: [String: Any] = ["number": episode]
                    if let watchedAt { payload["watched_at"] = watchedAt }
                    episodes.append(payload)
                    row["episodes"] = episodes
                    seasons[index] = row
                } else {
                    var payload: [String: Any] = ["number": episode]
                    if let watchedAt { payload["watched_at"] = watchedAt }
                    seasons.append(["number": season, "episodes": [payload]])
                }
                show["seasons"] = seasons
                if shows[key] == nil { showOrder.append(key) }
                shows[key] = show
            } else {
                var payload: [String: Any] = ["title": item.title, "ids": ids]
                if let watchedAt { payload["watched_at"] = watchedAt }
                movies.append(payload)
            }
        }

        var body: [String: Any] = [:]
        if !movies.isEmpty { body["movies"] = movies }
        if !shows.isEmpty { body["shows"] = showOrder.compactMap { shows[$0] } }
        guard !body.isEmpty else { return }

        let response = try await authorizedRequest(path: "/sync/history", method: "POST", json: body)
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "Trakt")
        }
    }

    /// `POST /sync/history/remove`.
    public func removeFromHistory(_ items: [TrackingWatchedRecord]) async throws {
        guard !items.isEmpty else { return }
        var movies: [[String: Any]] = []
        var shows: [String: [String: Any]] = [:]
        var showOrder: [String] = []

        for item in items {
            var ids: [String: Any] = [:]
            if let imdb = IDParser.imdb(from: item.contentId) { ids["imdb"] = imdb }
            if let tmdb = IDParser.tmdb(from: item.contentId) { ids["tmdb"] = tmdb }
            if ids.isEmpty { continue }
            if let season = item.season, let episode = item.episode {
                let key = item.contentId
                var show = shows[key] ?? ["ids": ids, "seasons": [[String: Any]]()]
                var seasons = show["seasons"] as? [[String: Any]] ?? []
                if let index = seasons.firstIndex(where: { ($0["number"] as? Int) == season }) {
                    var row = seasons[index]
                    var episodes = row["episodes"] as? [[String: Any]] ?? []
                    episodes.append(["number": episode])
                    row["episodes"] = episodes
                    seasons[index] = row
                } else {
                    seasons.append(["number": season, "episodes": [["number": episode]]])
                }
                show["seasons"] = seasons
                if shows[key] == nil { showOrder.append(key) }
                shows[key] = show
            } else {
                movies.append(["ids": ids])
            }
        }

        var body: [String: Any] = [:]
        if !movies.isEmpty { body["movies"] = movies }
        if !shows.isEmpty { body["shows"] = showOrder.compactMap { shows[$0] } }
        guard !body.isEmpty else { return }

        let response = try await authorizedRequest(path: "/sync/history/remove", method: "POST", json: body)
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "Trakt")
        }
    }

    /// `GET /sync/watched/movies` and `/sync/watched/shows` (extended=progress),
    /// paged with `x-pagination-page-count`. Mirrors `TraktWatchedSyncAdapter`.
    public func pullWatched() async throws -> [TrackingWatchedRecord] {
        var result: [TrackingWatchedRecord] = []

        var page = 1
        while page <= 50 {
            let response = try await authorizedRequest(
                path: "/sync/watched/movies",
                query: ["page": "\(page)", "limit": "100"]
            )
            let rows = try response.checked("Trakt").jsonArray()
            if rows.isEmpty { break }
            for row in rows {
                guard let movie = row["movie"] as? [String: Any],
                      let ids = movie["ids"] as? [String: Any] else { continue }
                let contentId = Self.contentID(ids)
                guard !contentId.isEmpty else { continue }
                result.append(TrackingWatchedRecord(
                    contentId: contentId,
                    contentType: "movie",
                    title: movie["title"] as? String ?? "",
                    watchedAt: TrackingTime.parseISO8601(row["last_watched_at"] as? String).map { TrackingTime.epochMs($0) } ?? 0
                ))
            }
            if let pageCount = Self.pageCount(response), page >= pageCount { break }
            if rows.count < 100 { break }
            page += 1
        }

        page = 1
        while page <= 50 {
            let response = try await authorizedRequest(
                path: "/sync/watched/shows",
                query: ["page": "\(page)", "limit": "100", "extended": "progress"]
            )
            let rows = try response.checked("Trakt").jsonArray()
            if rows.isEmpty { break }
            for row in rows {
                guard let show = row["show"] as? [String: Any],
                      let ids = show["ids"] as? [String: Any] else { continue }
                let contentId = Self.contentID(ids)
                guard !contentId.isEmpty else { continue }
                let showTitle = show["title"] as? String ?? ""
                for season in row["seasons"] as? [[String: Any]] ?? [] {
                    let seasonNumber = season["number"] as? Int
                    for episode in season["episodes"] as? [[String: Any]] ?? [] {
                        let plays = (episode["plays"] as? Int) ?? 1
                        guard plays > 0, let episodeNumber = episode["number"] as? Int else { continue }
                        result.append(TrackingWatchedRecord(
                            contentId: contentId,
                            contentType: "series",
                            title: showTitle,
                            season: seasonNumber,
                            episode: episodeNumber,
                            watchedAt: TrackingTime.parseISO8601(
                                (episode["last_watched_at"] as? String) ?? (row["last_watched_at"] as? String)
                            ).map { TrackingTime.epochMs($0) } ?? 0
                        ))
                    }
                }
            }
            if let pageCount = Self.pageCount(response), page >= pageCount { break }
            if rows.count < 100 { break }
            page += 1
        }
        return result
    }

    private static func pageCount(_ response: TrackingHTTPResponse) -> Int? {
        guard let raw = response.headers["x-pagination-page-count"] else { return nil }
        let first = raw.components(separatedBy: ",")[0]
        return Int(first.trimmingCharacters(in: .whitespaces))
    }

    /// `GET /sync/playback` — Trakt's resume points, used by the source
    /// progress pull.
    public func pullPlayback() async throws -> [TrackingProgressRecord] {
        let response = try await authorizedRequest(path: "/sync/playback")
        let rows = try response.checked("Trakt").jsonArray()
        return rows.compactMap { row in
            let progress = (row["progress"] as? Double) ?? 0
            guard progress > 0 else { return nil }
            if let movie = row["movie"] as? [String: Any],
               let ids = movie["ids"] as? [String: Any] {
                let contentId = Self.contentID(ids)
                guard !contentId.isEmpty else { return nil }
                return TrackingProgressRecord(
                    contentId: contentId,
                    contentType: "movie",
                    videoId: contentId,
                    position: 0,
                    duration: 0,
                    lastWatched: TrackingTime.parseISO8601(row["paused_at"] as? String).map { TrackingTime.epochMs($0) } ?? 0,
                    progressPercent: progress,
                    title: movie["title"] as? String
                )
            }
            if let show = row["show"] as? [String: Any],
               let ids = show["ids"] as? [String: Any],
               let episode = row["episode"] as? [String: Any],
               let season = episode["season"] as? Int,
               let number = episode["number"] as? Int {
                let contentId = Self.contentID(ids)
                guard !contentId.isEmpty else { return nil }
                return TrackingProgressRecord(
                    contentId: contentId,
                    contentType: "series",
                    videoId: "\(contentId):\(season):\(number)",
                    season: season,
                    episode: number,
                    lastWatched: TrackingTime.parseISO8601(row["paused_at"] as? String).map { TrackingTime.epochMs($0) } ?? 0,
                    progressPercent: progress,
                    title: show["title"] as? String
                )
            }
            return nil
        }
    }

    // MARK: Comments

    /// `GET /movies|shows/{id}/comments` — used by the details Comments section.
    /// Trakt accepts an IMDB id here, so the addon id is enough. Returns raw
    /// dictionaries; the details loader maps only the fields it renders.
    public func comments(mediaID: String, isMovie: Bool) async throws -> [[String: Any]] {
        guard isAuthenticated else { throw TrackingError.notAuthenticated("Trakt") }
        let path = isMovie ? "/movies/\(mediaID)/comments" : "/shows/\(mediaID)/comments"
        let response = try await authorizedRequest(
            path: path,
            query: ["limit": "20", "extended": "full"]
        )
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "Trakt")
        }
        return try response.jsonArray()
    }

    // MARK: Helpers

    private static func contentID(_ ids: [String: Any]) -> String {
        if let imdb = ids["imdb"] as? String, !imdb.isEmpty { return imdb }
        if let tmdb = ids["tmdb"] as? Int { return "tmdb:\(tmdb)" }
        if let trakt = ids["trakt"] as? Int { return "trakt:\(trakt)" }
        return ""
    }

    private static func parseToken(_ response: TrackingHTTPResponse, previousRefresh: String?) throws -> TrackerToken {
        guard let object = try? response.jsonObject(),
              let access = object["access_token"] as? String, !access.isEmpty else {
            throw TrackingError.invalidResponse("Trakt token response")
        }
        let refresh = (object["refresh_token"] as? String) ?? previousRefresh
        let expiresIn = (object["expires_in"] as? Double) ?? (object["expires_in"] as? Int).map(Double.init)
        let created = (object["created_at"] as? Double) ?? (object["created_at"] as? Int).map(Double.init)
        var expiresAt: Date?
        if let expiresIn {
            let base = created.map { Date(timeIntervalSince1970: $0) } ?? Date()
            expiresAt = base.addingTimeInterval(expiresIn)
        }
        return TrackerToken(accessToken: access, refreshToken: refresh, expiresAt: expiresAt)
    }

    private static func randomState() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<24).map { _ in alphabet.randomElement()! })
    }
}
