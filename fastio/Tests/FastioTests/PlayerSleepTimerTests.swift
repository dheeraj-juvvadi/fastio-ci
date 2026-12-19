import XCTest
@testable import Fastio

@MainActor
final class PlayerSleepTimerTests: XCTestCase {
    func testRearmExpiryPausesOnceAndClearsRemainingTime() async throws {
        let timer = PlayerSleepTimer()
        var callbacks: [Int] = []
        timer.start(after: .seconds(15 * 60)) { callbacks.append(1) }
        XCTAssertEqual(timer.minutesRemaining, 15)
        let expired = expectation(description: "new countdown expires")
        timer.start(after: .milliseconds(25)) { callbacks.append(2); expired.fulfill() }
        XCTAssertEqual(timer.minutesRemaining, 1)
        await fulfillment(of: [expired], timeout: 2)
        XCTAssertEqual(callbacks, [2])
        XCTAssertEqual(timer.minutesRemaining, 0)
    }

    func testCancelledCountdownDoesNotPauseNextTitle() async throws {
        let timer = PlayerSleepTimer()
        var count = 0
        timer.start(after: .milliseconds(30)) { count += 1 }
        timer.cancel()
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(count, 0)
        XCTAssertEqual(timer.minutesRemaining, 0)
    }
}
