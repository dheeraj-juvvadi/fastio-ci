import XCTest
@testable import Fastio

final class PlaybackStateAttackTests: XCTestCase {
    func testWatchedThresholdBoundary() {
        let duration = 1000.0
        XCTAssertFalse(WatchHistory.isProgressComplete(
            positionSeconds: 899, durationSeconds: duration, isEnded: false))
        XCTAssertFalse(WatchHistory.isProgressComplete(
            positionSeconds: 899.999, durationSeconds: duration, isEnded: false))
        XCTAssertTrue(WatchHistory.isProgressComplete(
            positionSeconds: 900, durationSeconds: duration, isEnded: false))
        XCTAssertTrue(WatchHistory.isProgressComplete(
            positionSeconds: 1, durationSeconds: duration, isEnded: true))
    }

    func testResumeThresholdBoundaryIsEightyFivePercent() {
        let ceiling = PlayerBridge.resumeProgressCeiling
        XCTAssertEqual(ceiling, 0.85)
        XCTAssertTrue(0.8499 < ceiling, "just below the ceiling must still resume")
        XCTAssertFalse(0.85 < ceiling, "exactly at the ceiling must restart from zero")
    }

    func testShortContentNeverCountsAsWatched() {
        XCTAssertTrue(WatchHistory.isShortPlaceholderDuration(120))
        XCTAssertFalse(WatchHistory.isShortPlaceholderDuration(121))
        XCTAssertFalse(WatchHistory.isProgressComplete(
            positionSeconds: 120, durationSeconds: 120, isEnded: true))
        XCTAssertTrue(WatchHistory.shouldStoreProgress(positionSeconds: 1, durationSeconds: 121))
        XCTAssertFalse(WatchHistory.shouldStoreProgress(positionSeconds: 0.5, durationSeconds: 121))
    }
}
