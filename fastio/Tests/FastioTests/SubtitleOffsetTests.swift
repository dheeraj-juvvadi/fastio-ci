import XCTest
@testable import Fastio

final class SubtitleOffsetTests: XCTestCase {
    private var starts: [Double] {
        var time = 10.0
        return (0..<180).map { index in
            time += 1.7 + Double((index * index * 31 + index * 17) % 113) / 13
            return time
        }
    }

    func testPositiveNegativeAndAlreadyAligned() throws {
        for delay in [-8.3, 0, 12.4] {
            let reference = starts.enumerated().map { index, time in
                time + delay + Double(index % 3 - 1) * 0.035
            }
            let result = try SubtitleOffsetAligner.align(starts: starts, references: [reference])
            XCTAssertEqual(result.delay, delay, accuracy: 0.1)
            XCTAssertGreaterThan(result.count, 170)
        }
    }

    func testMissingCuesStillAlign() throws {
        let reference = starts.enumerated().filter { $0.offset % 5 != 0 }.map { $0.element + 3.6 }
        let result = try SubtitleOffsetAligner.align(starts: starts, references: [reference])
        XCTAssertEqual(result.delay, 3.6, accuracy: 0.1)
    }

    func testRejectsTooFewAmbiguousDriftAndDifferentCuts() {
        XCTAssertThrowsError(try SubtitleOffsetAligner.align(starts: Array(starts.prefix(39)), references: [starts]))
        let periodic = (0..<120).map { Double($0) * 5 + 20 }
        XCTAssertThrowsError(try SubtitleOffsetAligner.align(starts: periodic, references: [periodic]))
        XCTAssertThrowsError(try SubtitleOffsetAligner.align(starts: starts, references: [starts.map { $0 * 25 / 24 }]))
        let cuts = starts.enumerated().map { $0.element + ($0.offset < 90 ? 2 : 12) }
        XCTAssertThrowsError(try SubtitleOffsetAligner.align(starts: starts, references: [cuts]))
        XCTAssertThrowsError(try SubtitleOffsetAligner.align(starts: starts, references: [starts, starts.map { $0 + 8 }]))
    }

    func testSmallCorrectionsAndMalformedTimes() throws {
        XCTAssertEqual(try SubtitleOffsetAligner.align(starts: starts, references: [starts.map { $0 + 0.1 }]).delay, 0)
        let text = "1\r\n00:00:12,400 --> 00:00:13,500\r\nHello\r\n\r\n2\r\n00:00:14,200 --> 00:00:13,000\r\nInvalid\r\n"
        XCTAssertEqual(try SubtitleCueParser.starts(in: Data(text.utf8)), [12.4])
        let vtt = "WEBVTT\n\n00:12.300 --> 00:14.100 align:start\nHello\n"
        XCTAssertEqual(try SubtitleCueParser.starts(in: Data(vtt.utf8)), [12.3])
        XCTAssertThrowsError(try SubtitleCueParser.starts(in: Data("00:99:00,000 --> 01:00:00,000\nInvalid".utf8)))
    }

    @MainActor
    func testRapidNudgesIgnoreOldAcknowledgementsAndManualIPCChangesCancelAuto() {
        let controller = SubtitleSyncController()
        controller.connected = true
        controller.track = SubtitleSyncTrack(id: 3, filename: "/tmp/test.srt")
        controller.nudge(0.1)
        controller.nudge(0.1)
        controller.receive("sub-delay", track: nil, number: 0.1)
        controller.nudge(0.1)
        XCTAssertEqual(controller.delay, 0.3, accuracy: 0.001)
        controller.receive("sub-delay", track: nil, number: 0.2)
        XCTAssertEqual(controller.delay, 0.3, accuracy: 0.001)
        controller.receive("sub-delay", track: nil, number: 0.3)
        XCTAssertTrue(controller.pendingDelays.isEmpty)
        controller.busy = true
        controller.receive("sub-delay", track: nil, number: 0.5)
        XCTAssertFalse(controller.busy)
        XCTAssertEqual(controller.delay, 0.5, accuracy: 0.001)
        controller.receive("track-list", track: nil, number: nil)
        XCTAssertNil(controller.track)
        XCTAssertEqual(controller.delay, Settings.shared.playback.subtitleStyle.delaySeconds, accuracy: 0.001)
    }

    @MainActor
    func testManualChangeCancelsAutoAndTrackSelectionExcludesEmbedded() {
        let controller = SubtitleSyncController()
        controller.connected = true
        controller.track = SubtitleSyncTrack(id: 3, filename: "/tmp/test.srt")
        controller.busy = true
        let previous = controller.revision
        controller.nudge(0.1)
        XCTAssertFalse(controller.busy)
        XCTAssertGreaterThan(controller.revision, previous)
        XCTAssertEqual(controller.delay, 0.1, accuracy: 0.001)
        let embedded: [[String: Any]] = [["id": 1, "type": "sub", "selected": true, "external": false]]
        XCTAssertNil(SubtitleSyncTrack.selected(in: embedded))
        let external: [[String: Any]] = [["id": 2, "type": "sub", "selected": true,
                                        "external": true, "external-filename": "/tmp/sub.srt"]]
        XCTAssertEqual(SubtitleSyncTrack.selected(in: external)?.id, 2)
    }
}
