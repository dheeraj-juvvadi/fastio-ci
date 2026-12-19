import XCTest
@testable import Fastio

@MainActor
final class ScrobbleCoalescerTests: XCTestCase {
    private func drain(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    func testFirstEventSendsImmediately() {
        let coalescer = ScrobbleCoalescer(minimumInterval: 0.05)
        var sent: [TrackingScrobbleAction] = []
        coalescer.submit(.start, percent: 1) { action, _ in sent.append(action) }
        XCTAssertEqual(sent, [.start])
    }

    func testPauseThenResumeInsideTheWindowSendsNothing() async {
        let coalescer = ScrobbleCoalescer(minimumInterval: 0.05)
        var sent: [(TrackingScrobbleAction, Double)] = []
        coalescer.submit(.start, percent: 5) { action, percent in sent.append((action, percent)) }
        coalescer.submit(.pause, percent: 6) { action, percent in sent.append((action, percent)) }
        coalescer.submit(.start, percent: 7) { action, percent in sent.append((action, percent)) }
        XCTAssertEqual(sent.count, 1, "a pause/resume pair inside the window must not POST")
        await drain(0.2)
        XCTAssertEqual(sent.map(\.0), [.start, .start])
        XCTAssertEqual(sent.map(\.1), [5, 7], "the flushed event carries the latest progress")
    }

    func testLatestStateOnlySurvivesSeveralToggles() async {
        let coalescer = ScrobbleCoalescer(minimumInterval: 0.05)
        var actions: [TrackingScrobbleAction] = []
        coalescer.submit(.start, percent: 1) { action, _ in actions.append(action) }
        for _ in 0..<4 {
            coalescer.submit(.pause, percent: 2) { action, _ in actions.append(action) }
            coalescer.submit(.start, percent: 3) { action, _ in actions.append(action) }
        }
        await drain(0.2)
        XCTAssertEqual(actions, [.start, .start])
    }

    func testStopNeverWaitsForTheWindow() {
        let coalescer = ScrobbleCoalescer(minimumInterval: 60)
        var sent: [TrackingScrobbleAction] = []
        coalescer.submit(.start, percent: 3) { action, _ in sent.append(action) }
        coalescer.submit(.pause, percent: 4) { action, _ in sent.append(action) }
        coalescer.submit(.stop, percent: 90) { action, _ in sent.append(action) }
        XCTAssertEqual(sent, [.start, .stop], "a stop must go out now, not after the window")
        XCTAssertNil(coalescer.pending, "a stop clears the queued pause")
    }

    func testFlushSendsTheQueuedEventNow() {
        let coalescer = ScrobbleCoalescer(minimumInterval: 60)
        var sent: [(TrackingScrobbleAction, Double)] = []
        coalescer.submit(.start, percent: 10) { action, percent in sent.append((action, percent)) }
        coalescer.submit(.pause, percent: 11) { action, percent in sent.append((action, percent)) }
        coalescer.flush { action, percent in sent.append((action, percent)) }
        XCTAssertEqual(sent.map(\.0), [.start, .pause])
        XCTAssertEqual(sent.map(\.1), [10, 11])
        XCTAssertNil(coalescer.pending)
    }

    func testResetDropsAQueuedEvent() async {
        let coalescer = ScrobbleCoalescer(minimumInterval: 0.05)
        var actions: [TrackingScrobbleAction] = []
        coalescer.submit(.start, percent: 1) { action, _ in actions.append(action) }
        coalescer.submit(.pause, percent: 2) { action, _ in actions.append(action) }
        coalescer.reset()
        await drain(0.2)
        XCTAssertEqual(actions, [.start])
        XCTAssertNil(coalescer.pending)
    }
}
