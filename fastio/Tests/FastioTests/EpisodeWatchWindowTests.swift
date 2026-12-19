import XCTest
@testable import Fastio

final class EpisodeWatchWindowTests: XCTestCase {
    private func episode(_ number: Int) -> Video {
        Video(id: "tt1:1:\(number)", title: "Episode \(number)", season: 1, episode: number)
    }

    func testPreviousReturnsEarlierEpisodesInDisplayOrder() {
        let episodes = [episode(1), episode(2), episode(3), episode(4)]
        let previous = EpisodeWatchWindow.previous(in: episodes, before: episodes[2])
        XCTAssertEqual(previous.map(\.id), [episodes[0].id, episodes[1].id])
    }

    func testSeasonSearchIncludesTitleReleaseAndEpisodeCode() {
        let video = Video(id: "a", title: "The Crossing", season: 2, episode: 6, released: "2026-04-19")
        for query in ["crossing", "2026-04", "s02e06", "episode 6"] {
            XCTAssertTrue(EpisodeWatchWindow.matches(video, query: query))
        }
        XCTAssertFalse(EpisodeWatchWindow.matches(video, query: "finale"))
    }

    func testManualLookupPreservesProviderIDsAndAllowsUnlistedSpecials() {
        let listed = Video(id: "provider-origin-7", season: 2, episode: 7)
        let groups = [SeasonGroup(season: 2, episodes: [listed])]
        XCTAssertEqual(EpisodeWatchWindow.manualVideo(seriesID: "tt123", groups: groups, season: "2", episode: "07")?.id, listed.id)
        XCTAssertEqual(EpisodeWatchWindow.manualVideo(seriesID: "tt123", groups: [], season: "0", episode: "1")?.id, "tt123:0:1")
        for input in ["0", "-1", "1.5", "", "99999999999999999999999"] {
            XCTAssertNil(EpisodeWatchWindow.manualVideo(seriesID: "tt123", groups: groups, season: "1", episode: input))
        }
    }

    func testEarlierSeasonsExcludeSpecialsCurrentSeasonAndFutureReleases() {
        let videos = [Video(id: "special", season: 0, episode: 1),
                      Video(id: "eligible", season: 1, episode: 3),
                      Video(id: "future", season: 1, episode: 4, released: "2099-01-01"),
                      Video(id: "current", season: 2, episode: 1)]
        XCTAssertEqual(EpisodeWatchWindow.earlierSeasons(videos, before: 2).map(\.id), ["eligible"])
        XCTAssertTrue(EpisodeWatchWindow.earlierSeasons(videos, before: 1).isEmpty)
    }

    func testFirstEpisodeHasNoPrevious() {
        let episodes = [episode(1), episode(2)]
        XCTAssertTrue(EpisodeWatchWindow.previous(in: episodes, before: episodes[0]).isEmpty)
    }

    func testUnknownEpisodeHasNoPrevious() {
        let episodes = [episode(1), episode(2)]
        let other = Video(id: "tt2:1:5", season: 1, episode: 5)
        XCTAssertTrue(EpisodeWatchWindow.previous(in: episodes, before: other).isEmpty)
    }
}
