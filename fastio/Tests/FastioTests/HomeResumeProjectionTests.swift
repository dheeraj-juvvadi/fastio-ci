import Foundation
import Testing
@testable import Fastio

@MainActor
struct HomeResumeProjectionTests {
    private var movie: WatchHistoryEntry {
        WatchHistoryEntry(id: "film", itemID: "film", mediaType: "movie", title: "Film",
                          positionSeconds: 15, durationSeconds: 350)
    }

    private func localHistory() -> WatchHistory {
        let history = WatchHistory(startsTracking: false)
        history.setSavesSuspended(true)
        history.replaceEntries([movie])
        return history
    }

    @Test func releaseBoundariesAndClockChangesRefreshTheOrder() throws {
        let history = localHistory()
        let air = try #require(homeReleaseDate("2026-12-08"))
        var film = movie
        film.updatedAt = air - 60
        let watched = WatchHistoryEntry(id: "show:1:1", itemID: "show", mediaType: "series", title: "Show",
                                        updatedAt: air - 120, season: 1, episode: 1, watched: true)
        history.replaceEntries([film, watched])
        var preferences = HomePreferences()
        preferences.seriesMetadata["show"] = MediaItem(id: "show", type: .series, name: "Show", videos: [
            Video(id: "show:1:1", season: 1, episode: 1, released: "2026-11-01"),
            Video(id: "show:1:2", season: 1, episode: 2, released: "2026-12-08")
        ])
        func titles(_ date: Date) -> [String] {
            history.homeContinueWatching(preferences: preferences, now: date).map(\.title)
        }
        #expect(titles(air - 2) == ["Film"])
        #expect(titles(air - 1) == ["Film"])
        #expect(titles(air) == ["Show", "Film"])
        #expect(titles(air - 1) == ["Film"])
        preferences.showUnairedNextUp = true
        #expect(titles(air - 1) == ["Film", "Show"])
        #expect(titles(air) == ["Show", "Film"])
    }

    @Test func preferencesProgressAndProfileReplacementInvalidateAProjection() {
        let history = localHistory()
        var preferences = HomePreferences()
        #expect(history.homeContinueWatching(preferences: preferences).first?.positionSeconds == 15)
        preferences.dismissedEntries["film"] = .distantFuture
        #expect(history.homeContinueWatching(preferences: preferences).isEmpty)
        preferences.dismissedEntries.removeAll()
        var newer = movie
        newer.positionSeconds = 21
        history.replaceEntries([newer])
        #expect(history.homeContinueWatching(preferences: preferences).first?.positionSeconds == 21)
        history.replaceEntries([])
        #expect(history.homeContinueWatching(preferences: preferences).isEmpty)
    }

    @Test func artworkOnlyChangesDoNotRestartTheSamePrefetch() {
        typealias Target = ContinueWatchingPrefetcher.Target
        let initial = Target.leading([movie])
        var changed = movie
        changed.poster = "poster"
        changed.title = "Updated"
        #expect(initial == Target.leading([changed]))
        changed.positionSeconds += 1
        #expect(initial != Target.leading([changed]))
        changed.positionSeconds -= 1
        changed.episode = 2
        changed.season = 1
        #expect(initial != Target.leading([changed]))
        #expect(Target.leading([movie, changed, movie]).count == 2)
        changed.durationSeconds = 0
        #expect(Target.leading([changed]).isEmpty)
    }

    @Test func metadataCannotCrossAProfileOrAccountChange() async throws {
        typealias Owner = ContinueWatchingMetadata.Owner
        let history = localHistory()
        let personal = UUID()
        var owner = Owner(profile: personal, account: "one")
        let service = ContinueWatchingMetadata(owner: { owner }, history: { history })
        let updated = MediaItem(id: "film", type: .movie, name: "New title")
        let first = try #require(service.enrich([movie]) { _, _ in
            owner = Owner(profile: UUID(), account: "one")
            return updated
        })
        await first.value
        #expect(history.entries.first?.title == "Film")
        let second = try #require(service.enrich([movie]) { _, _ in
            owner = Owner(profile: owner.profile, account: "two")
            return updated
        })
        await second.value
        #expect(history.entries.first?.title == "Film")
        let last = try #require(service.enrich([movie]) { _, _ in updated })
        await last.value
        #expect(history.entries.first?.title == "New title")
        let duplicate = service.enrich([movie]) { _, _ in
            Issue.record("Duplicate metadata request")
            return nil
        }
        #expect(duplicate == nil)
    }
}
