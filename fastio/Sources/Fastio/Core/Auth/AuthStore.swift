import Foundation
import Combine

// MARK: - Auth state
//
// Port of upstream core/auth/AuthRepository.kt + AuthModels.kt. Session is
// persisted under ~/Library/Application Support/fastio/auth.json. Anonymous
// mode mirrors the source exactly: a locally generated UUID, never a Supabase
// anonymous grant.

public enum AuthState: Equatable, Sendable {
    case loading
    case unauthenticated
    case authenticated(userId: String, email: String?, isAnonymous: Bool)

    public var isLoggedIn: Bool {
        if case .authenticated = self { return true }
        return false
    }

    public var userId: String? {
        if case .authenticated(let id, _, _) = self { return id }
        return nil
    }

    public var isAnonymous: Bool {
        if case .authenticated(_, _, let anonymous) = self { return anonymous }
        return false
    }
}

public enum DeviceLinkState: Equatable, Sendable {
    case idle
    case starting
    case waiting(code: String, verificationURL: String, isCompleting: Bool)
    case failed(reason: String)
}

struct StoredAuth: Codable {
    var accessToken: String?
    var refreshToken: String?
    var expiresAt: Date?
    var userId: String?
    var email: String?
    var isAnonymous: Bool?
    var anonymousUserId: String?
}

// MARK: - AuthStore

@MainActor
public final class AuthStore: ObservableObject {
    public static let shared = AuthStore()

    /// Distinguish an uninterrupted restore from sign-out and sign-in as the
    /// same user. Token rotation and updates to a user's email keep ownership.
    private(set) var accountRevision: UInt64 = 0
    @Published public private(set) var state: AuthState = .loading {
        didSet {
            if oldValue.userId != state.userId || oldValue.isAnonymous != state.isAnonymous {
                accountRevision &+= 1
                accessTokenTask?.cancel()
                accessTokenTask = nil
            }
        }
    }
    @Published public private(set) var deviceLink: DeviceLinkState = .idle
    @Published public private(set) var isBusy = false
    @Published public var errorMessage: String?

    private let client = SupabaseClient.shared
    private var stored: StoredAuth
    private var refreshTask: Task<Void, Never>?
    private var accessTokenTask: Task<String?, Never>?
    private var deviceLinkTask: Task<Void, Never>?

    private init() {
        self.stored = AuthStore.load()
        if let anonymousId = stored.anonymousUserId, !anonymousId.isEmpty {
            state = .authenticated(userId: anonymousId, email: nil, isAnonymous: true)
        } else if let token = stored.accessToken,
                  let refresh = stored.refreshToken,
                  !token.isEmpty, !refresh.isEmpty {
            state = .authenticated(
                userId: stored.userId ?? "",
                email: stored.email,
                isAnonymous: false
            )
            Task { [weak self] in await self?.validateStoredSession() }
        } else {
            state = .unauthenticated
        }
    }

    // MARK: Email

    public func signInWithEmail(_ email: String, _ password: String) async {
        errorMessage = nil
        isBusy = true
        defer { isBusy = false }
        do {
            let session = try await client.signInWithPassword(
                email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password
            )
            apply(session)
            await validateCurrentSession()
        } catch {
            errorMessage = AuthStore.describe(error)
        }
    }

    public func signUpWithEmail(_ email: String, _ password: String) async {
        errorMessage = nil
        isBusy = true
        defer { isBusy = false }
        do {
            let session = try await client.signUp(
                email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password
            )
            apply(session)
            await validateCurrentSession()
        } catch is EmailConfirmationRequired {
            errorMessage = "Account created. Check your email to confirm, then sign in."
        } catch {
            errorMessage = AuthStore.describe(error)
        }
    }

    // MARK: Anonymous

    /// The source (AuthRepository.signInAnonymously) generates a local UUID and
    /// never touches the network; ported verbatim.
    public func signInAnonymously() {
        errorMessage = nil
        // Data safety: switching accounts never deletes local profiles,
        // settings or watch history. Only the auth token document changes.
        let userId = UUID().uuidString.lowercased()
        stored = StoredAuth(anonymousUserId: userId)
        persist()
        state = .authenticated(userId: userId, email: nil, isAnonymous: true)
    }

    // MARK: Sign out

