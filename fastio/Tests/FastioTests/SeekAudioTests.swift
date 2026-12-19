import FastioRecs
import Foundation
import XCTest
@testable import Fastio

final class SeekAudioTests: XCTestCase {
    private let proxy = URL(string: "http://127.0.0.1:49151/stream")!
    private let fixtureHash = String(repeating: "a", count: 40)

    func testOnlyVerifiedSourcesAndInteriorWindowsQualify() throws {
        let external = try XCTUnwrap(URL(string: "https://fixture.invalid/stream"))
        XCTAssertNil(SeekAudioInput(url: external, cacheKey: nil))
        for key in ["-/-/99999", "\(fixtureHash)/-/-", "\(fixtureHash)/-/-5", "https://fixture.invalid/path"] {
            XCTAssertNil(SeekAudioInput(url: external, cacheKey: key))
        }
        let source = try XCTUnwrap(SeekAudioInput(url: external, cacheKey: "\(fixtureHash)/2/99999"))
        XCTAssertNil(source.file)
        func window(_ from: Double, _ to: Double, track: String = "2") -> SeekAudioWindow? {
            SeekAudioWindow(from: from, to: to, duration: 600, input: source, audio: track)
        }
        let forward = try XCTUnwrap(window(100, 116))
        XCTAssertEqual(forward.start, 106.5)
        XCTAssertEqual(forward.track, 2)
        XCTAssertEqual(window(116, 100), forward)
        XCTAssertNotNil(window(60, 68))
        XCTAssertNotNil(window(100, 250))
        XCTAssertNil(window(100, 107.9))
        XCTAssertNil(window(100, 251))
        XCTAssertNil(window(59, 80))
        XCTAssertNil(window(480, 440))
        XCTAssertNil(window(.nan, 440))
        XCTAssertNil(window(100, 120, track: "no"))
        XCTAssertNil(window(100, 120, track: "auto"))
        XCTAssertNil(SeekAudioLabel(.song, confidence: .nan))
        XCTAssertNil(SeekAudioLabel(.song, confidence: 0.599))
        XCTAssertNil(SeekAudioLabel(.song, confidence: 1.001))
        XCTAssertNotNil(SeekAudioLabel(.dialogue, confidence: 0.6))
    }

