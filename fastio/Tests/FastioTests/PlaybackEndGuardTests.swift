import XCTest
@testable import Fastio

final class PlaybackEndGuardTests: XCTestCase {
    func testQuitEndFileMakesTheFollowingSocketCloseClean() {
        let guardrail = PlaybackEndGuard()
        guardrail.recordEndFile(reason: "quit")
        XCTAssertFalse(guardrail.socketCloseIsFailure(stopped: false))
    }

    func testEOFEndFileMakesTheFollowingSocketCloseClean() {
        let guardrail = PlaybackEndGuard()
        guardrail.recordEndFile(reason: "eof")
        XCTAssertFalse(guardrail.socketCloseIsFailure(stopped: false))
    }

    func testASocketCloseWithoutAnEndEventStillReportsAFailure() {
        let guardrail = PlaybackEndGuard()
        XCTAssertTrue(guardrail.socketCloseIsFailure(stopped: false))
    }

    func testAnErrorEndIsNotACleanEnd() {
        let guardrail = PlaybackEndGuard()
        guardrail.recordEndFile(reason: "error")
        XCTAssertTrue(guardrail.socketCloseIsFailure(stopped: false))
    }

    func testAnAlreadyStoppedSessionNeverReports() {
        let guardrail = PlaybackEndGuard()
        XCTAssertFalse(guardrail.socketCloseIsFailure(stopped: true))
    }
}