    /// Signing out only drops the session. Local profiles, settings, addon
    /// installs and watch history stay on this Mac; clearing them requires the
    /// explicit `clearLocalData` opt-in (nothing in the UI passes true today).
    public func signOut(clearLocalData: Bool = false) async {
        let token = stored.accessToken
        let wasAnonymous = stored.anonymousUserId != nil
        cancelDeviceLink()
        if !wasAnonymous, let token {
            await client.signOut(accessToken: token)
        }
        clearLocalSession()
        if clearLocalData, !wasAnonymous {
            AccountDataCleaner.shared.clearAccountData()
        }
    }

    /// Called when the backend rejects the session (revoked/deleted account).
    public func invalidateSession() {
        clearLocalSession()
    }

    // MARK: Delete account

    /// Deletes the signed-in account on the backend, then wipes this Mac's
    /// copy of its data. Throws on failure so the UI can offer Retry; nothing
    /// local is removed unless the server confirms.
    public func deleteAccount() async throws {
        guard !state.isAnonymous else { throw SupabaseError.notAuthenticated }
        isBusy = true
        defer { isBusy = false }
        errorMessage = nil
        guard let token = await currentAccessToken() else {
            throw SupabaseError.notAuthenticated
        }
        do {
            try await client.deleteAccount(accessToken: token)
        } catch {
            errorMessage = AuthStore.describe(error)
            throw error
        }
        clearLocalSession()
        AccountDataCleaner.shared.clearAccountData()
        errorMessage = nil
    }

    // MARK: Token access (with automatic refresh)

    /// Returns a valid access token for backend calls, refreshing when the
    /// stored one is missing/expired. Anonymous accounts return nil — the
    /// source disables account sync for them.
    public func currentAccessToken() async -> String? {
        if state.isAnonymous { return nil }
        guard let access = stored.accessToken,
              let refresh = stored.refreshToken,
              !access.isEmpty, !refresh.isEmpty else { return nil }

        let expiry = stored.expiresAt ?? .distantPast
        if expiry.timeIntervalSinceNow > 60 {
            return access
        }

        // Single-flight: concurrent expiry calls share one rotation so the
        // refresh token is only consumed once.
        let revision = accountRevision
        if let task = accessTokenTask {
            let value = await task.value
            return accountRevision == revision ? value : nil
        }
        let task = Task { [weak self] () -> String? in
            guard let self, self.accountRevision == revision else { return nil }
            return await self.refreshAccessToken(refresh, revision: revision)
        }
        accessTokenTask = task
        let value = await task.value
        guard accountRevision == revision else { return nil }
        accessTokenTask = nil
        return value
    }

    private func refreshAccessToken(_ refresh: String, revision: UInt64) async -> String? {
        do {
            let session = try await client.refresh(refreshToken: refresh)
            guard accountRevision == revision, stored.refreshToken == refresh else { return nil }
            apply(session)
            return session.accessToken
        } catch {
            guard accountRevision == revision, stored.refreshToken == refresh else { return nil }
            errorMessage = AuthStore.describe(error)
            // Transport/5xx/timeout and malformed responses are transient; only
            // a consumed/revoked refresh token invalidates the session.
            if let supabase = error as? SupabaseError, supabase.isInvalidRefreshGrant {
                clearLocalSession()
            }
            return nil
        }
    }

    /// Validates the stored tokens with `GET /auth/v1/user` at launch and after
    /// sign-in. Only 401/403/JWT/user-missing clears local auth; transient
    /// failures keep the session so the user is not signed out while offline.
    private func validateStoredSession() async {
        await validateCurrentSession()
    }

    private func validateCurrentSession() async {
        guard let token = await currentAccessToken() else { return }
        let revision = accountRevision
        do {
            let user = try await client.user(accessToken: token)
            guard accountRevision == revision, stored.accessToken == token else { return }
            guard !user.id.isEmpty else {
                clearLocalSession()
                return
            }
            if stored.userId != user.id || stored.email != user.email {
                stored.userId = user.id
                stored.email = user.email
                persist()
            }
            state = .authenticated(
                userId: user.id,
                email: user.email,
                isAnonymous: user.isAnonymous
            )
            await DeviceRegistration.shared.registerIfAuthenticated(force: true)
        } catch let error as SupabaseError where error.isInvalidSession {
            guard accountRevision == revision, stored.accessToken == token else { return }
            clearLocalSession()
        } catch {
            guard accountRevision == revision, stored.accessToken == token else { return }
            errorMessage = AuthStore.describe(error)
        }
    }

