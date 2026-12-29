import Foundation
import Combine

// MARK: - Account profile restore
//
// Port of upstream core/sync/ProfileSettingsSync.kt + SyncManager.kt +
// ProfileRepository.kt (pullProfiles) + ProviderCredentialSync.kt.
//
// Restore pulls, for the signed-in account:
//   • profiles                → RPC `sync_pull_profiles` (returns rows directly)
//   • per-profile addons      → GET /rest/v1/addons?select=…&profile_id=eq.N&order=sort_order.asc
//   • per-profile debrid keys → RPC `sync_pull_provider_credentials` {p_profile_id}
//   • per-profile playback     → RPC `sync_pull_profile_settings_blob`
//                                {p_profile_id, p_platform:"mobile"} → settings_json.features.player_settings
// and materialises them into Settings.shared.

public struct RestoreSummary: Sendable {
    public var profileCount: Int = 0
    public var addonCount: Int = 0
    public var debridCount: Int = 0
    public var playbackCount: Int = 0
    public var lockedProfileCount: Int = 0
    public var message: String = ""
}

struct RemoteProfile: Decodable, Sendable {
    let id: String?
    let userId: String?
    let profileIndex: Int
    let hasExplicitProfileIndex: Bool
    let name: String
    let avatarColorHex: String
    let avatarID: String?
    let avatarURL: String?
    let backgroundID: String?
    let backgroundURL: String?
    let usesPrimaryAddons: Bool
    let usesPrimaryPlugins: Bool
    let pinEnabled: Bool
    let pinLockedUntil: Date?

    enum CodingKeys: String, CodingKey {
        case id, name
        case userId = "user_id"
        case profileIndex = "profile_index"
        case avatarColorHex = "avatar_color_hex"
        case avatarID = "avatar_id"
        case avatarURL = "avatar_url"
        case backgroundID = "profile_background_id"
        case backgroundURL = "profile_background_url"
        case usesPrimaryAddons = "uses_primary_addons"
        case usesPrimaryPlugins = "uses_primary_plugins"
        case pinEnabled = "pin_enabled"
        case pinLockedUntil = "pin_locked_until"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        userId = try? c.decodeIfPresent(String.self, forKey: .userId)
        let index = try? c.decode(Int.self, forKey: .profileIndex)
        profileIndex = index ?? 1
        hasExplicitProfileIndex = index.map { $0 > 0 } ?? false
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        avatarColorHex = (try? c.decode(String.self, forKey: .avatarColorHex)) ?? "#0A84FF"
        avatarID = try? c.decodeIfPresent(String.self, forKey: .avatarID)
        avatarURL = try? c.decodeIfPresent(String.self, forKey: .avatarURL)
        backgroundID = try? c.decodeIfPresent(String.self, forKey: .backgroundID)
        backgroundURL = try? c.decodeIfPresent(String.self, forKey: .backgroundURL)
        usesPrimaryAddons = (try? c.decode(Bool.self, forKey: .usesPrimaryAddons)) ?? false
        usesPrimaryPlugins = (try? c.decode(Bool.self, forKey: .usesPrimaryPlugins)) ?? false
        pinEnabled = (try? c.decode(Bool.self, forKey: .pinEnabled)) ?? false
        let rawLockedUntil = try? c.decodeIfPresent(LenientDate.self, forKey: .pinLockedUntil)
        pinLockedUntil = rawLockedUntil?.value
    }
}

struct RemoteAddon: Decodable, Sendable {
    let url: String
    let name: String?
    let enabled: Bool?
    let sortOrder: Int?

    enum CodingKeys: String, CodingKey {
        case url, name, enabled
        case sortOrder = "sort_order"
    }
}

private struct RemoteCredential: Decodable, Sendable {
    let provider: String
    let credentialJSON: [String: LenientString]

    enum CodingKeys: String, CodingKey {
        case provider
        case credentialJSON = "credential_json"
    }
}

private struct LenientString: Decodable, Sendable {
    let value: String?
    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(String.self)
    }
}

