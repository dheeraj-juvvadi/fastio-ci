import Foundation
import CryptoKit

// MARK: - Simkl client
//
// Port of upstream `features/simkl/SimklAuthRepository.kt`,
// `SimklPkce.kt` and the mutation/read paths in `SimklMutationRepository.kt`
// and `SimklSyncRemote.kt`.
//
// Auth is PKCE authorization code:
//   https://simkl.com/oauth/authorize?response_type=code&client_id=…&redirect_uri=nuvio://auth/simkl&state=…&code_challenge=…&code_challenge_method=S256
// The callback (`nuvio://auth/simkl?code=…&state=…`) is pasted back in and
// exchanged at `https://api.simkl.com/oauth/token`. Every API call carries
// `client_id`, `app-name` and `app-version` query params plus
// `User-Agent`/`Accept`/`Authorization` headers, exactly like
// `buildSimklApiUrl` + `simklRequestHeaders`.

public final class SimklClient: ObservableObject {
    public static let shared = SimklClient()

    public static let apiBase = "https://api.simkl.com"
    public static let authorizeURL = "https://simkl.com/oauth/authorize"
    public static let redirectURI = "nuvio://auth/simkl"
    public static let appName = "nuvio"
    public static let appVersion = "1.0.1"

    private let store = TrackingCredentialStore.shared

    private init() {}

    private var clientID: String { store.credentials.simklClientID }

    public var hasRequiredCredentials: Bool { !clientID.isEmpty }

    public var isAuthenticated: Bool { store.state(for: .simkl).token != nil }

    public var accountLabel: String? { store.state(for: .simkl).accountLabel }

    struct PairingCode: Equatable {
        let code: String
        let page: URL
        let interval: TimeInterval
        let expiresAt: Date

