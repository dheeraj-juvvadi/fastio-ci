import Foundation

struct ContinueWatchingProjection {
    let preferences: HomePreferences
    let created: Date
    let nextRelease: Date?
    let rows: [WatchHistoryEntry]

    func applies(to input: HomePreferences, at date: Date) -> Bool {
        guard date >= created, nextRelease.map({ date < $0 }) ?? true else { return false }
        return input == preferences
    }
}

extension WatchHistory {
    func projectContinueWatching(preferences: HomePreferences, now: Date) -> ContinueWatchingProjection {
        var result: [WatchHistoryEntry] = []
        var nextRelease: Date?
        let groups = Dictionary(grouping: entries, by: { "\($0.mediaType)/\($0.itemID)" })
        for rows in groups.values {
            let recent = rows.sorted { $0.updatedAt > $1.updatedAt }
            guard let latest = recent.first else { continue }
            let metadata = preferences.seriesMetadata[latest.itemID]
            if let active = recent.first(where: {
                !$0.isEffectivelyCompleted && ($0.positionSeconds > 0 || $0.progress > 0)
            }) {
                result.append(decorated(active, metadata: metadata, preferences: preferences))
                continue
            }
            guard latest.isEpisode else { continue }
            let completed = recent.filter(\.isEffectivelyCompleted)
            let seed = preferences.upNextFromFurthest
                ? completed.max(by: { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) })
                : completed.first
            guard let seed, let videos = metadata?.videos else { continue }
            let ordered = videos.filter { ($0.season ?? 0) > 0 && $0.episode != nil }.sorted {
                ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0)
            }
            guard let index = ordered.firstIndex(where: { $0.season == seed.season && $0.episode == seed.episode }),
                  ordered.indices.contains(index + 1) else { continue }
            let video = ordered[index + 1]
            let released = homeReleaseDate(video.released)
            if let released, released > now {
                // Visible unaired episodes can move to the front on release.
                nextRelease = min(nextRelease ?? released, released)
                if !preferences.showUnairedNextUp { continue }
            }
            // Zero-wait queue: a followed show's episode that aired after the
            // viewer caught up is new, so it sorts by its air date instead of
            // sinking below shows watched since.
            let queuedAt = released.map { $0 > seed.updatedAt && $0 <= now ? $0 : seed.updatedAt } ?? seed.updatedAt
            let next = WatchHistoryEntry(
                id: WatchHistory.key(itemID: seed.itemID, season: video.season, episode: video.episode),
                itemID: seed.itemID, mediaType: seed.mediaType, title: metadata?.name ?? seed.title,
                poster: metadata?.poster ?? seed.poster, updatedAt: queuedAt,
                season: video.season, episode: video.episode
            )
            guard !rows.contains(where: { $0.id == next.id && $0.isEffectivelyCompleted }) else { continue }
            result.append(decorated(next, metadata: metadata, preferences: preferences))
        }
        result = result.filter { !preferences.isDismissed($0) }
        result.sort {
            if preferences.continueWatchingSort == .streaming, ($0.progress > 0) != ($1.progress > 0) {
                return $0.progress > 0
            }
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id < $1.id
        }
        return ContinueWatchingProjection(preferences: preferences, created: now, nextRelease: nextRelease,
                                          rows: Array(result.prefix(Self.continueWatchingLimit)))
    }

    private func decorated(_ entry: WatchHistoryEntry, metadata: MediaItem?, preferences: HomePreferences) -> WatchHistoryEntry {
        var result = entry
        if let metadata { result.title = metadata.name }
        if preferences.continueWatchingStyle == .poster {
            result.poster = metadata?.poster ?? entry.poster
        } else {
            // The card draws a 16:9 backdrop, so a tall poster is only kept
            // as the last fallback (drawn aspect-fit, never cropped).
            if preferences.useEpisodeThumbnails {
                if let thumbnail = homeEpisode(entry, preferences: preferences)?.thumbnail {
                    result.still = thumbnail
                }
            } else {
                result.still = nil
            }
            result.background = metadata?.background ?? entry.background
            result.poster = metadata?.poster ?? entry.poster
        }
        return result
    }
}

func homeEpisode(_ entry: WatchHistoryEntry, preferences: HomePreferences) -> Video? {
    preferences.seriesMetadata[entry.itemID]?.videos?.first {
        $0.season == entry.season && $0.episode == entry.episode
    }
}