    private func scheduleRefresh(expiresAt: Date) {
        refreshTask?.cancel()
        let delay = max(expiresAt.timeIntervalSinceNow - 120, 5)
        refreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            _ = await self.currentAccessToken()
        }
    }

    private func apply(_ session: SupabaseSession) {
        stored = StoredAuth(
            accessToken: session.accessToken,
            refreshToken: session.refreshToken,
            expiresAt: session.expiresAt,
            userId: session.user.id,
            email: session.user.email,
            isAnonymous: false,
            anonymousUserId: nil
        )
        persist()
        state = .authenticated(
            userId: session.user.id,
            email: session.user.email,
            isAnonymous: session.user.isAnonymous
        )
        scheduleRefresh(expiresAt: session.expiresAt)
    }

    private func clearLocalSession() {
        refreshTask?.cancel()
        refreshTask = nil
        stored = StoredAuth()
        persist()
        state = .unauthenticated
        // Local profiles/settings/history are deliberately untouched.
        Task { await DeviceRegistration.shared.reset() }
    }

    // MARK: Device link (DeviceLinkAuthRepository.kt)

    public func startDeviceLink() {
        if case .starting = deviceLink { return }
        if case .waiting = deviceLink { return }
        deviceLinkTask?.cancel()
        deviceLinkTask = Task { [weak self] in
            await self?.runDeviceLink()
        }
    }

    public func cancelDeviceLink() {
        deviceLinkTask?.cancel()
        deviceLinkTask = nil
        deviceLink = .idle
    }

    private func runDeviceLink() async {
        errorMessage = nil
        deviceLink = .starting
        let nonce = UUID().uuidString.lowercased()
        let configuration = await client.configuration()
        let redirect = configuration.isCustom
            ? configuration.normalizedBackendURL + "/link"
            : "https://nuvio.tv/link"
        let deviceName = Host.current().localizedName ?? "Mac"
        do {
            let session = try await startDeviceSession(
                nonce: nonce,
                redirectBaseURL: redirect,
                deviceName: deviceName
            )
            deviceLink = .waiting(
                code: AuthStore.formatDeviceLinkCode(session.userCode),
                verificationURL: session.verificationURIComplete,
                isCompleting: false
            )
            try await pollDeviceSession(session: session, nonce: nonce)
        } catch is CancellationError {
            return
        } catch let error as DeviceLinkError {
            deviceLink = .failed(reason: error.message)
        } catch {
            deviceLink = .failed(reason: AuthStore.describe(error))
        }
    }

    private func startDeviceSession(
        nonce: String,
        redirectBaseURL: String,
        deviceName: String
    ) async throws -> DeviceLinkStart {
        let params: [String: Any] = [
            "p_device_nonce": nonce,
            "p_redirect_base_url": redirectBaseURL,
            "p_device_name": deviceName,
            "p_device_type": "mobile",
        ]
        let data = try await client.rpc("start_device_login_session", params: params, accessToken: nil)
        let rows = try JSONDecoder().decode([DeviceLinkStart].self, from: data)
        guard let first = rows.first,
              !first.deviceCode.isEmpty,
              !first.userCode.isEmpty,
              !first.verificationURIComplete.isEmpty else {
            throw DeviceLinkError(message: "Device link could not be started.")
        }
        return first
    }

    private func pollDeviceSession(session: DeviceLinkStart, nonce: String) async throws {
        let interval = UInt64(min(max(session.pollIntervalSeconds, 2), 10)) * 1_000_000_000
        var attempts = 0
        var consecutiveFailures = 0
        let maxAttempts = 120

        while attempts < maxAttempts {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: interval)
            attempts += 1
            let status: String
            do {
                let data = try await client.rpc(
                    "poll_tv_login_session",
                    params: ["p_code": session.deviceCode, "p_device_nonce": nonce],
                    accessToken: nil
                )
                let rows = try JSONDecoder().decode([DeviceLinkPoll].self, from: data)
                guard let first = rows.first else {
                    throw DeviceLinkError(message: "Device link session expired.")
                }
                status = first.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as DeviceLinkError {
                throw error
            } catch {
                consecutiveFailures += 1
                if consecutiveFailures >= 3 { throw error }
                continue
            }
            consecutiveFailures = 0

            switch status {
            case "pending":
                continue
            case "approved":
                deviceLink = .waiting(
                    code: AuthStore.formatDeviceLinkCode(session.userCode),
                    verificationURL: session.verificationURIComplete,
                    isCompleting: true
                )
                try await completeDeviceSession(deviceCode: session.deviceCode, nonce: nonce)
                return
            default:
                throw DeviceLinkError(message: "Device link session expired.")
            }
        }
        throw DeviceLinkError(message: "Device link session expired.")
    }

    private func completeDeviceSession(deviceCode: String, nonce: String) async throws {
        let body: [String: Any] = ["code": deviceCode, "device_nonce": nonce]
        let data = try await client.invokeFunction(
            "tv-logins-exchange",
            body: body,
            accessToken: nil
        )
        let exchange = try JSONDecoder().decode(DeviceLinkExchange.self, from: data)
        guard !exchange.accessToken.isEmpty, !exchange.refreshToken.isEmpty else {
            throw DeviceLinkError(message: "Device link exchange failed.")
        }
        // Upstream rejects an exchange without a positive lifetime instead of
        // inventing one (DeviceLinkAuthRepository.kt:178).
        guard let expiresIn = exchange.expiresIn, expiresIn > 0 else {
            throw DeviceLinkError(message: "Device link exchange returned no session lifetime.")
        }
        let resolvedUser: SupabaseUser
        if let fromExchange = exchange.user?.toUser() {
            resolvedUser = fromExchange
        } else if let fetched = try? await client.user(accessToken: exchange.accessToken) {
            resolvedUser = fetched
        } else {
            resolvedUser = SupabaseUser(id: "", email: nil, isAnonymous: false)
        }
        apply(SupabaseSession(
            accessToken: exchange.accessToken,
            refreshToken: exchange.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn)),
            user: resolvedUser
        ))
        await DeviceRegistration.shared.registerIfAuthenticated(force: true)
        deviceLink = .idle
    }

    static func formatDeviceLinkCode(_ value: String) -> String {
        let normalized = String(value.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(6))
        guard normalized.count > 3 else { return normalized }
        let split = normalized.index(normalized.startIndex, offsetBy: 3)
        return "\(normalized[..<split])-\(normalized[split...])"
    }

    // MARK: Persistence

    private static var storageFile: URL {
        StoreLocation.directory.appendingPathComponent("auth.json")
    }

    static func load(from file: URL) -> StoredAuth {
        guard let data = try? Data(contentsOf: file) else { return StoredAuth() }
        do {
            return try JSONDecoder().decode(StoredAuth.self, from: data)
        } catch {
            UnreadableFile.preserve(file, error: error)
            return StoredAuth()
        }
    }

    private static func load() -> StoredAuth {
        load(from: storageFile)
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(
                at: AuthStore.storageFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(stored)
            try data.write(to: AuthStore.storageFile, options: .atomic)
        } catch {
            print("[fastio] auth save failed: \(LogRedaction.redact(error.localizedDescription))")
        }
    }

    private static func describe(_ error: Error) -> String {
        if let supabase = error as? SupabaseError {
            return supabase.errorDescription ?? "Request failed."
        }
        return error.localizedDescription
    }
}

