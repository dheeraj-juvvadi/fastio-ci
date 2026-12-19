import Foundation

struct DetailEpisodeKey: Hashable, Sendable {
    let season: Int
    let episode: Int
    init?(_ season: Int?, _ episode: Int?) {
        guard let season, let episode else { return nil }
        self.season = season
        self.episode = episode
    }
}

/// The hero, source lookup and initial season must agree on the same episode.
/// Completion comes from WatchHistory, including remote progress and short-clip rules.
struct DetailPlaybackSelection: Equatable, Sendable {
    var video: Video?
    var resumeEntry: WatchHistoryEntry?
    var isUpNext = false

    static func resolve(item: MediaItem, groups: [SeasonGroup], entries: [WatchHistoryEntry],
                        preferFurthest: Bool = true, now: Date = Date()) -> Self {
        let rows = DetailEpisodeState.entries(for: item, in: entries)
        guard item.type == .series || item.type == .tv else {
            let latest = rows.filter { !$0.isEpisode }.max { $0.updatedAt < $1.updatedAt }
            return Self(resumeEntry: latest.flatMap { resumable($0) ? $0 : nil })
        }

        let episodes = groups.sorted {
            DetailFormatting.seasonSortKey($0.season) < DetailFormatting.seasonSortKey($1.season)
        }.flatMap(\.episodes)
        let released = DetailEpisodeState.released(episodes, now: now)
        let available = Set(episodes.compactMap { DetailEpisodeKey($0.season, $0.episode) })
        let episodeRows = rows.filter { row in
            row.isEpisode && DetailEpisodeKey(row.season, row.episode).map(available.contains) == true
        }
        let releasedIDs = Set(released.map(\.id))
        let history = DetailEpisodeState.latestEpisodes(episodeRows)
        let latest = episodeRows.max { $0.updatedAt < $1.updatedAt }
        if let latest, resumable(latest),
           let video = released.first(where: { $0.season == latest.season && $0.episode == latest.episode }) {
            return Self(video: video, resumeEntry: latest)
        }

        let completed = episodeRows.filter(\.isEffectivelyCompleted)
        let seed = preferFurthest
            ? completed.max { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }
            : completed.max { $0.updatedAt < $1.updatedAt }
        if let seed,
           let index = episodes.firstIndex(where: { $0.season == seed.season && $0.episode == seed.episode }),
           let next = episodes.dropFirst(index + 1).first(where: { video in
               (video.season ?? 0) > 0 && releasedIDs.contains(video.id)
                   && DetailEpisodeKey(video.season, video.episode).map { history[$0]?.isEffectivelyCompleted != true } == true
           }) {
            return Self(video: next, isUpNext: true)
        }
        // Upstream details permit a rewatch after the last released episode.
        return Self(video: released.first { ($0.season ?? 0) > 0 } ?? released.first)
    }

    private static func resumable(_ entry: WatchHistoryEntry) -> Bool {
        !entry.isEffectivelyCompleted && (entry.positionSeconds > 0 || entry.progress > 0)
    }
}

enum DetailEpisodeState {
    static func entries(for item: MediaItem, in entries: [WatchHistoryEntry]) -> [WatchHistoryEntry] {
        entries.filter {
            $0.itemID == item.id && ($0.mediaType == item.type.rawValue ||
                ((item.type == .series || item.type == .tv) && ["series", "tv"].contains($0.mediaType)))
        }
    }

    static func latestEpisodes(_ rows: [WatchHistoryEntry]) -> [DetailEpisodeKey: WatchHistoryEntry] {
        var latest: [DetailEpisodeKey: WatchHistoryEntry] = [:]
        for row in rows {
            guard let key = DetailEpisodeKey(row.season, row.episode) else { continue }
            if let old = latest[key], old.updatedAt >= row.updatedAt { continue }
            latest[key] = row
        }
        return latest
    }

    static func entry(for video: Video, item: MediaItem, entries: [WatchHistoryEntry]) -> WatchHistoryEntry? {
        guard let season = video.season, let episode = video.episode else { return nil }
        return self.entries(for: item, in: entries)
            .filter { $0.season == season && $0.episode == episode }
            .max { $0.updatedAt < $1.updatedAt }
    }

