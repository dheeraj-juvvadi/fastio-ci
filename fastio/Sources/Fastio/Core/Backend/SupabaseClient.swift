import Foundation

// MARK: - Backend configuration
//
// Port of upstream core/network/ServerConfiguration.kt + ServerDiscovery.kt.
// The official backend host is committed in the source
// (ServerDiscoveryPolicy.canonicalOfficialBackend = "https://api.nuvio.tv").
// Fresh installs get their public client configuration over HTTPS from
// GET /.well-known/nuvio. The app and repository carry no fallback token.

public struct BackendServerConfiguration: Codable, Sendable, Equatable {
    public var backendURL: String
    public var publishableKey: String
    public var fallbackURL: String?
    /// true when the active config came from an explicit custom/self-hosted
    /// server rather than the official discovery document.
    public var isCustom: Bool

    public init(
        backendURL: String,
        publishableKey: String,
        fallbackURL: String? = nil,
        isCustom: Bool = false
    ) {
        self.backendURL = backendURL
        self.publishableKey = publishableKey
        self.fallbackURL = fallbackURL
        self.isCustom = isCustom
    }

    /// Mirrors DiscoveryDocument.parse's normalizeBackendUrl (trim + no slash).
    public var normalizedBackendURL: String {
        backendURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

private enum BackendDefaults {
    static let officialBackendURL = "https://api.nuvio.tv"
    static let discoveryPath = "/.well-known/nuvio"
    /// Upstream sends `NuvioMobile/<version>` on every Supabase request.
    static var userAgent: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
        return "NuvioMobile/\(version)"
    }
}

/// Resolves and caches the active backend configuration. Equivalent to
/// ServerConfigurationRepository + ServerDiscoveryService: official defaults
/// first, then a best-effort remote-config fetch persisted to disk.
public actor BackendConfiguration {
    public static let shared = BackendConfiguration()

    private var config: BackendServerConfiguration
    private var didLoadFromDisk = false
    private var didRefreshDiscovery = false

    private let session: URLSession
    private let storageOverride: URL?
    private var discovery: (id: UUID, task: Task<BackendServerConfiguration?, Never>)?
    private var revision = UUID()

    init(session: URLSession = .shared, storageFile: URL? = nil) {
        self.session = session
        self.storageOverride = storageFile
        self.config = BackendServerConfiguration(
            backendURL: BackendDefaults.officialBackendURL,
            publishableKey: "",
            fallbackURL: nil,
            isCustom: false
        )
    }

    public func current() -> BackendServerConfiguration {
        loadFromDiskIfNeeded()
        return config
    }

    /// A new installation may reach the account screen before the startup
    /// discovery task. Join that request, retry a previous offline failure,
    /// and never send a login to a different server after an intervening edit.
    func configurationForRequest() async throws -> BackendServerConfiguration {
        loadFromDiskIfNeeded()
        if !config.publishableKey.isEmpty { return config }
        let original = revision
        let resolved = await refreshFromDiscoveryIfNeeded()
        try Task.checkCancellation()
        guard revision == original, !resolved.publishableKey.isEmpty else {
            throw SupabaseError.notConfigured
        }
        return resolved
    }

    /// POSTs nothing; GETs `/.well-known/nuvio` and applies backend_url +
    /// publishable_key when the document is a valid self-hosted nuvio v1 doc.
    /// A valid cached configuration is available even when the network is down.
    @discardableResult
    public func refreshFromDiscoveryIfNeeded() async -> BackendServerConfiguration {
        loadFromDiskIfNeeded()
        if didRefreshDiscovery && !config.publishableKey.isEmpty { return config }
        return await refreshFromDiscovery()
    }

    @discardableResult
    public func refreshFromDiscovery() async -> BackendServerConfiguration {
        loadFromDiskIfNeeded()
        let attempt: (id: UUID, task: Task<BackendServerConfiguration?, Never>)
        if let discovery {
            attempt = discovery
        } else {
            let prior = config
            let session = session
            let task = Task { await Self.discover(using: session, config: prior) }
            attempt = (UUID(), task)
            discovery = attempt
        }
        let fetched = await attempt.task.value
        guard discovery?.id == attempt.id else { return config }
        discovery = nil
        didRefreshDiscovery = true
        if let fetched, fetched != config {
            config = fetched
            persist()
        }
        return config
    }

    private static func discover(using session: URLSession,
                                 config: BackendServerConfiguration) async -> BackendServerConfiguration? {
        let official = BackendDefaults.officialBackendURL
        let base = config.isCustom ? config.normalizedBackendURL : official
        guard let url = URL(string: base + BackendDefaults.discoveryPath) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(BackendDefaults.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              !Task.isCancelled, data.count <= 128 * 1024,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let document = try? JSONDecoder().decode(DiscoveryDocument.self, from: data),
              document.version == 1, document.service.lowercased() == "nuvio",
              config.isCustom || document.selfHosted == true else { return nil }
        let key = document.publishableKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let advertised = document.backendURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Server changes go through the explicit server picker. A silent
        // refresh must never transfer an existing login to another origin.
        guard !key.isEmpty, !key.contains("\n"), !key.contains("\r"),
              advertised == base,
              config.isCustom || response.url == url else { return nil }
        return BackendServerConfiguration(backendURL: base, publishableKey: key,
                                          fallbackURL: config.fallbackURL, isCustom: config.isCustom)
    }

    private func invalidateDiscovery() {
        discovery?.task.cancel()
        discovery = nil
        revision = UUID()
        didRefreshDiscovery = false
        didLoadFromDisk = true
    }

    public func apply(_ newConfig: BackendServerConfiguration) {
        invalidateDiscovery()
        config = newConfig
        persist()
    }

    /// The committed official host, for the "reset to official" affordance.
    public var officialBackendURL: String { BackendDefaults.officialBackendURL }

    /// Points this Mac at a user-supplied server. Discovery at
    /// `<base>/.well-known/nuvio` supplies the publishable key (same contract
    /// as the official flow); without a valid document the server is rejected,
    /// so a typo never silently breaks sign-in.
    @discardableResult
    public func connectCustomServer(_ rawURL: String) async throws -> BackendServerConfiguration {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CustomServerError.emptyURL }
        let candidate = trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
            ? trimmed
            : "https://" + trimmed
        let base = candidate.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let probe = URL(string: base + BackendDefaults.discoveryPath) else {
            throw CustomServerError.invalidURL
        }

        var request = URLRequest(url: probe)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(BackendDefaults.userAgent, forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { throw CustomServerError.unreachable }

        guard let document = try? JSONDecoder().decode(DiscoveryDocument.self, from: data),
              document.version == 1,
              document.service.lowercased() == "nuvio"
        else { throw CustomServerError.notNuvio }

        let key = document.publishableKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CustomServerError.missingKey }

        // Trust the document's own backend_url (mirrors refreshFromDiscovery).
        let backend = document.backendURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let newConfig = BackendServerConfiguration(
            backendURL: backend.isEmpty ? base : backend,
            publishableKey: key,
            fallbackURL: config.fallbackURL,
            isCustom: true
        )
        apply(newConfig)
        return newConfig
    }

    /// Restores the official backend and re-runs discovery.
    @discardableResult
    public func resetToOfficial() async -> BackendServerConfiguration {
        invalidateDiscovery()
        config = BackendServerConfiguration(
            backendURL: BackendDefaults.officialBackendURL,
            publishableKey: "",
            fallbackURL: nil,
            isCustom: false
        )
        persist()
        return await refreshFromDiscovery()
    }

    private func loadFromDiskIfNeeded() {
        guard !didLoadFromDisk else { return }
        didLoadFromDisk = true
        guard let stored = Self.read(from: storageFile) else { return }
        if (stored.isCustom || stored.normalizedBackendURL == BackendDefaults.officialBackendURL),
           !stored.publishableKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            config = stored
        }
    }

