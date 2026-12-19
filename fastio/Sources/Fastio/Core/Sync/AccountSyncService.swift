import Foundation

// MARK: - Account data sync (library / collections / pushes)
//
// Port of the upstream SyncManager fan-out that fastio had not implemented:
// SupabaseLibrarySyncAdapter + CollectionSyncService. Pulls are upserts — a
// remote row never deletes a local row unless the delta explicitly says so.
// Cursors live in TrackingSyncBackend so they survive relaunches.
//
// Home catalog settings and media servers have no local model in fastio;
// those upstream pulls are intentionally absent rather than faking state.

@MainActor
public final class AccountSyncService {
    public static let shared = AccountSyncService()

    private let client = SupabaseClient.shared
    private let backend = TrackingSyncBackend.shared

    private init() {}

    // MARK: Library

    public func pullLibraryAndCollections(profileIndex: Int, token: String) async {
        await pullLibrary(profileIndex: profileIndex, token: token)
        await pullCollections(profileIndex: profileIndex, token: token)
    }

    private func pullLibrary(profileIndex: Int, token: String) async {
        let cursor = backend.cachedLibraryCursor(profileId: profileIndex)
        if cursor > 0 {
            await pullLibraryDelta(profileIndex: profileIndex, cursor: cursor, token: token)
            return
        }

        var offset = 0
        let limit = 200
        while true {
            let params: [String: Any] = [
                "p_profile_id": profileIndex,
                "p_limit": limit,
                "p_offset": offset,
            ]
            guard let data = try? await client.rpc(
                "sync_pull_library", params: params, accessToken: token
            ), let rows = try? JSONDecoder().decode([RemoteLibraryRow].self, from: data) else {
                return
            }
            for row in rows { upsert(row.toMediaItem()) }
            if rows.count < limit { break }
            offset += rows.count
        }
        if let data = try? await client.rpc(
            "sync_get_library_delta_cursor",
            params: ["p_profile_id": profileIndex],
            accessToken: token
        ), let value = Self.decodeInt64(data) {
            backend.storeLibraryCursor(value, profileId: profileIndex)
        }
    }

    private func pullLibraryDelta(profileIndex: Int, cursor: Int64, token: String) async {
        let params: [String: Any] = [
            "p_profile_id": profileIndex,
            "p_since_event_id": cursor,
            "p_limit": 500,
        ]
        guard let data = try? await client.rpc(
            "sync_pull_library_delta", params: params, accessToken: token
        ), let rows = try? JSONDecoder().decode([RemoteLibraryDelta].self, from: data) else {
            return
        }
        for row in rows {
            if row.operation.lowercased() == "delete" {
                LibraryStore.shared.remove(id: row.contentId, type: row.contentType, notifyAddons: false)
            } else {
                upsert(row.toMediaItem())
            }
        }
        if let last = rows.last {
            backend.storeLibraryCursor(last.eventId, profileId: profileIndex)
        }
    }

    private func upsert(_ item: MediaItem) {
        LibraryStore.shared.save(item, notifyAddons: false)
    }

    // MARK: Collections

