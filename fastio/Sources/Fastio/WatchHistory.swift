import Foundation
import Combine

// MARK: - Watch history
//
// Progress log for Continue Watching. One JSON document per profile at
// ~/Library/Application Support/fastio/history/<uuid>.json. `fileURL` is set
// by `Settings` on profile activation, before rows are loaded, and every save
// goes to that one file. Entries are keyed by media id (plus season/episode
// for series) so re-recording the same title updates it in place instead of
// stacking duplicates.

public struct WatchHistoryEntry: Codable, Identifiable, Hashable, Sendable {
    public var id: String              // "itemID" or "itemID:s:e"
    public var itemID: String          // media id (show id for episodes)
    public var mediaType: String       // "movie" / "series"
    public var title: String
    public var poster: String?
    /// 16:9 backdrop used by the Continue Watching card. The poster is only a
    /// last-resort fallback there because it would crop.
    public var background: String?
    /// Episode still (16:9) for series rows, resolved from the series meta.
    public var still: String?
    public var positionSeconds: Double
    public var durationSeconds: Double
    public var updatedAt: Date
    public var season: Int?
    public var episode: Int?
    /// Explicit completion flag. Mirrors the source `WatchedRepository` mark so a
    /// title stays "watched" (source Bookkeeping rules) independent of whether a
    /// later progress sample falls under the 0.90 completion fraction.
    public var watched: Bool
    /// Remote trackers report a resume percentage without absolute positions
    /// (`Trakt /sync/playback`, `Simkl /sync/playback`, `MDBList /sync/playback`).
    /// Kept separately so a pulled row still shows progress before the next
    /// local sample provides real seconds.
    public var remoteProgressPercent: Double?
    public var sourceVideoID: String?

    public init(
        id: String,
        itemID: String,
        mediaType: String,
        title: String,
        poster: String? = nil,
        background: String? = nil,
        still: String? = nil,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0,
        updatedAt: Date = Date(),
        season: Int? = nil,
        episode: Int? = nil,
        watched: Bool = false,
        remoteProgressPercent: Double? = nil,
        sourceVideoID: String? = nil
    ) {
        self.id = id
        self.itemID = itemID
        self.mediaType = mediaType
        self.title = title
        self.poster = poster
        self.background = background
        self.still = still
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.updatedAt = updatedAt
        self.season = season
        self.episode = episode
        self.watched = watched
        self.remoteProgressPercent = remoteProgressPercent
        self.sourceVideoID = sourceVideoID
    }

    public var progress: Double {
        if durationSeconds > 0 {
            return min(max(positionSeconds / durationSeconds, 0), 1)
        }
        if let remoteProgressPercent {
            return min(max(remoteProgressPercent / 100, 0), 1)
        }
        return 0
    }

    /// Whole-percent badge value (used by the Continue Watching card).
    public var percent: Int { Int((progress * 100).rounded()) }

    public var isEpisode: Bool { season != nil && episode != nil }

    public var episodeLabel: String? {
        guard let season, let episode else { return nil }
        return "S\(season)E\(episode)"
    }

    /// Source `isProgressComplete`: explicit end, or >= 0.90 of a real (>=121s)
    /// runtime. Short clips are treated as error/debrid placeholders, never
    /// complete.
    public var isEffectivelyCompleted: Bool {
        if watched { return true }
        if durationSeconds > 0 {
            return WatchHistory.isProgressComplete(
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds,
                isEnded: false
            )
        }
        if let remoteProgressPercent {
            return remoteProgressPercent >= WatchHistory.completionThreshold * 100
        }
        return false
    }

    public var mediaItem: MediaItem {
        MediaItem(
            id: itemID,
            type: MediaType(rawValue: mediaType) ?? .movie,
            name: title,
            poster: poster
        )
    }

    /// Progress writes and tracker pulls never carry artwork. Without this every
    /// save dropped the resolved backdrop and still, and Keep watching fell back
    /// to the tall poster.
    func keepingArtwork(from previous: WatchHistoryEntry) -> WatchHistoryEntry {
        func present(_ value: String?) -> String? { (value ?? "").isEmpty ? nil : value }
        var out = self
        out.poster = present(poster) ?? previous.poster
        out.background = present(background) ?? previous.background
        out.still = present(still) ?? previous.still
        out.sourceVideoID = present(sourceVideoID) ?? previous.sourceVideoID
        return out
    }

    enum CodingKeys: String, CodingKey {
        case id, itemID, mediaType, title, poster, background, still
        case positionSeconds, durationSeconds, updatedAt
        case season, episode, watched, remoteProgressPercent, sourceVideoID
    }

