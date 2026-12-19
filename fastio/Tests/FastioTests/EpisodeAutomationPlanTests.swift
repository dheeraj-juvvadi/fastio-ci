import XCTest
@testable import Fastio

final class EpisodeAutomationPlanTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let showID = "tt0123456"
    private func video(_ season: Int, _ number: Int, released: String? = "2026-01-02") -> Video {
        Video(id: "\(showID):\(season):\(number)", season: season, episode: number, released: released)
    }
    private func profile(_ videos: [Video]) -> CloudProfileMedia {
        let series = MediaItem(id: showID, type: .series, name: "The Harbour", videos: videos)
        return CloudProfileMedia(saved: [.init(id: showID, type: "series", name: series.name)], series: [showID: series])
    }

    private func plan(_ media: CloudProfileMedia, season: Int?, downloads: [DownloadItem] = []) throws -> EpisodeAutomationShow {
        var preferences = EpisodeAutomationPreferences()
        preferences.follow(showID, season: season)
        let result = EpisodeAutomationPlanner.shows(media, downloads: downloads, preferences: preferences, now: now)
        return try XCTUnwrap(result.first(where: { $0.id == showID }))
    }

    func testSavedShowIsAnOptionButNeverAnImplicitFollow() throws {
        let row = try plan(profile([video(1, 1), video(2, 8)]), season: nil)
        XCTAssertEqual(row.seasons, [1, 2])
        XCTAssertNil(row.scope)
        XCTAssertNil(row.filter)
        XCTAssertNil(row.next)
        XCTAssertFalse(EpisodeAutomationPreferences().betterCopies)
    }

    func testHistoryOffersSeriesWithoutAutoFollowingMoviesOrEmptyRows() {
        var media = CloudProfileMedia()
        media.history = [
            .init(id: "a", itemID: "alpha", mediaType: "tv", title: "Harbour", season: 3, episode: 2, watched: true),
            .init(id: "b", itemID: "other", mediaType: "movie", title: "Film", watched: true),
            .init(id: "c", itemID: "blank", mediaType: "series", title: "Unstarted", season: 1, episode: 1)
        ]
        let rows = EpisodeAutomationPlanner.shows(media, downloads: [], preferences: .init(), now: now)
        XCTAssertEqual(rows.map(\.id), ["alpha"])
        XCTAssertEqual(rows.first?.seasons, [3])
        XCTAssertNil(rows.first?.scope)
    }

    func testWholeShowAndSeasonHaveDistinctChronologicalPlans() throws {
        let media = profile([video(2, 3), video(1, 9), video(2, 1), video(1, 2), video(0, 1), video(1, 0)])
        XCTAssertEqual(try plan(media, season: 0).next, video(1, 2))
        XCTAssertEqual(try plan(media, season: 2).next, video(2, 1))
        XCTAssertNil(try plan(media, season: 3).next)
        XCTAssertEqual(try plan(media, season: 3).seasons, [1, 2, 3])
    }

    func testPlanSkipsInProgressWatchedQueuedAndCompletedEpisodes() throws {
        var media = profile((1...6).map { video(1, $0) })
        media.history = [.init(id: "1", itemID: showID, mediaType: "series", title: "The Harbour",
                               positionSeconds: 7, season: 1, episode: 1)]
        media.watched = [.init(id: "2", itemID: showID, type: "tv", name: "The Harbour", season: 1, episode: 2)]
        let reserved: [DownloadItem] = [3, 4, 5].map { number in
            DownloadItem(title: "The Harbour", itemID: showID, mediaType: "series", season: 1, episode: number,
                         fileName: "\(number).mkv", state: number == 3 ? .queued : number == 4 ? .completed : .paused)
        }
        XCTAssertEqual(try plan(media, season: 1, downloads: reserved).next, video(1, 6))
        media.watched.append(.init(id: "all", itemID: showID, type: "series", name: "The Harbour"))
        XCTAssertNil(try plan(media, season: 1).next)
    }

    func testFutureUnknownInvalidAndContradictoryEpisodesAreNeverTargets() throws {
        let broken = Video(id: "\(showID):1:9", season: 1, episode: 4, released: "2025-01-02")
        let media = profile([video(1, 1, released: nil), video(1, 2, released: "2040-01-01"),
                             video(1, 3, released: "2026-02-30"), broken, video(1, 5)])
        XCTAssertEqual(try plan(media, season: 0).next, video(1, 5))
    }

    func testUnrelatedMetadataCannotSupplyEpisodes() throws {
        var media = profile([])
        media.series[showID] = MediaItem(id: "wrong", type: .series, name: "Unrelated", videos: [video(1, 1)])
        let row = try plan(media, season: 0)
        XCTAssertEqual(row.name, "The Harbour")
        XCTAssertNil(row.next)
    }

    func testRSSFilterAnchorsShowEscapesPatternAndRejectsOtherSeasonsAndPacks() throws {
        let filter = try XCTUnwrap(EpisodeAutomationRSS(name: "Harbour (UK)+", season: 1))
        let pattern = try NSRegularExpression(pattern: filter.include)
        func matches(_ text: String) -> Bool {
            pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        XCTAssertTrue(matches("Harbour.(UK)+.S01E09.1080p.mkv"))
        XCTAssertTrue(matches("harbour (uk)+ s1e1"))
        for bad in ["Harbour UK S01E09", "A Harbour (UK)+ S01E09", "Harbour (UK)+ S10E09",
                    "Harbour (UK)+ S01", "Harbour (UK)+ S01E00", "Harbour (UK)+ S01E01E02",
                    "Harbour (UK)+ S01E01-E02", "Harbour (UK)+ S01E01.sample.mkv"] {
            XCTAssertFalse(matches(bad), bad)
        }
    }

    func testShowFilterSkipsSpecialsAndUnsafeDrafts() throws {
        let filter = try XCTUnwrap(EpisodeAutomationRSS(name: "The Harbour", season: 0))
        let expression = try NSRegularExpression(pattern: filter.include)
        func matches(_ title: String) -> Bool {
            expression.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
        }
        XCTAssertTrue(matches("The_Harbour.S02E10"))
        XCTAssertFalse(matches("The Harbour S00E01"))
        XCTAssertNil(EpisodeAutomationRSS(name: " ", season: 1))
        XCTAssertNil(EpisodeAutomationRSS(name: ".*", season: 1))
        XCTAssertNil(EpisodeAutomationRSS(name: "https://invalid.test/foo", season: 1))
        XCTAssertNil(EpisodeAutomationRSS(name: "The Harbour", season: -1))
    }

    func testOneRulePerShowAndExplicitRemoval() {
        var value = EpisodeAutomationPreferences()
        value.follow(showID, season: 2)
        value.follow(showID, season: 0)
        value.follow(showID, season: -1)
        XCTAssertEqual(value.follows.count, 1)
        XCTAssertEqual(value.scope(for: showID), 0)
        XCTAssertNil(value.scope(for: "another"))
        value.follow(showID, season: nil)
        XCTAssertTrue(value.follows.isEmpty)
    }

    func testSparseHistoryDoesNotBackfillEarlierSeasonsUnlessSelected() throws {
        var media = profile([video(1, 1), video(3, 1), video(3, 7), video(3, 9)])
        media.history = [.init(id: "third", itemID: showID, mediaType: "series", title: "The Harbour",
                               season: 3, episode: 8, watched: true)]
        XCTAssertEqual(try plan(media, season: 0).next, video(3, 9))
        XCTAssertEqual(try plan(media, season: 1).next, video(1, 1))
    }

    func testCheckSourcesUsesOnlyRealSavedEpisodeIDsAfterOptIn() throws {
        let media = profile([video(2, 1), video(2, 3), video(2, 3), video(2, 4)])
        let finished = EpisodeAutomationFixture.download()
        var inProgress = EpisodeAutomationFixture.download(state: .queued)
        inProgress.episode = 4
        var unknown = EpisodeAutomationFixture.download()
        unknown.episode = 19
        var prefs = EpisodeAutomationPreferences()
        let hidden = EpisodeAutomationPlanner.shows(media, downloads: [finished], preferences: prefs, now: now)
        XCTAssertEqual(hidden.first?.downloaded, [])
        prefs.betterCopies = true
        let list = EpisodeAutomationPlanner.shows(media, downloads: [finished, inProgress, unknown],
                                                  preferences: prefs, now: now)
        XCTAssertEqual(list.first?.downloaded, [video(2, 3)])
        XCTAssertNil(list.first?.scope)
    }

    func testRemovingUnavailableRulesLeavesTheRemainingShowUntouched() throws {
        var prefs = EpisodeAutomationPreferences()
        prefs.follow(showID, season: 2)
        prefs.follow("no-longer-saved", season: 0)
        let row = try plan(profile([video(2, 1)]), season: 2)
        prefs.removeUnavailable(keeping: [row])
        XCTAssertEqual(prefs.scope(for: showID), 2)
        XCTAssertNil(prefs.scope(for: "no-longer-saved"))
    }
}