/// Supabase `timestamptz` arrives as an ISO-8601 string (sometimes with
/// fractional seconds, sometimes as epoch millis); parse either, or nil.
private struct LenientDate: Decodable {
    let value: Date?

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let text = try? c.decode(String.self) {
            value = LenientDate.parse(text)
        } else if let number = try? c.decode(Double.self) {
            value = Date(timeIntervalSince1970: number > 1_000_000_000_000 ? number / 1000 : number)
        } else {
            value = nil
        }
    }

    static func parse(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

private struct RemoteSettingsRow: Decodable, Sendable {
    let settingsJSON: SettingsBlob?
    enum CodingKeys: String, CodingKey {
        case settingsJSON = "settings_json"
    }
}

private struct SettingsBlob: Decodable, Sendable {
    let features: [String: [String: SyncValue]]?
}

struct RemoteProfileLock: Decodable, Sendable {
    let profileIndex: Int
    let pinEnabled: Bool
    let pinLockedUntil: Date?

    enum CodingKeys: String, CodingKey {
        case profileIndex = "profile_index"
        case pinEnabled = "pin_enabled"
        case pinLockedUntil = "pin_locked_until"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A missing index or flag cannot stand in for an unlocked primary.
        profileIndex = try c.decode(Int.self, forKey: .profileIndex)
        pinEnabled = try c.decode(Bool.self, forKey: .pinEnabled)
        let rawLockedUntil = try? c.decodeIfPresent(LenientDate.self, forKey: .pinLockedUntil)
        pinLockedUntil = rawLockedUntil?.value
    }
}

private struct SyncValue: Decodable, Sendable {
    let type: String
    let stringValue: String?
    let boolValue: Bool?
    let intValue: Int?
    let doubleValue: Double?

    enum CodingKeys: String, CodingKey { case type, value }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decode(String.self, forKey: .type)) ?? ""
        if let s = try? c.decode(String.self, forKey: .value) {
            stringValue = s
            boolValue = nil
            intValue = nil
            doubleValue = nil
        } else if let b = try? c.decode(Bool.self, forKey: .value) {
            stringValue = nil
            boolValue = b
            intValue = nil
            doubleValue = nil
        } else if let i = try? c.decode(Int.self, forKey: .value) {
            stringValue = nil
            boolValue = nil
            intValue = i
            doubleValue = Double(i)
        } else if let d = try? c.decode(Double.self, forKey: .value) {
            stringValue = nil
            boolValue = nil
            intValue = Int(d)
            doubleValue = d
        } else {
            stringValue = nil
            boolValue = nil
            intValue = nil
            doubleValue = nil
        }
    }
}

/// The transport has no access to live Settings. All requests in a restore
/// use the same validated token, including profiles inheriting primary addons.
struct ProfileRestoreSource: Sendable {
    enum Resource: Hashable, Sendable {
        case settings(Int), credentials(Int), addons(Int)
    }

    typealias ManifestReader = @Sendable (InstalledAddon) async -> AddonManifest?
    let read: @Sendable (Resource) async -> Data?
    let manifest: ManifestReader

    static func live(client: SupabaseClient, token: String) -> Self {
        Self(read: { resource in
            switch resource {
            case .settings(let index):
                return try? await client.rpc("sync_pull_profile_settings_blob",
                    params: ["p_profile_id": index, "p_platform": "mobile"], accessToken: token)
            case .credentials(let index):
                return try? await client.rpc("sync_pull_provider_credentials",
                    params: ["p_profile_id": index], accessToken: token)
            case .addons(let index):
                let query = [
                    URLQueryItem(name: "select", value: "url,name,enabled,sort_order"),
                    URLQueryItem(name: "profile_id", value: "eq.\(index)"),
                    URLQueryItem(name: "order", value: "sort_order.asc")
                ]
                return try? await client.select(table: "addons", query: query, accessToken: token)
            }
        }, manifest: { addon in
            guard let client = addon.makeClient() else { return nil }
            return try? await client.fetchManifest()
        })
    }
}

struct RestoredProfileResources: Sendable {
    let remote: RemoteProfile
    fileprivate let player: [String: SyncValue]?
    fileprivate let credentials: [RemoteCredential]
    let addons: [InstalledAddon]
}

