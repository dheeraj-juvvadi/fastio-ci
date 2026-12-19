import Foundation

// MARK: - Account sync backend
//
// Port of upstream `watching/sync/SupabaseProgressSyncAdapter.kt` and
// `SupabaseWatchedSyncAdapter.kt`. All calls are PostgREST RPCs against the
// existing backend, authenticated with the signed-in account token; anonymous
// accounts have no token and therefore no account sync (source behaviour).

public struct ProgressDeltaEvent: Sendable {
    public var eventId: Int64
    public var operation: String
    public var progressKey: String
    public var record: TrackingProgressRecord
}

public struct WatchedDeltaEvent: Sendable {
    public var eventId: Int64
    public var operation: String
    public var record: TrackingWatchedRecord
}

public enum TrackingSyncBackendError: LocalizedError {
    case notSignedIn
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Sign in to a Nuvio account to sync progress."
        case .transport(let detail):
            return detail
        }
    }
}

public final class TrackingSyncBackend {
    public static let shared = TrackingSyncBackend()

    private let client = SupabaseClient.shared
    private let cursorLock = NSLock()
    private var cursors: [String: Int64] = [:]
    private var cursorsLoaded = false

    private init() {}

    private func token() async throws -> String {
        guard let token = await AuthStore.shared.currentAccessToken() else {
            throw TrackingSyncBackendError.notSignedIn
        }
        return token
    }

    private func rpc(_ name: String, params: [String: Any]) async throws -> Data {
        let token = try await token()
        do {
            return try await client.rpc(name, params: params, accessToken: token)
        } catch {
            throw TrackingSyncBackendError.transport(error.localizedDescription)
        }
    }

    /// Same identity file/format as `ProfileRestore.syncClientID()`, duplicated
    /// here because that helper is main-actor isolated and RPC params are built
    /// on the calling task.
    private static func originParam() -> [String: Any] {
        ["p_origin_client_id": syncClientID()]
    }

    private static func syncClientID() -> String {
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

    // MARK: Progress

    public func progressCursor(profileId: Int) async throws -> Int64 {
        let data = try await rpc("sync_get_watch_progress_delta_cursor", params: ["p_profile_id": profileId])
        return Self.decodeInt64(data) ?? 0
    }

    public func pullProgressDelta(profileId: Int, sinceEventId: Int64, limit: Int = 500) async throws -> [ProgressDeltaEvent] {
        let data = try await rpc("sync_pull_watch_progress_delta", params: [
            "p_profile_id": profileId,
            "p_since_event_id": sinceEventId,
            "p_limit": limit,
        ])
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let eventId = Self.int64(row["event_id"]),
                  let operation = row["operation"] as? String else { return nil }
            let contentId = row["content_id"] as? String ?? ""
            let season = Self.int(row["season"])
            let episode = Self.int(row["episode"])
            let record = TrackingProgressRecord(
                contentId: contentId,
                contentType: row["content_type"] as? String ?? "",
                videoId: row["video_id"] as? String ?? "",
                season: season,
                episode: episode,
                position: Self.int64(row["position"]) ?? 0,
                duration: Self.int64(row["duration"]) ?? 0,
                lastWatched: Self.int64(row["last_watched"]) ?? 0,
                progressKey: row["progress_key"] as? String ?? ""
            )
            return ProgressDeltaEvent(
                eventId: eventId,
                operation: operation,
                progressKey: record.resolvedProgressKey,
                record: record
            )
        }
    }

    public func pullProgress(profileId: Int, sinceLastWatched: Int64? = nil, limit: Int? = nil) async throws -> [TrackingProgressRecord] {
        var params: [String: Any] = ["p_profile_id": profileId]
        if let sinceLastWatched { params["p_since_last_watched"] = sinceLastWatched }
        if let limit { params["p_limit"] = limit }
        let data = try await rpc("sync_pull_watch_progress", params: params)
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return rows.map { row in
            TrackingProgressRecord(
                contentId: row["content_id"] as? String ?? "",
                contentType: row["content_type"] as? String ?? "",
                videoId: row["video_id"] as? String ?? "",
                season: Self.int(row["season"]),
                episode: Self.int(row["episode"]),
                position: Self.int64(row["position"]) ?? 0,
                duration: Self.int64(row["duration"]) ?? 0,
                lastWatched: Self.int64(row["last_watched"]) ?? 0,
                progressKey: row["progress_key"] as? String ?? ""
            )
        }
    }