    /// Tolerant decode: files written before the `watched` flag existed carry no
    /// key, and both `id`/`itemID` may be absent on hand-edited payloads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemID = (try? c.decode(String.self, forKey: .itemID)) ?? ""
        id = (try? c.decode(String.self, forKey: .id)) ?? itemID
        mediaType = (try? c.decode(String.self, forKey: .mediaType)) ?? "movie"
        title = (try? c.decode(String.self, forKey: .title)) ?? itemID
        poster = try? c.decodeIfPresent(String.self, forKey: .poster)
        background = try? c.decodeIfPresent(String.self, forKey: .background)
        still = try? c.decodeIfPresent(String.self, forKey: .still)
        positionSeconds = (try? c.decode(Double.self, forKey: .positionSeconds)) ?? 0
        durationSeconds = (try? c.decode(Double.self, forKey: .durationSeconds)) ?? 0
        updatedAt = (try? c.decode(Date.self, forKey: .updatedAt)) ?? Date()
        season = try? c.decodeIfPresent(Int.self, forKey: .season)
        episode = try? c.decodeIfPresent(Int.self, forKey: .episode)
        watched = (try? c.decodeIfPresent(Bool.self, forKey: .watched)) ?? false
        remoteProgressPercent = try? c.decodeIfPresent(Double.self, forKey: .remoteProgressPercent)
        sourceVideoID = try? c.decodeIfPresent(String.self, forKey: .sourceVideoID)
    }
}

/// Local mutation broadcast. `upsert` carries the settled row (progress or
/// watched flag), `remove` carries the identity that disappeared.
public enum WatchHistoryChange: Sendable {
    case upsert(WatchHistoryEntry)
    case remove(itemID: String, season: Int?, episode: Int?)
    case clear
}

public final class WatchHistory: ObservableObject {
    public static let shared = WatchHistory()

    @Published public private(set) var entries: [WatchHistoryEntry] = [] {
        didSet { resumeSnapshot = nil }
    }
    private var resumeSnapshot: ContinueWatchingProjection?

    /// The single file this profile's rows are written to. `Settings` points
    /// this at `history/<uuid>.json` on activation; the legacy global path is
    /// only a safe default for callers that record before activation.
    public var fileURL: URL = StoreLocation.directory
        .appendingPathComponent("watch-history.json")

    private let changes = PassthroughSubject<WatchHistoryChange, Never>()
    /// Suppresses writes while a profile file is being read and replayed, so
    /// the previous profile's rows can never land in the new profile's file.
    private var savesSuspended = false

