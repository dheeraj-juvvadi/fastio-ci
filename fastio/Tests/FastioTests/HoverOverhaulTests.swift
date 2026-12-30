import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import XCTest
@testable import Fastio

private func words(_ values: Int...) -> Data {
    var bytes = Data()
    for value in values {
        for shift in [24, 16, 8, 0] { bytes.append(UInt8(truncatingIfNeeded: value >> shift)) }
    }
    return bytes
}

private func box(_ kind: String, _ parts: Data...) -> Data {
    var bytes = words(parts.reduce(8) { $0 + $1.count })
    bytes.append(contentsOf: kind.utf8)
    for part in parts { bytes.append(part) }
    return bytes
}

/// One 640x360 keyframe, red on the left and blue on the right, inside the
/// one-picture MP4 that `single_movie` in player/src/index.rs writes.
private struct StillMovie {
    var entry: String
    var record: String
    var codec: CMVideoCodecType
    var config: Data
    var sample: Data
    var width = 640
    var height = 360
    /// Another box in the sample entry, after the codec record.
    var extra = Data()

    static let avc = StillMovie(entry: "avc1", record: "avcC", codec: kCMVideoCodecType_H264, config: decoded("""
        AWQAH//hAB9nZAAfrHIEQKAv+XAWoEBAKAAAAwAIAAADABB4wYwjAQAHaOhDhEsiwP34+AA=
        """), sample: decoded("""
        AAAAb2WIgQACv/7jq/gU0OlRzYBBO6fnRjT88Ul2zyEzccr/4HfTVgADu8J8iVFYsGlnwYAAAAMACKQQv1kzJ3D/wC864ABtAYMSQEj4
        QDn7LgiIFU/qXE+5lIcOhCgSMgygPgB9gPECDIU0C3AXQDHNQQ==
        """))

    static let hevc = StillMovie(entry: "hvc1", record: "hvcC", codec: kCMVideoCodecType_HEVC, config: decoded("""
        AQFgAAAAkAAAAAAAP/AA/P34+AAADwOgAAEAGUABDAH//wFgAAADAJAAAAMAAAMAP5mKAkChAAEALkIBAQFgAAADAJAAAAMAAAMAP6AF
        AgFpZZmKkkba8BagQEAggAAAAwCAAAADAISiAAEAB0QBwXK2YkA=
        """), sample: decoded("""
        AAAAgigBryzGqPMLKusA0f/5hoP6H4h0z9oCCPrMYkpXyFACvAy6//+TCB7vk/7cdYMAAAMAAdOlAMgAAUgFeGA7J5AAAAY8kwHGHEAA
        OmmgAAAgoIcAAAMAAVORgAAKmAAAAwAAZJyAABCQCcAAAAMAAAMAAAMAAbsNo4AAAAMAAAMABww=
        """))

    private static func decoded(_ text: String) -> Data {
        Data(base64Encoded: text, options: .ignoreUnknownCharacters) ?? Data()
    }

    static func unit(_ bytes: [UInt8]) -> Data { words(bytes.count) + Data(bytes) }

    var packet: Data {
        let type = box("ftyp", Data("isom".utf8), words(512), Data("isomiso2mp41".utf8))
        // Every header size is fixed, so a first pass finds the offset.
        let offset = type.count + header(offset: 0).count + 8
        return type + header(offset: offset) + box("mdat", sample)
    }

    private func header(offset: Int) -> Data {
        let unity = words(1 << 16, 0, 0, 0, 1 << 16, 0, 0, 0, 1 << 30)
        let visual = box(entry, words(0, 1, 0, 0, 0, 0, width << 16 | height, 72 << 16, 72 << 16, 0),
                         Data([0, 1]), Data(count: 32), words(0x18ffff), box(record, config), extra)
        let table = box("stbl", box("stsd", words(0, 1), visual), box("stts", words(0, 1, 1, 1000)),
                        box("stsc", words(0, 1, 1, 1, 1)), box("stco", words(0, 1, offset)),
                        box("stsz", words(0, sample.count, 1)))
        let source = box("dinf", box("dref", words(0, 1, 12), Data("url ".utf8), words(1)))
        let media = box("minf", box("vmhd", words(1, 0, 0)), source, table)
        let handler = box("hdlr", words(0, 0), Data("vide".utf8), words(0, 0, 0, 0))
        let content = box("mdia", box("mdhd", words(0, 0, 0, 1000, 1000, 0x55c4_0000)), handler, media)
        let place = box("tkhd", words(3, 0, 0, 1, 0, 1000, 0, 0, 0, 0), unity, words(width << 16, height << 16))
        let clock = box("mvhd", words(0, 0, 0, 1000, 1000, 1 << 16, 1 << 24, 0, 0), unity,
                        words(0, 0, 0, 0, 0, 0, 2))
        return box("moov", clock, box("trak", place, content))
    }
}

/// Stands in for VideoToolbox, so no result depends on a media engine.
private final class FakeEngine: @unchecked Sendable {
    private final class Session: SceneDecompressionSession {
        private let engine: FakeEngine
        init(_ engine: FakeEngine) { self.engine = engine }
        func decode(_ sample: CMSampleBuffer) -> CVPixelBuffer? { engine.decode(sample) }
        func invalidate() { engine.close() }
    }

    private let lock = NSLock()
    private let available: Bool
    private let surface: CVPixelBuffer?
    private let onClose: @Sendable () -> Void
    private var sizes: [[Int]] = []
    private var samples: [Data] = []
    private var closes = 0

    init(available: Bool = true, surface: CVPixelBuffer? = nil, onClose: @escaping @Sendable () -> Void = {}) {
        self.available = available
        self.surface = surface
        self.onClose = onClose
    }

    /// The picture size of every session that was asked for.
    var opened: [[Int]] { lock.withLock { sizes } }
    /// The exact bytes of every picture that was submitted.
    var decoded: [Data] { lock.withLock { samples } }
    var closed: Int { lock.withLock { closes } }

    func open(_ width: Int, _ height: Int) -> (any SceneDecompressionSession)? {
        lock.withLock { sizes.append([width, height]) }
        return available ? Session(self) : nil
    }

    func decode(_ sample: CMSampleBuffer) -> CVPixelBuffer? {
        let size = CMSampleBufferGetTotalSampleSize(sample)
        var bytes = Data(count: size)
        if let block = CMSampleBufferGetDataBuffer(sample) {
            bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                guard let base = raw.baseAddress else { return }
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: base)
            }
        }
        lock.withLock { samples.append(bytes) }
        return surface
    }

    func close() {
        lock.withLock { closes += 1 }
        onClose()
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [String] = []
    var all: [String] { lock.withLock { urls } }

    func add(_ url: URL) -> Int {
        lock.withLock {
            urls.append(url.absoluteString)
            return urls.count
        }
    }
}

