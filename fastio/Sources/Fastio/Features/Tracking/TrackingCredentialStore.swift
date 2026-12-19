import Foundation
import Combine
import CryptoKit

// MARK: - Tracker credential store
//
// Upstream persists tracker auth per profile through each provider's own
// storage (`TraktAuthStorage`, `SimklAuthStorage`, `MdbListAuthStorage`). The
// desktop app has no tracker keys in its build config (upstream reads them from
// the absent `local.properties`), so the client credentials are user-entered and
// stored here too, alongside the tokens, in one JSON document:
//
//   ~/Library/Application Support/fastio/tracking.json
//
// Everything is keyed by profile UUID so switching profiles swaps accounts the
// same way the source's `onProfileChanged` does.

public struct TrackerToken: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var username: String?
    public var accountID: Int?
    public var scope: String?

    // A queued stop belongs to one authorization. Keep its opaque identity
    // across token rotation, without putting credentials into the queue.
    private var originalGrant: String?
    var scrobbleGrant: String {
        originalGrant ?? Data(SHA256.hash(data: Data(accessToken.utf8))).base64EncodedString()
    }

    func refreshed(with replacement: TrackerToken) -> TrackerToken {
        var result = replacement
        result.originalGrant = scrobbleGrant
        result.accountID = accountID
        result.username = username
        return result
    }

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        username: String? = nil,
        accountID: Int? = nil,
        scope: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.username = username
        self.accountID = accountID
        self.scope = scope
    }

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSinceNow <= 60
    }
}

public struct TrackerAuthState: Codable, Sendable, Equatable {
    public var token: TrackerToken?
    public var pendingState: String?
    public var pendingVerifier: String?
    public var pendingStartedAt: Date?
    public var apiKey: String?
    public var enabled: Bool

    public init(
        token: TrackerToken? = nil,
        pendingState: String? = nil,
        pendingVerifier: String? = nil,
        pendingStartedAt: Date? = nil,
        apiKey: String? = nil,
        enabled: Bool = false
    ) {
        self.token = token
        self.pendingState = pendingState
        self.pendingVerifier = pendingVerifier
        self.pendingStartedAt = pendingStartedAt
        self.apiKey = apiKey
        self.enabled = enabled
    }

    /// OAuth session present. Write endpoints (history, scrobble) need this;
    /// an MDBList API key only authenticates read calls.
    public var isAuthenticated: Bool { token != nil }

