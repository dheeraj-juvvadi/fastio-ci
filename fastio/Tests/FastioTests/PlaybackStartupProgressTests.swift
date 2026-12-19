import XCTest
@testable import Fastio

final class PlaybackStartupProgressTests: XCTestCase {
    func testResumeAndPausedSamplesAreNotAdvancement() {
        var progress = PlaybackStartupProgress()
        XCTAssertFalse(progress.observe(position: 900, playing: false))
        XCTAssertFalse(progress.observe(position: 900, playing: true))
        XCTAssertFalse(progress.observe(position: 900, playing: true))
        XCTAssertTrue(progress.observe(position: 900.04, playing: true))
        XCTAssertFalse(progress.observe(position: 900.08, playing: true))
    }

    func testSeekAndInvalidSamplesDoNotClaimAdvancement() {
        var progress = PlaybackStartupProgress()
        XCTAssertFalse(progress.observe(position: .nan, playing: true))
        XCTAssertFalse(progress.observe(position: 2, playing: true))
        XCTAssertFalse(progress.observe(position: 800, playing: true))
        XCTAssertFalse(progress.observe(position: 1, playing: true))
        XCTAssertTrue(progress.observe(position: 1.04, playing: true))
    }
}
