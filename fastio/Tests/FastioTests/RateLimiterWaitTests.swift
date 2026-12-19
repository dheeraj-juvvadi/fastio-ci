import XCTest
@testable import Fastio

final class RateLimiterWaitTests: XCTestCase {
    override func setUp() async throws {
        await RateLimiter.shared.resetForTests()
    }

    override func tearDown() async throws {
        await RateLimiter.shared.resetForTests()
    }

    func testBlockedHostFailsInsteadOfWaitingOutTheBlock() async throws {
        await RateLimiter.shared.setWaitLimitForTests(0.3)
        let host = "blocked-\(UUID().uuidString).test"
        await RateLimiter.shared.recordFailure(host: host, status: 429, retryAfter: 60)
        let started = Date()
        do {
            try await RateLimiter.shared.acquire(host: host)
            XCTFail("a blocked host must fail, not spin")
        } catch is RateLimiter.WaitError {
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2,
                          "the wait must end well before the 15 s visible-failure budget")
    }

    func testExhaustedRequestDLBudgetFailsWithinTheWaitLimit() async throws {
        await RateLimiter.shared.setWaitLimitForTests(0.3)
        let host = "budget-\(UUID().uuidString).test"
        for _ in 0..<20 {
            try await RateLimiter.shared.acquire(host: host, kind: .torboxRequestDL)
        }
        let started = Date()
        do {
            try await RateLimiter.shared.acquire(host: host, kind: .torboxRequestDL)
            XCTFail("the 21st requestdl must not spin for the minute window")
        } catch is RateLimiter.WaitError {
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }
}