final class HoverOverhaulTests: XCTestCase {
    private func request(_ id: Int, _ seconds: Double, x: Int = 576) throws -> ScenePreviewRequest {
        try XCTUnwrap(ScenePreviewRequest("\(id)|\(seconds)|288|162|\(x)|608|1440|900"))
    }

    private func image(_ width: Int = 16, _ height: Int = 9) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        return try XCTUnwrap(context.makeImage())
    }

    func testCoverageUsesTheActualPointerAndHalfOpenCue() throws {
        let sampled = try request(1, 60.0001)
        let cue = 60.0..<60.0004
        XCTAssertTrue(EmbeddedPlaybackSession.covers(sampled, current: try request(2, 60.0003), cue: cue))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(sampled, current: try request(3, 60.0004), cue: cue))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(sampled, current: try request(4, 125), cue: cue))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(sampled, current: try request(5, 65), cue: 64..<66))
        XCTAssertNil(ScenePreviewRequest("1|60|288|162|1153|608|1440|900"))
        XCTAssertNil(ScenePreviewRequest("2|60|288|162|576|-1|1440|900"))
        XCTAssertNil(ScenePreviewRequest("3|60|288|162|576|608|0|900"))
        XCTAssertNil(ScenePreviewRequest("4|60|288|162|576|608|1440"))
        XCTAssertNil(try XCTUnwrap(ScenePreviewRequest("5|60|288|162")).placement)
    }

    @MainActor
    func testTwoReadsSurviveSweepAndReversalCanHitWithoutWaitingForAFreeSlot() async throws {
        var pool = SceneReadScheduler()
        pool.plan = SceneTimeline(times: [0, 2, 4, 6, 8], duration: 10, small: false)
        let a = try request(1, 0.1), b = try request(2, 2.2), c = try request(3, 4.5)
        let first = pool.key(for: a, rendition: nil), second = pool.key(for: b, rendition: nil)
        let holds = [AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream()]
        let began = expectation(description: "both admitted")
        let done = expectation(description: "both completed")
        began.expectedFulfillmentCount = 2
        done.expectedFulfillmentCount = 2
        func read(_ index: Int) -> @MainActor @Sendable () async -> Void {
            let stream = holds[index].stream
            return {
                began.fulfill()
                for await _ in stream { break }
                XCTAssertFalse(Task.isCancelled)
                done.fulfill()
            }
        }
        defer { holds.forEach { $0.continuation.finish() }; pool.cancelAll() }
        pool.select(first)
        XCTAssertTrue(pool.start(first, request: a, attempt: 1, at: 0, read: read(0)))
        let same = pool.key(for: try request(4, 1.99), rendition: nil)
        XCTAssertEqual(first, same)
        XCTAssertFalse(pool.start(same, request: a, attempt: 1, at: 0.04, read: read(0)))
        XCTAssertNotEqual(first, pool.key(for: a, rendition: UUID()))
        pool.select(second)
        XCTAssertTrue(pool.start(second, request: b, attempt: 1, at: 0.08, read: read(1)))
        await fulfillment(of: [began], timeout: 2)
        for id in 5...124 {
            let next = try request(id, id.isMultiple(of: 2) ? 4.5 : 6.1)
            let key = pool.key(for: next, rendition: nil)
            pool.select(key)
            XCTAssertFalse(pool.start(key, request: next, attempt: 1, at: Double(id), read: read(0)))
        }
        XCTAssertEqual(pool.count, 2)
        XCTAssertEqual(pool.desired, pool.key(for: c, rendition: nil))
        pool.select(same)
        XCTAssertEqual(pool.joinedAttempt, 1)
        holds.forEach { $0.continuation.finish() }
        await fulfillment(of: [done], timeout: 2)
        let third = pool.key(for: c, rendition: nil)
        pool.select(third)
        let still = ScenePreview.Picture(try image(), source: "network", cue: 0..<2)
        XCTAssertTrue(pool.finish(first, request: a, picture: still))
        XCTAssertFalse(pool.finish(first, request: a, picture: still))
        XCTAssertTrue(pool.start(third, request: c, attempt: 0, at: 5) {})
        XCTAssertTrue(pool.full)
        XCTAssertEqual(pool.probeDelay(at: 5.01), 0.07, accuracy: 0.00001)
        let hit = try XCTUnwrap(pool.images.lookup(at: 1.75, rendition: nil))
        XCTAssertTrue(hit.image === still.image)
        XCTAssertEqual(hit.source, "memory")
        XCTAssertEqual(hit.requestMS + hit.decodeMS + hit.bytesIn, 0)
        XCTAssertNil(pool.images.lookup(at: 2, rendition: nil))
        XCTAssertNil(pool.images.lookup(at: 1, rendition: UUID()))
    }

    @MainActor
    func testSeekLeavePressureAndSourceReplacementCancelAllWorkers() async throws {
        for reason in SceneInterruption.allCases {
            var pool = SceneReadScheduler()
            let image = try image()
            pool.images.insert(.init(image, source: "sheet"), at: 10, rendition: nil)
            let gates = [AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream()]
            let started = expectation(description: "started \(reason)")
            let cancelled = expectation(description: "cancelled \(reason)")
            started.expectedFulfillmentCount = 2
            cancelled.expectedFulfillmentCount = 2
            for id in 1...2 {
                let target = try request(id, Double(id))
                let key = pool.key(for: target, rendition: nil)
                pool.select(key)
                let stream = gates[id - 1].stream
                XCTAssertTrue(pool.start(key, request: target, attempt: 1, at: Double(id)) {
                    started.fulfill()
                    for await _ in stream { break }
                    if Task.isCancelled { cancelled.fulfill() }
                })
            }
            await fulfillment(of: [started], timeout: 2)
            let old = try XCTUnwrap(pool.desired)
            pool.cancelAll(reason)
            gates.forEach { $0.continuation.finish() }
            await fulfillment(of: [cancelled], timeout: 2)
            XCTAssertEqual(pool.desired, reason == .reserve ? old : nil)
            XCTAssertEqual(pool.count, 0)
            let late = ScenePreview.Picture(image, source: "network", cue: 2..<3)
            XCTAssertFalse(pool.finish(old, request: try request(2, 2), picture: late))
            XCTAssertNil(pool.images.lookup(at: 2.5, rendition: nil))
            XCTAssertEqual(pool.generation != old.generation, reason == .source)
            if reason == .source || reason == .memoryPressure {
                XCTAssertEqual(pool.images.bytes, 0)
                XCTAssertEqual(pool.images.count, 0)
            } else {
                XCTAssertTrue(pool.images.lookup(at: 10, rendition: nil)?.image === image)
            }
        }
    }

    func testCacheEvictsLeastRecentlyUsedByActualRowStrideAndReleasesAllBytes() throws {
        let first = try image(), second = try image(), third = try image()
        let cost = first.bytesPerRow * first.height
        var cache = SceneImageCache(byteLimit: 2 * cost, countLimit: 8)
        cache.insert(.init(first, source: "network", cue: 1..<2), at: 1.2, rendition: nil)
        cache.insert(.init(second, source: "network", cue: 2..<3), at: 2.2, rendition: nil)
        XCTAssertTrue(cache.lookup(at: 1.9, rendition: nil)?.image === first)
        cache.insert(.init(third, source: "network", cue: 3..<4), at: 3.2, rendition: nil)
        XCTAssertEqual(cache.bytes, 2 * cost)
        XCTAssertEqual(cache.count, 2)
        XCTAssertNil(cache.lookup(at: 2.2, rendition: nil))
        XCTAssertTrue(cache.lookup(at: 1.2, rendition: nil)?.image === first)
        XCTAssertTrue(cache.lookup(at: 3.9, rendition: nil)?.image === third)
        let revised = SceneTimeline(times: [0, 1, 1.5, 2, 3], duration: 4, small: false)
        XCTAssertNil(cache.lookup(at: 1.2, rendition: nil, plan: revised))
        cache.insert(.init(try image(96, 54), source: "disk"), at: 7, rendition: nil)
        XCTAssertNil(cache.lookup(at: 7, rendition: nil))
        XCTAssertEqual(cache.bytes, 2 * cost)
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.bytes, 0)
        XCTAssertNil(cache.lookup(at: 1.9, rendition: nil))

        var full = SceneImageCache()
        for i in 0..<500 {
            let still = ScenePreview.Picture(first, source: "network", allocation: SceneFrameDecoder.outputCapacity)
            full.insert(still, at: Double(i), rendition: nil)
        }
        XCTAssertEqual(full.count, full.byteLimit / SceneFrameDecoder.outputCapacity)
        XCTAssertLessThanOrEqual(full.bytes, 24 * 1024 * 1024)
        XCTAssertNotNil(full.lookup(at: 499, rendition: nil))
        XCTAssertNil(full.lookup(at: 0, rendition: nil))
    }

    @MainActor
    func testNativeLayerFollowsTheRasterClampsAndHoldsTheLastImageOnMiss() throws {
        let bounds = CGRect(x: 0, y: 0, width: 720, height: 450)
        let center = try request(1, 60)
        let rect = try XCTUnwrap(ScenePreviewLayer.frame(for: center, imageSize: CGSize(width: 320, height: 180),
                                                        in: bounds, flipped: false, scale: 2))
        XCTAssertEqual(rect, CGRect(x: 288, y: 65, width: 144, height: 81))
        let flipped = try XCTUnwrap(ScenePreviewLayer.frame(for: center, imageSize: CGSize(width: 320, height: 180),
                                                           in: bounds, flipped: true, scale: 2))
        XCTAssertEqual(flipped.minY, 304)
        for x in [0, 1152] {
            let edge = try request(2, 65, x: x)
            let fitted = try XCTUnwrap(ScenePreviewLayer.frame(for: edge, imageSize: CGSize(width: 120, height: 180),
                                                              in: bounds, flipped: false, scale: 2))
            XCTAssertTrue(bounds.contains(fitted))
            XCTAssertEqual(fitted.width / fitted.height, 2.0 / 3.0, accuracy: 0.01)
            XCTAssertEqual(fitted.minY, rect.minY)
        }
        let preview = ScenePreviewLayer()
        let first = try image(), second = try image()
        let moved = try request(2, 90, x: 900)
        preview.update(center, image: first, in: bounds, flipped: false, scale: 2)
        XCTAssertEqual(preview.container.frame, rect)
        preview.update(moved, image: nil, in: bounds, flipped: false, scale: 2)
        XCTAssertTrue(preview.image === first)
        XCTAssertFalse(preview.container.isHidden)
        XCTAssertGreaterThan(preview.container.frame.minX, rect.minX)
        XCTAssertNil(preview.container.animationKeys())
        preview.update(moved, image: second, in: bounds, flipped: false, scale: 2)
        XCTAssertTrue(preview.image === second)
        XCTAssertEqual(preview.container.sublayers?.count, 1)
        preview.update(nil, image: nil, in: bounds, flipped: false, scale: 2)
        XCTAssertTrue(preview.container.isHidden)
        XCTAssertNil(preview.image)
        XCTAssertNil(preview.container.sublayers?.first?.contents)
    }

    func testStationary202UsesMillisecondsFirstAndOnlyOneRetry() throws {
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/stream"))
        func miss(_ headers: [String: String]) throws -> PreviewMiss {
            .http(try XCTUnwrap(HTTPURLResponse(url: proxy, statusCode: 202, httpVersion: nil, headerFields: headers)))
        }
        let reason = try miss(["X-Fastio-Preview-Reason": "index-pending", "X-Fastio-Retry-Ms": "350",
                               "Retry-After": "1"])
        XCTAssertEqual(reason, .pending(.indexPending, 0.35))
        XCTAssertEqual(try miss(["X-Fastio-Retry-Ms": "invalid", "Retry-After": "2"]).retryDelay, 2)
        XCTAssertEqual(try miss(["X-Fastio-Preview-Reason": "cooldown", "X-Fastio-Retry-Ms": "5000"]), .cooldown(5))
        XCTAssertEqual(try miss(["X-Fastio-Retry-Ms": "0"]).retryDelay, 0.08)
        XCTAssertEqual(try miss([:]), .busy)
        var hover = SceneHover()
        let a = try request(1, 10.1), b = try request(2, 10.3)
        XCTAssertTrue(hover.replace(with: a, at: 0))
        XCTAssertEqual(hover.admit(a, ready: true, at: 0), .start)
        XCTAssertTrue(hover.miss(a, reason: reason, at: 0.1))
        XCTAssertTrue(hover.replace(with: b, at: 0.25, sameCue: true))
        guard case .delay(let seconds) = hover.admit(b, ready: true, at: 0.25) else {
            return XCTFail("same-cue movement reset the helper deadline")
        }
        XCTAssertEqual(seconds, 0.2, accuracy: 0.0001)
        XCTAssertEqual(hover.admit(b, ready: true, at: 0.451), .start)
        XCTAssertFalse(hover.miss(b, reason: reason, at: 0.5))
        XCTAssertEqual(hover.admit(b, ready: true, at: 10), .ignore)
        XCTAssertEqual(hover.retries, 1)
    }

    func testOnlyOwnedLoopbackLoadDisablesReconnectAndKeepsRedirectGuard() {
        let policy = EmbeddedPlaybackMemory(sizeBytes: nil, durationSeconds: nil)
        let proxy = "http://127.0.0.1:43817/stream"
        let options = "reconnect=0,reconnect_streamed=0,max_redirects=0"
        XCTAssertEqual(EmbeddedMPV.streamLavfOptions(url: proxy, proxyMemory: policy), options)
        XCTAssertNil(EmbeddedMPV.streamLavfOptions(url: proxy, proxyMemory: nil))
        let load = EmbeddedMPV.loadCommand(url: proxy, start: 17.25, proxyMemory: policy, supplyBps: nil)
        XCTAssertEqual(load.last, "start=17.250,cache=yes,cache-secs=10,stream-lavf-o=\"\(options)\"")
        for direct in ["https://example.test/movie.mp4", "http://127.0.0.1.example:43817/stream",
                       "http://127.0.0.1:43817/other", "http://localhost:43817/stream", proxy + "?file=1",
                       "http://name@127.0.0.1:43817/stream", "file:///movie.mkv"] {
            XCTAssertNil(EmbeddedMPV.streamLavfOptions(url: direct, proxyMemory: policy))
            XCTAssertEqual(EmbeddedMPV.loadCommand(url: direct, start: 0, proxyMemory: policy, supplyBps: nil),
                           ["loadfile", direct, "replace"])
        }
    }

    // The existing 16x16 synthetic AVC keyframe in the helper's two actual
    // envelopes. Both are self-contained and require no files or network.
    private static let mkv = """
        GkXfo6NChoEBQveBAULygQRC84EIQoKIbWF0cm9za2FCh4EEQoWBAhhTgGcB/////////xVJqWbJv4Q9lL46Ktexgw9CQE2A
        jExhdmY2My4xLjEwMldBjExhdmY2My4xLjEwMnOkkNqD12nB2TYtfrbb6uJIk3lEiYhAVMAAAAAAABZUrmtAlr+EdCcJBq4B
        AAAAAAAAh9eBAXPFiBK3iRA8uZcPnIEAIrWcg3VuZIiBAIaPVl9NUEVHNC9JU08vQVZDg4EBI+ODhAT3kNXgkLCBELqBEJqB
        AlWwhFW5gQFV7oEA7AEAAAAAAAACAABjoqwBZAAK/+EAF2dkAAqssj2AiAAAAwAIAAADAMR4kTJAAQAGaOvDyyLA/fj4AB9D
        tnX/54EAoxAAABaBAACAAAAADmWIhAS//vet34FNwys9
        """
    private static let mp4 = """
        AAAAHGZ0eXBpc29tAAACAGlzb21pc28ybXA0MQAAAmJtb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAAD6AABAAABAAAA
        AAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAC
        AAAB7nRyYWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAAD6AAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAA
        AAEAAAAAAAAAAAAAAAAAAEAAAAAAEAAAABAAAAAAAYptZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAAAPoAAAD6FXEAAAAAAAk
        aGRscgAAAAAAAAAAdmlkZQAAAAAAAAAAAAAAAAAAAAAAAAE+bWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAc
        ZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAA/nN0YmwAAACac3RzZAAAAAAAAAABAAAAimF2YzEAAAAAAAAAAQAAAAAAAAAA
        AAAAAAAAAAAAEAAQAEgAAABIAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAY//8AAAA0YXZjQwFk
        AAr/4QAXZ2QACqyyPYCIAAADAAgAAAMAxHiRMkABAAZo68PLIsD9+PgAAAAAGHN0dHMAAAAAAAAAAQAAAAEAAAPoAAAAHHN0
        c2MAAAAAAAAAAQAAAAEAAAABAAAAAQAAABRzdGNvAAAAAAAAAAEAAAKGAAAAFHN0c3oAAAAAAAAAEgAAAAEAAAAabWRhdAAA
        AA5liIQEv/73rd+BTcMrPQ==
        """

    func testDecoderAcceptsBothEnvelopesAndRejectsTruncationOrWrongHints() throws {
        let decoder = SceneFrameDecoder()
        let mkv = try XCTUnwrap(Data(base64Encoded: Self.mkv, options: .ignoreUnknownCharacters))
        let mp4 = try XCTUnwrap(Data(base64Encoded: Self.mp4, options: .ignoreUnknownCharacters))
        for (body, kind) in [(mkv, "mkv"), (mp4, "mp4"), (mkv, "mkv")] {
            for _ in 0..<3 {
                let image = try XCTUnwrap(decoder.decode(body, container: kind))
                XCTAssertEqual(image.width, 180)
                XCTAssertEqual(image.height, 180)
                XCTAssertEqual(image.bytesPerRow, 1280)
            }
            XCTAssertNil(decoder.decode(body.prefix(20)))
            XCTAssertNil(decoder.decode(body, container: kind == "mkv" ? "mp4" : "mkv"))
        }
        decoder.close()
        XCTAssertNotNil(decoder.decode(mp4))
    }

    func testTwoAdmittedNetworkRepliesRemainIndependentlyOwnedAndCloseInvalidatesBoth() async throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8800/stream"))
        let body = try XCTUnwrap(Data(base64Encoded: Self.mp4, options: .ignoreUnknownCharacters))
        for close in [false, true] {
            let held = [AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream()]
            let ready = expectation(description: "overlapping HTTP requests")
            ready.expectedFulfillmentCount = 2
            let worker = ScenePreview { request in
                guard let url = request.url, let start = Double(url.lastPathComponent).map({ Int($0) }) else {
                    throw URLError(.badURL)
                }
                ready.fulfill()
                for await _ in held[start == 5 ? 0 : 1].stream { break }
                let headers = ["X-Fastio-Preview": "network", "X-Fastio-Container": "mp4", "X-Fastio-Codec": "avc1",
                               "X-Fastio-Cue-Start": String(start), "X-Fastio-Cue-End": String(start + 1)]
                guard let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
                else { throw URLError(.badServerResponse) }
                return (body, http)
            }
            let a = try request(1, 5.25), b = try request(2, 20.25)
            let one = Task { try await worker.picture(a, input: .proxy(url), sheet: nil, network: true) }
            let two = Task { try await worker.picture(b, input: .proxy(url), sheet: nil, network: true) }
            await fulfillment(of: [ready], timeout: 2)
            if close { await worker.close() }
            held.forEach { $0.continuation.finish() }
            let first = try await one.value, second = try await two.value
            if close {
                XCTAssertNil(first)
                XCTAssertNil(second)
            } else {
                XCTAssertEqual(first?.cue, 5..<6)
                XCTAssertEqual(second?.cue, 20..<21)
                XCTAssertEqual(first?.bytes, SceneFrameDecoder.outputCapacity)
                let fileBytes = await worker.cachedBytes()
                XCTAssertEqual(fileBytes, 0)
                await worker.close()
            }
        }
    }

    // MARK: Media engine thumbnails

    private func hardware(_ engine: FakeEngine, wait: @escaping HardwareSceneDecoder.Wait = { _ in
        try await Task.sleep(for: .seconds(3600))
    }) -> HardwareSceneDecoder {
        HardwareSceneDecoder(wait: wait, makeSession: { _, width, height in engine.open(width, height) })
    }

    /// The same picture as StillMovie, as a decoder would hand it over.
    private func surface(_ width: Int = 320, _ height: Int = 180) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let red: UInt32 = 0xffc0_3020, blue: UInt32 = 0xff20_40c0
        for y in 0..<height {
            for x in 0..<width {
                base.storeBytes(of: x < width / 2 ? red : blue, toByteOffset: y * stride + x * 4, as: UInt32.self)
            }
        }
        return buffer
    }

    private func assertRedThenBlue(_ image: CGImage, _ label: String, line: UInt = #line) throws {
        XCTAssertEqual([image.width, image.height, image.bytesPerRow], [320, 180, 1280], label, line: line)
        let copied = try XCTUnwrap(image.dataProvider?.data, label, line: line)
        let pixels = copied as Data
        for (x, expected) in [(40, [192, 48, 32]), (280, [32, 64, 192])] {
            let at = 90 * image.bytesPerRow + x * 4
            let found = [pixels[at + 2], pixels[at + 1], pixels[at]]
            for (value, wanted) in zip(found, expected) {
                XCTAssertEqual(Double(value), Double(wanted), accuracy: 6, "\(label) \(x) \(found)", line: line)
            }
        }
    }

    func testMovieParserYieldsTheExactRecordAndPictureForEverySampleEntry() throws {
        // Rebuilding the helper's real packet proves the writer used below.
        let real = try XCTUnwrap(Data(base64Encoded: Self.mp4, options: .ignoreUnknownCharacters))
        let small = try XCTUnwrap(SceneMovieSample(real))
        XCTAssertEqual([small.format.width, small.format.height, small.payload.count], [16, 16, 18])
        XCTAssertTrue(small.format.fitsThumbnail)
        let rebuilt = StillMovie(entry: "avc1", record: "avcC", codec: kCMVideoCodecType_H264,
                                 config: small.format.config, sample: small.payload, width: 16, height: 16)
        XCTAssertEqual(rebuilt.packet, real)

        for entry in ["avc1", "avc3", "hvc1", "hev1"] {
            var still = entry.hasPrefix("avc") ? StillMovie.avc : StillMovie.hevc
            still.entry = entry
            let sample = try XCTUnwrap(SceneMovieSample(still.packet), entry)
            XCTAssertEqual(sample.format.codec, still.codec, entry)
            XCTAssertEqual([sample.format.width, sample.format.height, sample.format.lengthSize], [640, 360, 4], entry)
            XCTAssertEqual(sample.format.config, still.config, entry)
            XCTAssertEqual(sample.payload, still.sample, entry)
            XCTAssertFalse(sample.format.fitsThumbnail, entry)
            let headers = sample.format.parameterSets.map { sample.format.config[$0.lowerBound] }
            let expected: [UInt8] = entry.hasPrefix("avc") ? [0x67, 0x68] : [0x40, 0x42, 0x44]
            XCTAssertEqual(headers, expected, entry)
            // A packet can be a slice of a larger reply.
            let shifted = (Data(repeating: 7, count: 5) + still.packet).dropFirst(5)
            XCTAssertEqual(SceneMovieSample(shifted), sample, entry)
        }
    }

    func testMovieParserDeclinesEveryTruncationAndDamagedBox() throws {
        XCTAssertNil(SceneMovieSample(Data()))
        for still in [StillMovie.avc, .hevc] {
            let movie = still.packet
            XCTAssertNotNil(SceneMovieSample(movie))
            for length in 0..<movie.count {
                XCTAssertNil(SceneMovieSample(movie.prefix(length)), "\(still.entry) cut at \(length)")
            }
            // One damaged byte can leave a readable movie, but it can never
            // move the picture or make any later step read past the end.
            for offset in movie.indices {
                for value: UInt8 in [0, 1, 0x7f, 0xff] {
                    var damaged = movie
                    damaged[offset] = value
                    guard let sample = SceneMovieSample(damaged) else { continue }
                    XCTAssertEqual(sample.payload.count, still.sample.count, "\(still.entry) \(value) at \(offset)")
                    _ = sample.format.videoDescription()
                }
            }
            for kind in ["ftyp", "moov", "trak", "mdia", "minf", "stbl", "stsd", "stsz", "stco",
                         still.entry, still.record, "mdat"] {
                let name = try XCTUnwrap(movie.range(of: Data(kind.utf8)), kind).lowerBound
                for size in [0, 1, 7, 9, 0x7fff_ffff, 0xffff_ffff] {
                    var damaged = movie
                    damaged.replaceSubrange((name - 4)..<name, with: words(size))
                    XCTAssertNil(SceneMovieSample(damaged), "\(kind) with size \(size)")
                }
            }
            XCTAssertNil(SceneMovieSample(movie + box("mdat", still.sample)), "two pictures")
            XCTAssertNil(SceneMovieSample(movie + Data([0, 0, 0])), "trailing bytes")
            XCTAssertNil(SceneMovieSample(movie.dropFirst(28)), "no ftyp")
            var changed = still
            changed.config = Data()
            XCTAssertNil(SceneMovieSample(changed.packet), "empty record")
            changed = still
            changed.sample = Data()
            XCTAssertNil(SceneMovieSample(changed.packet), "empty picture")
            changed = still
            changed.sample[3] &+= 1
            XCTAssertNil(SceneMovieSample(changed.packet), "unit longer than the picture")
        }
    }

    func testMovieParserLeavesUnsupportedPicturesToTheSoftwareDecoder() throws {
        let mkv = try XCTUnwrap(Data(base64Encoded: Self.mkv, options: .ignoreUnknownCharacters))
        XCTAssertNil(SceneMovieSample(mkv))
        let avc = StillMovie.avc, hevc = StillMovie.hevc
        func accepts(_ still: StillMovie, _ change: (inout StillMovie) -> Void) -> Bool {
            var changed = still
            change(&changed)
            return SceneMovieSample(changed.packet) != nil
        }
        for (entry, record) in [("av01", "av1C"), ("vp09", "vpcC"), ("mp4v", "esds"), ("dvh1", "hvcC"),
                                ("avc1", "hvcC"), ("hvc1", "avcC")] {
            XCTAssertFalse(accepts(avc) { $0.entry = entry; $0.record = record }, "\(entry) \(record)")
            XCTAssertFalse(accepts(hevc) { $0.entry = entry; $0.record = record }, "\(entry) \(record)")
        }
        XCTAssertFalse(accepts(avc) { $0.extra = box("pasp", words(4, 3)) })
        XCTAssertFalse(accepts(avc) { $0.width = 4098 })
        XCTAssertFalse(accepts(avc) { $0.height = 0 })
        // High 10, High 4:2:2 and High 4:4:4 Predictive.
        for profile: UInt8 in [110, 122, 244] { XCTAssertFalse(accepts(avc) { $0.config[1] = profile }) }
        // HEVC range extensions, 4:2:2 chroma and 12-bit luma.
        XCTAssertFalse(accepts(hevc) { $0.config[1] = 4 })
        XCTAssertFalse(accepts(hevc) { $0.config[16] = 0xfe })
        XCTAssertFalse(accepts(hevc) { $0.config[17] = 0xfc })
        // Main 10 is worth a try. A refusal there still reaches FFmpeg.
        XCTAssertTrue(accepts(hevc) { $0.config[1] = 2; $0.config[17] = 0xfa; $0.config[18] = 0xfa })

        // Open-GOP movies start on ordinary intra slices. A predicted slice
        // needs a picture that is not in the packet.
        let predicted = StillMovie.unit([0x41, 0x9a, 0x02])
        XCTAssertTrue(accepts(avc) { $0.sample[4] = 0x41 })
        XCTAssertFalse(accepts(avc) { $0.sample = predicted })
        XCTAssertFalse(accepts(avc) { $0.sample += predicted })
        XCTAssertTrue(accepts(hevc) { $0.sample[4] = 21 << 1 })
        XCTAssertFalse(accepts(hevc) { $0.sample[4] = 1 << 1 })
        XCTAssertFalse(accepts(hevc) { $0.sample += StillMovie.unit([1 << 1, 1, 0]) })
        // End markers and Dolby Vision metadata do not change the picture.
        XCTAssertTrue(accepts(avc) { $0.sample += StillMovie.unit([10]) })
        XCTAssertTrue(accepts(hevc) { $0.sample += StillMovie.unit([62 << 1, 1, 5, 5]) })
        XCTAssertFalse(accepts(avc) { $0.sample = StillMovie.unit([9, 0xf0]) }, "no slice")

        // A session only knows the record, so other sets must not be ignored.
        for still in [avc, hevc] {
            let format = try XCTUnwrap(SceneMovieSample(still.packet)).format
            for set in format.parameterSets {
                var unit = [UInt8](format.config[set])
                XCTAssertTrue(accepts(still) { $0.sample = StillMovie.unit(unit) + $0.sample })
                unit[unit.count - 1] ^= 1
                XCTAssertFalse(accepts(still) { $0.sample = StillMovie.unit(unit) + $0.sample })
            }
        }
    }

    func testVideoDescriptionCarriesTheRecordAndRejectsADisagreeingEntry() throws {
        for still in [StillMovie.avc, .hevc] {
            let format = try XCTUnwrap(SceneMovieSample(still.packet)).format
            let description = try XCTUnwrap(format.videoDescription())
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), still.codec)
            let size = CMVideoFormatDescriptionGetDimensions(description)
            XCTAssertEqual([size.width, size.height], [640, 360])
            let atoms = CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            XCTAssertEqual((atoms as? [String: Any])?[still.record] as? Data, still.config)
            let matrix = CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix)
            XCTAssertEqual(matrix as? String, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)
            var other = still
            other.width = 656
            XCTAssertNil(try XCTUnwrap(SceneMovieSample(other.packet)).format.videoDescription())
        }
    }

    func testHardwareSessionIsReusedUntilTheFormatSignatureChanges() throws {
        let engine = FakeEngine(surface: try surface())
        let decoder = hardware(engine)
        let avc = StillMovie.avc, hevc = StillMovie.hevc
        XCTAssertFalse(decoder.holdsSession)
        for _ in 0..<3 {
            let image = try XCTUnwrap(decoder.decode(avc.packet))
            try assertRedThenBlue(image, "reused")
        }
        XCTAssertEqual(engine.opened, [[320, 180]])
        XCTAssertEqual(engine.decoded, [avc.sample, avc.sample, avc.sample])
        XCTAssertEqual(engine.closed, 0)
        XCTAssertNotNil(decoder.decode(hevc.packet))
        XCTAssertEqual(engine.opened.count, 2)
        XCTAssertEqual(engine.closed, 1)
        XCTAssertEqual(engine.decoded.last, hevc.sample)
        // The same codec and size with another record is another signature.
        var level = avc
        level.config[3] = 0x20
        for (still, sessions) in [(avc, 3), (level, 4), (level, 4), (avc, 5)] {
            XCTAssertNotNil(decoder.decode(still.packet))
            XCTAssertEqual(engine.opened.count, sessions)
            XCTAssertEqual(engine.closed, sessions - 1)
        }
        XCTAssertNil(decoder.decode(Data(avc.packet.dropLast())))
        XCTAssertTrue(decoder.holdsSession)
        XCTAssertEqual(engine.opened.count, 5)
    }

    func testHardwareRefusalFallsBackToTheSoftwareDecoderWithoutAMiss() throws {
        let mkv = try XCTUnwrap(Data(base64Encoded: Self.mkv, options: .ignoreUnknownCharacters))
        let small = try XCTUnwrap(Data(base64Encoded: Self.mp4, options: .ignoreUnknownCharacters))
        // No session at all, and a session whose decode fails.
        for available in [false, true] {
            let engine = FakeEngine(available: available)
            let decoder = SceneFrameDecoder(hardware: hardware(engine))
            for still in [StillMovie.avc, .avc, .hevc, .hevc, .avc] {
                let image = try XCTUnwrap(decoder.decode(still.packet, container: "mp4"), still.entry)
                try assertRedThenBlue(image, "\(still.entry) after a refusal")
            }
            // One attempt for each format, then straight to FFmpeg.
            XCTAssertEqual(engine.opened.count, 2)
            XCTAssertEqual(engine.decoded.count, available ? 2 : 0)
            XCTAssertEqual(engine.closed, available ? 2 : 0)
            // Neither Matroska nor a ready-made thumbnail is ever offered.
            XCTAssertNotNil(decoder.decode(mkv, container: "mkv"))
            XCTAssertNotNil(decoder.decode(small, container: "mp4"))
            XCTAssertEqual(engine.opened.count, 2)
            // A released decoder may try the media engine again.
            decoder.close()
            XCTAssertNotNil(decoder.decode(StillMovie.avc.packet))
            XCTAssertEqual(engine.opened.count, 3)
        }
    }

    func testIdleLimitResetAndCloseReleaseTheHardwareSession() async throws {
        let picture = StillMovie.avc.packet
        let armed = expectation(description: "idle timer armed")
        let released = expectation(description: "idle session released")
        let gate = AsyncStream<Void>.makeStream()
        let engine = FakeEngine(surface: try surface(), onClose: { released.fulfill() })
        let idle = hardware(engine, wait: { limit in
            XCTAssertEqual(limit, .seconds(10))
            armed.fulfill()
            for await _ in gate.stream {}
        })
        XCTAssertNotNil(idle.decode(picture))
        await fulfillment(of: [armed], timeout: 2)
        XCTAssertTrue(idle.holdsSession)
        XCTAssertEqual(engine.closed, 0)
        gate.continuation.finish()
        await fulfillment(of: [released], timeout: 2)
        XCTAssertFalse(idle.holdsSession)
        XCTAssertEqual(engine.closed, 1)

        let second = FakeEngine(surface: try surface())
        let held = hardware(second)
        XCTAssertNotNil(held.decode(picture))
        held.reset()
        XCTAssertFalse(held.holdsSession)
        held.reset()
        XCTAssertEqual(second.closed, 1)
        // Closing the frame decoder is what a session teardown does.
        let frames = SceneFrameDecoder(hardware: held)
        XCTAssertNotNil(frames.decode(picture))
        XCTAssertTrue(held.holdsSession)
        frames.close()
        XCTAssertFalse(held.holdsSession)
        XCTAssertEqual([second.opened.count, second.closed], [2, 2])
    }

    func testDecodeBeforeTheIdleLimitKeepsTheHardwareSession() async throws {
        let engine = FakeEngine(surface: try surface())
        let replaced = expectation(description: "first timer replaced")
        replaced.assertForOverFulfill = false
        // This timer reports its end even when it was cancelled, which is
        // what a timer does when it runs out just as a new picture arrives.
        let decoder = hardware(engine, wait: { _ in
            try? await Task.sleep(for: .seconds(3600))
            replaced.fulfill()
        })
        XCTAssertNotNil(decoder.decode(StillMovie.avc.packet))
        XCTAssertNotNil(decoder.decode(StillMovie.avc.packet))
        await fulfillment(of: [replaced], timeout: 2)
        for _ in 0..<100 { await Task.yield() }
        XCTAssertTrue(decoder.holdsSession)
        XCTAssertEqual([engine.opened.count, engine.closed], [1, 0])
        decoder.reset()
    }

    func testHardwarePictureMatchesTheSoftwareSizeStrideAndColours() throws {
        // The media engine normally scales. A larger surface is scaled here.
        for source in [try surface(), try surface(640, 360)] {
            let image = try XCTUnwrap(HardwareSceneDecoder.image(source, width: 320, height: 180))
            try assertRedThenBlue(image, "\(CVPixelBufferGetWidth(source)) wide")
        }
        let sizes: [(CGSize, [Int])] = [
            (CGSize(width: 1920, height: 1080), [320, 180]), (CGSize(width: 3840, height: 1600), [320, 132]),
            (CGSize(width: 1080, height: 1920), [100, 180]), (CGSize(width: 720, height: 540), [240, 180]),
            (CGSize(width: 4096, height: 2), [320, 2])
        ]
        for (shown, expected) in sizes {
            let size = try XCTUnwrap(HardwareSceneDecoder.fit(shown))
            XCTAssertEqual([size.width, size.height], expected)
        }
        XCTAssertNil(HardwareSceneDecoder.fit(.zero))
    }

    // Runs on the media engine where there is one and on FFmpeg elsewhere.
    // Nobody hovering a timeline may be able to tell which it was.
    func testDefaultDecoderShowsTheSamePictureWithOrWithoutAMediaEngine() throws {
        let decoder = SceneFrameDecoder()
        for still in [StillMovie.avc, .avc, .hevc, .hevc, .avc] {
            let image = try XCTUnwrap(decoder.decode(still.packet, container: "mp4"), still.entry)
            try assertRedThenBlue(image, still.entry)
        }
        decoder.close()
    }

    // MARK: Warm seeks

    private func cue(_ start: Double, generation: UInt64 = 0, rendition: UUID? = nil) -> SceneReadScheduler.Key {
        SceneReadScheduler.Key(generation: generation, rendition: rendition, start: start)
    }

    private func assertWaits(_ step: SceneWarmDwell.Step, _ expected: Double, line: UInt = #line) {
        guard case .wait(let seconds) = step else { return XCTFail("\(step) is not a wait", line: line) }
        XCTAssertEqual(seconds, expected, accuracy: 0.000001, line: line)
    }

    func testWarmDwellSendsOnceAfterTheThresholdWithAHealthyReserve() {
        XCTAssertEqual(SceneWarmDwell.threshold, 0.22)
        XCTAssertEqual(SceneWarmDwell.minimumReserve, 8)
        let key = cue(60)
        var dwell = SceneWarmDwell()
        assertWaits(dwell.step(on: key, resolved: key, reserve: 8, seeking: false, at: 10), 0.22)
        assertWaits(dwell.step(on: key, resolved: key, reserve: 8, seeking: false, at: 10.2), 0.02)
        XCTAssertEqual(dwell.step(on: key, resolved: key, reserve: 8, seeking: false, at: 10.221), .send(key))
        for now in [10.222, 10.5, 11, 500] {
            XCTAssertEqual(dwell.step(on: key, resolved: key, reserve: 30, seeking: false, at: now), .idle)
        }

        // The thumbnail outlasts the dwell. Its completion sends at once.
        var loading = SceneWarmDwell()
        assertWaits(loading.step(on: key, resolved: nil, reserve: 9, seeking: false, at: 20), 0.22)
        XCTAssertEqual(loading.step(on: key, resolved: nil, reserve: 9, seeking: false, at: 20.3), .hold)
        XCTAssertEqual(loading.step(on: key, resolved: key, reserve: 9, seeking: false, at: 20.6), .send(key))
        XCTAssertEqual(loading.step(on: key, resolved: nil, reserve: 9, seeking: false, at: 20.7), .idle)
    }

    func testWarmDwellRestartsAfterLowReserveSeekMoveAndLeave() {
        let here = cue(60), there = cue(64)
        var dwell = SceneWarmDwell()
        var now = 10.0
        func rest(_ dwell: inout SceneWarmDwell) {
            dwell.cancel()
            now += 1
            assertWaits(dwell.step(on: here, resolved: here, reserve: 9, seeking: false, at: now), 0.22)
            now += 0.2
        }
        for reserve in [7.999, 0, -1, Double.nan] {
            rest(&dwell)
            XCTAssertEqual(dwell.step(on: here, resolved: here, reserve: reserve, seeking: false, at: now), .idle)
            now += 0.1
            assertWaits(dwell.step(on: here, resolved: here, reserve: 8, seeking: false, at: now), 0.22)
        }
        rest(&dwell)
        XCTAssertEqual(dwell.step(on: here, resolved: here, reserve: 30, seeking: true, at: now + 5), .idle)
        now += 6
        rest(&dwell)
        assertWaits(dwell.step(on: there, resolved: there, reserve: 9, seeking: false, at: now), 0.22)
        now += 0.2
        assertWaits(dwell.step(on: here, resolved: here, reserve: 9, seeking: false, at: now), 0.22)
        dwell.cancel()
        now += 5
        assertWaits(dwell.step(on: here, resolved: here, reserve: 9, seeking: false, at: now), 0.22)
        // None of the interruptions spent the cue's one request.
        XCTAssertEqual(dwell.step(on: here, resolved: here, reserve: 9, seeking: false, at: now + 0.221), .send(here))
    }

    func testWarmDwellNeverRepeatsAGenerationRenditionAndCue() {
        let small = UUID(), key = cue(60)
        var dwell = SceneWarmDwell()
        var now = 0.0
        func linger(on hovered: SceneReadScheduler.Key, resolved: SceneReadScheduler.Key) -> [SceneWarmDwell.Step] {
            dwell.cancel()
            now += 10
            _ = dwell.step(on: hovered, resolved: resolved, reserve: 9, seeking: false, at: now)
            return [0.25, 0.5, 9].map {
                dwell.step(on: hovered, resolved: resolved, reserve: 9, seeking: false, at: now + $0)
            }
        }
        XCTAssertEqual(linger(on: key, resolved: key), [.send(key), .idle, .idle])
        XCTAssertEqual(linger(on: key, resolved: key), [.idle, .idle, .idle])
        // Before the index arrives, positions inside one cue differ.
        for position in [60.5, 61.25, 63] {
            XCTAssertEqual(linger(on: cue(position), resolved: key), [.idle, .idle, .idle])
        }
        for other in [cue(64), cue(60, rendition: small), cue(60, generation: 1)] {
            XCTAssertEqual(linger(on: other, resolved: other), [.send(other), .idle, .idle])
            XCTAssertEqual(linger(on: other, resolved: other), [.idle, .idle, .idle])
        }
    }

    func testWarmCueComesFromTheIndexOrAFinishedPicture() throws {
        var pool = SceneReadScheduler()
        let target = try request(1, 4.5)
        let bare = pool.key(for: target, rendition: nil)
        XCTAssertEqual(bare.start, 4.5)
        XCTAssertNil(pool.resolved(bare, at: 4.5))
        pool.images.insert(.init(try image(), source: "network", cue: 4..<6), at: 4.5, rendition: nil)
        XCTAssertEqual(pool.resolved(bare, at: 4.5), cue(4))
        XCTAssertNil(pool.resolved(bare, at: 6))
        pool.plan = SceneTimeline(times: [0, 2, 4.25, 6, 8], duration: 10, small: false)
        XCTAssertEqual(pool.resolved(bare, at: 4.5), cue(4.25))
        XCTAssertEqual(pool.resolved(bare, at: 6), cue(6))
        // A small rendition is cut in other places and has its own index.
        let token = UUID()
        let small = pool.key(for: target, rendition: token)
        XCTAssertNil(pool.resolved(small, at: 4.5))
        pool.plan = SceneTimeline(times: [0, 3, 6], duration: 10, small: true)
        XCTAssertEqual(pool.resolved(small, at: 4.5), cue(3, rendition: token))
        pool.cancelAll(.source)
        XCTAssertNil(pool.resolved(bare, at: 4.5))
        pool.plan = SceneTimeline(times: [0, 2, 4, 6, 8], duration: 10, small: false)
        XCTAssertEqual(pool.resolved(bare, at: 4.5), cue(4, generation: 1))
    }

    func testWarmRequestFollowsTheHelperContract() async throws {
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:8800/stream"))
        let replies: [(Int, [String: String])] = [
            (200, ["X-Fastio-Preview": "cache", "X-Fastio-Warm-Bytes": "3145728"]),
            (200, ["X-Fastio-Preview": "network", "X-Fastio-Warm-Bytes": "0"]),
            (200, ["X-Fastio-Preview": "cache"]),
            (202, ["X-Fastio-Preview-Reason": "reserve-low", "X-Fastio-Retry-Ms": "350"]),
            (204, [:]), (503, ["Retry-After": "1"])
        ]
        let log = RequestLog()
        let worker = ScenePreview { request in
            guard let url = request.url else { throw URLError(.badURL) }
            let index = log.add(url) - 1
            guard replies.indices.contains(index),
                  let http = HTTPURLResponse(url: url, statusCode: replies[index].0, httpVersion: nil,
                                             headerFields: replies[index].1)
            else { throw URLError(.badServerResponse) }
            return (Data([1, 2, 3]), http)
        }
        for expected in [3_145_728, 0, nil, nil, nil, nil] as [Int?] {
            let bytes = await worker.warm(proxy, at: 12.5)
            XCTAssertEqual(bytes, expected)
        }
        let url = "http://127.0.0.1:8800/scene-preview/interactive/12.5?warm=1"
        XCTAssertEqual(log.all, Array(repeating: url, count: replies.count))

        // Never the movie itself, another host, or a worker that has closed.
        for other in ["https://example.test/movie.mkv", "http://localhost:8800/stream", "file:///movie.mkv"] {
            let address = try XCTUnwrap(URL(string: other))
            let bytes = await worker.warm(address, at: 12.5)
            XCTAssertNil(bytes, other)
        }
        await worker.close()
        let late = await worker.warm(proxy, at: 12.5)
        XCTAssertNil(late)
        XCTAssertEqual(log.all.count, replies.count)
    }

    func testThumbnailRequestCarriesTheWarmFlagOnlyForThePlayingFile() async throws {
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:8800/stream"))
        let body = try XCTUnwrap(Data(base64Encoded: Self.mp4, options: .ignoreUnknownCharacters))
        let token = UUID(), log = RequestLog()
        let worker = ScenePreview { request in
            guard let url = request.url else { throw URLError(.badURL) }
            _ = log.add(url)
            let source = url.path.contains("/lite-") ? "lite" : "network"
            let headers = ["X-Fastio-Preview": source, "X-Fastio-Container": "mp4", "X-Fastio-Cue-Start": "5",
                           "X-Fastio-Cue-End": "6", "X-Fastio-Warm-Bytes": "1024"]
            guard let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
            else { throw URLError(.badServerResponse) }
            return (body, http)
        }
        let input = ScenePreview.Input.proxy(proxy)
        let plain = try await worker.picture(try request(1, 5.25), input: input, sheet: nil, network: true)
        let warm = try await worker.picture(try request(2, 5.25), input: input, sheet: nil, network: true, warm: true)
        let small = try await worker.picture(try request(3, 5.25), input: input, sheet: nil, network: true,
                                             token: token, warm: true)
        for picture in [plain, warm, small] { XCTAssertEqual(picture?.cue, 5..<6) }
        XCTAssertEqual(log.all, [
            "http://127.0.0.1:8800/scene-preview/interactive/5.25",
            "http://127.0.0.1:8800/scene-preview/interactive/5.25?warm=1",
            "http://127.0.0.1:8800/scene-preview/lite-\(token.uuidString)/5.25"
        ])
        await worker.close()
    }
}
