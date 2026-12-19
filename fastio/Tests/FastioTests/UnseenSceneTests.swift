import Foundation
import XCTest
@testable import Fastio

final class UnseenSceneTests: XCTestCase {
    func testNoFrameIsEverAssignedToAnAdjacentCue() {
        let plan = SceneTimeline(times: [0, 3.1, 6, 10], duration: 11, small: false)
        XCTAssertTrue(plan.valid)
        XCTAssertEqual(plan.index(at: 3.099), 0)
        XCTAssertEqual(plan.index(at: 3.1), 1)
        XCTAssertEqual(plan.index(at: 10.99), 3)
        XCTAssertNil(plan.index(at: -1))
        XCTAssertNil(plan.index(at: 11))
        XCTAssertEqual(plan.cue(1), 3.1..<6)
        XCTAssertNil(SceneTimeline(times: [0, 16], duration: 18, small: false).cue(0))
    }

    func testPreparationCoversAllCuesOnceAtAnyPosition() {
        for n in [1, 2, 7, 64, 1024, 2898] {
            let plan = SceneTimeline(times: (0..<n).map { Double($0 * 3) }, duration: Double(n * 3), small: true)
            for start in [0, n / 2, n - 1] {
                let order = plan.order(around: Double(3 * start + 1))
                XCTAssertEqual(order.count, n)
                XCTAssertEqual(order.first, start)
                XCTAssertEqual(Set(order), Set(0..<n))
                if n > 64 {
                    XCTAssertEqual(Set(order.prefix(16).map { $0 * 4 / n }).count, 4)
                }
            }
        }
    }

    func testMalformedAndOversizedPlansAreRejected() {
        for times: [Double] in [[], [0,0], [3,1], [-1,2], [0, .nan], [0,10]] {
            let plan = SceneTimeline(times: times, duration: 10, small: false)
            XCTAssertFalse(plan.valid)
            XCTAssertTrue(plan.order(around: 2).isEmpty)
        }
    }
}
