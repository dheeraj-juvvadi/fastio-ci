import XCTest
@testable import Fastio

final class EmbeddedWindowDemandTests: XCTestCase {
    func testUnattachedViewCanDrainWithoutDrawing() {
        var requests = EmbeddedFrameRequests()
        XCTAssertTrue(requests.enqueue())
        let pending = requests.begin()
        XCTAssertTrue(requests.canSkipWindow(pending))
        XCTAssertFalse(requests.setWindowDemand(false))
        XCTAssertTrue(requests.canSkipWindow(pending))
        XCTAssertTrue(requests.setWindowDemand(true))
        XCTAssertFalse(requests.canSkipWindow(pending))
    }

    func testRevealWinsBeforeAndAfterQueuedDrainBegins() {
        for began in [false, true] {
            var requests = EmbeddedFrameRequests()
            XCTAssertTrue(requests.enqueue())
            let pending = began ? requests.begin() : nil
            XCTAssertTrue(requests.setWindowDemand(true))
            XCTAssertEqual(requests.enqueue(), began, "An existing task must pick up the reveal.")
            if let pending { XCTAssertFalse(requests.canSkipWindow(pending)) }
            let redraw = requests.begin()
            XCTAssertTrue(requests.windowRequested)
            XCTAssertFalse(requests.canSkipWindow(redraw))
            requests.drew()
            XCTAssertFalse(requests.takeRetry(redraw))
        }
    }

    func testHiddenTransitionInvalidatesBothRetryStages() {
        for retried in [true, false] {
            var requests = EmbeddedFrameRequests()
            requests.setWindowDemand(true)
            XCTAssertTrue(requests.enqueue())
            let original = requests.begin()
            if retried { XCTAssertTrue(requests.takeRetry(original)) }
            XCTAssertTrue(requests.setWindowDemand(false))
            XCTAssertFalse(requests.takeRetry(original))
            XCTAssertFalse(requests.takeUndrawn(original))
            XCTAssertFalse(requests.canSkipWindow(original))
            XCTAssertTrue(requests.enqueue())
            let drain = requests.begin()
            XCTAssertTrue(requests.canSkipWindow(drain))
            XCTAssertTrue(requests.enqueue())
            XCTAssertFalse(requests.canSkipWindow(drain))
        }
    }

    func testResizeAtUnchangedDemandPreservesRetry() {
        var requests = EmbeddedFrameRequests()
        requests.setWindowDemand(true)
        XCTAssertTrue(requests.enqueue())
        let original = requests.begin()
        XCTAssertFalse(requests.setWindowDemand(true))
        XCTAssertTrue(requests.takeRetry(original))
        XCTAssertTrue(requests.takeUndrawn(original))
    }

    func testRapidCoverAndRevealCannotAcknowledgeOldFrame() {
        var requests = EmbeddedFrameRequests()
        XCTAssertTrue(requests.enqueue())
        let old = requests.begin()
        for _ in 0..<30 {
            requests.setWindowDemand(true)
            _ = requests.enqueue()
            requests.setWindowDemand(false)
            XCTAssertFalse(requests.enqueue())
            XCTAssertFalse(requests.canSkipWindow(old))
        }
        let newest = requests.begin()
        XCTAssertTrue(requests.canSkipWindow(newest))
    }
}
