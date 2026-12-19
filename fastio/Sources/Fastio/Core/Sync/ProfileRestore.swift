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

struct RemoteProfile: Decodable {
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

struct RemoteAddon: Decodable {
    let url: String
    let name: String?
    let enabled: Bool?
    let sortOrder: Int?

    enum CodingKeys: String, CodingKey {
        case url, name, enabled
        case sortOrder = "sort_order"
    }
}

private struct RemoteCredential: Decodable {
    let provider: String
    let credentialJSON: [String: LenientString]

    enum CodingKeys: String, CodingKey {
        case provider
        case credentialJSON = "credential_json"
    }
}

private struct LenientString: Decodable {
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

private struct RemoteSettingsRow: Decodable {
    let settingsJSON: SettingsBlob?
    enum CodingKeys: String, CodingKey {
        case settingsJSON = "settings_json"
    }
}

private struct SettingsBlob: Decodable {
    let features: [String: [String: SyncValue]]?
}

struct RemoteProfileLock: Decodable {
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
        profileIndex = (try? c.decode(Int.self, forKey: .profileIndex)) ?? 1
        pinEnabled = (try? c.decode(Bool.self, forKey: .pinEnabled)) ?? false
        let rawLockedUntil = try? c.decodeIfPresent(LenientDate.self, forKey: .pinLockedUntil)
        pinLockedUntil = rawLockedUntil?.value
    }
}

private struct SyncValue: Decodable {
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
        let remote: RemoteProfile
        let profile: Profile
        let data: ProfileData
        let debridKeys: Int
        let playbackMapped: Bool
    }

