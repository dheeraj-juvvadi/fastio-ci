import XCTest
@testable import Fastio

final class SeriesNextUpTests: XCTestCase {
    private func episode(_ number: Int) -> Video {
        Video(id: "tt1:1:\(number)", title: "Episode \(number)", season: 1, episode: number)
    }

    func testNoWatchedEpisodeMeansNoNextUp() {
        let episodes = [episode(1), episode(2), episode(3)]
        XCTAssertNil(SeriesNextUp.episode(in: episodes, watchedIDs: [], progressByID: [:]))
    }

    func testFirstUnwatchedEpisodeAfterProgress() {
        let episodes = [episode(1), episode(2), episode(3)]
        let next = SeriesNextUp.episode(in: episodes,
                                        watchedIDs: ["tt1:1:1", "tt1:1:2"],
                                        progressByID: [:])
        XCTAssertEqual(next?.id, "tt1:1:3")
    }

    func testOutOfOrderWatchingStillContinuesAtTheFirstGap() {
        let episodes = [episode(1), episode(2), episode(3), episode(4)]
        let next = SeriesNextUp.episode(in: episodes,
                                        watchedIDs: ["tt1:1:1", "tt1:1:3"],
                                        progressByID: [:])
        XCTAssertEqual(next?.id, "tt1:1:2")
    }

    func testPartiallyWatchedEpisodeWinsOverTheNextUnwatched() {
        let episodes = [episode(1), episode(2), episode(3)]
        let next = SeriesNextUp.episode(in: episodes,
                                        watchedIDs: ["tt1:1:1"],
                                        progressByID: ["tt1:1:2": 0.4])
        XCTAssertEqual(next?.id, "tt1:1:2")
    }

    func testFinishedSeasonHasNoNextUp() {
        let episodes = [episode(1), episode(2)]
        let next = SeriesNextUp.episode(in: episodes,
                                        watchedIDs: ["tt1:1:1", "tt1:1:2"],
                                        progressByID: [:])
        XCTAssertNil(next)
    }
}