    func testRangeRejectsPartialMissRedirectChangedSizeAndNonCacheEndpoints() throws {
        for raw in ["https://127.0.0.1:49151/stream", "http://localhost:49151/stream",
                    "http://fixture.invalid:49151/stream", "http://127.0.0.1:49151/scene-preview/prime",
                    "http://127.0.0.1:49151/stream?extra=1", "http://127.0.0.1:49151/stream#fragment"] {
            XCTAssertNil(SeekAudioRange(url: try XCTUnwrap(URL(string: raw)), offset: 0, size: nil))
        }
        XCTAssertNil(SeekAudioRange(url: proxy, offset: -1, size: nil))
        XCTAssertNil(SeekAudioRange(url: proxy, offset: 20, size: 20))
        let range = try XCTUnwrap(SeekAudioRange(url: proxy, offset: 100, size: 200))
        XCTAssertEqual(range.request.value(forHTTPHeaderField: "X-Nvp-Cache-Only"), "1")
        XCTAssertEqual(range.request.value(forHTTPHeaderField: "Range"), "bytes=100-199")
        func response(_ status: Int, _ range: String, length: Int = 100) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: proxy, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Range": range, "Content-Length": String(length)]))
        }
        XCTAssertEqual(range.validate(try response(206, "bytes 100-199/200"))?.count, 100)
        XCTAssertNil(range.validate(try response(206, "bytes 100-109/200", length: 10)))
        XCTAssertNil(range.validate(try response(206, "bytes 100-199/201")))
        XCTAssertNil(range.validate(try response(206, "bytes 100-199/200", length: 101)))
        XCTAssertNil(range.validate(try response(200, "bytes 100-199/200")))
        XCTAssertNil(range.validate(try response(302, "bytes 100-199/200")))
        XCTAssertNil(range.validate(try response(416, "bytes */200", length: 0)))
    }

    /// 24 seconds of synthetic mono PCM. The final third has a distinctive
    /// sample value, so decoding from the start instead of seeking must fail.
    private func fixture() throws -> Data {
        let count = 24 * 8000 * 2
        let header = try XCTUnwrap(SeekAudioReader.wave(Data(count: 3 * 8000 * 2), rate: 8000))
        var wav = Data(header.prefix(44))
        func put(_ value: Int, at offset: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { wav.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        put(count + 36, at: 4)
        put(count, at: 40)
        wav.append(Data(count: 16 * 8000 * 2))
        wav.append(Data(repeating: 0x11, count: 8 * 8000 * 2))
        return wav
    }

    func testLocalDecodeSelectsRequestedWindowAndRejectsMissingTrackAndTruncation() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let data = try fixture()
        try data.write(to: file)
        let input = try XCTUnwrap(SeekAudioInput(url: file, cacheKey: nil))
        let sample = await SeekAudioReader.read(input, track: 1, start: 18)
        let bytes = try XCTUnwrap(sample)
        XCTAssertEqual(bytes.count, 44 + 3 * 8000 * 2)
        XCTAssertEqual(bytes.dropFirst(44), Data(repeating: 0x11, count: 3 * 8000 * 2))
        let missing = await SeekAudioReader.read(input, track: 2, start: 18)
        XCTAssertNil(missing)
        try data.prefix(1024).write(to: file)
        let truncated = await SeekAudioReader.read(input, track: 1, start: 18)
        XCTAssertNil(truncated)
    }

    private actor ReplacedCache {
        var checks = 0
        func status() -> (port: Int, ahead: Double)? {
            checks += 1
            return checks == 1 ? (49151, 20) : (49152, 20)
        }
    }

    func testEveryReadUsesResidentBytesAndNeverRetriesAMiss() async throws {
        let fixture = try self.fixture()
        let proxy = self.proxy
        let key = "\(fixtureHash)/1/\(fixture.count)"
        let input = try XCTUnwrap(SeekAudioInput(url: proxy, cacheKey: key))
        let access = SeekAudioCacheAccess(status: { observed in
            observed == key ? (49151, 20) : nil
        }, protocolClass: StubURLProtocol.self)
        defer { StubURLProtocol.uninstall() }
        func install(miss: Bool) {
            StubURLProtocol.install { request in
                guard request.url == proxy, request.httpMethod == "GET",
                      request.value(forHTTPHeaderField: "X-Nvp-Cache-Only") == "1",
                      let header = request.value(forHTTPHeaderField: "Range"), header.hasPrefix("bytes=") else {
                    XCTFail("Non-cache request")
                    return .init(status: 403)
                }
                let bounds = header.dropFirst(6).split(separator: "-").compactMap { Int($0) }
                guard bounds.count == 2, bounds[0] >= 0, bounds[1] >= bounds[0], bounds[1] < fixture.count,
                      bounds[1] - bounds[0] < SeekAudioRange.blockSize else {
                    XCTFail("Unbounded range")
                    return .init(status: 416)
                }
                if miss && bounds[0] > 0 { return .init(status: 416) }
                let data = fixture.subdata(in: bounds[0]..<(bounds[1] + 1))
                return .init(status: 206, headers: [
                    "Content-Length": String(data.count),
                    "Content-Range": "bytes \(bounds[0])-\(bounds[1])/\(fixture.count)"
                ], body: data)
            }
        }
        install(miss: false)
        let decoded = await SeekAudioReader.read(input, track: 1, start: 18, access: access)
        XCTAssertEqual(decoded?.count, 44 + 3 * 8000 * 2)
        XCTAssertGreaterThanOrEqual(StubURLProtocol.requests.count, 2)
        XCTAssertLessThanOrEqual(StubURLProtocol.requests.count, 48)
        let replaced = ReplacedCache()
        let switched = SeekAudioCacheAccess(status: { _ in await replaced.status() }, protocolClass: StubURLProtocol.self)
        let stale = await SeekAudioReader.read(input, track: 1, start: 18, access: switched)
        XCTAssertNil(stale, "The original file must still own the cache after the read")
        let checks = await replaced.checks
        XCTAssertEqual(checks, 2)
        StubURLProtocol.uninstall()
        install(miss: true)
        let failed = await SeekAudioReader.read(input, track: 1, start: 18, access: access)
        XCTAssertNil(failed)
        XCTAssertEqual(StubURLProtocol.requests.filter {
            $0.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=0-") == false
        }.count, 1)
        let count = StubURLProtocol.requests.count
        let starved = SeekAudioCacheAccess(status: { _ in (49151, 2) }, protocolClass: StubURLProtocol.self)
        let blocked = await SeekAudioReader.read(input, track: 1, start: 18, access: starved)
        XCTAssertNil(blocked)
        XCTAssertEqual(StubURLProtocol.requests.count, count)
    }

    func testMissingOrMismatchedDaemonCannotStartOrReadBytes() async throws {
        let key = "\(fixtureHash)/2/12345"
        let input = try XCTUnwrap(SeekAudioInput(url: proxy, cacheKey: key))
        let daemon = NvpDaemonClient.shared
        let pid = await daemon.testProcessPID()
        let restarts = await daemon.unreachableRestartCountForTests()
        let status = await daemon.seekAudioStatus(key: UUID().uuidString)
        XCTAssertNil(status, "A missing or unrelated player cannot answer the query")
        let after = await daemon.testProcessPID()
        let count = await daemon.unreachableRestartCountForTests()
        XCTAssertEqual(after, pid)
        XCTAssertEqual(count, restarts)
        StubURLProtocol.install { _ in
            XCTFail("No side read is allowed without a matching, live cache")
            return .init(status: 416)
        }
        defer { StubURLProtocol.uninstall() }
        let absent = SeekAudioCacheAccess(status: { _ in nil }, protocolClass: StubURLProtocol.self)
        let other = SeekAudioCacheAccess(status: { observed in
            observed == "\(String(repeating: "b", count: 40))/2/12345" ? (49151, 20) : nil
        }, protocolClass: StubURLProtocol.self)
        for access in [absent, other] {
            let result = await SeekAudioReader.read(input, track: 1, start: 105, access: access)
            XCTAssertNil(result)
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testPrivateSampleIsUnlinkedAfterSuccessAndCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try XCTUnwrap(SeekAudioReader.wave(Data(count: 3 * 8000 * 2), rate: 8000))
        let classified = await SeekAudioClassifier.withPrivateSample(sample, directory: root) { file in
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attributes?[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            XCTAssertEqual(try? Data(contentsOf: file), sample)
            return SeekAudioLabel(.action, confidence: 0.91)
        }
        XCTAssertEqual(classified?.kind, .action)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let opened = expectation(description: "Analyser started")
        let task = Task {
            await SeekAudioClassifier.withPrivateSample(sample, directory: root) { _ in
                opened.fulfill()
                try? await Task.sleep(for: .seconds(10))
                return SeekAudioLabel(.action, confidence: 0.91)
            }
        }
        await fulfillment(of: [opened], timeout: 2)
        task.cancel()
        let cancelled = await task.value
        XCTAssertNil(cancelled)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}

@MainActor
final class RecsSeekRecorderTests: XCTestCase {
    private let input = SeekAudioInput(url: URL(fileURLWithPath: "/fixture.mkv"), cacheKey: nil)

    func testOriginalSeekDatesAndDirectionFeedExistingRanking() async throws {
        var events: [Event] = []
        let song = expectation(description: "Forward")
        let dialogue = expectation(description: "Replay")
        let recorder = RecsSeekRecorder(settle: .zero, current: { true }, analyze: { window in
            SeekAudioLabel(window.start < 250 ? .song : .dialogue, confidence: 0.9)
        }, publish: { date, duration, telemetry in
            var event = Event(key: UUID().uuidString, profile: "fixture", title: TitleID(.movie, 1),
                              date: date, source: .app, signal: .seek)
            event.durationSeconds = duration
            event.playbackSession = "playback"
            event.telemetry = telemetry
            events.append(event)
            if events.count == 1 { song.fulfill() } else { dialogue.fulfill() }
        })
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        recorder.submit(from: 200, to: 240, duration: 1000, input: input, audio: "1", date: date, now: 1)
        await fulfillment(of: [song], timeout: 2)
        recorder.submit(from: 400, to: 370, duration: 1000, input: input, audio: "1",
                        date: date.addingTimeInterval(20), now: 21)
        await fulfillment(of: [dialogue], timeout: 2)
        recorder.flush()
        XCTAssertEqual(events.map(\.date), [date, date.addingTimeInterval(20)])
        let weights = PlaybackLearning.boredomMap(events)
        XCTAssertLessThan(weights[.song] ?? 0, 0)
        XCTAssertGreaterThan(weights[.dialogue] ?? 0, 0)
        XCTAssertNil(weights[.action])
    }

    func testBurstsAndSessionEndFlushExactlyOnceWithoutAnalysis() {
        var events: [PlayerTelemetry] = []
        let recorder = RecsSeekRecorder(current: { true }, analyze: { _ in
            XCTFail("Rapid gestures should be cancelled before analysis")
            return nil
        }, publish: { _, _, telemetry in events.append(telemetry) })
        recorder.submit(from: 100, to: 140, duration: 1000, input: input, audio: "1", now: 10)
        recorder.submit(from: 140, to: 150, duration: 1000, input: input, audio: "1", now: 10.4)
        recorder.submit(from: 150, to: 153, duration: 1000, input: input, audio: "1", now: 20)
        recorder.submit(from: 153, to: 183, duration: 1000, input: nil, audio: "1", now: 30)
        recorder.submit(from: 183, to: 203, duration: 1000, input: input, audio: "1", now: 50)
        recorder.flush()
        recorder.flush()
        XCTAssertEqual(events.compactMap(\.toSeconds), [140, 150, 153, 183, 203])
        XCTAssertTrue(events.allSatisfy { $0.segment == nil && $0.segmentConfidence == nil })
    }

    func testCancelledResultCannotReachAnotherProfile() async {
        var live = true
        let started = expectation(description: "Analysis started")
        let returned = expectation(description: "Cancelled analysis returned")
        let recorder = RecsSeekRecorder(settle: .zero, current: { live }, analyze: { _ in
            started.fulfill()
            try? await Task.sleep(for: .seconds(10))
            returned.fulfill()
            return SeekAudioLabel(.song, confidence: 0.98)
        }, publish: { _, _, _ in XCTFail("Retired profile received a late seek") })
        recorder.submit(from: 100, to: 130, duration: 1000, input: input, audio: "1")
        await fulfillment(of: [started], timeout: 2)
        live = false
        recorder.discard()
        await fulfillment(of: [returned], timeout: 2)
        recorder.flush()
    }

    func testTimeoutFallsBackToOnePlainEventAndHonoursCooldown() async {
        var events: [PlayerTelemetry] = []
        let timedOut = expectation(description: "Plain seek published")
        let recorder = RecsSeekRecorder(settle: .zero, timeout: .milliseconds(100), current: { true }, analyze: { _ in
            try? await Task.sleep(for: .seconds(10))
            return SeekAudioLabel(.dialogue, confidence: 0.95)
        }, publish: { _, _, telemetry in
            events.append(telemetry)
            if events.count == 1 { timedOut.fulfill() }
        })
        recorder.submit(from: 100, to: 140, duration: 1000, input: input, audio: "1", now: 10)
        await fulfillment(of: [timedOut], timeout: 2)
        recorder.submit(from: 140, to: 160, duration: 1000, input: input, audio: "1", now: 16)
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events.allSatisfy { $0.segment == nil })
        recorder.flush()
    }
}