    static func read(from file: URL) -> BackendServerConfiguration? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        guard let stored = try? JSONDecoder().decode(BackendServerConfiguration.self, from: data) else {
            UnreadableFile.preserve(file)
            return nil
        }
        return stored
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(
                at: storageFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(config)
            try data.write(to: storageFile, options: .atomic)
        } catch {
            print("[fastio] backend config save failed: \(LogRedaction.redact(error.localizedDescription))")
        }
    }

    private var storageFile: URL {
        storageOverride ?? StoreLocation.directory.appendingPathComponent("backend.json")
    }
}

/// Errors surfaced by the custom-server connection flow.
public enum CustomServerError: Error, LocalizedError, Sendable {
    case emptyURL
    case invalidURL
    case unreachable
    case notNuvio
    case missingKey

    public var errorDescription: String? {
        switch self {
        case .emptyURL: return "Enter a server address."
        case .invalidURL: return "That server address is not a valid URL."
        case .unreachable: return "Could not reach that server."
        case .notNuvio: return "That server does not advertise a Nuvio v1 backend."
        case .missingKey: return "That server's discovery document has no publishable key."
        }
    }
}

private struct DiscoveryDocument: Decodable {
    let version: Int
    let service: String
    let backendURL: String
    let publishableKey: String
    let selfHosted: Bool?

