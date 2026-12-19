import XCTest
@testable import Fastio

@MainActor
final class PlaybackReserveReportTests: XCTestCase {
    func testReserveDistinguishesMissingZeroAndInvalidAndPreservesCadence() throws {
        var report = PlaybackReserveReport()
        func line(_ at: Double, ready: Bool = true) -> String? {
            report.line(position: 77.25, duration: 900, paused: false, buffering: false, frame: ready, now: at)
        }
        XCTAssertFalse(try XCTUnwrap(line(0)).contains("buffer_ahead_s"))
        report.observe(175)
        XCTAssertNil(line(1))
        XCTAssertTrue(try XCTUnwrap(line(2)).contains("buffer_ahead_s=175.000"))
        report.seek(true)
        report.observe(175)
        XCTAssertFalse(try XCTUnwrap(line(4)).contains("buffer_ahead_s"))
        report.seek(false)
        XCTAssertFalse(try XCTUnwrap(line(6)).contains("buffer_ahead_s"))
        report.observe(0)
        XCTAssertTrue(try XCTUnwrap(line(8)).contains("buffer_ahead_s=0.000"))
        XCTAssertFalse(try XCTUnwrap(line(10, ready: false)).contains("buffer_ahead_s"))
        for (i, bad) in [Double.nan, .infinity, -1].enumerated() {
            report.observe(bad)
            XCTAssertFalse(try XCTUnwrap(line(12 + Double(2 * i))).contains("buffer_ahead_s"))
        }
    }

    func testBothNativePlaybackPathsPublishTheSameFreshBufferAndSeekState() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reserve-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = PlaybackIdentity(itemID: "fixture", mediaType: .movie, title: "Fixture", resumeSeconds: 0)
        let url = URL(string: "https://media.invalid/fixture")!
        var samples = [[String]]()
        for embedded in [false, true] {
            var lines = [String]()
            let hooks = PlaybackTestHooks(events: AsyncStream { $0.finish() }, reserveReport: { lines.append($0) })
            let event: (String, Any?) -> Void
            let stop: () -> Void
            if embedded {
                let s = EmbeddedPlaybackSession(url: url, identity: id, source: nil, torrentID: nil, fileID: nil, torboxKey: "",
                    properties: [:], script: nil, timeline: nil, onState: { _ in }, onTelemetry: { _ in }, onNext: {}, onAnotherSource: {}, hooks: hooks)
                s.start(); event = { s.handle($0, $1) }; stop = { s.stop() }
            } else {
                let s = DaemonPlaybackSession(url: url, identity: id, source: nil, torrentID: nil, fileID: nil, torboxKey: "",
                    properties: [:], script: nil, timeline: nil, onState: { _ in }, onTelemetry: { _ in }, onNext: {}, onAnotherSource: {}, hooks: hooks)
                s.start()
                event = { s.handle(name: $0, number: $1 as? Double, flag: $1 as? Bool, text: $1 as? String) }
                stop = { s.stop() }
            }
            event("duration", 900.0)
            event("time-pos", 7.5)
            event("demuxer-cache-duration", 175.25)
            event("playback-restart", nil)
            XCTAssertTrue(try XCTUnwrap(lines.last).contains("buffer_ahead_s=175.250"))
            event("pause", true)
            XCTAssertTrue(try XCTUnwrap(lines.last).contains("paused=1"))
            event("seeking", true)
            XCTAssertTrue(try XCTUnwrap(lines.last).contains("seeking=1"))
            XCTAssertFalse(try XCTUnwrap(lines.last).contains("buffer_ahead_s"))
            event("seeking", false)
            event("demuxer-cache-duration", 0.0)
            event("paused-for-cache", true)
            XCTAssertTrue(try XCTUnwrap(lines.last).contains("buffer_ahead_s=0.000"))
            let beforeClose = lines.count
            stop()
            event("pause", false)
            XCTAssertEqual(lines.count, beforeClose)
            samples.append(lines)
        }
        XCTAssertEqual(samples[0], samples[1])
    }
}
