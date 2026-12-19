import XCTest
@testable import Fastio

final class NextEpisodeParityTests: XCTestCase {
    private func video(_ s: Int?, _ e: Int?, id: String? = nil) -> Video {
        Video(id: id ?? "v-\(s ?? -1)-\(e ?? -1)", season: s, episode: e)
    }

    private func item(_ videos: [Video]) -> MediaItem {
        MediaItem(id: "show", type: .series, name: "Show", videos: videos)
    }

    private func assertParity(
        _ videos: [Video], from current: Video, manifests: [String] = ["https://a/manifest.json"],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let plan = NextEpisodePlan.make(
            videos: videos, matchingID: current.id,
            season: current.season, episode: current.episode,
            item: item(videos), manifests: manifests
        )
        let next = WatchHistory.nextEpisode(
            in: videos, season: current.season, episode: current.episode
        )
        if let next {
            XCTAssertNotNil(plan, "plan dropped a next episode history found", file: file, line: line)
            XCTAssertEqual(plan?.season, next.season, file: file, line: line)
            XCTAssertEqual(plan?.episode, next.episode, file: file, line: line)
        } else {
            XCTAssertNil(plan, "plan invented a next episode history did not", file: file, line: line)
        }
    }

    func testLastEpisodeOfSeasonMovesToNextSeason() {
        let videos = [video(1, 1), video(1, 2), video(2, 1)]
        assertParity(videos, from: videos[1])
        XCTAssertEqual(NextEpisodePlan.make(
            videos: videos, matchingID: videos[1].id,
            season: videos[1].season, episode: videos[1].episode,
            item: item(videos), manifests: ["https://a/manifest.json"])?.episode, 1)
    }

    func testSpecialsSeasonZeroSkipped() {
        let videos = [video(0, 1), video(1, 1), video(0, 2), video(1, 2)]
        assertParity(videos, from: videos[1])
        let plan = NextEpisodePlan.make(
            videos: videos, matchingID: videos[1].id,
            season: videos[1].season, episode: videos[1].episode,
            item: item(videos), manifests: ["https://a/manifest.json"])
        XCTAssertEqual(plan?.season, 1)
        XCTAssertEqual(plan?.episode, 2)
    }

    func testNilEpisodeNumbersSkipped() {
        let videos = [video(1, 1), video(1, nil), video(1, 2)]
        assertParity(videos, from: videos[0])
        XCTAssertEqual(NextEpisodePlan.make(
            videos: videos, matchingID: videos[0].id,
            season: videos[0].season, episode: videos[0].episode,
            item: item(videos), manifests: ["https://a/manifest.json"])?.episode, 2)
    }

    func testUnsortedVideosUseEpisodeOrder() {
        let videos = [video(2, 1), video(1, 2), video(1, 1)]
        assertParity(videos, from: videos[2])
        XCTAssertEqual(NextEpisodePlan.make(
            videos: videos, matchingID: videos[2].id,
            season: videos[2].season, episode: videos[2].episode,
            item: item(videos), manifests: ["https://a/manifest.json"])?.episode, 2)
    }

    func testFinaleHasNoPlanOrNext() {
        let videos = [video(1, 1), video(1, 2)]
        assertParity(videos, from: videos[1])
        XCTAssertNil(NextEpisodePlan.make(
            videos: videos, matchingID: videos[1].id,
            season: videos[1].season, episode: videos[1].episode,
            item: item(videos), manifests: ["https://a/manifest.json"]))
    }

    func testNoEnabledAddonsHasNoPlan() {
        let videos = [video(1, 1), video(1, 2)]
        XCTAssertNil(NextEpisodePlan.make(
            videos: videos, matchingID: videos[0].id,
            season: videos[0].season, episode: videos[0].episode,
            item: item(videos), manifests: []))
    }
}
