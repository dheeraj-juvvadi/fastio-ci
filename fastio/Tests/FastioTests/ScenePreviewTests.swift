import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import Fastio

final class ScenePreviewTests: XCTestCase {
    func testPausedHoverCanFetchWithoutConsumingPlaybackReserve() {
        for seconds: Double? in [nil, 0, 1, 7.9] {
            XCTAssertTrue(ScenePreview.mayFetch(paused: true, buffering: false, seeking: false, ahead: seconds, rate: 1))
            XCTAssertFalse(ScenePreview.mayFetch(paused: false, buffering: false, seeking: false, ahead: seconds, rate: 1))
        }
        for paused in [true, false] {
            XCTAssertFalse(ScenePreview.mayFetch(paused: paused, buffering: true, seeking: false, ahead: 30, rate: 1))
            XCTAssertFalse(ScenePreview.mayFetch(paused: paused, buffering: false, seeking: true, ahead: 30, rate: 1))
        }
        XCTAssertFalse(ScenePreview.mayFetch(paused: false, buffering: false, seeking: false, ahead: 8, rate: 2))
        XCTAssertTrue(ScenePreview.mayFetch(paused: false, buffering: false, seeking: false, ahead: 16, rate: 2))
    }

    func testRunningClockUnlocksLowReserveOnlyForHealthyPlayback() {
        var clock = PreviewPlaybackClock()
        clock.observe(52, now: 1)
        XCTAssertFalse(clock.advancing(now: 1))
        clock.observe(52.04, now: 1.04)
        XCTAssertTrue(clock.advancing(now: 1.05))
        for reserve: Double? in [nil, 0, 0.448, 0.96] {
            XCTAssertTrue(ScenePreview.mayFetch(paused: false, buffering: false, seeking: false,
                ahead: reserve, rate: 1, advancing: clock.advancing(now: 1.05)))
            XCTAssertFalse(ScenePreview.mayFetch(paused: false, buffering: true, seeking: false,
                ahead: reserve, rate: 1, advancing: true))
            XCTAssertFalse(ScenePreview.mayFetch(paused: false, buffering: false, seeking: true,
                ahead: reserve, rate: 1, advancing: true))
        }
        clock.observe(52.04, now: 1.5)
        XCTAssertFalse(clock.advancing(now: 1.85))
        clock.observe(90, now: 1.9)
        XCTAssertFalse(clock.advancing(now: 1.95))
        clock.observe(90.1, now: 2)
        XCTAssertTrue(clock.advancing(now: 2.05))
        clock.observe(89, now: 2.1)
        XCTAssertFalse(clock.advancing(now: 2.1))
    }

    func testColdStartUsesGrowingReserveOnlyWhileHealthy() {
        var report = PlaybackReserveReport()
        report.observe(4, now: 10)
        XCTAssertFalse(report.growing(at: 10))
        report.observe(5, now: 10.6)
        XCTAssertTrue(report.growing(at: 10.6))
        XCTAssertTrue(ScenePreview.mayFetch(paused: false, buffering: false, seeking: false,
            ahead: report.seconds, rate: 1, growing: report.growing(at: 10.6)))
        XCTAssertFalse(ScenePreview.mayFetch(paused: false, buffering: false, seeking: false,
            ahead: 3.9, rate: 1, growing: true))
        XCTAssertFalse(ScenePreview.mayFetch(paused: false, buffering: false, seeking: false,
            ahead: 5, rate: 2, growing: true))
        XCTAssertFalse(report.growing(at: 12))
        report.seek(true)
        XCTAssertFalse(report.growing(at: 10.7))
    }

    func testShortDecoderReserveCanUseVerifiedHelperCoverage() {
        func allowed(_ decoder: Double?, _ helper: Double?, buffering: Bool = false,
                     seeking: Bool = false, rate: Double = 1) -> Bool {
            ScenePreview.mayFetch(paused: false, buffering: buffering, seeking: seeking,
                                  ahead: decoder, rate: rate, helperAhead: helper)
        }
        XCTAssertTrue(allowed(0.96, 4.2995))
        XCTAssertFalse(allowed(0.96, nil))
        XCTAssertFalse(allowed(0.96, 3.99))
        XCTAssertFalse(allowed(nil, 12))
        XCTAssertFalse(allowed(0.2, 12))
        XCTAssertFalse(allowed(0.96, 12, buffering: true))
        XCTAssertFalse(allowed(0.96, 12, seeking: true))
        XCTAssertFalse(allowed(0.96, 12, rate: 2))
        XCTAssertFalse(allowed(0.96, .infinity))
    }

