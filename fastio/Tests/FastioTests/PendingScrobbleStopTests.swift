import XCTest
@testable import Fastio

final class PendingScrobbleStopTests: XCTestCase {
    private func entry() -> WatchHistoryEntry {
        WatchHistoryEntry(
            id: "show:1:2",
            itemID: "show",
            mediaType: "series",
            title: "Show",
            season: 1,
            episode: 2
        )
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("pending-scrobble-\(UUID().uuidString).json")
    }

    // MARK: Retry policy

    func testStopIsRetriedOnceAfterATwoSecondThrottle() {
        let delay = ScrobbleStopRetry.delay(
            action: .stop, attempts: 0, error: TrackingError.rateLimited(retryAfter: 2)
        )
        XCTAssertEqual(delay ?? -1, 30, "a short Retry-After still waits the 30 s floor")
    }

    func testStopHonoursALongerRetryAfter() {
        let delay = ScrobbleStopRetry.delay(
            action: .stop, attempts: 0, error: TrackingError.rateLimited(retryAfter: 120)
        )
        XCTAssertEqual(delay ?? -1, 120)
    }

    func testStopIsRetriedAfterATransportFailure() {
        XCTAssertEqual(
            ScrobbleStopRetry.delay(action: .stop, attempts: 0,
                                    error: TrackingError.transport("offline")) ?? -1,
            30
        )
        XCTAssertEqual(
            ScrobbleStopRetry.delay(action: .stop, attempts: 0,
                                    error: URLError(.notConnectedToInternet)) ?? -1,
            30
        )
    }

    func testStartAndPauseAreNeverRetried() {
        XCTAssertNil(ScrobbleStopRetry.delay(
            action: .start, attempts: 0, error: TrackingError.rateLimited(retryAfter: 1)
        ))
        XCTAssertNil(ScrobbleStopRetry.delay(
            action: .pause, attempts: 0, error: TrackingError.rateLimited(retryAfter: 1)
        ))
    }

    func testSecondAttemptIsFinal() {
        XCTAssertNil(ScrobbleStopRetry.delay(
            action: .stop, attempts: 1, error: TrackingError.rateLimited(retryAfter: 1)
        ))
    }

    func testAuthFailureIsNotRetried() {
        XCTAssertNil(ScrobbleStopRetry.delay(
            action: .stop, attempts: 0,
            error: TrackingError.http(status: 401, body: "", provider: "Trakt")
        ))
    }

    // MARK: Persistence

    func testRecordSurvivesARelaunch() {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let stop = PendingScrobbleStop(entry: entry(), percent: 42)
        PendingScrobbleStopStore.save(stop, to: file)
        XCTAssertEqual(PendingScrobbleStopStore.load(from: file), stop)
        PendingScrobbleStopStore.clear(from: file)
        XCTAssertNil(PendingScrobbleStopStore.load(from: file))
    }

    func testCorruptRecordIsMovedAsideInsteadOfTrapping() throws {
        let file = temporaryFile()
        try Data("not json".utf8).write(to: file)
        XCTAssertNil(PendingScrobbleStopStore.load(from: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let siblings = try FileManager.default.contentsOfDirectory(
            at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil
        )
        XCTAssertTrue(
            siblings.contains { $0.lastPathComponent.hasPrefix(file.lastPathComponent + ".bak-") },
            "the unreadable record is preserved for diagnosis"
        )
    }
}
