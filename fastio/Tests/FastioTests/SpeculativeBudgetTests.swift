import XCTest
@testable import Fastio

final class SpeculativeBudgetTests: XCTestCase {
    func testPruneDropsOnlyExpiredBudgets() {
        let now = Date(timeIntervalSince1970: 10_000_000)
        let entries = [
            "fresh": now.addingTimeInterval(-60),
            "edge": now.addingTimeInterval(-(2 * 60 * 60 + 15 * 60) + 1),
            "expired": now.addingTimeInterval(-(2 * 60 * 60 + 15 * 60) - 1),
            "stale": now.addingTimeInterval(-60 * 60 * 48)
        ]
        let pruned = SpeculativeResolver.pruned(
            entries, now: now, olderThan: 2 * 60 * 60 + 15 * 60
        )
        XCTAssertEqual(Set(pruned.keys), Set(["fresh", "edge"]))
    }

    func testEventStreamKeepsTheNewestEventsForASlowConsumer() async {
        let (stream, continuation) = NvpDaemonClient.makeEventStream()
        for index in 0..<(NvpDaemonClient.eventBufferLimit + 6) {
            continuation.yield(NvpDaemonEvent(kind: .other, name: "event-\(index)",
                                              key: nil, at: nil, reason: nil))
        }
        var received: [String] = []
        for await event in stream {
            received.append(event.name)
            if received.count == NvpDaemonClient.eventBufferLimit { break }
        }
        XCTAssertEqual(received.first, "event-6")
        XCTAssertEqual(received.last, "event-69")
    }
}