        init(response: TrackingHTTPResponse, now: Date = Date()) throws {
            let object = try response.checked("Simkl").jsonObject()
            guard (object["result"] as? String)?.uppercased() == "OK",
                  let code = (object["user_code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !code.isEmpty, code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                  let address = (object["verification_uri"] ?? object["verification_url"]) as? String,
                  let page = URL(string: address), page.scheme == "https", let host = page.host?.lowercased(),
                  host == "simkl.com" || host.hasSuffix(".simkl.com") else {
                throw TrackingError.invalidResponse("Simkl did not provide a usable pairing code.")
            }
            self.code = code
            self.page = page
            interval = max(1, object["interval"] as? Double ?? 5)
            expiresAt = now.addingTimeInterval(max(1, object["expires_in"] as? Double ?? 900))
        }

        static func token(in response: TrackingHTTPResponse) throws -> String? {
            let object = try response.checked("Simkl").jsonObject()
            if let replacement = object["device_code"] as? String, !replacement.isEmpty {
                throw TrackingError.invalidResponse("Pairing code expired. Request a new code.")
            }
            switch (object["result"] as? String)?.uppercased() {
            case "KO": return nil
            case "OK":
                if let token = (object["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !token.isEmpty { return token }
                fallthrough
            default: throw TrackingError.invalidResponse("Simkl could not verify this code.")
            }
        }

        @MainActor func awaitApproval(
            checkOwner: () throws -> Void,
            poll: () async throws -> TrackingHTTPResponse,
            now: () -> Date = Date.init,
            wait: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
        ) async throws -> String {
            while now() < expiresAt {
                try checkOwner()
                try await wait(min(interval, max(0, expiresAt.timeIntervalSince(now()))))
                try checkOwner()
                guard now() < expiresAt else { break }
                let response = try await poll()
                try checkOwner()
                guard now() < expiresAt else { break }
                if let token = try Self.token(in: response) { return token }
            }
            throw TrackingError.invalidResponse("Pairing code expired. Request a new code.")
        }
    }

    @MainActor func pair(onCode: (PairingCode) -> Void) async throws {
        store.syncActiveProfile()
        let profile = store.activeProfileID ?? ""
        let client = clientID
        guard !client.isEmpty else { throw TrackingError.missingCredentials("Simkl") }
        func checkOwner() throws {
            try Task.checkCancellation()
            guard (Settings.shared.activeProfileID?.uuidString ?? "") == profile,
                  clientID == client else { throw CancellationError() }
        }
        func request(_ path: String) async throws -> TrackingHTTPResponse {
            try checkOwner()
            let url = try TrackingHTTP.url(Self.apiBase, path: path, query: [
                "client_id": client, "app-name": Self.appName, "app-version": Self.appVersion
            ])
            return try await TrackingHTTP.request(url, headers: ["User-Agent": "\(Self.appName)/\(Self.appVersion)"], body: nil)
        }
        let pin = try PairingCode(response: await request("/oauth/pin"))
        try checkOwner()
        onCode(pin)
        let token = try await pin.awaitApproval(checkOwner: checkOwner, poll: {
            try await request("/oauth/pin/\(pin.code)")
        })
        try checkOwner()
        store.update(.simkl, profileID: profile) { state in
            state.token = TrackerToken(accessToken: token)
            state.enabled = true
            state.pendingState = nil
            state.pendingVerifier = nil
            state.pendingStartedAt = nil
        }
    }

    // MARK: Authorization (PKCE)

    public func authorizationURL() throws -> URL {
        guard hasRequiredCredentials else {
            throw TrackingError.missingCredentials("Simkl")
        }
        let verifier = Self.randomVerifier()
        let challenge = Self.codeChallenge(for: verifier)
        let state = Self.randomState()
        store.update(.simkl) { state_ in
            state_.pendingState = state
            state_.pendingVerifier = verifier
            state_.pendingStartedAt = Date()
        }
        var components = URLComponents(string: Self.authorizeURL)
        components?.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "app-name", value: Self.appName),
            URLQueryItem(name: "app-version", value: Self.appVersion),
        ]
        guard let url = components?.url else {
            throw TrackingError.invalidResponse("Simkl authorize URL")
        }
        return url
    }

    public func completeAuthorization(callback: String) async throws {
        let trimmed = callback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TrackingError.invalidResponse("empty callback") }
        let profile = store.activeProfileID ?? ""
        let pending = store.state(for: .simkl)
        guard let verifier = pending.pendingVerifier, !verifier.isEmpty else {
            throw TrackingError.invalidResponse("Simkl authorization expired")
        }

        var code = trimmed
        if let components = URLComponents(string: trimmed), components.scheme != nil {
            let items = components.queryItems ?? []
            if let error = items.first(where: { $0.name == "error" })?.value {
                throw TrackingError.invalidResponse("Simkl authorization failed (\(error))")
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
            "redirect_uri": Self.redirectURI,
            "grant_type": "authorization_code",
            "code_verifier": verifier,
        ]
        let response = try await TrackingHTTP.request(
            try TrackingHTTP.url(
                Self.apiBase,
                path: "/oauth/token",
                query: [
                    "client_id": clientID,
                    "app-name": Self.appName,
                    "app-version": Self.appVersion,
                ]
            ),
            method: "POST",
            headers: ["User-Agent": "\(Self.appName)/\(Self.appVersion)"],
            json: body
        )
        guard response.isSuccess, let object = try? response.jsonObject(),
              let access = object["access_token"] as? String, !access.isEmpty else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "Simkl")
        }
        let expiresIn = (object["expires_in"] as? Double) ?? (object["expires_in"] as? Int).map(Double.init)
        let token = TrackerToken(
            accessToken: access,
            expiresAt: expiresIn.map { Date().addingTimeInterval($0) }
        )
        try Task.checkCancellation()
        guard profile == (store.activeProfileID ?? ""),
              store.state(for: .simkl, profileID: profile).pendingVerifier == verifier else { throw CancellationError() }
        store.update(.simkl, profileID: profile) { state in
            state.token = token
            state.pendingState = nil
            state.pendingVerifier = nil
            state.pendingStartedAt = nil
            state.enabled = true
        }
        _ = try? await refreshUserSettings()
    }

    public func cancelAuthorization() {
        store.update(.simkl) { state in
            state.pendingState = nil
            state.pendingVerifier = nil
            state.pendingStartedAt = nil
        }
    }

    public func disconnect() async {
        store.clear(.simkl)
    }

    // MARK: Authorized API