    public func pushProgress(profileId: Int, entries: [TrackingProgressRecord]) async throws {
        guard !entries.isEmpty else { return }
        var params: [String: Any] = [
            "p_profile_id": profileId,
            "p_entries": entries.map(Self.progressPayload),
        ]
        params.merge(Self.originParam()) { _, new in new }
        _ = try await rpc("sync_push_watch_progress", params: params)
    }

    public func deleteProgress(profileId: Int, keys: [String]) async throws {
        guard !keys.isEmpty else { return }
        var params: [String: Any] = ["p_profile_id": profileId, "p_keys": keys]
        params.merge(Self.originParam()) { _, new in new }
        _ = try await rpc("sync_delete_watch_progress", params: params)
    }

    // MARK: Watched

    public func watchedCursor(profileId: Int) async throws -> Int64 {
        let data = try await rpc("sync_get_watched_items_delta_cursor", params: ["p_profile_id": profileId])
        return Self.decodeInt64(data) ?? 0
    }

    public func pullWatchedDelta(profileId: Int, sinceEventId: Int64, limit: Int = 500) async throws -> [WatchedDeltaEvent] {
        let data = try await rpc("sync_pull_watched_items_delta", params: [
            "p_profile_id": profileId,
            "p_since_event_id": sinceEventId,
            "p_limit": limit,
        ])
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let eventId = Self.int64(row["event_id"]),
                  let operation = row["operation"] as? String else { return nil }
            return WatchedDeltaEvent(
                eventId: eventId,
                operation: operation,
                record: TrackingWatchedRecord(
                    contentId: row["content_id"] as? String ?? "",
                    contentType: row["content_type"] as? String ?? "",
                    title: row["title"] as? String ?? "",
                    season: Self.int(row["season"]),
                    episode: Self.int(row["episode"]),
                    watchedAt: Self.int64(row["watched_at"]) ?? 0
                )
            )
        }
    }

    public func pullWatched(profileId: Int, pageSize: Int = 500) async throws -> [TrackingWatchedRecord] {
        var all: [TrackingWatchedRecord] = []
        var page = 1
        while true {
            let data = try await rpc("sync_pull_watched_items", params: [
                "p_profile_id": profileId,
                "p_page": page,
                "p_page_size": pageSize,
            ])
            guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { break }
            all += rows.map { row in
                TrackingWatchedRecord(
                    contentId: row["content_id"] as? String ?? "",
                    contentType: row["content_type"] as? String ?? "",
                    title: row["title"] as? String ?? "",
                    season: Self.int(row["season"]),
                    episode: Self.int(row["episode"]),
                    watchedAt: Self.int64(row["watched_at"]) ?? 0
                )
            }
            if rows.count < pageSize { break }
            page += 1
        }
        return all
    }

    public func pushWatched(profileId: Int, items: [TrackingWatchedRecord]) async throws {
        guard !items.isEmpty else { return }
        var params: [String: Any] = [
            "p_profile_id": profileId,
            "p_items": items.map { item in
                var payload: [String: Any] = [
                    "content_id": item.contentId,
                    "content_type": item.contentType,
                    "title": item.title,
                    "watched_at": item.watchedAt,
                ]
                if let season = item.season { payload["season"] = season }
                if let episode = item.episode { payload["episode"] = episode }
                return payload
            },
        ]
        params.merge(Self.originParam()) { _, new in new }
        _ = try await rpc("sync_push_watched_items", params: params)
    }

    public func deleteWatched(profileId: Int, items: [TrackingWatchedRecord]) async throws {
        guard !items.isEmpty else { return }
        var params: [String: Any] = [
            "p_profile_id": profileId,
            "p_keys": items.map(\.deleteKey),
        ]
        params.merge(Self.originParam()) { _, new in new }
        _ = try await rpc("sync_delete_watched_items", params: params)
    }

    // MARK: Cursor cache

    private static var cursorFile: URL {
        StoreLocation.directory.appendingPathComponent("sync-cursors.json")
    }

    private func cachedCursor(_ key: String) -> Int64 {
        cursorLock.lock()
        loadCursorsIfNeededLocked()
        let value = cursors[key] ?? 0
        cursorLock.unlock()
        return value
    }

    private func storeCursor(_ value: Int64, key: String) {
        cursorLock.lock()
        loadCursorsIfNeededLocked()
        cursors[key] = value
        let snapshot = cursors
        cursorLock.unlock()
        PersistenceWriter.shared.enqueue {
            do {
                try FileManager.default.createDirectory(
                    at: StoreLocation.directory,
                    withIntermediateDirectories: true
                )
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: Self.cursorFile, options: .atomic)
            } catch {
                print("[fastio] sync cursor save failed: \(error.localizedDescription)")
            }
        }
    }

    private func loadCursorsIfNeededLocked() {
        guard !cursorsLoaded else { return }
        cursorsLoaded = true
        guard let data = try? Data(contentsOf: Self.cursorFile),
              let stored = try? JSONDecoder().decode([String: Int64].self, from: data) else {
            return
        }
        cursors = stored
    }

    /// Drops the in-memory delta cursors (explicit account cleanup only). The
    /// persisted file is archived as `.bak-<ts>`, never deleted.
    public func clearCursors() {
        cursorLock.lock()
        cursors = [:]
        cursorsLoaded = true
        cursorLock.unlock()
        PersistenceWriter.shared.enqueue {
            StoreLocation.moveAside(Self.cursorFile)
        }
    }

    public func cachedProgressCursor(profileId: Int) -> Int64 {
        cachedCursor("progress:\(profileId)")
    }

    public func storeProgressCursor(_ value: Int64, profileId: Int) {
        storeCursor(value, key: "progress:\(profileId)")
    }

    public func cachedWatchedCursor(profileId: Int) -> Int64 {
        cachedCursor("watched:\(profileId)")
    }

    public func storeWatchedCursor(_ value: Int64, profileId: Int) {
        storeCursor(value, key: "watched:\(profileId)")
    }

    public func cachedLibraryCursor(profileId: Int) -> Int64 {
        cachedCursor("library:\(profileId)")
    }

    public func storeLibraryCursor(_ value: Int64, profileId: Int) {
        storeCursor(value, key: "library:\(profileId)")
    }

    // MARK: Payload helpers

    private static func progressPayload(_ entry: TrackingProgressRecord) -> [String: Any] {
        var payload: [String: Any] = [
            "content_id": entry.contentId,
            "content_type": entry.contentType,
            "video_id": entry.videoId,
            "position": entry.position,
            "duration": entry.duration,
            "last_watched": entry.lastWatched,
            "progress_key": entry.resolvedProgressKey,
        ]
        if let season = entry.season { payload["season"] = season }
        if let episode = entry.episode { payload["episode"] = episode }
        return payload
    }

    private static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? Int64 { return Int(value) }
        if let value = value as? Double { return Int(value) }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let value = value as? Int64 { return value }
        if let value = value as? Int { return Int64(value) }
        if let value = value as? Double { return Int64(value) }
        if let value = value as? String { return Int64(value) }
        return nil
    }

    private static func decodeInt64(_ data: Data) -> Int64? {
        if let value = try? JSONSerialization.jsonObject(with: data) {
            if let number = value as? NSNumber { return number.int64Value }
            if let string = value as? String { return Int64(string) }
            if let array = value as? [Any], let first = array.first { return int64(first) }
        }
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            return Int64(text)
        }
        return nil
    }
}
