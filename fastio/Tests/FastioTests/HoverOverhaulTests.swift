import CoreGraphics
import Foundation
import QuartzCore
import XCTest
@testable import Fastio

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
}