    func testPreviewFingerprintValidatesCompleteLocalHeaderAndLength() throws {
        let profile = UUID()
        var header = Data(repeating: 0, count: 65536)
        header.replaceSubrange(0..<4, with: [0x1a, 0x45, 0xdf, 0xa3])
        func archive(_ bytes: Data, size: Int64 = 1_000_000) -> SceneArchive? {
            SceneArchive.fromPrefix(bytes, contentRange: "bytes 0-65535/1000000",
                                    profile: profile, item: "film", duration: 100, advertised: size)
        }
        let key = try XCTUnwrap(archive(header)?.lookupKey(25))
        XCTAssertEqual(key, archive(header)?.lookupKey(25))
        XCTAssertNil(archive(header.dropLast()))
        XCTAssertNil(archive(header, size: 999_999))
        header[55000] = 1
        XCTAssertNotEqual(key, archive(header)?.lookupKey(25))
        header[0] = 0
        XCTAssertNil(archive(header))
    }

    func testSavedPreviewRequiresSameFileProfileRuntimeAndExactCue() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let saved = ResponseCache.diskDirectoryOverride
        ResponseCache.diskDirectoryOverride = temporary
        defer {
            ResponseCache.diskDirectoryOverride = saved
            try? FileManager.default.removeItem(at: temporary)
        }
        let profile = UUID()
        let key = String(repeating: "a", count: 40) + "/0/555"
        func archive(_ id: UUID, _ file: String, _ duration: Double) throws -> SceneArchive {
            try XCTUnwrap(SceneArchive(profile: id, item: "film", key: file, size: 555, duration: duration,
                                       cache: ResponseCache()))
        }
        let original = try archive(profile, key, 125)
        let jpg = try redJPEG()
        let src = try XCTUnwrap(CGImageSourceCreateWithData(jpg as CFData, nil))
        let still = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        await original.save(still, at: 8.1, cue: 8..<10)
        let reopened = try archive(profile, key, 125)
        let hit = await reopened.read(at: 9.98)
        XCTAssertEqual(hit?.1, 8..<10)
        let boundary = await reopened.read(at: 10)
        XCTAssertNil(boundary)
        for other in [try archive(UUID(), key, 125), try archive(profile, key, 126),
                      try archive(profile, key.replacingOccurrences(of: "/0/", with: "/1/"), 125)] {
            let miss = await other.read(at: 8.1)
            XCTAssertNil(miss)
        }
        XCTAssertNil(SceneArchive(profile: profile, item: "film", key: "-/-/555", size: 555, duration: 125))
    }

    func testSweepStartsImmediatelyAndRetiresOnlyOldestRequest() {
        var window = PreviewReadWindow()
        XCTAssertEqual(window.delay(at: 10), 0)
        XCTAssertNil(window.start(1, at: 10))
        XCTAssertEqual(window.delay(at: 10.04), 0.04, accuracy: 0.0001)
        XCTAssertNil(window.start(2, at: 10.08))
        XCTAssertNil(window.start(3, at: 10.16))
        XCTAssertEqual(window.active, [1, 2, 3])
        XCTAssertEqual(window.delay(at: 10.16), 0.25, accuracy: 0.0001)
        XCTAssertEqual(window.start(4, at: 10.41), 1)
        window.finish(1)
        window.finish(3)
        XCTAssertEqual(window.active, [2, 4])
        XCTAssertNil(window.start(5, at: 10.49))
        XCTAssertEqual(window.active, [2, 4, 5])
    }

    func testContinuousMovementDoesNotEvictAllPendingReads() {
        var window = PreviewReadWindow()
        for i in 1...3 { XCTAssertNil(window.start(i, at: Double(i) * 0.08)) }
        for tick in 1...120 {
            let now = 0.24 + Double(tick) / 60
            XCTAssertGreaterThanOrEqual(window.delay(at: now), 0.10)
        }
        XCTAssertEqual(window.active, [1, 2, 3])
        window.finish(2)
        XCTAssertEqual(window.delay(at: 2.25), 0)
        XCTAssertNil(window.start(4, at: 2.25))
        XCTAssertEqual(window.active, [1, 3, 4])
    }

    func testPendingFrameOnlyFollowsPointerWithinItsOwnCueAndSize() throws {
        let request = try XCTUnwrap(ScenePreviewRequest("1|5315.31|310|174"))
        func covers(_ raw: String) throws -> Bool {
            let latest = try XCTUnwrap(ScenePreviewRequest(raw))
            return EmbeddedPlaybackSession.covers(request, current: latest, cue: 5315.31..<5318.313)
        }
        XCTAssertTrue(try covers("2|5316.916|310|174"))
        XCTAssertFalse(try covers("3|5318.313|310|174"))
        XCTAssertFalse(try covers("4|5315.2|310|174"))
        XCTAssertFalse(try covers("5|5316.916|320|180"))
    }

    func testSinglePlaneUsesQuarterSizeAndKeepsRoundedMask() throws {
        let jpg = try redJPEG()
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let still = try XCTUnwrap(ScenePreview.bitmap(image, width: 310, height: 174, single: true))
        let animated = try XCTUnwrap(ScenePreview.bitmap(image, width: 310, height: 174))
        XCTAssertEqual(still.count, 310 * 174 * 4)
        XCTAssertEqual(still, animated.prefix(still.count))
        XCTAssertEqual(still[3], 0)
        XCTAssertEqual(still.count * 4, animated.count)
    }

    func testCueReuseStopsAtNextKeyframe() {
        let cue = ScenePreview.cueRange(start: "36", end: "39", time: 38.9)
        XCTAssertEqual(cue, 36..<39)
        XCTAssertTrue(cue?.contains(36) == true)
        XCTAssertFalse(cue?.contains(39) == true)
        XCTAssertNil(ScenePreview.cueRange(start: "36", end: "39", time: 39))
        XCTAssertNil(ScenePreview.cueRange(start: "39", end: "36", time: 39))
        XCTAssertNil(ScenePreview.cueRange(start: "36", end: "inf", time: 39))
        XCTAssertNil(ScenePreview.cueRange(start: nil, end: nil, time: 39))
    }

    func testUnrecognizedAddonPreviewKeepsStreamPlayable() throws {
        let data = Data(#"{"url":"https://example.test/movie.mkv","preview":{"kind":"other","url":"https://example.test/index"}}"#.utf8)
        let stream = try JSONDecoder().decode(Stream.self, from: data)
        XCTAssertEqual(stream.url, "https://example.test/movie.mkv")
        XCTAssertNil(stream.scenePreview)
    }

    func testWebVTTCropsOwnedSpriteAndRejectsOtherOrigin() throws {
        let origin = try XCTUnwrap(URL(string: "https://example.test/media/index.vtt"))
        let content = "WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nshots.jpg#xywh=160,90,160,90\n\n"
            + "00:00:02.000 --> 00:00:04.000\nhttps://other.test/shots.jpg#xywh=0,0,160,90\n"
        let data = Data(content.utf8)
        let match = try XCTUnwrap(ScenePreviewSheet.vttCue(data, at: 1, base: origin))
        XCTAssertEqual(match.0.path, "/media/shots.jpg")
        XCTAssertEqual(match.1, CGRect(x: 160, y: 90, width: 160, height: 90))
        XCTAssertNil(ScenePreviewSheet.vttCue(data, at: 2, base: origin))
    }

    func testJellyfinGridUsesSourceIntervalAndClampsLastCell() throws {
        let grid = try XCTUnwrap(ScenePreviewSheet.Grid([
            "Width": 160, "Height": 90, "TileWidth": 2, "TileHeight": 2,
            "ThumbnailCount": 6, "Interval": 2_000
        ]))
        XCTAssertEqual(grid.tile(at: 8).index, 1)
        XCTAssertEqual(grid.tile(at: 90).rect, CGRect(x: 160, y: 0, width: 160, height: 90))
    }

    func testBIFUsesIntervalAndValidatesOffsets() throws {
        let archive = bif([Data([1, 2]), Data([3, 4])])
        XCTAssertEqual(ScenePreviewSheet.bifFrame(archive, at: 1.9), Data([1, 2]))
        XCTAssertEqual(ScenePreviewSheet.bifFrame(archive, at: 2), Data([3, 4]))
        XCTAssertNil(ScenePreviewSheet.bifFrame(archive.dropLast(), at: 2))
    }

    func testHeadlessDecoderReturnsSmallLocalKeyframe() throws {
        let local = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".e2e/clip.mp4")
        let fixture = ProcessInfo.processInfo.environment["FASTIO_NATIVE_AV_FIXTURE"]
            .map { URL(fileURLWithPath: $0) } ?? local
        try XCTSkipUnless(FileManager.default.fileExists(atPath: fixture.path),
                          "Set FASTIO_NATIVE_AV_FIXTURE to a headless test clip")
        let image = try XCTUnwrap(SceneFrameDecoder.image(file: fixture, at: 3))
        XCTAssertLessThanOrEqual(image.width, 320)
        XCTAssertLessThanOrEqual(image.height, 180)
    }

    func testHeadlessDecoderReadsUnindexedDaemonSample() throws {
        // One synthetic H.264 keyframe in the same unindexed Matroska layout as nvp's sample.
        let base64 = """
        GkXfo6NChoEBQveBAULygQRC84EIQoKIbWF0cm9za2FCh4EEQoWBAhhTgGcB/////////xVJqWbJv4Q9lL46Ktexgw9CQE2AjExh
        dmY2My4xLjEwMldBjExhdmY2My4xLjEwMnOkkNqD12nB2TYtfrbb6uJIk3lEiYhAVMAAAAAAABZUrmtAlr+EdCcJBq4BAAAAAAAA
        h9eBAXPFiBK3iRA8uZcPnIEAIrWcg3VuZIiBAIaPVl9NUEVHNC9JU08vQVZDg4EBI+ODhAT3kNXgkLCBELqBEJqBAlWwhFW5gQFV
        7oEA7AEAAAAAAAACAABjoqwBZAAK/+EAF2dkAAqssj2AiAAAAwAIAAADAMR4kTJAAQAGaOvDyyLA/fj4AB9DtnX/54EAoxAAABaB
        AACAAAAADmWIhAS//vet34FNwys9
        """
        let sample = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mkv")
        defer { try? FileManager.default.removeItem(at: sample) }
        try XCTUnwrap(Data(base64Encoded: base64, options: .ignoreUnknownCharacters)).write(to: sample)
        let packet = try Data(contentsOf: sample)
        let direct = SceneFrameDecoder()
        for _ in 0..<3 {
            let decoded = try XCTUnwrap(direct.decode(packet))
            XCTAssertEqual(decoded.width, 180)
            XCTAssertEqual(decoded.height, 180)
            XCTAssertNil(direct.decode(packet.prefix(25)), "Truncated data must never return the prior keyframe")
        }
        direct.close()
        XCTAssertNotNil(direct.decode(packet))
        let image = try XCTUnwrap(SceneFrameDecoder.image(file: sample, at: nil))
        XCTAssertEqual(image.width, 180)
        XCTAssertEqual(image.height, 180)
    }

    func testSheetPrecedesMediaAndPreviewFilesAreBoundedAndReleased() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let media = dir.appendingPathComponent("feature.mkv")
        let still = try redJPEG()
        try bif(Array(repeating: still, count: 10)).write(to: dir.appendingPathComponent("feature.bif"))
        let cache = ScenePreview()
        let first = try XCTUnwrap(ScenePreviewRequest("1|0|320|180"))
        let firstResult = await cache.frame(first, input: .file(media), sheet: nil, network: false)
        let frame = try XCTUnwrap(firstResult)
        XCTAssertEqual(frame.source, "sheet")
        let same = await cache.frame(first, input: .none, sheet: nil, network: false)
        XCTAssertEqual(same?.url, frame.url)
        let bytes = try Data(contentsOf: frame.url)
        XCTAssertEqual(bytes.count, 4 * 320 * 180 * 4)
        XCTAssertEqual(bytes[3], 0)
        let alpha = (90 * 320 + 160) * 4 + 3
        XCTAssertEqual(bytes[alpha], 255)
        XCTAssertLessThan(bytes[alpha + 320 * 180 * 4], 255)
        for time in [2, 4, 6, 8] {
            let request = try XCTUnwrap(ScenePreviewRequest("\(time + 1)|\(time)|320|180"))
            let result = await cache.frame(request, input: .file(media), sheet: nil, network: false)
            XCTAssertNotNil(result)
        }
        let retained = await cache.cachedBytes()
        XCTAssertLessThanOrEqual(retained, ScenePreview.byteLimit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: frame.url.path))
        await cache.close()
        let released = await cache.cachedBytes()
        XCTAssertEqual(released, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: frame.url.deletingLastPathComponent().path))
    }

    private func bif(_ frames: [Data]) -> Data {
        var data = Data([0x89, 0x42, 0x49, 0x46, 0x0D, 0x0A, 0x1A, 0x0A])
        func word(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        word(0)
        word(UInt32(frames.count))
        word(2_000)
        data.append(Data(count: 44))
        var offset = UInt32(64 + (frames.count + 1) * 8)
        for (index, frame) in frames.enumerated() {
            word(UInt32(index))
            word(offset)
            offset += UInt32(frame.count)
        }
        word(.max)
        word(offset)
        for frame in frames { data.append(frame) }
        return data
    }

    private func redJPEG() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 36, height: 20, bitsPerComponent: 8,
                                              bytesPerRow: 36 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 36, height: 20))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
