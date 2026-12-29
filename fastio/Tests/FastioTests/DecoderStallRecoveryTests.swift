import XCTest
@testable import Fastio

final class DecoderStallRecoveryTests: XCTestCase {
    private func health(_ t: Int, speed: Int = 28_000, ahead: Double = 0,
                        other: [String: Any] = [:]) -> NvpOriginHealth {
        NvpOriginHealth(["key": "test", "origin_waits_observed": true, "bytes_fetched": 279_102_988 + speed * t,
                         "origin_conns": 1, "ahead_s": ahead, "bitrate_bps": 73_188_576]
            .merging(other) { _, new in new })
    }

    func testTricklingBytesCannotHideControlsForever() {
        var state = EmbeddedBufferRecovery()
        for t in stride(from: 0, through: 12, by: 3) {
            XCTAssertFalse(state.sample(now: Double(t), position: 38.163, seeking: false,
                                        health: health(t), playerIsReceiving: true))
            if t == 6 { XCTAssertEqual(state.status, .receiving) }
        }
        XCTAssertEqual(state.status, .choices)
        XCTAssertTrue(state.requestRetry(now: 12))
        XCTAssertFalse(state.requestRetry(now: 13))
        XCTAssertFalse(state.sample(now: 15, position: 38.163, seeking: false, health: health(15)))
        XCTAssertEqual(state.status, .waiting)
    }

    func testThrottlingSeekingAndRestoredSupplyWinOverAnEarlierShortage() {
        for (fields, expected) in [
            (["origin_throttle_remaining_s": 27], EmbeddedBufferRecovery.Status.providerWait(27)),
            (["origin_budget_wait_remaining_s": 6], .requestWait(6)),
            (["origin_down": true], .reconnecting)
        ] as [([String: Any], EmbeddedBufferRecovery.Status)] {
            var state = EmbeddedBufferRecovery()
            for t in stride(from: 0, through: 15, by: 3) {
                XCTAssertFalse(state.sample(now: Double(t), position: 38, seeking: false,
                    health: health(t, other: t >= 12 ? fields : [:])))
            }
            XCTAssertEqual(state.status, expected)
            XCTAssertFalse(state.requestRetry(now: 15))
            XCTAssertFalse(state.sample(now: 18, position: 38, seeking: true, health: health(18)))
            XCTAssertEqual(state.status, .finding)
            XCTAssertFalse(state.sample(now: 21, position: 38, seeking: false, health: health(21)))
            XCTAssertEqual(state.status, .receiving)
            XCTAssertFalse(state.sample(now: 24, position: 38.5, seeking: false, health: health(24)))
            XCTAssertEqual(state.status, .clear)
        }
    }

    func testActiveRefillAndUnknownMeasurementsDoNotOfferAnUnnecessaryRetry() {
        for (speed, ahead) in [(12_000_000, 0.0), (28_000, 3.0)] {
            var state = EmbeddedBufferRecovery()
            for t in stride(from: 0, through: 21, by: 3) {
                XCTAssertFalse(state.sample(now: Double(t), position: 38, seeking: false,
                    health: health(t, speed: speed, ahead: ahead)))
            }
            XCTAssertEqual(state.status, .receiving)
            XCTAssertFalse(state.requestRetry(now: 21))
        }
        var state = EmbeddedBufferRecovery()
        for t in stride(from: 0, through: 21, by: 3) {
            XCTAssertFalse(state.sample(now: Double(t), position: 38, seeking: false,
                health: health(t, other: ["origin_waits_observed": false])))
        }
        XCTAssertEqual(state.status, .receiving)
    }
}
