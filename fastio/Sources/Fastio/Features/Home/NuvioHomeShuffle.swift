// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// HomeEpisodeShuffle.kt and ResumePromptRepository.kt. See Notices/NuvioDesktop.
import SwiftUI

struct NuvioHomeShuffle {
    struct Request: Equatable {
        let owner: ContinueWatchingMetadata.Owner
        let targets: [String: NuvioShowShuffle]
        let rows: [WatchHistoryEntry]

        init?(owner: ContinueWatchingMetadata.Owner, settings: MetaScreenSettings, rows: [WatchHistoryEntry]) {
            guard settings.shuffleAvailable, owner.profile != nil, !rows.isEmpty else { return nil }
            var active: [String: NuvioShowShuffle] = [:]
            for row in rows {
                guard let type = MediaType(rawValue: row.mediaType) else { continue }
                let choice = settings.shuffle(for: row.itemID, type: type)
                if choice.enabled { active[row.itemID] = choice }
            }
            guard !active.isEmpty else { return nil }
            self.owner = owner
            targets = active
            self.rows = rows.filter { active[$0.itemID] != nil }
        }
    }

    let request: Request
    let episodes: [String: Video]

    /// Preserve the newest partial watch ahead of a random next episode.
    /// Additional rows for a shuffled show are collapsed to one title.
    func apply(to rows: [WatchHistoryEntry]) -> [WatchHistoryEntry] {
        var latest: [String: WatchHistoryEntry] = [:]
        for row in rows where request.targets[row.itemID] != nil && row.progress > 0 {
            if let previous = latest[row.itemID], previous.updatedAt >= row.updatedAt { continue }
            latest[row.itemID] = row
        }
        var shown = Set<String>()
        return rows.compactMap { row in
            guard request.targets[row.itemID] != nil else { return row }
            if let resume = latest[row.itemID] {
                return resume.id == row.id && shown.insert(row.itemID).inserted ? resume : nil
            }
            guard let picked = episodes[row.itemID], shown.insert(row.itemID).inserted else { return nil }
            return Self.replacing(row, with: picked)
        }
    }

    static func replacing(_ original: WatchHistoryEntry, with video: Video) -> WatchHistoryEntry {
        var row = original
        row.id = WatchHistory.key(itemID: row.itemID, season: video.season, episode: video.episode)
        row.season = video.season
        row.episode = video.episode
        row.sourceVideoID = video.id
        row.still = video.thumbnail
        row.watched = false
        row.positionSeconds = 0
        row.durationSeconds = video.runtime.map { Double($0) * 60 } ?? 0
        row.remoteProgressPercent = nil
        return row
    }

    @MainActor static func load(_ request: Request, visit: UUID) async -> Self? {
        guard request.owner == .current else { return nil }
        let history = WatchHistory.shared.entries
        let marks = WatchedStore.shared.items
        let resumable = Set(request.rows.filter { $0.progress > 0 }.map(\.itemID))
        var result: [String: Video] = [:]
        for (id, settings) in request.targets where !resumable.contains(id) {
            guard !Task.isCancelled, request.owner == .current else { return nil }
            var catalog = Settings.shared.home.seriesMetadata[id]?.videos ?? []
            if catalog.isEmpty && !IsolatedRun.isActive && !SnapshotHarness.isActive {
                let meta = await ContinueWatchingMetadata.loadAddonMeta(mediaType: "series", itemID: id)
                catalog = meta?.videos ?? []
            }
            guard !Task.isCancelled, request.owner == .current else { return nil }
            let videos = catalog
            let work = Task.detached(priority: .utility) {
                NuvioShufflePool(id: id, videos: videos, entries: history, marks: marks)
            }
            let pool = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, request.owner == .current else { return nil }
            result[id] = NuvioShuffleSequence.select(pool: pool, id: id, settings: settings,
                                                      surface: .home, visit: visit).first
        }
        return Self(request: request, episodes: result)
    }
}