    /// `startsTracking: false` gives tests a private store with no observers.
    init(startsTracking: Bool = true) {
        guard startsTracking, !IsolatedRun.isActive else { return }
        // Bootstrap the tracking/sync stack without touching the frozen app
        // shell: the first surface that reads Continue Watching is the first
        // thing that needs progress sync, and it constructs this singleton.
        // Deferred so `WatchHistory.shared` is assigned before the service
        // reads it back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            TrackingSyncService.shared.start()
        }
    }

    // MARK: Change stream (tracker write-through)

    /// Emits every local mutation so the tracking layer can mirror progress and
    /// watched marks to the connected providers and to the account sync RPCs.
    /// Mirrors the source `WatchProgressStore`/`WatchedRepository` observers.
    public func observe(_ handler: @escaping (WatchHistoryChange) -> Void) -> AnyCancellable {
        changes.sink(receiveValue: handler)
    }

    // MARK: Remote merge

    /// Applies rows pulled from the account backend. `overwriteProgress` mirrors
    /// the source last-write-wins merge: a remote row replaces the local one only
    /// when it is newer (or when the caller forces it).
    @discardableResult
    public func mergeRemote(_ remote: [WatchHistoryEntry], overwriteProgress: Bool = false,
                            policy: TrackingConflictPolicy = .newest) -> Int {
        var changed = 0
        var indices: [String: Int] = [:]
        for (index, entry) in entries.enumerated() where indices[entry.id] == nil { indices[entry.id] = index }
        for row in remote {
            let key = row.id.isEmpty ? WatchHistory.key(
                itemID: row.itemID,
                season: row.season,
                episode: row.episode
            ) : row.id
            var entry = row
            entry.id = key
            if let index = indices[key] {
                let local = entries[index]
                guard overwriteProgress || policy.accepts(remote: entry.updatedAt, local: local.updatedAt) else { continue }
                entry = entry.keepingArtwork(from: local)
                guard entry != local else { continue }
                entries[index] = entry
            } else {
                indices[key] = entries.count
                entries.append(entry)
            }
            changed += 1
        }
        guard changed > 0 else { return 0 }
        entries.sort { $0.updatedAt > $1.updatedAt }
        save()
        return changed
    }

    /// Remote deletion of one row (delta `delete` operation).
    public func removeRemote(itemID: String, season: Int?, episode: Int?) {
        let key = WatchHistory.key(itemID: itemID, season: season, episode: episode)
        guard entries.contains(where: { $0.id == key }) else { return }
        entries.removeAll { $0.id == key }
        save()
    }

    public func record(
        itemID: String,
        mediaType: MediaType,
        title: String,
        poster: String?,
        position: Double = 0,
        duration: Double = 0,
        season: Int? = nil,
        episode: Int? = nil
    ) {
        let key = WatchHistory.key(itemID: itemID, season: season, episode: episode)
        // Preserve an explicit watched mark across progress updates.
        let wasWatched = entries.first { $0.id == key }?.watched ?? false
        upsert(
            WatchHistoryEntry(
                id: key,
                itemID: itemID,
                mediaType: mediaType.rawValue,
                title: title,
                poster: poster,
                positionSeconds: position,
                durationSeconds: duration,
                season: season,
                episode: episode,
                watched: wasWatched || WatchHistory.isProgressComplete(
                    positionSeconds: position,
                    durationSeconds: duration,
                    isEnded: false
                )
            )
        )
        save()
    }

    /// Progress write from the player. Applies the source rules: positions under
    /// 1s are dropped and runs under 121s are treated as error/placeholder clips
    /// (so they never enter Continue Watching or auto-complete).
    public func recordPlayback(
        itemID: String,
        mediaType: MediaType,
        title: String,
        poster: String?,
        position: Double,
        duration: Double,
        season: Int? = nil,
        episode: Int? = nil,
        isEnded: Bool = false
    ) {
        guard WatchHistory.shouldStoreProgress(positionSeconds: position, durationSeconds: duration) else {
            return
        }
        let key = WatchHistory.key(itemID: itemID, season: season, episode: episode)
        let existing = entries.first { $0.id == key }
        let completed = WatchHistory.isProgressComplete(
            positionSeconds: position,
            durationSeconds: duration,
            isEnded: isEnded
        )
        upsert(
            WatchHistoryEntry(
                id: key,
                itemID: itemID,
                mediaType: mediaType.rawValue,
                title: title,
                poster: poster ?? existing?.poster,
                positionSeconds: position,
                durationSeconds: duration,
                season: season,
                episode: episode,
                watched: (existing?.watched ?? false) || completed
            )
        )
        save()
    }

    /// Fills in a title/poster resolved from an addon's meta response, without
    /// touching progress or the watched flag.
    public func applyMetadata(itemID: String, season: Int?, episode: Int?,
                              title: String, poster: String?,
                              background: String? = nil, still: String? = nil) {
        guard let index = entries.firstIndex(where: {
            $0.itemID == itemID && $0.season == season && $0.episode == episode
        }) else { return }
        var entry = entries[index]
        var changed = false
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, name != entry.title { entry.title = name; changed = true }
        if let poster, !poster.isEmpty, poster != entry.poster { entry.poster = poster; changed = true }
        if let background, !background.isEmpty, background != entry.background {
            entry.background = background; changed = true
        }
        if let still, !still.isEmpty, still != entry.still { entry.still = still; changed = true }
        guard changed else { return }
        entries[index] = entry
        save()
    }

    /// Explicit mark watched/unwatched for a poster. Mirrors the source
    /// `WatchingActions.togglePosterWatched` movie path and the series
    /// "fully watched" key.
    public func setWatched(_ watched: Bool, itemID: String, mediaType: MediaType, title: String, poster: String?) {
        let wasWatched = watched ? entry(itemID: itemID)?.isEffectivelyCompleted == true
            : entries.contains(where: { $0.itemID == itemID && $0.isEffectivelyCompleted })
        if wasWatched != watched {
            AddonActivityCenter.record(.init(kind: .library, type: mediaType.rawValue, id: itemID,
                action: watched ? "watched" : "unwatched"), ownerFile: fileURL)
        }
        if watched {
            let key = WatchHistory.key(itemID: itemID, season: nil, episode: nil)
            let existing = entries.first { $0.id == key }
            upsert(
                WatchHistoryEntry(
                    id: key,
                    itemID: itemID,
                    mediaType: mediaType.rawValue,
                    title: title,
                    poster: poster ?? existing?.poster,
                    positionSeconds: existing?.durationSeconds ?? 0,
                    durationSeconds: existing?.durationSeconds ?? 0,
                    watched: true
                )
            )
        } else {
            let removed = entries.filter { $0.itemID == itemID }
            entries.removeAll { $0.itemID == itemID }
            for row in removed {
                changes.send(.remove(itemID: row.itemID, season: row.season, episode: row.episode))
            }
        }
        save()
    }

    /// Episode-level watched toggle used by the details episode context menu.
    public func setEpisodeWatched(
        _ watched: Bool,
        item: MediaItem,
        season: Int,
        episode: Int,
        title: String?,
        videoID: String? = nil
    ) {
        let key = WatchHistory.key(itemID: item.id, season: season, episode: episode)
        let existing = entries.first { $0.id == key }
        if watched && existing?.watched == true { return }
        let wasWatched = existing?.isEffectivelyCompleted == true
        if wasWatched != watched, let id = videoID ?? item.videos?.first(where: { $0.season == season && $0.episode == episode })?.id {
            AddonActivityCenter.record(.init(kind: .library, type: item.type.rawValue, id: item.id,
                action: watched ? "watched" : "unwatched", videos: [id]), ownerFile: fileURL)
        }
        if watched {
            let duration = max(1, existing?.durationSeconds ?? 0)
            upsert(
                WatchHistoryEntry(
                    id: key,
                    itemID: item.id,
                    mediaType: item.type.rawValue,
                    title: title ?? existing?.title ?? item.name,
                    poster: item.poster,
                    positionSeconds: duration,
                    durationSeconds: duration,
                    season: season,
                    episode: episode,
                    watched: true
                )
            )
            save()
        } else {
            entries.removeAll { $0.id == key }
            changes.send(.remove(itemID: item.id, season: season, episode: episode))
            save()
        }
    }

    public func entry(itemID: String, season: Int? = nil, episode: Int? = nil) -> WatchHistoryEntry? {
        entries.first { $0.id == WatchHistory.key(itemID: itemID, season: season, episode: episode) }
    }

    public func entries(forItem itemID: String) -> [WatchHistoryEntry] {
        entries.filter { $0.itemID == itemID }
    }

    public func remove(id: String) {
        if let row = entries.first(where: { $0.id == id }) {
            changes.send(.remove(itemID: row.itemID, season: row.season, episode: row.episode))
        }
        entries.removeAll { $0.id == id }
        save()
    }

    /// Clears every progress row for a title (all seasons/episodes). Used when a
    /// poster is marked watched so it leaves Continue Watching.
    public func removeAll(itemID: String) {
        for row in entries where row.itemID == itemID {
            changes.send(.remove(itemID: row.itemID, season: row.season, episode: row.episode))
        }
        entries.removeAll { $0.itemID == itemID }
        save()
    }

    public func clear() {
        entries = []
        changes.send(.clear)
        save()
    }

    /// Continue Watching selection, ported from `continueWatchingEntries`:
    /// in-progress entries only (started playback, not completed), series
    /// collapsed to the newest episode, capped at `continueWatchingLimit` (20),
    /// then a synthesized "Next Up" card for series whose latest episode is done.
    public var continueWatching: [WatchHistoryEntry] {
        homeContinueWatching(preferences: Settings.shared.home)
    }

    /// A single current snapshot serves Home, Library and the app menu.
    /// History changes (including a profile replacement) discard it, and
    /// a future episode release can invalidate it without a history write.
    func homeContinueWatching(preferences: HomePreferences, now: Date = Date()) -> [WatchHistoryEntry] {
        if let resumeSnapshot, resumeSnapshot.applies(to: preferences, at: now) {
            return resumeSnapshot.rows
        }
        let next = projectContinueWatching(preferences: preferences, now: now)
        resumeSnapshot = next
        return next.rows
    }

    // MARK: Series continuity

    /// Registers a series' episode list so Next Up can resolve the following
    /// episode without a refetch. Called by the Library/Details surfaces as
    /// they load a series.
    public func registerSeries(_ item: MediaItem) {
        guard let videos = item.videos, !videos.isEmpty else { return }
        seriesEpisodes[item.id] = videos
        if Settings.shared.home.seriesMetadata[item.id] != item {
            Settings.shared.home.seriesMetadata[item.id] = item
        }
    }

    func nextEpisode(after entry: WatchHistoryEntry) -> (season: Int?, episode: Int?)? {
        guard let videos = seriesEpisodes[entry.itemID] else { return nil }
        return Self.nextEpisode(in: videos, season: entry.season, episode: entry.episode)
    }

    static func nextEpisode(
        in videos: [Video], season: Int?, episode: Int?
    ) -> (season: Int?, episode: Int?)? {
        let sorted = videos
            .filter { ($0.season ?? 0) > 0 && $0.episode != nil }
            .sorted { lhs, rhs in
                (lhs.season ?? 0, lhs.episode ?? 0) < (rhs.season ?? 0, rhs.episode ?? 0)
            }
        guard let index = sorted.firstIndex(where: {
            $0.season == season && $0.episode == episode
        }) else { return nil }
        let next = sorted.index(after: index)
        guard next < sorted.count else { return nil }
        return (sorted[next].season, sorted[next].episode)
    }

    private var seriesEpisodes: [String: [Video]] = [:]

    // MARK: Source thresholds (watching/domain/WatchingPolicies.kt)

    public static let completionThreshold = 0.90
    public static let progressStoreThresholdSeconds = 1.0
    public static let minRealContentDurationSeconds = 121.0
    public static let continueWatchingLimit = 20

    public static func isShortPlaceholderDuration(_ durationSeconds: Double) -> Bool {
        durationSeconds >= 1 && durationSeconds < minRealContentDurationSeconds
    }

    public static func shouldStoreProgress(positionSeconds: Double, durationSeconds: Double) -> Bool {
        !isShortPlaceholderDuration(durationSeconds) && positionSeconds >= progressStoreThresholdSeconds
    }

    public static func isProgressComplete(positionSeconds: Double, durationSeconds: Double, isEnded: Bool) -> Bool {
        if isShortPlaceholderDuration(durationSeconds) { return false }
        if isEnded { return true }
        guard durationSeconds > 0 else { return false }
        return positionSeconds / durationSeconds >= completionThreshold
    }

    private static func hasStartedPlayback(_ entry: WatchHistoryEntry) -> Bool {
        entry.positionSeconds > 0 || entry.progress > 0
    }

    private func upsert(_ incoming: WatchHistoryEntry) {
        var entry = incoming
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entry = entry.keepingArtwork(from: entries[index])
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        entries.sort { $0.updatedAt > $1.updatedAt }
        changes.send(.upsert(entry))
    }

    static func key(itemID: String, season: Int?, episode: Int?) -> String {
        guard let season, let episode else { return itemID }
        return "\(itemID):\(season):\(episode)"
    }

    /// Server-side progress identity (`contentId_s1e2`), matching upstream
    /// `buildWatchProgressKey`.
    public static func syncKey(itemID: String, season: Int?, episode: Int?) -> String {
        guard let season, let episode else { return itemID }
        return "\(itemID)_s\(season)e\(episode)"
    }

    /// Writes only `fileURL`, off-main, through the shared serial persistence
    /// queue. Every caller snapshots on its own thread first; the write itself
    /// is atomic and ordering is preserved with settings/history flushes.
    private func save() {
        guard !savesSuspended else { return }
        let snapshot = entries
        let destination = fileURL
        PersistenceWriter.shared.enqueue {
            do {
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let encoder = JSONEncoder()
                                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot)
                try data.write(to: destination, options: .atomic)
            } catch {
                print("[fastio] watch history save failed: \(error.localizedDescription)")
            }
        }
    }

    /// Reads a history document. Call off-main; `Settings` applies the result
    /// on main via `replaceEntries`.
    static func read(from url: URL) -> [WatchHistoryEntry]? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode([WatchHistoryEntry].self, from: raw)
        } catch {
            // Never let the next save overwrite an unreadable file: set it aside
            // so the user's history can still be recovered by hand.
            let stamp = Int(Date().timeIntervalSince1970)
            let aside = url.deletingPathExtension()
                .appendingPathExtension("corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: url, to: aside)
            print("[fastio] unreadable history moved to \(aside.lastPathComponent): \(error)")
            return nil
        }
    }

    /// Replaces the live rows from a persisted snapshot without re-saving them
    /// (the source file is already authoritative). Used while switching
    /// profiles and at launch.
    func replaceEntries(_ rows: [WatchHistoryEntry]) {
        entries = rows.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Pauses `save()` while a profile snapshot is being loaded.
    func setSavesSuspended(_ suspended: Bool) {
        savesSuspended = suspended
    }
}