    public var hasAPIKey: Bool {
        !(apiKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public var accountLabel: String? {
        if let username = token?.username, !username.isEmpty { return username }
        if let key = apiKey, !key.isEmpty { return "API key" }
        return nil
    }
}

public struct TrackerClientCredentials: Codable, Sendable, Equatable {
    public var traktClientID: String
    public var traktClientSecret: String
    public var simklClientID: String
    public var mdblistClientID: String

    public init(
        traktClientID: String = "",
        traktClientSecret: String = "",
        simklClientID: String = "",
        mdblistClientID: String = ""
    ) {
        self.traktClientID = traktClientID
        self.traktClientSecret = traktClientSecret
        self.simklClientID = simklClientID
        self.mdblistClientID = mdblistClientID
    }

    public func clientID(for provider: TrackingProviderId) -> String {
        switch provider {
        case .trakt: return traktClientID
        case .simkl: return simklClientID
        case .mdblist: return mdblistClientID
        }
    }

    public func hasCredentials(for provider: TrackingProviderId) -> Bool {
        switch provider {
        case .trakt: return !traktClientID.isEmpty && !traktClientSecret.isEmpty
        case .simkl: return !simklClientID.isEmpty
        case .mdblist: return !mdblistClientID.isEmpty
        }
    }
}

struct TrackingDocument: Codable {
    var credentials: TrackerClientCredentials
    var profiles: [String: [String: TrackerAuthState]]

    init(credentials: TrackerClientCredentials = TrackerClientCredentials(), profiles: [String: [String: TrackerAuthState]] = [:]) {
        self.credentials = credentials
        self.profiles = profiles
    }
}

public final class TrackingCredentialStore: ObservableObject {
    public static let shared = TrackingCredentialStore()

    @Published public private(set) var credentials: TrackerClientCredentials
    @Published public private(set) var profileStates: [String: [String: TrackerAuthState]]
    @Published public private(set) var activeProfileID: String?

    private var saveCancellable: AnyCancellable?

    public static var fileURL: URL {
        StoreLocation.directory.appendingPathComponent("tracking.json")
    }

    private init() {
        let document = Self.loadFromDisk()
        credentials = document.credentials
        profileStates = document.profiles
        activeProfileID = Settings.shared.activeProfileID?.uuidString
        saveCancellable = objectWillChange
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.save() }
    }

    // MARK: Profile binding

    /// Mirrors upstream `TrackingProviderRegistry.onProfileChanged`: called when
    /// the active profile changes so every provider reloads its own state.
    public func syncActiveProfile() {
        let id = Settings.shared.activeProfileID?.uuidString
        guard id != activeProfileID else { return }
        activeProfileID = id
    }

    /// 1-based profile index used by the Supabase sync RPCs (`p_profile_id`).
    /// Account-restored profiles carry the server value; local-only profiles
    /// fall back to their position so they still have a stable key.
    public var activeProfileIndex: Int {
        let settings = Settings.shared
        guard let id = settings.activeProfileID,
              let index = settings.profiles.firstIndex(where: { $0.id == id }) else { return 1 }
        return settings.profiles[index].profileIndex ?? (index + 1)
    }

    // MARK: Credentials

    public func setCredentials(_ value: TrackerClientCredentials) {
        guard credentials != value else { return }
        credentials = value
    }

    public func state(for provider: TrackingProviderId, profileID: String? = nil) -> TrackerAuthState {
        let key = profileID ?? activeProfileID ?? ""
        return profileStates[key]?[provider.rawValue] ?? TrackerAuthState()
    }

    public func update(
        _ provider: TrackingProviderId,
        profileID: String? = nil,
        _ mutate: (inout TrackerAuthState) -> Void
    ) {
        let key = profileID ?? activeProfileID ?? ""
        var states = profileStates[key] ?? [:]
        var state = states[provider.rawValue] ?? TrackerAuthState()
        mutate(&state)
        guard state != states[provider.rawValue] else { return }
        states[provider.rawValue] = state
        profileStates[key] = states
    }

    public func clear(_ provider: TrackingProviderId, profileID: String? = nil) {
        let key = profileID ?? activeProfileID ?? ""
        guard var states = profileStates[key] else { return }
        guard states.removeValue(forKey: provider.rawValue) != nil else { return }
        profileStates[key] = states
    }

    /// Drops tracker bindings for profiles that no longer exist locally.
    public func clearProfiles(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        var states = profileStates
        for key in keys { states.removeValue(forKey: key) }
        if states != profileStates { profileStates = states }
    }

    public func isConnected(_ provider: TrackingProviderId) -> Bool {
        let value = state(for: provider)
        return value.isAuthenticated || value.hasAPIKey
    }

    /// True when the provider has an OAuth session and can accept writes.
    public func hasWriteSession(_ provider: TrackingProviderId) -> Bool {
        state(for: provider).isAuthenticated
    }

    // MARK: Persistence

    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: StoreLocation.directory,
                withIntermediateDirectories: true
            )
            let document = TrackingDocument(credentials: credentials, profiles: profileStates)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(document)
            try data.write(to: Self.fileURL, options: .atomic)
        } catch {
            print("[fastio] tracking credentials save failed: \(error.localizedDescription)")
        }
    }

    static func load(from file: URL) -> TrackingDocument {
        guard let raw = try? Data(contentsOf: file) else { return TrackingDocument() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(TrackingDocument.self, from: raw)
        } catch {
            UnreadableFile.preserve(file, error: error)
            return TrackingDocument()
        }
    }

    private static func loadFromDisk() -> TrackingDocument {
        load(from: fileURL)
    }
}