    private func pullCollections(profileIndex: Int, token: String) async {
        guard let data = try? await client.rpc(
            "sync_pull_collections",
            params: ["p_profile_id": profileIndex],
            accessToken: token
        ), let blobs = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return
        }
        for blob in blobs {
            guard let remote = blob["collections_json"] as? [[String: Any]] else { continue }
            for row in remote {
                guard let title = row["title"] as? String,
                      !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let id = row["id"] as? String
                let backdrop = row["backdropImageUrl"] as? String
                let pinned = row["pinToTop"] as? Bool ?? false
                let store = CollectionStore.shared
                if let id, let existing = store.collection(id: id) {
                    if existing.title != title { store.rename(id: id, title: title) }
                    if existing.pinToTop != pinned { store.setPinned(pinned, id: id) }
                } else if let match = store.collections.first(where: {
                    $0.title.localizedCaseInsensitiveCompare(title) == .orderedSame
                }) {
                    if match.pinToTop != pinned { store.setPinned(pinned, id: match.id) }
                } else {
                    store.create(title: title, backdropImageUrl: backdrop)
                }
            }
        }
    }

    private static func decodeInt64(_ data: Data) -> Int64? {
        if let object = try? JSONSerialization.jsonObject(with: data) {
            if let number = object as? NSNumber { return number.int64Value }
            if let rows = object as? [Any], let first = rows.first {
                if let number = first as? NSNumber { return number.int64Value }
                if let text = first as? String { return Int64(text) }
            }
            if let text = object as? String { return Int64(text) }
        }
        if let text = String(data: data, encoding: .utf8) {
            return Int64(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    // MARK: Pushes

    /// Pushes addons, player settings and provider credentials for the active
    /// account profile. Local-only profiles are never uploaded.
    public func pushCurrentProfile() async {
        guard let token = await AuthStore.shared.currentAccessToken(),
              let profile = Settings.shared.activeProfile,
              let profileIndex = profile.profileIndex else { return }
        let data = Settings.shared.activeProfileData
        let origin = ProfileRestore.syncClientID()

        await pushAddons(profileIndex: profileIndex, addons: data.addons, origin: origin, token: token)
        await pushSettings(profileIndex: profileIndex, playback: data.playback, origin: origin, token: token)
        await pushCredentials(
            profileIndex: profileIndex,
            debrid: data.debrid,
            origin: origin,
            token: token
        )
        await pushLibrary(profileIndex: profileIndex, origin: origin, token: token)
    }

    private func pushAddons(
        profileIndex: Int,
        addons: [InstalledAddon],
        origin: String,
        token: String
    ) async {
        let rows: [[String: Any]] = addons.map { addon in
            [
                "url": addon.manifestURL,
                "name": addon.name,
                "enabled": addon.enabled,
                "sort_order": addon.order,
            ]
        }
        _ = try? await client.rpc(
            "sync_push_addons",
            params: [
                "p_profile_id": profileIndex,
                "p_addons": rows,
                "p_origin_client_id": origin,
            ],
            accessToken: token
        )
    }

    private func pushSettings(
        profileIndex: Int,
        playback: PlaybackSettings,
        origin: String,
        token: String
    ) async {
        var features = await remoteFeatures(profileIndex: profileIndex, token: token)
        features["player_settings"] = Self.exportPlayerSettings(playback)
        _ = try? await client.rpc(
            "sync_push_profile_settings_blob",
            params: [
                "p_profile_id": profileIndex,
                "p_platform": "mobile",
                "p_settings_json": ["features": features],
                "p_origin_client_id": origin,
            ],
            accessToken: token
        )
    }

    private func remoteFeatures(profileIndex: Int, token: String) async -> [String: Any] {
        guard let data = try? await client.rpc(
            "sync_pull_profile_settings_blob",
            params: ["p_profile_id": profileIndex, "p_platform": "mobile"],
            accessToken: token
        ), let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let blob = rows.first?["settings_json"] as? [String: Any],
           let features = blob["features"] as? [String: Any] else {
            return [:]
        }
        return features
    }

    private func pushCredentials(
        profileIndex: Int,
        debrid: DebridSettings,
        origin: String,
        token: String
    ) async {
        var rows: [[String: Any]] = []
        for provider in DebridSettings.providers {
            let key = debrid.apiKey(for: provider.id)
            guard !key.isEmpty else { continue }
            rows.append([
                "provider": "debrid:\(provider.id)",
                "credential_json": ["api_key": key],
            ])
        }
        guard !rows.isEmpty else { return }
        _ = try? await client.rpc(
            "sync_push_provider_credentials",
            params: [
                "p_profile_id": profileIndex,
                "p_credentials": rows,
                "p_origin_client_id": origin,
            ],
            accessToken: token
        )
    }

    private func pushLibrary(profileIndex: Int, origin: String, token: String) async {
        let items = LibraryStore.shared.items
        guard !items.isEmpty else { return }
        let batchSize = 100
        var start = 0
        while start < items.count {
            let batch = Array(items[start..<min(start + batchSize, items.count)])
            let rows: [[String: Any]] = batch.map { item in
                var row: [String: Any] = [
                    "content_id": item.id,
                    "content_type": item.type,
                    "name": item.name,
                    "poster_shape": item.posterShape.uppercased(),
                    "genres": item.genres,
                    "added_at": Int64(item.savedAt.timeIntervalSince1970 * 1000),
                ]
                if let value = item.poster { row["poster"] = value }
                if let value = item.banner { row["background"] = value }
                if let value = item.logo { row["logo"] = value }
                if let value = item.description { row["description"] = value }
                if let value = item.releaseInfo { row["release_info"] = value }
                if let value = item.rating { row["imdb_rating"] = value }
                return row
            }
            _ = try? await client.rpc(
                "sync_push_library_items",
                params: [
                    "p_profile_id": profileIndex,
                    "p_items": rows,
                    "p_origin_client_id": origin,
                ],
                accessToken: token
            )
            start += batch.count
        }
    }

    private static func exportPlayerSettings(_ playback: PlaybackSettings) -> [String: Any] {
        func string(_ value: String) -> [String: Any] { ["type": "string", "value": value] }
        func boolean(_ value: Bool) -> [String: Any] { ["type": "boolean", "value": value] }
        func integer(_ value: Int) -> [String: Any] { ["type": "int", "value": value] }

        return [
            "preferred_audio_language": string(playback.preferredAudioLanguage),
            "secondary_preferred_audio_language": string(playback.secondaryPreferredAudioLanguage),
            "preferred_subtitle_language": string(playback.preferredSubtitleLanguage),
            "secondary_preferred_subtitle_language": string(playback.secondaryPreferredSubtitleLanguage),
            "stream_auto_play_next_episode_enabled": boolean(playback.autoplayNextEpisode),
            "stream_auto_play_enabled": boolean(playback.autoPlayStreams),
            "stream_auto_play_timeout_seconds": integer(playback.streamAutoPlayTimeoutSeconds),
            "show_loading_overlay": boolean(playback.showLoadingOverlay),
            "external_player_enabled": boolean(playback.externalPlayerEnabled),
            "subtitle_show_only_preferred_languages": boolean(playback.showPreferredSubtitlesOnly),
            "stream_reuse_last_link_enabled": boolean(playback.reuseLastLink),
            "stream_reuse_last_link_cache_hours": integer(playback.lastLinkCacheHours),
            "skip_intro_enabled": boolean(playback.skipIntroEnabled),
            "animeskip_enabled": boolean(playback.animeSkipEnabled),
            "preload_next_episode_sources": boolean(playback.preloadNextEpisodeSources),
            "vod_cache_enabled": boolean(playback.vodCacheEnabled),
            "vod_cache_size_mb": integer(playback.vodCacheSizeMB),
            "buffer_engine_enabled": boolean(playback.bufferEngineEnabled),
        ]
    }
}

private struct RemoteLibraryRow: Decodable {
    let contentId: String
    let contentType: String
    let name: String
    let poster: String?
    let posterShape: String?
    let background: String?
    let logo: String?
    let description: String?
    let releaseInfo: String?
    let imdbRating: LenientDouble?
    let genres: [String]?
    let addedAt: Int64?

    enum CodingKeys: String, CodingKey {
        case name, poster, background, logo, description, genres
        case contentId = "content_id"
        case contentType = "content_type"
        case posterShape = "poster_shape"
        case releaseInfo = "release_info"
        case imdbRating = "imdb_rating"
        case addedAt = "added_at"
    }

    func toMediaItem() -> MediaItem {
        MediaItem(
            id: contentId,
            type: MediaType(rawValue: contentType.lowercased()) ?? .movie,
            name: name,
            poster: poster,
            background: background,
            logo: logo,
            description: description,
            rating: imdbRating?.value,
            genres: genres,
            releaseInfo: releaseInfo
        )
    }
}

private struct RemoteLibraryDelta: Decodable {
    let eventId: Int64
    let operation: String
    let contentId: String
    let contentType: String
    let name: String?
    let poster: String?
    let background: String?
    let logo: String?
    let description: String?
    let releaseInfo: String?
    let imdbRating: LenientDouble?
    let genres: [String]?

    enum CodingKeys: String, CodingKey {
        case operation, name, poster, background, logo, description, genres
        case eventId = "event_id"
        case contentId = "content_id"
        case contentType = "content_type"
        case releaseInfo = "release_info"
        case imdbRating = "imdb_rating"
    }

    func toMediaItem() -> MediaItem {
        MediaItem(
            id: contentId,
            type: MediaType(rawValue: contentType.lowercased()) ?? .movie,
            name: name ?? contentId,
            poster: poster,
            background: background,
            logo: logo,
            description: description,
            rating: imdbRating?.value,
            genres: genres,
            releaseInfo: releaseInfo
        )
    }
}

private struct LenientDouble: Decodable {
    let value: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = Double(string)
        } else {
            value = nil
        }
    }
}