    private var authObservation: AnyCancellable?
    private var autoRestoredUserID: String?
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
                      !anonymous else {
                    if !state.isLoggedIn { self.autoRestoredUserID = nil }
                    return
                }
                guard self.autoRestoredUserID != userID else { return }
                self.autoRestoredUserID = userID
                Task { await self.restoreProfilesFromAccount() }
            }
    }

    public func restoreProfilesFromAccount() async {
        guard !isRestoring else { return }
        errorMessage = nil
        summary = nil
        progress = 0
        statusText = "Checking account…"

        let owner = AuthStore.shared.state.userId
        let backend = await client.configuration().normalizedBackendURL
        guard let owner, !owner.isEmpty, let token = await AuthStore.shared.currentAccessToken(), AuthStore.shared.state.userId == owner else {
            errorMessage = "Sign in to an account before restoring profiles."
            reset()
            return
        }

        isRestoring = true
        defer { isRestoring = false }

        do {
            statusText = "Fetching profiles…"
            let data = try await client.rpc("sync_pull_profiles", accessToken: token)
            let remotes = try JSONDecoder().decode([RemoteProfile].self, from: data)
            guard !remotes.isEmpty else {
                summary = RestoreSummary(message: "No profiles found on this account.")
                progress = 1
                statusText = "Nothing to restore"
                return
            }

            guard remotes.allSatisfy({ $0.userId == nil || $0.userId == owner }),
                  Set(remotes.map(\.profileIndex)).count == remotes.count,
                  remotes.allSatisfy({ $0.profileIndex > 0 }) else {
                throw ProfilePINRecovery.Failure.unconfirmed
            }
            let sorted = remotes.sorted { $0.profileIndex < $1.profileIndex }
            let locks = await fetchProfileLocks(token: token)
            var built: [BuiltProfile] = []
            var totalAddons = 0
            var totalDebrid = 0
            var playbackCount = 0
            var locked = 0
            let primaryIndex = sorted.first?.profileIndex ?? 1

            for (offset, remote) in sorted.enumerated() {
                statusText = "Restoring “\(displayName(remote, index: offset))”…"
                let one = try await buildProfile(
                    remote,
                    fallbackIndex: offset,
                    primaryIndex: primaryIndex,
                    lock: locks[remote.profileIndex], owner: owner, backend: backend,
                    token: token
                )
                totalAddons += one.data.addons.count
                totalDebrid += one.debridKeys
                if one.playbackMapped { playbackCount += 1 }
                if remote.pinEnabled { locked += 1 }
                built.append(one)
                progress = Double(offset + 1) / Double(sorted.count) * 0.9
            }

            guard AuthStore.shared.state.userId == owner,
                  await client.configuration().normalizedBackendURL == backend, AuthStore.shared.state.userId == owner else { return }
            statusText = "Applying to this device…"
            let selectedID = merge(built)
            progress = 1

            if let selected = Settings.shared.profiles.first(where: { $0.id == selectedID }),
               let profileIndex = selected.profileIndex {
                statusText = "Syncing library and history…"
                async let library: Void = AccountSyncService.shared.pullLibraryAndCollections(
                    profileIndex: profileIndex,
                    token: token
                )
                TrackingSyncService.shared.syncNow()
                await library
            }

            var result = RestoreSummary()
            result.profileCount = built.count
            result.addonCount = totalAddons
            result.debridCount = totalDebrid
            result.playbackCount = playbackCount
            result.lockedProfileCount = locked
            result.message = "Restored \(result.profileCount) profile(s), \(totalAddons) addon(s), "
                + "\(totalDebrid) debrid credential(s)."
            if locked > 0 {
                result.message += " \(locked) profile PIN lock(s) stay on the account and were not copied."
            }
            summary = result
            statusText = "Restore complete"
        } catch {
            if let supabase = error as? SupabaseError, supabase.isInvalidSession {
                AuthStore.shared.invalidateSession()
            }
            errorMessage = (error as? SupabaseError)?.errorDescription ?? error.localizedDescription
            statusText = "Restore failed"
        }
    }

    private func fetchProfileLocks(token: String) async -> [Int: RemoteProfileLock] {
        guard let data = try? await client.rpc("sync_pull_profile_locks", accessToken: token),
              let rows = try? JSONDecoder().decode([RemoteProfileLock].self, from: data) else {
            return [:]
        }
        var result: [Int: RemoteProfileLock] = [:]
        for row in rows { result[row.profileIndex] = row }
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

    private func buildProfile(
        _ remote: RemoteProfile,
        fallbackIndex: Int,
        primaryIndex: Int,
        lock: RemoteProfileLock?, owner: String, backend: String,
        token: String
    ) async throws -> BuiltProfile {
        let index = remote.profileIndex
        let settings = Settings.shared
        let existing = settings.profiles.first {
            ProfilePINRecovery.matchesRestored($0, index: remote.profileIndex, owner: owner, backend: backend, serverID: remote.id)
        }
        let existingData = existing.flatMap { settings.perProfile[$0.id.uuidString] }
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

        // 1. Settings blob (player keys; union with local values).
        var playback = existingData?.playback ?? PlaybackSettings()
        var playbackMapped = false
        if let blobData = try? await client.rpc(
            "sync_pull_profile_settings_blob",
            params: ["p_profile_id": index, "p_platform": "mobile"],
            accessToken: token
        ), let rows = try? JSONDecoder().decode([RemoteSettingsRow].self, from: blobData),
           let features = rows.first?.settingsJSON?.features,
           let player = features["player_settings"] {
            playbackMapped = Self.applyPlayback(&playback, player: player)
        }

        // 2. Provider credentials (debrid keys for every supported provider).
        let credentials = (try? await client.rpc(
            "sync_pull_provider_credentials",
            params: ["p_profile_id": index],
            accessToken: token
        )) ?? Data("[]".utf8)
        let rows = (try? JSONDecoder().decode([RemoteCredential].self, from: credentials)) ?? []
        let (debrid, debridKeyCount) = Self.buildDebrid(
            rows,
            into: existingData?.debrid ?? DebridSettings()
        )

        // 3. Addons, redirected to profile 1 when this profile says so.
        let addonIndex = remote.usesPrimaryAddons ? primaryIndex : index
        var addons = await fetchAddons(profileIndex: addonIndex, token: token)
        addons = await Self.loadManifests(addons)

        return BuiltProfile(
            remote: remote,
            profile: profile,
            data: ProfileData(addons: addons, debrid: debrid, playback: playback),
            debridKeys: debridKeyCount,
            playbackMapped: playbackMapped
        )
    }

    private func fetchAddons(profileIndex: Int, token: String) async -> [InstalledAddon] {
        let query = [
            URLQueryItem(name: "select", value: "url,name,enabled,sort_order"),
            URLQueryItem(name: "profile_id", value: "eq.\(profileIndex)"),
            URLQueryItem(name: "order", value: "sort_order.asc"),
        ]
        guard let data = try? await client.select(table: "addons", query: query, accessToken: token),
              let rows = try? JSONDecoder().decode([RemoteAddon].self, from: data) else {
            return []
        }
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

    /// Upserts the account rows into the local document. Local-only profiles,
    /// local addons and local watch history are never removed. Returns the
    /// profile that should stay active.
    private func merge(_ built: [BuiltProfile]) -> UUID? {
        let settings = Settings.shared
        let previousActive = settings.activeProfileID
        var profiles = settings.profiles
        var perProfile = settings.perProfile

        for item in built {
            let key = item.profile.id.uuidString
            if let index = profiles.firstIndex(where: { $0.id == item.profile.id }) {
                profiles[index] = item.profile
            } else {
                profiles.append(item.profile)
            }
            var data = perProfile[key] ?? ProfileData()
            data.addons = Self.mergeAddons(local: data.addons, remote: item.data.addons)
            data.debrid = item.data.debrid
            data.playback = item.data.playback
            // Local watch history is never touched by an account pull.
            perProfile[key] = data
        }

        let accountIDs = Set(built.map { $0.profile.id })
        let active: UUID?
        if let previousActive, accountIDs.contains(previousActive) {
            active = previousActive
        } else {
            active = built.first?.profile.id ?? previousActive ?? profiles.first?.id
        }

        settings.profiles = profiles
        settings.perProfile = perProfile
        settings.activeProfileID = active
        settings.saveNow()
        return active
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

    private func reset() {
        isRestoring = false
    }

    // MARK: Static helpers

    private func displayName(_ remote: RemoteProfile, index: Int) -> String {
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
    static func ensureManifestSuffix(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let querySplit = trimmed.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var path = querySplit.first.map(String.init) ?? trimmed
        let query = querySplit.count > 1 ? String(querySplit[1]) : ""
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/manifest.json") { path += "/manifest.json" }
        return query.isEmpty ? path : "\(path)?\(query)"
    }

    static func nameFromURL(_ urlString: String) -> String {
        guard let url = URL(string: urlString), let host = url.host else { return urlString }
        return host
    }

    static func loadManifests(_ addons: [InstalledAddon]) async -> [InstalledAddon] {
        guard !addons.isEmpty else { return addons }
        return await withTaskGroup(of: (Int, AddonManifest?).self) { group in
            for (index, addon) in addons.enumerated() {
                group.addTask {
                    guard let client = addon.makeClient() else { return (index, nil) }
                    return (index, try? await client.fetchManifest())
                }
            }
            var manifests: [Int: AddonManifest] = [:]
            for await (index, manifest) in group {
                if let manifest { manifests[index] = manifest }
            }
            return addons.enumerated().map { index, addon in
                var updated = addon
                if let manifest = manifests[index] { updated.manifest = manifest }
                return updated
            }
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