private struct DeviceLinkError: Error {
    let message: String
}

private struct DeviceLinkUser: Decodable {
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

// MARK: - Device-link wire shapes (DeviceLinkAuthRepository.kt)

private struct DeviceLinkStart: Decodable {
    let deviceCode: String
    let userCode: String
    let verificationURIComplete: String
    let pollIntervalSeconds: Int

    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURIComplete = "verification_uri_complete"
        case pollIntervalSeconds = "poll_interval_seconds"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceCode = (try? c.decode(String.self, forKey: .deviceCode)) ?? ""
        userCode = (try? c.decode(String.self, forKey: .userCode)) ?? ""
        verificationURIComplete = (try? c.decode(String.self, forKey: .verificationURIComplete)) ?? ""
        pollIntervalSeconds = (try? c.decode(Int.self, forKey: .pollIntervalSeconds)) ?? 3
    }
}

private struct DeviceLinkPoll: Decodable {
    let status: String
}

private struct DeviceLinkExchange: Decodable {
    let accessToken: String
    let refreshToken: String
    let tokenType: String?
    let expiresIn: Double?
    let user: DeviceLinkUser?

    enum CodingKeys: String, CodingKey {
        case user
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = (try? c.decode(String.self, forKey: .accessToken)) ?? ""
        refreshToken = (try? c.decode(String.self, forKey: .refreshToken)) ?? ""
        tokenType = try? c.decodeIfPresent(String.self, forKey: .tokenType)
        expiresIn = try? c.decodeIfPresent(Double.self, forKey: .expiresIn)
        user = try? c.decodeIfPresent(DeviceLinkUser.self, forKey: .user)
    }
}
