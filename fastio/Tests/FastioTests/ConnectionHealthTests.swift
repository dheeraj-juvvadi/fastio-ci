import XCTest
@testable import Fastio

final class ConnectionHealthTests: XCTestCase {
    func testOnlyBareTorBoxMediaHostsQualify() {
        XCTAssertTrue(CDNRegion.isTorBoxMediaHost("nexus-170.apac.tb-cdn.pw"))
        XCTAssertTrue(CDNRegion.isTorBoxMediaHost("Store-3.EU.tb-cdn.pw."))
        XCTAssertFalse(CDNRegion.isTorBoxMediaHost(".tb-cdn.pw"))
        XCTAssertFalse(CDNRegion.isTorBoxMediaHost("tb-cdn.pw.evil.test"))
        XCTAssertFalse(CDNRegion.isTorBoxMediaHost("addon.example/redirect"))
        XCTAssertFalse(CDNRegion.isTorBoxMediaHost(nil))
        XCTAssertEqual(CDNRegion.of(host: "nexus-170.apac.tb-cdn.pw"), "apac")
        XCTAssertNil(CDNRegion.of(host: "apac.tb-cdn.pw"), "a host needs a node label before the region")
    }

    func testMeterReportsOnlyWhilePullingBelowTarget() {
        var meter = CDNThroughputMeter()
        XCTAssertNil(meter.observe(bytes: 0, connections: 2, aheadSeconds: 10, targetAheadSeconds: 120, at: 0, active: true))
        let mbps = meter.observe(bytes: 12_500_000, connections: 2, aheadSeconds: 12, targetAheadSeconds: 120, at: 5, active: true)
        XCTAssertEqual(mbps ?? 0, 20, accuracy: 0.001)
        XCTAssertNil(meter.observe(bytes: 20_000_000, connections: 2, aheadSeconds: 115, targetAheadSeconds: 120, at: 10, active: true),
                     "a full window is idle by design, not a slow server")
        XCTAssertNil(meter.observe(bytes: 30_000_000, connections: 0, aheadSeconds: 20, targetAheadSeconds: 120, at: 15, active: true))
        XCTAssertNil(meter.observe(bytes: 40_000_000, connections: 2, aheadSeconds: 20, targetAheadSeconds: 120, at: 20, active: false))
        XCTAssertNil(meter.observe(bytes: 1, connections: 2, aheadSeconds: 20, targetAheadSeconds: 120, at: 25, active: true),
                     "a counter reset is not a negative rate")
    }

    func testDetectorNeedsThreeDrainingWindowsAndCoolsDown() {
        var detector = CDNDegradationDetector()
        var fired: [TimeInterval] = []
        var ahead = 40.0
        for step in 0..<40 {
            let now = Double(step) * 2.5
            ahead -= 0.5
            if detector.observe(mbps: 8, bitrateMbps: 20, aheadSeconds: ahead, now: now, excused: false) { fired.append(now) }
        }
        XCTAssertEqual(fired.count, 1, "a uniformly slow server fires once per cooldown")
        XCTAssertGreaterThanOrEqual(fired.first ?? 0, 15)
    }

    func testDetectorIgnoresBudgetWaitsAndHealthyRates() {
        var excused = CDNDegradationDetector()
        var healthy = CDNDegradationDetector()
        var ahead = 40.0
        for step in 0..<40 {
            let now = Double(step) * 2.5
            ahead -= 0.5
            XCTAssertFalse(excused.observe(mbps: 8, bitrateMbps: 20, aheadSeconds: ahead, now: now, excused: true))
            XCTAssertFalse(healthy.observe(mbps: 40, bitrateMbps: 20, aheadSeconds: ahead, now: now, excused: false))
        }
    }

    @MainActor
    func testMeasurementsKeepHostsOnlyWithCaps() {
        let book = CDNHostMeasurements()
        book.record(host: "https://nexus-1.apac.tb-cdn.pw/dl?token=secret", mbps: 50)
        XCTAssertEqual(book.sampleCount(host: "https://nexus-1.apac.tb-cdn.pw/dl?token=secret"), 0, "a URL is never stored")
        for value in 0..<100 { book.record(host: "nexus-1.apac.tb-cdn.pw", mbps: Double(value)) }
        XCTAssertEqual(book.sampleCount(host: "NEXUS-1.apac.tb-cdn.pw"), CDNHostMeasurements.maxSamplesPerHost)
        for index in 0..<40 { book.record(host: "node-\(index).eu.tb-cdn.pw", mbps: 10) }
        XCTAssertEqual(book.sampleCount(host: "nexus-1.apac.tb-cdn.pw"), 0, "the oldest host is evicted past the cap")
        XCTAssertEqual(book.sampleCount(host: "node-39.eu.tb-cdn.pw"), 1)
        XCTAssertNil(book.median(host: "node-39.eu.tb-cdn.pw"), "one sample is not a measurement")
    }

    @MainActor
    func testFreshHostChoiceRejectsOnlyMeasuredSlowServers() {
        let book = CDNHostMeasurements()
        let fast = "a-1.apac.tb-cdn.pw", slow = "b-2.apac.tb-cdn.pw", fair = "c-3.apac.tb-cdn.pw"
        for _ in 0..<5 {
            book.record(host: fast, mbps: 80)
            book.record(host: slow, mbps: 12)
            book.record(host: fair, mbps: 70)
        }
        XCTAssertTrue(CDNHostChoice.accept(fresh: "new-9.apac.tb-cdn.pw", current: fast, bitrateMbps: 20, measurements: book),
                      "unmeasured servers are accepted; no probe traffic")
        XCTAssertFalse(CDNHostChoice.accept(fresh: slow, current: fast, bitrateMbps: 20, measurements: book))
        XCTAssertTrue(CDNHostChoice.accept(fresh: fair, current: fast, bitrateMbps: 20, measurements: book))
        XCTAssertTrue(CDNHostChoice.accept(fresh: fast, current: fast, bitrateMbps: 20, measurements: book))
        XCTAssertFalse(CDNHostChoice.accept(fresh: slow, current: fair, bitrateMbps: nil, measurements: book),
                       "much slower than the server in use")
        XCTAssertTrue(CDNHostChoice.accept(fresh: slow, current: "x-1.apac.tb-cdn.pw", bitrateMbps: 10, measurements: book))
        XCTAssertFalse(CDNHostChoice.accept(fresh: nil, current: fast, bitrateMbps: 20, measurements: book))
    }

    func testOriginHealthReadsConnectionHealthInputs() {
        let health = NvpOriginHealth(["key": "k", "ahead_s": 42.5, "target_ahead_s": 480.0, "bitrate_bps": 20_000_000,
                                      "bytes_fetched": 1_000, "origin_conns": 3])
        XCTAssertEqual(health.aheadSeconds, 42.5)
        XCTAssertEqual(health.targetAheadSeconds, 480)
        XCTAssertEqual(health.bitrateBps, 20_000_000)
        let unknown = NvpOriginHealth(["bitrate_bps": 0, "ahead_s": true])
        XCTAssertNil(unknown.bitrateBps, "0 means the daemon does not know the bitrate yet")
        XCTAssertNil(unknown.aheadSeconds)
    }
}
