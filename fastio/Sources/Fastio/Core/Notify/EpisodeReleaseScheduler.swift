import Foundation
import Combine

// MARK: - Episode release scheduler
//
// Local stand-in for upstream's push service (source
// `NotificationsSettingsPage.kt` + its alert worker). It scans the rows this
// profile is part-way through, asks TMDB for each show's next announced
// episode, and books a `UNCalendarNotificationTrigger` for that day. Every run
// is idempotent: pending alerts it did not just create are dropped, so a
// cancelled show, a finished season or a switched profile never leaves a stale
// reminder behind.

@MainActor
final class EpisodeReleaseScheduler: ObservableObject {
    static let shared = EpisodeReleaseScheduler()

    /// Alerts are booked at 09:00 local on the air date.
    static let alertHour = 9

    @Published private(set) var isRunning = false
    @Published private(set) var scheduled: [String: UpcomingEpisode] = [:]

    /// A run is doing live TMDB work; the settings screen disables its button
    /// while this is true.
    var isBusy: Bool { isRunning }

    private let maxShows = 24
    private let maxParallel = 4

    private init() {}

    /// Drops local bookkeeping after the caller has cancelled the pending
    /// alerts, so the settings screen stops reporting a stale count.
    func clearScheduled() {
        scheduled = [:]
        NotificationPreferences.shared.recordRun(scheduled: 0, message: nil)
    }

    func refresh() async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }

        let preferences = NotificationPreferences.shared
        let service = NotificationService.shared

        guard preferences.wantsEpisodeAlerts else {
            await service.cancelAllEpisodeAlerts()
            scheduled = [:]
            preferences.recordRun(scheduled: 0, message: "Episode alerts are off.")
            return
        }

        guard service.isSupported else {
            preferences.recordRun(
                scheduled: 0,
                message: "Local notifications need the installed app; this build has no bundle identifier."
            )
            return
        }

        await service.refreshPermission()
        guard service.permission.isGranted else {
            await service.cancelAllEpisodeAlerts()
            scheduled = [:]
            preferences.recordRun(scheduled: 0, message: "Allow notifications to receive release alerts.")
            return
        }

        let candidates = self.candidates()
        let client = TmdbClient(settings: EnrichmentStore.shared.settings)
        var found: [String: UpcomingEpisode] = [:]

        for batch in candidates.chunked(into: maxParallel) {
            let results = await withTaskGroup(of: (String, UpcomingEpisode?).self) { group in
                for candidate in batch {
                    group.addTask {
                        let episode = try? await client.nextEpisodeToAir(
                            imdbID: candidate.imdbID,
                            tmdbID: candidate.tmdbID
                        )
                        return (candidate.itemID, episode ?? nil)
                    }
                }
                var collected: [(String, UpcomingEpisode?)] = []
                for await entry in group { collected.append(entry) }
                return collected
            }
            for (itemID, episode) in results {
                if let episode { found[itemID] = episode }
            }
        }

        await reconcile(found: found, service: service, preferences: preferences)
    }

    private func reconcile(
        found: [String: UpcomingEpisode],
        service: NotificationService,
        preferences: NotificationPreferences
    ) async {
        let now = Date()
        var booked: [String: UpcomingEpisode] = [:]

        for (itemID, episode) in found {
            guard let fireAt = Self.alertTime(for: episode.airDate), fireAt > now else { continue }
            let identifier = Self.identifier(itemID: itemID, episode: episode)
            let title = episode.showName ?? "New episode"
            let body = Self.body(for: episode)
            let accepted = await service.schedule(
                identifier: identifier,
                title: title,
                body: body,
                at: fireAt,
                command: TitleRef(type: .series, id: itemID,
                                  season: episode.seasonNumber, episode: episode.episodeNumber).map(ShortcutCommand.play)
            )
            if accepted { booked[identifier] = episode }
        }

        let keep = Set(booked.keys)
        let stale = scheduled.keys.filter { !keep.contains($0) }
        await service.cancel(identifiers: Array(stale))
        scheduled = booked
        await service.reloadPendingIdentifiers()

        let message: String
        if booked.isEmpty {
            message = "No upcoming episodes found for shows in progress."
        } else {
            message = "\(booked.count) release alert\(booked.count == 1 ? "" : "s") scheduled."
        }
        preferences.recordRun(scheduled: booked.count, message: message)
    }

    // MARK: Candidates

    private struct Candidate: Sendable {
        let itemID: String
        let imdbID: String?
        let tmdbID: Int?
    }

    /// Series rows this profile has started (or finished) — the same set the
    /// Library and Continue Watching surfaces treat as "following". Newest
    /// activity wins per show, and only rows carrying an IMDB or TMDB id can be
    /// resolved, so unresolvable addon ids are skipped instead of erroring.
    private func candidates() -> [Candidate] {
        let seriesType = MediaType.series.rawValue
        let tvType = MediaType.tv.rawValue
        let entries = WatchHistory.shared.entries.filter {
            ($0.mediaType == seriesType || $0.mediaType == tvType)
                && ($0.positionSeconds > 0 || $0.watched)
        }
        var latest: [String: WatchHistoryEntry] = [:]
        for entry in entries where !entry.itemID.isEmpty {
            if let existing = latest[entry.itemID], existing.updatedAt >= entry.updatedAt { continue }
            latest[entry.itemID] = entry
        }
        return latest.values
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(maxShows)
            .compactMap { entry in
                let imdb = IDParser.imdb(from: entry.itemID)
                let tmdb = IDParser.tmdb(from: entry.itemID)
                guard imdb != nil || tmdb != nil else { return nil }
                return Candidate(itemID: entry.itemID, imdbID: imdb, tmdbID: tmdb)
            }
    }

    // MARK: Formatting

    static func identifier(itemID: String, episode: UpcomingEpisode) -> String {
        let safe = itemID.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        let season = episode.seasonNumber.map(String.init) ?? "x"
        let number = episode.episodeNumber.map(String.init) ?? "x"
        return "\(NotificationService.episodePrefix)\(safe).\(season)-\(number)"
    }

    /// 09:00 local on the air date; nil when the calendar refuses the day.
    static func alertTime(for airDate: Date) -> Date? {
        Calendar.current.date(
            bySettingHour: alertHour,
            minute: 0,
            second: 0,
            of: airDate
        )
    }

    static func body(for episode: UpcomingEpisode) -> String {
        var parts: [String] = []
        if let season = episode.seasonNumber, let number = episode.episodeNumber {
            parts.append("Season \(season), episode \(number)")
        }
        if let name = episode.episodeName, !name.isEmpty {
            parts.append(name)
        }
        parts.append("Airs today")
        return parts.joined(separator: " · ")
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0 ..< Swift.min($0 + size, count)])
        }
    }
}
