import XCTest
@testable import Fastio

final class EmbeddedPacketBudgetTests: XCTestCase {
    private typealias Budget = EmbeddedPacketBudget

    func testOnlyANominalUnconstrainedDeviceCanStartExtraWork() {
        for state in [ProcessInfo.ThermalState.nominal, .fair, .serious, .critical] {
            for power in [true, false] {
                for pressure in [true, false] {
                    XCTAssertEqual(PlaybackDeviceHeadroom.permits(thermal: state, lowPower: power,
                                                                  memoryPressure: pressure),
                                   state == .nominal && !power && !pressure)
                }
            }
        }
    }

    private func remux() -> Budget {
        Budget(sizeBytes: 114_183_043_747, duration: 9_600)!
    }

    func testNoGuessesForSmallUnknownOrImplausibleFiles() {
        XCTAssertNil(Budget(sizeBytes: 1_040_000_000, duration: 7200))
        XCTAssertNil(Budget(sizeBytes: nil, duration: 7200))
        XCTAssertNil(Budget(sizeBytes: 50_000_000_000, duration: .nan))
        XCTAssertNil(Budget(sizeBytes: Int64.max, duration: 0.0001))
        XCTAssertNil(Budget(sizeBytes: 50_000_000_000, duration: nil))
        XCTAssertEqual(remux().current, .init(seconds: 10, forwardMiB: 114, backMiB: 46))
    }

    func testMissingHintsCalibrateFromTheCurrentProxyAndRestoreOpeningLimits() throws {
        let measured: Int64 = 114_183_043_747
        let coverage = Budget.Reserve(ahead: 9, rewindOnDisk: true,
                                      measuredBytes: measured, duration: 9_600)
        for (size, duration) in [(nil, nil), (measured, nil), (nil, 9_600.0)] as [(Int64?, Double?)] {
            var pending = try XCTUnwrap(Budget.Calibration(size: size, duration: duration))
            XCTAssertNil(pending.receive(nil))
            XCTAssertNil(pending.receive(.init(ahead: 9, rewindOnDisk: true)))
            var budget = try XCTUnwrap(pending.receive(coverage))
            XCTAssertEqual(pending.remaining, 0)
            XCTAssertNil(pending.receive(coverage))
            XCTAssertEqual(budget.current, .init(seconds: 10, forwardMiB: 150, backMiB: 50))
            XCTAssertEqual(budget.observe(coverage, packets: 10, now: 2)?.seconds, 10)
            XCTAssertEqual(budget.observe(coverage, packets: 10, now: 4)?.seconds, 3)
            XCTAssertEqual(budget.restore(now: 5), .init(seconds: 10, forwardMiB: 150, backMiB: 50))
        }
    }

    func testCalibrationNeverBorrowsMissingOrConflictingFileFacts() throws {
        XCTAssertNil(Budget.Calibration(size: 30_000_000_000, duration: 7200))
        XCTAssertNil(Budget.Calibration(size: nil, duration: .nan))
        XCTAssertNil(Budget.Calibration(size: -1, duration: nil))
        var pending = try XCTUnwrap(Budget.Calibration(size: nil, duration: 7200))
        for _ in 0..<12 {
            XCTAssertNil(pending.receive(.init(ahead: 20, rewindOnDisk: true, duration: 7200)))
        }
        XCTAssertEqual(pending.remaining, 0)
        let later = Budget.Reserve(ahead: 20, rewindOnDisk: true, measuredBytes: 30_000_000_000, duration: 7200)
        XCTAssertNil(pending.receive(later))
        var mismatch = try XCTUnwrap(Budget.Calibration(size: 60_000_000_000, duration: nil))
        XCTAssertNil(mismatch.receive(later))
        XCTAssertEqual(mismatch.remaining, 0)
        var known = try XCTUnwrap(Budget.Calibration(size: 60_000_000_000, duration: nil))
        XCTAssertNotNil(known.receive(.init(ahead: 0, rewindOnDisk: false, duration: 7200)))
    }

    func testOnlySeparateSustainedHeadroomCanShrinkForwardReserve() {
        var budget = remux()
        XCTAssertNil(budget.observe(.init(ahead: 1, rewindOnDisk: false), packets: 10, now: 1))
        let healthy = Budget.Reserve(ahead: 8.8, rewindOnDisk: false)
        XCTAssertNil(budget.observe(healthy, packets: 9, now: 2))
        XCTAssertNil(budget.observe(healthy, packets: 9, now: 2.5))
        XCTAssertNil(budget.observe(healthy, packets: 9, now: 8))
        XCTAssertEqual(budget.observe(healthy, packets: 9, now: 10),
                       .init(seconds: 3, forwardMiB: 46, backMiB: 46))
        XCTAssertNil(budget.observe(healthy, packets: 2.8, now: 12))
        XCTAssertFalse(budget.expired(now: 16))
        XCTAssertTrue(budget.expired(now: 16.01))
    }

