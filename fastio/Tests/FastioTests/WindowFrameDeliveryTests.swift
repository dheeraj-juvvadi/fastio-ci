import XCTest
@testable import Fastio

final class WindowFrameDeliveryTests: XCTestCase {
    func testTransientPressureRetriesAndSuccessfulPresentationResetsTheLimit() {
        var delivery = WindowFrameDelivery()
        for _ in 0..<5 {
            for _ in 0..<3 {
                XCTAssertEqual(delivery.accept(.busy, afterRetry: false), .retry)
                XCTAssertEqual(delivery.accept(.busy, afterRetry: true), .drop)
            }
            XCTAssertEqual(delivery.accept(.busy, afterRetry: false), .retry)
            XCTAssertEqual(delivery.accept(.enqueued, afterRetry: true), .displayed)
            XCTAssertFalse(delivery.usingFallback)
        }
    }

    func testPersistentPressureFallsBackWithoutWaitingForAnotherDecode() {
        var delivery = WindowFrameDelivery()
        for i in 1...4 {
            XCTAssertEqual(delivery.accept(.busy, afterRetry: false), .retry)
            XCTAssertEqual(delivery.accept(.busy, afterRetry: true), i < 4 ? .drop : .fallback)
        }
        XCTAssertTrue(delivery.usingFallback)
        XCTAssertEqual(delivery.accept(.enqueued, afterRetry: false), .fallback)
    }

    func testHardFailureFallsBackImmediatelyEvenOnRetry() {
        for retry in [false, true] {
            var delivery = WindowFrameDelivery()
            XCTAssertEqual(delivery.accept(.unavailable, afterRetry: retry), .fallback)
            XCTAssertTrue(delivery.usingFallback)
        }
    }
}