    private func token(profileID: String? = nil, grant: String? = nil) throws -> String {
        guard let token = store.state(for: .simkl, profileID: profileID).token else {
            throw TrackingError.notAuthenticated("Simkl")
        }
        guard grant == nil || token.scrobbleGrant == grant else { throw CancellationError() }
        return token.accessToken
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
        var params = query
        params["client_id"] = clientID
        params["app-name"] = Self.appName
        params["app-version"] = Self.appVersion
        let url = try TrackingHTTP.url(Self.apiBase, path: path, query: params)
        var headers = [
            "User-Agent": "\(Self.appName)/\(Self.appVersion)",
            "Accept": "application/json",
            "Authorization": "Bearer \(try token(profileID: profileID, grant: grant))",
        ]
        if json != nil { headers["Content-Type"] = "application/json" }
        return try await TrackingHTTP.request(url, method: method, headers: headers, json: json)
    }

    // MARK: User settings

    @discardableResult
    public func refreshUserSettings() async throws -> String? {
        let profile = store.activeProfileID ?? ""
        let access = try token()
        let response = try await authorizedRequest(path: "/users/settings", method: "POST")
        guard profile == (store.activeProfileID ?? ""),
              store.state(for: .simkl, profileID: profile).token?.accessToken == access else { throw CancellationError() }
        guard response.isSuccess, let object = try? response.jsonObject() else { return nil }
        let user = object["user"] as? [String: Any]
        let account = object["account"] as? [String: Any]
        let username = user?["name"] as? String
        let accountID = (account?["id"] as? Int) ?? (account?["id"] as? Double).map(Int.init)
        store.update(.simkl, profileID: profile) { state in
            state.token?.username = username
            state.token?.accountID = accountID
        }
        return username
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
        let rounded = (clamped * 100).rounded() / 100
        var body: [String: Any] = ["progress": rounded]
        var mediaBody: [String: Any] = [:]
        if !media.title.isEmpty { mediaBody["title"] = media.title }
        if !media.ids.isEmpty { mediaBody["ids"] = media.ids.jsonObject }
        switch media.kind {
        case .movie:
            body["movie"] = mediaBody
        case .show:
            body["show"] = mediaBody
        case .anime:
            body["anime"] = mediaBody
        }
        if media.isEpisode, let season = media.season, let episode = media.episode {
            body["episode"] = ["season": season, "number": episode]
        }
        let response = try await authorizedRequest(
            path: "/scrobble/\(action.wireValue)",
            method: "POST",
            json: body,
            profileID: profileID,
            grant: grant
        )
        // Source treats a 409 stop as success.
        guard response.isSuccess || (action == .stop && response.status == 409) else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "Simkl")
        }
    }

    // MARK: History

    public func addToHistory(_ items: [TrackingWatchedRecord]) async throws {
        guard !items.isEmpty else { return }
        let body = try Self.historyBody(items, includeWatchedAt: true)
        guard !body.isEmpty else { return }
        let response = try await authorizedRequest(path: "/sync/history", method: "POST", json: body)
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "Simkl")
        }
    }

    public func removeFromHistory(_ items: [TrackingWatchedRecord]) async throws {
        guard !items.isEmpty else { return }
        let body = try Self.historyBody(items, includeWatchedAt: false)
        guard !body.isEmpty else { return }
        let response = try await authorizedRequest(path: "/sync/history/remove", method: "POST", json: body)
        guard response.isSuccess else {
            throw TrackingError.http(status: response.status, body: response.body, provider: "Simkl")
        }
    }

    /// `GET /sync/all-items` — watched movies/episodes plus playback. Query
    /// params mirror `SimklSyncRemote` bootstrap (episode watched-at + tvdb ids
    /// + full anime seasons).
    public func pullAllItems() async throws -> [TrackingWatchedRecord] {
        let response = try await authorizedRequest(
            path: "/sync/all-items",
            query: [
                "extended": "full_anime_seasons",
                "episode_watched_at": "yes",
                "episode_tvdb_id": "yes",
                "include_all_episodes": "yes",
                "language": "en",
            ]
        )
        let object = try response.checked("Simkl").jsonObject()
        var result: [TrackingWatchedRecord] = []
        if let movies = object["movies"] as? [[String: Any]] {
            for row in movies {
                guard let movie = row["movie"] as? [String: Any] else { continue }
                let contentId = Self.contentID(movie["ids"] as? [String: Any] ?? [:])
                guard !contentId.isEmpty else { continue }
                result.append(TrackingWatchedRecord(
                    contentId: contentId,
                    contentType: "movie",
                    title: movie["title"] as? String ?? "",
                    watchedAt: TrackingTime.parseISO8601(row["last_watched_at"] as? String).map { TrackingTime.epochMs($0) } ?? 0
                ))
            }
        }
        let shows = (object["shows"] as? [[String: Any]] ?? []) + (object["anime"] as? [[String: Any]] ?? [])
        if !shows.isEmpty {
            for row in shows {
                guard let show = (row["show"] as? [String: Any]) ?? (row["anime"] as? [String: Any]),
                      let seasons = row["seasons"] as? [[String: Any]] else { continue }
                let contentId = Self.contentID(show["ids"] as? [String: Any] ?? [:])
                guard !contentId.isEmpty else { continue }
                for season in seasons {
                    let number = season["number"] as? Int
                    for episode in season["episodes"] as? [[String: Any]] ?? [] {
                        guard let episodeNumber = episode["number"] as? Int else { continue }
                        result.append(TrackingWatchedRecord(
                            contentId: contentId,
                            contentType: "series",
                            title: show["title"] as? String ?? "",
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

    /// `GET /sync/playback` — resume points.
    public func pullPlayback() async throws -> [TrackingProgressRecord] {
        let response = try await authorizedRequest(path: "/sync/playback")
        let rows = try response.checked("Simkl").jsonArray()
        return rows.compactMap { row in
            let progress = (row["progress"] as? Double) ?? 0
            guard progress > 0 else { return nil }
            if let movie = row["movie"] as? [String: Any] {
                let contentId = Self.contentID(movie["ids"] as? [String: Any] ?? [:])
                guard !contentId.isEmpty else { return nil }
                return TrackingProgressRecord(
                    contentId: contentId,
                    contentType: "movie",
                    videoId: contentId,
                    lastWatched: TrackingTime.parseISO8601(row["paused_at"] as? String).map { TrackingTime.epochMs($0) } ?? 0,
                    progressPercent: progress,
                    title: movie["title"] as? String
                )
            }
            if let show = row["show"] as? [String: Any],
               let episode = row["episode"] as? [String: Any],
               let season = episode["season"] as? Int,
               let number = episode["number"] as? Int {
                let contentId = Self.contentID(show["ids"] as? [String: Any] ?? [:])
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

    /// `GET /sync/activities` — cheap change probe used before a full pull.
    public func activities() async throws -> [String: Any]? {
        let response = try await authorizedRequest(path: "/sync/activities")
        guard response.isSuccess else { return nil }
        return try? response.jsonObject()
    }

    // MARK: Helpers

    private static func historyBody(_ items: [TrackingWatchedRecord], includeWatchedAt: Bool) throws -> [String: Any] {
        var movies: [[String: Any]] = []
        var shows: [String: [String: Any]] = [:]
        var showOrder: [String] = []

        for item in items {
            var ids: [String: Any] = [:]
            if let imdb = IDParser.imdb(from: item.contentId) { ids["imdb"] = imdb }
            if let tmdb = IDParser.tmdb(from: item.contentId) { ids["tmdb"] = tmdb }
            if ids.isEmpty { continue }
            let watchedAt = includeWatchedAt && item.watchedAt > 0
                ? TrackingTime.iso8601(TrackingTime.date(epochMs: item.watchedAt))
                : nil

            if let season = item.season, let episode = item.episode {
                var show = shows[item.contentId] ?? [
                    "title": item.title,
                    "ids": ids,
                    "seasons": [[String: Any]](),
                ]
                var seasons = show["seasons"] as? [[String: Any]] ?? []
                var episodePayload: [String: Any] = ["number": episode]
                if let watchedAt { episodePayload["watched_at"] = watchedAt }
                if let index = seasons.firstIndex(where: { ($0["number"] as? Int) == season }) {
                    var row = seasons[index]
                    var episodes = row["episodes"] as? [[String: Any]] ?? []
                    episodes.append(episodePayload)
                    row["episodes"] = episodes
                    seasons[index] = row
                } else {
                    seasons.append(["number": season, "episodes": [episodePayload]])
                }
                show["seasons"] = seasons
                if shows[item.contentId] == nil { showOrder.append(item.contentId) }
                shows[item.contentId] = show
            } else {
                var payload: [String: Any] = ["title": item.title, "ids": ids]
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
        if let simkl = ids["simkl"] as? Int { return "simkl:\(simkl)" }
        return ""
    }

    private static func randomVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncodedString()
    }

    private static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncodedString()
    }

    private static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64URLEncodedString()
    }
}

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