    func testLongPlaybackRetainsFullAllowanceWhenDiskStopsAcceptingBytes() {
        var budget = remux()
        let disk = Budget.Reserve(ahead: 9, rewindOnDisk: true)
        let ram = Budget.Reserve(ahead: 3.5, rewindOnDisk: false, ramOnlyAhead: true)
        XCTAssertEqual(budget.observe(disk, packets: 9, now: 0)?.seconds, 10)
        XCTAssertEqual(budget.observe(disk, packets: 9, now: 2)?.seconds, 3)
        XCTAssertEqual(budget.observe(ram, packets: 6, now: 3), budget.original)
        XCTAssertNil(budget.observe(ram, packets: 6, now: 4))
        XCTAssertNil(budget.observe(ram, packets: 9, now: 6))
        for t in [12.0, 14, 16, 18] {
            XCTAssertNil(budget.observe(.init(ahead: 9, rewindOnDisk: false, ramOnlyAhead: true),
                                        packets: 10, now: t))
        }
        XCTAssertEqual(budget.current, budget.original)
        let full = Budget.Reserve(ahead: 12, rewindOnDisk: false, ramOnlyAhead: true)
        XCTAssertNil(budget.observe(full, packets: 9, now: 20))
        XCTAssertEqual(budget.observe(full, packets: 9, now: 22)?.seconds, 3)
        XCTAssertEqual(budget.current.backMiB, budget.original.backMiB)
        XCTAssertEqual(budget.observe(ram, packets: 4, now: 24), budget.original)
    }

    func testStepDownThenRegainReserveWithoutChatter() {
        var budget = remux()
        for (t, ahead, packets, target) in [(0.0, 4.3, 9.1, 7), (4, 6.5, 6.5, 5), (8, 8.5, 4.9, 3)] {
            let sample = Budget.Reserve(ahead: ahead, rewindOnDisk: true)
            _ = budget.observe(sample, packets: packets, now: t)
            XCTAssertEqual(budget.observe(sample, packets: packets, now: t + 2)?.seconds, target)
        }
        XCTAssertNil(budget.observe(.init(ahead: 7.5, rewindOnDisk: true), packets: 3.1, now: 12))
        let reset = budget.observe(.init(ahead: 4.4, rewindOnDisk: true), packets: 3.2, now: 14)
        XCTAssertEqual(reset, budget.original)
        for t in [16.0, 18, 20] {
            XCTAssertNil(budget.observe(.init(ahead: 10, rewindOnDisk: true), packets: 9.2, now: t))
        }
        XCTAssertEqual(budget.current, budget.original)
    }

    func testRewindCapacityRestoredAsSoonAsDiskCoverageVanishes() {
        var budget = remux()
        XCTAssertEqual(budget.observe(.init(ahead: 2, rewindOnDisk: true), packets: 9, now: 4),
                       .init(seconds: 10, forwardMiB: 114, backMiB: 18))
        XCTAssertNil(budget.observe(.init(ahead: 2, rewindOnDisk: true), packets: 9, now: 6))
        let reset = budget.observe(.init(ahead: 2, rewindOnDisk: false), packets: 9, now: 8)
        XCTAssertEqual(reset, budget.original)
    }

    func testUncertainReadingsAndSeeksNeverKeepASmallerBuffer() {
        for sample in [Budget.Reserve(ahead: .nan, rewindOnDisk: true), .init(ahead: -1, rewindOnDisk: true), nil] {
            var budget = remux()
            _ = budget.observe(.init(ahead: 8, rewindOnDisk: true), packets: 9, now: 0)
            _ = budget.observe(.init(ahead: 8, rewindOnDisk: true), packets: 9, now: 2)
            let restored = budget.observe(sample, packets: 3.1, now: 3)
            XCTAssertEqual(restored, budget.original)
            XCTAssertNil(budget.restore(now: 4))
        }
        var budget = remux()
        _ = budget.observe(.init(ahead: 8, rewindOnDisk: true), packets: 9, now: 0)
        let reset = budget.restore(now: 1)
        XCTAssertEqual(reset, budget.original)
        XCTAssertNil(budget.observe(.init(ahead: 9, rewindOnDisk: true), packets: 10, now: 2))
    }

    func testOnlyRecentCoverageCanSupportBackgroundPreviews() {
        var budget = remux()
        let sample = Budget.Reserve(ahead: 9, rewindOnDisk: true)
        _ = budget.observe(sample, packets: 9, now: 0)
        _ = budget.observe(sample, packets: 9, now: 2)
        XCTAssertEqual(budget.availableForPreviews(packets: 3, now: 3), 11)
        XCTAssertEqual(budget.availableForPreviews(packets: 1, now: 3), 1)
        XCTAssertEqual(budget.availableForPreviews(packets: 3, now: 6), 3)
        XCTAssertNil(budget.availableForPreviews(packets: nil, now: 3))
        _ = budget.restore(now: 4)
        XCTAssertEqual(budget.availableForPreviews(packets: 3, now: 4), 3)
    }
}