@MainActor
public final class ProfileRestore: ObservableObject {
    public static let shared = ProfileRestore()

    @Published public private(set) var isRestoring = false
    @Published public private(set) var progress: Double = 0
    @Published public private(set) var statusText = ""
    @Published public private(set) var summary: RestoreSummary?
    @Published public var errorMessage: String?

    private let client = SupabaseClient.shared

    private struct BuiltProfile {
        let profile: Profile
        let data: ProfileData
        let debridKeys: Int
        let playbackMapped: Bool
    }

    private var authObservation: AnyCancellable?
    private var autoRestoredUserID: String?
    private var pendingAutoRestore: String?
    private var started = false

    /// Called once at launch. Mirrors AppGate: whenever auth becomes
    /// Authenticated (sign-in, device link, or restored session) profiles are
    /// pulled immediately. The Restore button stays as a manual retry.
    public func start() {
        guard !started else { return }
        started = true
        authObservation = AuthStore.shared.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                guard case .authenticated(let userID, _, let anonymous) = state,
                      !anonymous, !userID.isEmpty else {
                    self.autoRestoredUserID = nil
                    self.pendingAutoRestore = nil
                    return
                }
                guard self.autoRestoredUserID != userID else { return }
                self.autoRestoredUserID = userID
                if self.isRestoring {
                    self.pendingAutoRestore = userID
                } else {
                    self.startRestore(for: userID)
                }
            }
    }

    private func startRestore(for userID: String) {
        Task { @MainActor in
            guard AuthStore.shared.state.userId == userID else { return }
            await restoreProfilesFromAccount()
        }
    }

    public func restoreProfilesFromAccount() async {
        guard !isRestoring else { return }
        errorMessage = nil
        summary = nil
        progress = 0
        statusText = "Checking account…"
        let auth = AuthStore.shared
        guard let owner = auth.state.userId, !owner.isEmpty, !auth.state.isAnonymous else {
            errorMessage = "Sign in to an account before restoring profiles."
            return
        }
        guard Settings.shared.settingsAvailable else {
            errorMessage = "Could not read local settings. Check folder permissions before restoring."
            return
        }

        // Claim the flight before the first suspension. A new account arriving
        // during the pull gets its own restore once this one has unwound.
        isRestoring = true
        defer {
            isRestoring = false
            if let next = pendingAutoRestore {
                pendingAutoRestore = nil
                startRestore(for: next)
            }
        }
        let revision = auth.accountRevision
        let backend = await client.configuration().normalizedBackendURL
        @MainActor func current() async -> Bool {
            guard !Task.isCancelled, auth.accountRevision == revision, auth.state.userId == owner else { return false }
            let liveBackend = await client.configuration().normalizedBackendURL
            return !Task.isCancelled && liveBackend == backend && auth.accountRevision == revision && auth.state.userId == owner
        }
        guard auth.accountRevision == revision, let token = await auth.currentAccessToken() else {
            if auth.accountRevision == revision { errorMessage = "Sign in to an account before restoring profiles." }
            return
        }
        guard await current() else { return }

        do {
            statusText = "Fetching profiles…"
            let data = try await client.rpc("sync_pull_profiles", accessToken: token)
            guard await current() else { return }
            let remotes = try JSONDecoder().decode([RemoteProfile].self, from: data)
            guard !remotes.isEmpty else {
                summary = RestoreSummary(message: "No profiles found on this account.")
                progress = 1
                statusText = "Nothing to restore"
                return
            }

            let sorted = try Self.validatedProfiles(remotes, owner: owner)
            let locks = try await fetchProfileLocks(token: token)
            guard await current() else { return }
            progress = 0.1
            statusText = "Restoring profile settings and addons…"
            let resources = try await Self.fetchResources(for: sorted, source: .live(client: client, token: token))

            // No suspension between final validation, reading the latest local
            // values (including local PINs), and the ordered, single commit.
            guard await current() else { return }
            progress = 0.9
            statusText = "Applying to this device…"
            let settings = Settings.shared
            let result = Self.merge(resources, locks: locks, owner: owner, backend: backend,
                                    into: settings.profileRestoreSnapshot())
            let previous = settings.activeProfileID
            let selectedID = result.document.activeProfileID
            settings.profiles = result.document.profiles
            settings.perProfile = result.document.perProfile
            settings.activeProfileID = selectedID
            if previous != selectedID {
                // A pull does not unlock a PIN. Retarget history before the
                // hard flush so the old rows cannot overwrite the new file.
                settings.restoreActiveWatchHistory()
                settings.applyPlayerEnvironment()
            }
            settings.saveNow()
            progress = 1

            if let selected = settings.profiles.first(where: { $0.id == selectedID }),
               let profileIndex = selected.profileIndex {
                // A cached account can complete before the asynchronous launch
                // read. Never advance library cursors against placeholder data.
                guard LibraryStore.shared.hydrate(), CollectionStore.shared.hydrate() else {
                    summary = result.summary
                    statusText = "Profiles restored. Could not read the local library to sync it."
                    return
                }
                statusText = "Syncing library and history…"
                async let library: Void = AccountSyncService.shared.pullLibraryAndCollections(
                    profileIndex: profileIndex, token: token
                )
                // The first tracking observation also pulls the current profile.
                if InteractiveLaunchServices.shared.trackingStarted { TrackingSyncService.shared.syncNow() }
                await library
                guard await current() else { return }
            }
            summary = result.summary
            statusText = "Restore complete"
        } catch {
            guard await current() else { return }
            if let supabase = error as? SupabaseError, supabase.isInvalidSession {
                auth.invalidateSession()
            }
            errorMessage = (error as? SupabaseError)?.errorDescription ?? error.localizedDescription
            statusText = "Restore failed"
        }
    }

    nonisolated static func validatedProfiles(_ remotes: [RemoteProfile], owner: String) throws -> [RemoteProfile] {
        guard !owner.isEmpty, remotes.allSatisfy({ $0.userId == nil || $0.userId == owner }),
              Set(remotes.map(\.profileIndex)).count == remotes.count,
              remotes.allSatisfy({ $0.profileIndex > 0 }) else {
            throw ProfilePINRecovery.Failure.unconfirmed
        }
        return remotes.sorted { $0.profileIndex < $1.profileIndex }
    }

    private func fetchProfileLocks(token: String) async throws -> [Int: RemoteProfileLock] {
        // Older servers only include lock fields on the profile rows.
        guard let data = try? await client.rpc("sync_pull_profile_locks", accessToken: token) else { return [:] }
        return try Self.validatedLocks(data)
    }

    nonisolated static func validatedLocks(_ data: Data) throws -> [Int: RemoteProfileLock] {
        guard let rows = try? JSONDecoder().decode([RemoteProfileLock].self, from: data) else {
            throw ProfilePINRecovery.Failure.unconfirmed
        }
        var result: [Int: RemoteProfileLock] = [:]
        for row in rows {
            guard row.profileIndex > 0, result[row.profileIndex] == nil else {
                throw ProfilePINRecovery.Failure.unconfirmed
            }
            result[row.profileIndex] = row
        }
        return result
    }

    /// Minimal push path: mirrors ProfileRepository.pushProfiles —
    /// RPC `sync_push_profiles` {p_client_max_profiles, p_profiles, p_origin_client_id}.
    public func pushProfilesToAccount() async {
        guard let token = await AuthStore.shared.currentAccessToken() else {
            errorMessage = "Sign in to an account before pushing profiles."
            return
        }
        let profiles = Settings.shared.profiles
        let payload = profiles.enumerated().map { index, profile -> [String: Any] in
            var row: [String: Any] = [
                "profile_index": profile.profileIndex ?? (index + 1),
                "name": profile.name,
                "avatar_color_hex": profile.avatarColorHex,
                "uses_primary_addons": profile.usesPrimaryAddons,
                "uses_primary_plugins": profile.usesPrimaryPlugins,
            ]
            if let value = profile.avatarID { row["avatar_id"] = value }
            if let value = profile.avatarURL { row["avatar_url"] = value }
            if let value = profile.backgroundID { row["profile_background_id"] = value }
            if let value = profile.backgroundURL { row["profile_background_url"] = value }
            return row
        }
        let params: [String: Any] = [
            "p_client_max_profiles": Profile.maxProfiles,
            "p_profiles": payload,
            "p_origin_client_id": Self.syncClientID(),
        ]
        do {
            _ = try await client.rpc("sync_push_profiles", params: params, accessToken: token)
            await AccountSyncService.shared.pushCurrentProfile()
        } catch {
            errorMessage = (error as? SupabaseError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: Per-profile fetch

    nonisolated static let manifestConcurrency = 4

    /// A fixed-size sliding window, shared by all profiles in a restore. Keys
    /// retain response identity regardless of completion order. Individual
    /// optional reads keep the same best-effort fallbacks as the serial path.
    private nonisolated static func readBounded<Key: Hashable & Sendable, Value: Sendable>(
        _ keys: [Key], limit: Int, read: @escaping @Sendable (Key) async -> Value?
    ) async -> [Key: Value] {
        await withTaskGroup(of: (Key, Value?).self) { group in
            var iterator = keys.makeIterator()
            var result: [Key: Value] = [:]
            for _ in 0..<limit {
                guard !Task.isCancelled, let key = iterator.next() else { break }
                group.addTask { (key, await read(key)) }
            }
            while let (key, value) = await group.next() {
                guard !Task.isCancelled else { group.cancelAll(); break }
                result[key] = value
                if let next = iterator.next() {
                    group.addTask { (next, await read(next)) }
                }
            }
            return result
        }
    }

    /// Called only after validating the account, ordered profiles and locks.
    /// Manifest requests can overlap slow settings or credential responses.
    nonisolated static func fetchResources(for sorted: [RemoteProfile], source: ProfileRestoreSource) async throws
        -> [RestoredProfileResources] {
        try Task.checkCancellation()
        guard let primary = sorted.first?.profileIndex else { return [] }
        let requests: [ProfileRestoreSource.Resource] = sorted.flatMap {
            [.settings($0.profileIndex), .credentials($0.profileIndex)]
        }
        let addonIndices = sorted.map { $0.usesPrimaryAddons ? primary : $0.profileIndex }
        async let configuration = readBounded(requests, limit: 4, read: source.read)
        async let installations = fetchAddons(indices: addonIndices, source: source)
        let (responses, addons) = await (configuration, installations)
        try Task.checkCancellation()

        return zip(sorted, addonIndices).map { remote, index in
            let decoder = JSONDecoder()
            let settings = responses[.settings(remote.profileIndex)].flatMap {
                try? decoder.decode([RemoteSettingsRow].self, from: $0)
            }
            let credentials = responses[.credentials(remote.profileIndex)].flatMap {
                try? decoder.decode([RemoteCredential].self, from: $0)
            }
            var installed = addons[index] ?? []
            // A shared fetch must not create shared local installation IDs.
            if index != remote.profileIndex {
                for offset in installed.indices { installed[offset].id = UUID() }
            }
            return RestoredProfileResources(remote: remote,
                player: settings?.first?.settingsJSON?.features?["player_settings"],
                credentials: credentials ?? [], addons: installed)
        }
    }

    private nonisolated static func fetchAddons(indices: [Int], source: ProfileRestoreSource) async -> [Int: [InstalledAddon]] {
        var seen = Set<Int>()
        let unique = indices.filter { seen.insert($0).inserted }
        let lists = await readBounded(unique, limit: 2) { index in await source.read(.addons(index)) }
        guard !Task.isCancelled else { return [:] }
        let groups = lists.mapValues(installedAddons)
        let all = unique.flatMap { groups[$0] ?? [] }
        let loaded = await loadManifests(all, read: source.manifest)
        var offset = 0
        var result: [Int: [InstalledAddon]] = [:]
        for index in unique {
            let count = groups[index]?.count ?? 0
            result[index] = Array(loaded[offset..<(offset + count)])
            offset += count
        }
        return result
    }

    private static func buildProfile(
        _ resources: RestoredProfileResources, fallbackIndex: Int, lock: RemoteProfileLock?,
        owner: String, backend: String, existing: Profile?, existingData: ProfileData?
    ) -> BuiltProfile {
        let remote = resources.remote
        let color = Self.validColor(remote.avatarColorHex)
            ?? Profile.colorChoices[fallbackIndex % Profile.colorChoices.count]
        let emoji = existing?.avatarEmoji
            ?? Profile.emojiChoices[fallbackIndex % Profile.emojiChoices.count]
        var profile = Profile(
            id: existing?.id ?? UUID(),
            name: displayName(remote, index: fallbackIndex),
            avatarEmoji: emoji,
            avatarColorHex: color,
            createdAt: existing?.createdAt ?? Date(),
            profileIndex: remote.profileIndex,
            usesPrimaryAddons: remote.usesPrimaryAddons,
            usesPrimaryPlugins: remote.usesPrimaryPlugins,
            avatarID: remote.avatarID,
            avatarURL: remote.avatarURL,
            backgroundID: remote.backgroundID,
            backgroundURL: remote.backgroundURL,
            pinEnabled: (lock?.pinEnabled ?? remote.pinEnabled) || (existing?.pinHash != nil),
            pinLockedUntil: lock?.pinLockedUntil ?? remote.pinLockedUntil
        )
        if remote.hasExplicitProfileIndex && (remote.userId == nil || remote.userId == owner) {
            profile.remoteOwnerID = owner
            profile.remoteOwnerBackend = backend
        }
        // A locally verified PIN stays enforced; the server never sends it back.
        profile.pinHash = existing?.pinHash

        // Apply in the original order, always starting from current local values.
        var playback = existingData?.playback ?? PlaybackSettings()
        let playbackMapped = resources.player.map { Self.applyPlayback(&playback, player: $0) } ?? false
        let (debrid, debridKeyCount) = Self.buildDebrid(resources.credentials, into: existingData?.debrid ?? DebridSettings())
        return BuiltProfile(
            profile: profile,
            data: ProfileData(addons: resources.addons, debrid: debrid, playback: playback),
            debridKeys: debridKeyCount,
            playbackMapped: playbackMapped
        )
    }

    private nonisolated static func installedAddons(_ data: Data) -> [InstalledAddon] {
        guard let rows = try? JSONDecoder().decode([RemoteAddon].self, from: data) else { return [] }
        var seen = Set<String>()
        var result: [InstalledAddon] = []
        for row in rows {
            let manifestURL = Self.ensureManifestSuffix(row.url)
            guard !manifestURL.isEmpty, seen.insert(manifestURL).inserted else { continue }
            let name = row.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(InstalledAddon(
                name: (name?.isEmpty == false ? name! : Self.nameFromURL(manifestURL)),
                manifestURL: manifestURL,
                order: row.sortOrder ?? result.count,
                enabled: row.enabled ?? true
            ))
        }
        return result
    }

    // MARK: Merge

    /// Apply in server index order, retaining the local profile list, watch
    /// history, addon identities, and active account profile when still present.
    static func merge(_ resources: [RestoredProfileResources], locks: [Int: RemoteProfileLock],
                      owner: String, backend: String, into local: AppData) -> (document: AppData, summary: RestoreSummary) {
        var document = local
        var accountIDs: [UUID] = []
        var summary = RestoreSummary()
        for (offset, row) in resources.enumerated() {
            let remote = row.remote
            let existing = local.profiles.first {
                ProfilePINRecovery.matchesRestored($0, index: remote.profileIndex, owner: owner,
                                                   backend: backend, serverID: remote.id)
            }
            let item = buildProfile(row, fallbackIndex: offset, lock: locks[remote.profileIndex],
                                    owner: owner, backend: backend, existing: existing,
                                    existingData: existing.flatMap { local.perProfile[$0.id.uuidString] })
            accountIDs.append(item.profile.id)
            let key = item.profile.id.uuidString
            if let index = document.profiles.firstIndex(where: { $0.id == item.profile.id }) {
                document.profiles[index] = item.profile
            } else {
                document.profiles.append(item.profile)
            }
            var data = document.perProfile[key] ?? ProfileData()
            data.addons = mergeAddons(local: data.addons, remote: item.data.addons)
            data.debrid = item.data.debrid
            data.playback = item.data.playback
            document.perProfile[key] = data
            summary.addonCount += item.data.addons.count
            summary.debridCount += item.debridKeys
            if item.playbackMapped { summary.playbackCount += 1 }
            if remote.pinEnabled { summary.lockedProfileCount += 1 }
        }
        if let previous = local.activeProfileID, accountIDs.contains(previous) {
            document.activeProfileID = previous
        } else {
            document.activeProfileID = accountIDs.first ?? local.activeProfileID ?? document.profiles.first?.id
        }
        summary.profileCount = accountIDs.count
        summary.message = "Restored \(summary.profileCount) profile(s), \(summary.addonCount) addon(s), "
            + "\(summary.debridCount) debrid credential(s)."
        if summary.lockedProfileCount > 0 {
            summary.message += " \(summary.lockedProfileCount) profile PIN lock(s) stay on the account and were not copied."
        }
        return (document, summary)
    }

    private static func mergeAddons(
        local: [InstalledAddon],
        remote: [InstalledAddon]
    ) -> [InstalledAddon] {
        var result = local
        for addon in remote {
            let url = ensureManifestSuffix(addon.manifestURL)
            if let index = result.firstIndex(where: {
                ensureManifestSuffix($0.manifestURL) == url
            }) {
                result[index].name = addon.name
                result[index].enabled = addon.enabled
                result[index].order = addon.order
                if let manifest = addon.manifest { result[index].manifest = manifest }
            } else {
                result.append(addon)
            }
        }
        return result.sorted { lhs, rhs in
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    // MARK: Static helpers

    private static func displayName(_ remote: RemoteProfile, index: Int) -> String {
        let trimmed = remote.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Profile \(index + 1)" : trimmed
    }

    static func validColor(_ hex: String) -> String? {
        let value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let normalized = value.hasPrefix("#") ? value : "#\(value)"
        let digits = normalized.dropFirst()
        guard digits.count == 6 || digits.count == 8,
              digits.allSatisfy({ $0.isHexDigit }) else { return nil }
        return normalized
    }

    /// Mirrors AddonRepository.ensureManifestSuffix.
    nonisolated static func ensureManifestSuffix(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let querySplit = trimmed.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var path = querySplit.first.map(String.init) ?? trimmed
        let query = querySplit.count > 1 ? String(querySplit[1]) : ""
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/manifest.json") { path += "/manifest.json" }
        return query.isEmpty ? path : "\(path)?\(query)"
    }

    nonisolated static func nameFromURL(_ urlString: String) -> String {
        guard let url = URL(string: urlString), let host = url.host else { return urlString }
        return host
    }

    nonisolated static func loadManifests(
        _ addons: [InstalledAddon],
        read: @escaping ProfileRestoreSource.ManifestReader = { addon in
            guard let client = addon.makeClient() else { return nil }
            return try? await client.fetchManifest()
        }
    ) async -> [InstalledAddon] {
        var first: [String: InstalledAddon] = [:]
        var urls: [String] = []
        for addon in addons where first[addon.manifestURL] == nil {
            urls.append(addon.manifestURL)
            first[addon.manifestURL] = addon
        }
        let manifests: [String: AddonManifest] = await readBounded(urls, limit: manifestConcurrency) { [first] url in
            guard let addon = first[url] else { return nil }
            return await read(addon)
        }
        return addons.map { addon in
            var updated = addon
            if let manifest = manifests[addon.manifestURL] { updated.manifest = manifest }
            return updated
        }
    }

    private static func buildDebrid(
        _ rows: [RemoteCredential],
        into existing: DebridSettings
    ) -> (DebridSettings, Int) {
        var settings = existing
        var count = 0
        for row in rows {
            guard row.provider.hasPrefix("debrid:") else { continue }
            let provider = String(row.provider.dropFirst("debrid:".count))
            let key = row.credentialJSON["api_key"]?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !key.isEmpty else { continue }
            count += 1
            settings.setAPIKey(key, for: provider)
        }
        if count > 0 { settings.enabled = true }
        return (settings, count)
    }

    private static func applyPlayback(
        _ playback: inout PlaybackSettings,
        player: [String: SyncValue]
    ) -> Bool {
        var mapped = false
        func string(_ key: String) -> String? {
            guard let value = player[key]?.stringValue, !value.isEmpty else { return nil }
            mapped = true
            return value
        }
        func bool(_ key: String) -> Bool? {
            guard let value = player[key]?.boolValue else { return nil }
            mapped = true
            return value
        }
        func int(_ key: String) -> Int? {
            guard let value = player[key]?.intValue else { return nil }
            mapped = true
            return value
        }

        if let value = string("preferred_audio_language") { playback.preferredAudioLanguage = value }
        if let value = string("secondary_preferred_audio_language") {
            playback.secondaryPreferredAudioLanguage = value
        }
        if let value = string("preferred_subtitle_language") { playback.preferredSubtitleLanguage = value }
        if let value = string("secondary_preferred_subtitle_language") {
            playback.secondaryPreferredSubtitleLanguage = value
        }
        if let value = bool("stream_auto_play_next_episode_enabled") {
            playback.autoplayNextEpisode = value
        }
        if let value = bool("stream_auto_play_enabled") { playback.autoPlayStreams = value }
        if let value = int("stream_auto_play_timeout_seconds") {
            playback.streamAutoPlayTimeoutSeconds = value
        }
        if let value = bool("show_loading_overlay") { playback.showLoadingOverlay = value }
        if let value = bool("external_player_enabled") { playback.externalPlayerEnabled = value }
        if let value = bool("subtitle_show_only_preferred_languages") {
            playback.showPreferredSubtitlesOnly = value
        }
        if let value = bool("stream_reuse_last_link_enabled") { playback.reuseLastLink = value }
        if let value = int("stream_reuse_last_link_cache_hours") {
            playback.lastLinkCacheHours = value
        }
        if let value = bool("skip_intro_enabled") { playback.skipIntroEnabled = value }
        if let value = bool("animeskip_enabled") { playback.animeSkipEnabled = value }
        if let value = bool("auto_skip_segment_types") { playback.skipSegmentsEnabled = value }
        if let value = bool("auto_skip_post_credits") { playback.skipOutro = value }
        if let value = bool("preload_next_episode_sources") {
            playback.preloadNextEpisodeSources = value
        }
        if let value = bool("vod_cache_enabled") { playback.vodCacheEnabled = value }
        if let value = int("vod_cache_size_mb") { playback.vodCacheSizeMB = value }
        if let value = bool("buffer_engine_enabled") { playback.bufferEngineEnabled = value }
        if let value = string("subtitle_text_color") {
            playback.subtitleStyle.textColorHex = value
        }
        if let value = string("subtitle_outline_color") {
            playback.subtitleStyle.outlineColorHex = value
        }
        if let value = bool("subtitle_outline_enabled") {
            playback.subtitleStyle.outlineEnabled = value
        }
        if let value = int("subtitle_font_size_sp") { playback.subtitleStyle.fontSize = value }
        if let value = int("subtitle_bottom_offset") { playback.subtitleStyle.bottomOffset = Double(value) }
        return mapped
    }

    static func syncClientID() -> String {
        let file = StoreLocation.directory.appendingPathComponent("sync-client-id")
        if let existing = try? String(contentsOf: file, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 16, trimmed.count <= 96 { return trimmed }
        }
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let suffix = String((0..<32).map { _ in alphabet.randomElement()! })
        let id = "nuvio-mobile-\(suffix)"
        try? FileManager.default.createDirectory(at: StoreLocation.directory, withIntermediateDirectories: true)
        try? id.write(to: file, atomically: true, encoding: .utf8)
        return id
    }
}