    enum CodingKeys: String, CodingKey {
        case version, service
        case backendURL = "backend_url"
        case publishableKey = "publishable_key"
        case selfHosted = "self_hosted"
    }
}

// MARK: - Session + user models (GoTrue shapes)

public struct SupabaseUser: Codable, Sendable, Equatable {
    public let id: String
    public let email: String?
    public let isAnonymous: Bool

    public init(id: String, email: String?, isAnonymous: Bool = false) {
        self.id = id
        self.email = email
        self.isAnonymous = isAnonymous
    }
}

public struct SupabaseSession: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var user: SupabaseUser

    public init(accessToken: String, refreshToken: String, expiresAt: Date, user: SupabaseUser) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.user = user
    }
}

/// Thrown only when sign-up succeeds but GoTrue requires email confirmation,
/// so there is no session to import yet.
public struct EmailConfirmationRequired: Error {}

// MARK: - Errors

public enum SupabaseError: Error, LocalizedError, Sendable {
    case notConfigured
    case http(status: Int, message: String)
    case auth(String)
    case invalidResponse(String)
    case transport(String)
    case notAuthenticated
    /// The active backend has no self-service account deletion (older or
    /// minimal self-hosted deployments answer 404/405).
    case deletionUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "Backend is not configured."
        case .http(let status, let message):
            return message.isEmpty ? "Backend returned HTTP \(status)." : message
        case .auth(let message): return message
        case .invalidResponse(let detail): return "Unexpected backend response: \(detail)"
        case .transport(let detail): return "Network request failed: \(detail)"
        case .notAuthenticated: return "Not signed in."
        case .deletionUnavailable(let detail):
            return detail.isEmpty
                ? "This server does not support deleting your account. Contact support to remove it."
                : detail
        }
    }

    public var isDeletionUnavailable: Bool {
        if case .deletionUnavailable = self { return true }
        return false
    }

    /// 401/403 (or a deleted user) means the session is gone for good.
    /// Everything else — timeout, 5xx, offline — is transient and must keep
    /// the stored refresh token.
    public var isInvalidSession: Bool {
        switch self {
        case .http(let status, let message):
            if status == 401 || status == 403 { return true }
            let lower = message.lowercased()
            return lower.contains("jwt") || lower.contains("user not found")
                || lower.contains("user_not_found")
        case .auth(let message):
            let lower = message.lowercased()
            return lower.contains("jwt") || lower.contains("user not found")
                || lower.contains("user_not_found")
        case .notAuthenticated:
            return true
        default:
            return false
        }
    }

    /// A refresh token is only consumed on `invalid_grant` or 400/401.
    public var isInvalidRefreshGrant: Bool {
        switch self {
        case .http(let status, let message):
            return status == 400 || status == 401
                || message.lowercased().contains("invalid_grant")
        default:
            return false
        }
    }
}

// MARK: - Supabase client (GoTrue auth + PostgREST reads/RPC + functions)

