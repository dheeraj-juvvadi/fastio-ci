import XCTest
@testable import Fastio

final class NextEpisodeGateTests: XCTestCase {
    private func plan(key: String) -> NextEpisodePlan {
        NextEpisodePlan(videoID: "v-\(key)", season: 1, episode: 2, title: "Show",
                        itemID: "tt1", mediaType: "series", poster: nil,
                        playbackKey: key, addonManifests: ["https://addon.invalid/manifest.json"])
    }

    func testTheSamePlanAdvancesOnce() {
        var gate = NextEpisodeAdvanceGate()
        let now = Date()
        XCTAssertTrue(gate.allow(plan(key: "s1e2"), now: now))
        XCTAssertFalse(gate.allow(plan(key: "s1e2"), now: now.addingTimeInterval(60)))
    }

    func testASecondAdvanceInsideTheWindowIsIgnored() {
        var gate = NextEpisodeAdvanceGate()
        let now = Date()
        XCTAssertTrue(gate.allow(plan(key: "s1e2"), now: now))
        XCTAssertFalse(gate.allow(plan(key: "s1e3"), now: now.addingTimeInterval(0.2)),
                       "a stale signal after the swap must not skip the next episode")
        XCTAssertTrue(gate.allow(plan(key: "s1e3"),
                                 now: now.addingTimeInterval(NextEpisodeAdvanceGate.minimumSpacing)))
    }
}
