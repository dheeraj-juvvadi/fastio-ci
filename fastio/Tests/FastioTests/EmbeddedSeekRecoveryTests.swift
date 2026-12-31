import Foundation
import Testing
@testable import Fastio

struct EmbeddedSeekRecoveryTests {
    private let duration = 10_606.944
    private let target = 2_145.429

    @Test func failedSeekAndItsOwnRetryCannotCommitTheLastFrameOrLoop() {
        var state = EmbeddedSeekRecovery()
        #expect(state.seek(to: target, duration: duration, atEOF: false, now: 12) == true)
        #expect(state.restart(at: duration, atEOF: true) == false)
        #expect(!state.acceptsPosition(duration))
        #expect(state.seek(to: duration, duration: duration, atEOF: true, now: 12.016) == false)
        #expect(!state.acceptsPosition(duration - 0.042))
        #expect(state.end(keepOpen: true, now: 12.053) == .retry(target))
        #expect(state.end(keepOpen: true, now: 12.054) == .checking)
        #expect(state.beginRetry(now: 12.06) == true)
        #expect(state.seek(to: target, duration: duration, atEOF: false, now: 12.1) == false)
        #expect(state.seek(to: duration, duration: duration, atEOF: true, now: 12.12) == false)
        #expect(state.end(keepOpen: true, now: 12.13) == .failed)
    }

    @Test func realSeekSupersedesAPendingTargetAndNormalLandingDisarmsRecovery() {
        var state = EmbeddedSeekRecovery()
        #expect(state.seek(to: target, duration: duration, atEOF: false, now: 0) == true)
        #expect(state.seek(to: duration, duration: duration, atEOF: false, now: 0.01) == true)
        #expect(state.acceptsPosition(duration))
        #expect(state.end(keepOpen: true, now: 0.04) == .normal)
        #expect(state.seek(to: target, duration: duration, atEOF: false, now: 1) == true)
        #expect(state.restart(at: target, atEOF: false) == true)
        #expect(state.seek(to: duration, duration: duration, atEOF: true, now: 1.02) == true)
        #expect(state.end(keepOpen: true, now: 1.04) == .normal)
    }

    @Test(arguments: [nil, -Double.infinity, Double.nan, -1, 10_601.944, 10_606.944, 10_700] as [Double?])
    func invalidAndEndTargetsCannotArmRecovery(_ first: Double?) {
        var state = EmbeddedSeekRecovery()
        #expect(state.seek(to: first, duration: duration, atEOF: false, now: 1) == true)
        #expect(state.seek(to: duration, duration: duration, atEOF: true, now: 1.01) == true)
        #expect(state.end(keepOpen: true, now: 1.02) == .normal)
    }

    @Test func staleTargetOrRealEndFileSurfacesFailureWithoutRetry() {
        var state = EmbeddedSeekRecovery()
        #expect(state.seek(to: target, duration: duration, atEOF: false, now: 2) == true)
        #expect(state.restart(at: target, atEOF: true) == false)
        #expect(state.seek(to: duration, duration: duration, atEOF: true, now: 2.01) == false)
        #expect(state.end(keepOpen: false, now: 2.02) == .failed)
        #expect(state.end(keepOpen: true, now: 3.01) == .failed)
        #expect(state.end(keepOpen: true, now: 1.9) == .failed)
    }

    @Test func earlyEOFWithNoInternalJumpNeverEscalatesToASeek() {
        var state = EmbeddedSeekRecovery()
        #expect(state.seek(to: target, duration: duration, atEOF: false, now: 1) == true)
        #expect(state.end(keepOpen: true, now: 1.01) == .waitForJump)
        #expect(state.restart(at: target, atEOF: true) == false)
        #expect(state.end(keepOpen: true, now: 1.11, canWait: false) == .failed)
    }

    @Test func onlyMatchingHealthyProxyWithMeasuredZeroWaitsCanRetry() {
        func permits(_ extra: [String: Any]) -> Bool {
            let values: [String: Any] = ["key": "fixture", "origin_waits_observed": true]
            return EmbeddedSeekRecovery.canRetry(.init(values.merging(extra) { _, value in value }), key: "fixture")
        }
        #expect(permits([:]))
        #expect(!EmbeddedSeekRecovery.canRetry(nil, key: "fixture"))
        #expect(!permits(["key": "other"]))
        #expect(!permits(["origin_waits_observed": false]))
        #expect(!permits(["origin_budget_wait_remaining_s": 1]))
        #expect(!permits(["origin_throttle_remaining_s": 4]))
        #expect(!permits(["origin_down": true]))
        #expect(!permits(["source_truncated_bytes": 1]))
    }
}