public actor SupabaseClient {
    public static let shared = SupabaseClient()

    private let session: URLSession

    private let backend: BackendConfiguration

    public init(session: URLSession? = nil, backend: BackendConfiguration = .shared) {
        self.backend = backend
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    public func configuration() async -> BackendServerConfiguration {
        await backend.current()
    }

    // MARK: Auth (GoTrue)

    public func signUp(email: String, password: String) async throws -> SupabaseSession {
        let body: [String: Any] = ["email": email, "password": password]
        let data = try await send(
            path: "/auth/v1/signup",
            method: "POST",
            body: body,
            accessToken: nil,
            allowFallback: true
        )
        guard let parsed = try parseTokenResponse(data) else { throw EmailConfirmationRequired() }
        return parsed
    }

    public func signInWithPassword(email: String, password: String) async throws -> SupabaseSession {
        let body: [String: Any] = ["email": email, "password": password]
        let data = try await send(
            path: "/auth/v1/token",
            method: "POST",
            query: [URLQueryItem(name: "grant_type", value: "password")],
            body: body,
            accessToken: nil,
            allowFallback: true
        )
        guard let parsed = try parseTokenResponse(data) else {
            throw SupabaseError.invalidResponse("missing tokens")
        }
        return parsed
    }

    public func refresh(refreshToken: String) async throws -> SupabaseSession {
        let body: [String: Any] = ["refresh_token": refreshToken]
        let data = try await send(
            path: "/auth/v1/token",
            method: "POST",
            query: [URLQueryItem(name: "grant_type", value: "refresh_token")],
            body: body,
            accessToken: nil,
            allowFallback: true
        )
        guard let parsed = try parseTokenResponse(data) else {
            throw SupabaseError.invalidResponse("missing tokens")
        }
        return parsed
    }

    public func user(accessToken: String) async throws -> SupabaseUser {
        let data = try await send(
            path: "/auth/v1/user",
            method: "GET",
            body: nil,
            accessToken: accessToken,
            allowFallback: false
        )
        let raw = try decode(RawUser.self, from: data)
        return raw.toUser()
    }

    public func signOut(accessToken: String) async {
        _ = try? await send(
            path: "/auth/v1/logout",
            method: "POST",
            body: nil,
            accessToken: accessToken,
            allowFallback: false
        )
    }

    /// Self-service account deletion (`DELETE /auth/v1/user`). GoTrue only
    /// allows this when the project enables it; 404/405/501 mean the server
    /// cannot delete accounts and callers should point the user at support.
    public func deleteAccount(accessToken: String) async throws {
        do {
            _ = try await send(
                path: "/auth/v1/user",
                method: "DELETE",
                body: nil,
                accessToken: accessToken,
                allowFallback: false
            )
        } catch let error as SupabaseError {
            if case .http(let status, let message) = error,
               status == 404 || status == 405 || status == 501 {
                throw SupabaseError.deletionUnavailable(message)
            }
            throw error
        }
    }

    // MARK: PostgREST

    /// GET /rest/v1/<table>?select=…&<filters>. Extra query items are appended
    /// verbatim (PostgREST syntax: `profile_id=eq.3`, `order=sort_order.asc`).
    public func select(
        table: String,
        query: [URLQueryItem] = [],
        accessToken: String?
    ) async throws -> Data {
        try await send(
            path: "/rest/v1/\(table)",
            method: "GET",
            query: query,
            body: nil,
            accessToken: accessToken,
            allowFallback: true
        )
    }

    /// POST /rest/v1/rpc/<name> with a JSON object of named arguments.
    public func rpc(
        _ name: String,
        params: [String: Any] = [:],
        accessToken: String?
    ) async throws -> Data {
        try await send(
            path: "/rest/v1/rpc/\(name)",
            method: "POST",
            body: params,
            accessToken: accessToken,
            allowFallback: true
        )
    }

    // MARK: Edge functions

    public func invokeFunction(
        _ name: String,
        body: [String: Any],
        accessToken: String?
    ) async throws -> Data {
        try await send(
            path: "/functions/v1/\(name)",
            method: "POST",
            body: body,
            accessToken: accessToken,
            allowFallback: false
        )
    }

    // MARK: Transport

    private func send(
        path: String,
        method: String,
        query: [URLQueryItem] = [],
        body: [String: Any]?,
        accessToken: String?,
        allowFallback: Bool
    ) async throws -> Data {
        let config = try await backend.configurationForRequest()
        guard !config.normalizedBackendURL.isEmpty,
              let primary = URL(string: config.normalizedBackendURL) else {
            throw SupabaseError.notConfigured
        }

        let encodedBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let bases = candidateBases(primary: primary, config: config, allowFallback: allowFallback)
        var lastTransportError: Error?

        for (index, base) in bases.enumerated() {
            let isLastBase = index == bases.count - 1
            do {
                let request = try makeRequest(
                    base: base,
                    path: path,
                    method: method,
                    query: query,
                    body: encodedBody,
                    accessToken: accessToken,
                    publishableKey: config.publishableKey
                )
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw SupabaseError.invalidResponse("not an HTTP response")
                }
                guard (200..<300).contains(http.statusCode) else {
                    // Only fall back on origin-class failures (mirrors
                    // SupabaseEndpointConfig.isOriginFailureStatus).
                    if isOriginFailure(http.statusCode), !isLastBase { continue }
                    throw SupabaseError.http(status: http.statusCode, message: Self.errorMessage(from: data))
                }
                return data
            } catch let error as SupabaseError {
                throw error
            } catch {
                lastTransportError = error
                if isLastBase { break }
                continue
            }
        }
        let detail = lastTransportError?.localizedDescription ?? "no route to backend"
        throw SupabaseError.transport(detail)
    }

    private func candidateBases(
        primary: URL,
        config: BackendServerConfiguration,
        allowFallback: Bool
    ) -> [URL] {
        var bases = [primary]
        if allowFallback,
           let fallbackString = config.fallbackURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fallbackString.isEmpty,
           let fallback = URL(string: fallbackString),
           fallback != primary {
            bases.append(fallback)
        }
        return bases
    }

    private func makeRequest(
        base: URL,
        path: String,
        method: String,
        query: [URLQueryItem],
        body: Data?,
        accessToken: String?,
        publishableKey: String
    ) throws -> URLRequest {
        var baseString = base.absoluteString
        while baseString.hasSuffix("/") { baseString.removeLast() }
        guard var comps = URLComponents(string: baseString + path) else {
            throw SupabaseError.notConfigured
        }
        if !query.isEmpty { comps.queryItems = (comps.queryItems ?? []) + query }
        guard let url = comps.url else { throw SupabaseError.notConfigured }

        let bearer = accessToken ?? publishableKey
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue(BackendDefaults.userAgent, forHTTPHeaderField: "User-Agent")
        if body != nil {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func isOriginFailure(_ status: Int) -> Bool {
        (520...526).contains(status) || status == 502 || status == 503 || status == 504
    }

    // MARK: Decoding helpers

    private func parseTokenResponse(_ data: Data) throws -> SupabaseSession? {
        let raw = try decode(RawTokenResponse.self, from: data)
        guard let accessToken = raw.accessToken, let refreshToken = raw.refreshToken else {
            return nil
        }
        let expiresAt: Date
        if let expiresAtValue = raw.expiresAt {
            expiresAt = Date(timeIntervalSince1970: expiresAtValue)
        } else if let expiresIn = raw.expiresIn {
            expiresAt = Date().addingTimeInterval(expiresIn)
        } else {
            expiresAt = Date().addingTimeInterval(3600)
        }
        let user = raw.user?.toUser() ?? SupabaseUser(id: "", email: nil, isAnonymous: false)
        return SupabaseSession(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            user: user
        )
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw SupabaseError.invalidResponse(String(describing: error))
        }
    }

    private static func errorMessage(from data: Data) -> String {
        if let parsed = try? JSONDecoder().decode(RawError.self, from: data) {
            for candidate in [parsed.errorDescription, parsed.msg, parsed.message, parsed.error] {
                if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty {
                    return value
                }
            }
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

// MARK: - Wire shapes

private struct RawUser: Decodable {
    let id: String
    let email: String?
    let isAnonymous: Bool?

    enum CodingKeys: String, CodingKey {
        case id, email
        case isAnonymous = "is_anonymous"
    }

    func toUser() -> SupabaseUser {
        SupabaseUser(id: id, email: email, isAnonymous: isAnonymous ?? false)
    }
}

private struct RawTokenResponse: Decodable {
    let accessToken: String?
    let refreshToken: String?
    let expiresIn: Double?
    let expiresAt: Double?
    let tokenType: String?
    let user: RawUser?

    enum CodingKeys: String, CodingKey {
        case user
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case expiresAt = "expires_at"
        case tokenType = "token_type"
    }
}

private struct RawError: Decodable {
    let error: String?
    let errorDescription: String?
    let msg: String?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case error, msg, message
        case errorDescription = "error_description"
    }
}