    static func isWatched(_ video: Video, item: MediaItem, entries: [WatchHistoryEntry]) -> Bool {
        entry(for: video, item: item, entries: entries)?.isEffectivelyCompleted == true
    }

    /// Unknown dates remain usable, as in upstream; explicit future releases do not
    /// become next-up or acquire a watched mark through a bulk action.
    static func released(_ videos: [Video], now: Date = Date()) -> [Video] {
        videos.filter { video in
            guard video.season != nil, video.episode != nil else { return false }
            return homeReleaseDate(video.released).map { $0 <= now } ?? true
        }
    }

    static func initialSeason(groups: [SeasonGroup], preferredVideo: Video?) -> Int? {
        if let season = preferredVideo?.season, groups.contains(where: { $0.season == season }) {
            return season
        }
        return groups.min {
            DetailFormatting.seasonSortKey($0.season) < DetailFormatting.seasonSortKey($1.season)
        }?.season
    }
}

/// Rebuilt when the episode list, profile history, release time or selection
/// preference changes. Rendering a scroll frame only reads the result.
struct DetailEpisodeSnapshot: Equatable, Sendable {
    var selection = DetailPlaybackSelection()
    var released: [Video] = []
    var regular: [Video] = []
    var seasons: [Int: [Video]] = [:]
    var history: [DetailEpisodeKey: WatchHistoryEntry] = [:]
    var nextUpBySeason: [Int: Video] = [:]
    var titleWatched = false
    var allWatched = false
    var regularWatched = false
    var watchedSeasons = Set<Int>()
    var watchedCounts = [Int: Int]()
    var watchedPrefixes = [Int: Int]()
    var episodePositions = [String: Int]()
    var previousReleasedCounts = [String: Int]()
    var firstUnwatchedIndex: Int?
    var nextRelease: Date?

    init() {}

    init(item: MediaItem, groups: [SeasonGroup], entries: [WatchHistoryEntry], preferFurthest: Bool, now: Date = Date()) {
        let rows = DetailEpisodeState.entries(for: item, in: entries)
        selection = DetailPlaybackSelection.resolve(item: item, groups: groups, entries: rows, preferFurthest: preferFurthest, now: now)
        titleWatched = rows.first { !$0.isEpisode }?.isEffectivelyCompleted ?? false
        history = DetailEpisodeState.latestEpisodes(rows)
        for group in groups {
            var groupVideos: [Video] = []
            var watchedIDs = Set<String>()
            var progress: [String: Double] = [:]
            var watchedPrefix = 0
            for (index, video) in group.episodes.enumerated() {
                episodePositions[video.id] = index
                previousReleasedCounts[video.id] = released.count
                if let row = entry(for: video) {
                    if row.isEffectivelyCompleted {
                        watchedIDs.insert(video.id)
                        if index == watchedPrefix { watchedPrefix += 1 }
                    } else if row.progress > 0 { progress[video.id] = row.progress }
                }
                guard let season = video.season, video.episode != nil else { continue }
                if let date = homeReleaseDate(video.released), date > now {
                    nextRelease = min(nextRelease ?? date, date)
                    continue
                }
                if firstUnwatchedIndex == nil, !watchedIDs.contains(video.id) {
                    firstUnwatchedIndex = released.count
                }
                released.append(video)
                groupVideos.append(video)
                if season > 0 { regular.append(video) }
            }
            watchedCounts[group.season] = watchedIDs.count
            watchedPrefixes[group.season] = watchedPrefix
            nextUpBySeason[group.season] = SeriesNextUp.episode(in: group.episodes, watchedIDs: watchedIDs, progressByID: progress)
            seasons[group.season] = groupVideos
            if !groupVideos.isEmpty && groupVideos.allSatisfy(isWatched) { watchedSeasons.insert(group.season) }
        }
        regularWatched = !regular.isEmpty && regular.allSatisfy(isWatched)
        allWatched = !released.isEmpty && released.allSatisfy(isWatched)
    }

    func entry(for video: Video) -> WatchHistoryEntry? {
        DetailEpisodeKey(video.season, video.episode).flatMap { history[$0] }
    }

    func isWatched(_ video: Video) -> Bool {
        entry(for: video)?.isEffectivelyCompleted == true
    }
}
