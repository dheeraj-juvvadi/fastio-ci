import XCTest
@testable import Fastio

final class SkipSegmentTests: XCTestCase {
    func testMillisecondsAndInvalidIntervals() {
        let object: [String: Any] = [
            "intro": ["start_ms": 1000.0, "end_ms": 45000.0],
            "recap": ["start_sec": -5.0, "end_sec": 10.0],
            "outro": ["start_sec": 40.0, "end_sec": 30.0]
        ]
        let segments = SkipSegment.introDB(object, movie: false)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.start, 1)
        XCTAssertEqual(segments.first?.end, 45)
    }

    func testMovieCreditsStopBeforePostCreditsScene() {
        let object: [String: Any] = [
            "intro": ["start_sec": 0.0, "end_sec": 10.0],
            "outro": ["start_sec": 100.0, "end_sec": 180.0],
            "post_credits": ["start_sec": 140.0, "end_sec": 150.0]
        ]
        let segments = SkipSegment.introDB(object, movie: true)
        XCTAssertEqual(segments.map(\.kind), ["outro"])
        XCTAssertEqual(segments.first?.end, 140)
    }

    func testNonFiniteIntervalsAreRejected() {
        XCTAssertFalse(SkipSegment(start: 0, end: .infinity, kind: "intro", provider: "test").isValid)
        XCTAssertFalse(SkipSegment(start: .nan, end: 10, kind: "intro", provider: "test").isValid)
    }
}
