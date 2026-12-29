import CoreGraphics
import Foundation
import XCTest
@testable import Fastio

/// All HTTP replies are supplied in memory. No helper, player socket,
/// fixture movie, installed font, or timing-dependent sleeps are required.
final class HoverAndSubtitleParityTests: XCTestCase {
    private func request(_ id: Int, _ time: Double, width: Int = 160, height: Int = 90) throws -> ScenePreviewRequest {
        try XCTUnwrap(ScenePreviewRequest("\(id)|\(time)|\(width)|\(height)"))
    }

    func testBurstsKeepOneDrainAndSealEachButtonPosition() throws {
        var buffer = EmbeddedPointerBuffer()
        let queued = try XCTUnwrap(buffer.offer(.init(x: 0, y: 0)))
        XCTAssertNil(buffer.offer(region: "inside"))
        for i in 1...500 {
            XCTAssertNil(buffer.offer(.init(x: i, y: 2 * i)))
            XCTAssertNil(buffer.offer()) // Activity shares the same drain.
        }
        XCTAssertEqual(buffer.coalescedMoves, 500)
        XCTAssertEqual(buffer.coalescedActivity, 499)
        XCTAssertNil(buffer.offer(region: "button"))
        let press = try XCTUnwrap(buffer.flush())
        XCTAssertEqual(press.region, "button")
        XCTAssertEqual(press.position, .init(x: 500, y: 1000))
        XCTAssertTrue(press.activity)

        let drag = try XCTUnwrap(buffer.offer(.init(x: 400, y: 50)))
        XCTAssertNil(buffer.drain(queued), "A delayed move from before the press must not steal the drag")
        XCTAssertNil(buffer.offer(.init(x: 70, y: 51)))
        let release = try XCTUnwrap(buffer.flush())
        XCTAssertEqual(release.position, .init(x: 70, y: 51))
        XCTAssertFalse(release.activity)
        let after = try XCTUnwrap(buffer.offer(.init(x: 2, y: 9)))
        XCTAssertNil(buffer.drain(drag))
        XCTAssertEqual(buffer.drain(after)?.position, .init(x: 2, y: 9))
        XCTAssertNil(buffer.drain(after))
        XCTAssertNil(buffer.flush())
    }

    func testMainQueueCoalescesDestinationsWithoutSwallowingLeaveOrReplayingBeforeResize() throws {
        var mailbox = EmbeddedPreviewMailbox()
        let first = try XCTUnwrap(mailbox.offer("1|5|160|90"))
        XCTAssertNil(mailbox.offer("2|8|160|90"))
        XCTAssertNil(mailbox.offer(""))
        XCTAssertNil(mailbox.currentID)
        XCTAssertNil(mailbox.offer("3|2|160|90"))
        XCTAssertNil(mailbox.offer("2|8|160|90"))
        XCTAssertEqual(mailbox.currentID, 3)
        XCTAssertEqual(mailbox.drain(first), .init(clear: true, payload: "3|2|160|90"))

        let stale = try XCTUnwrap(mailbox.offer("4|4|160|90"))
        mailbox.invalidate()
        XCTAssertNil(mailbox.currentID)
        XCTAssertNil(mailbox.offer("4|4|160|90"))
        let resized = try XCTUnwrap(mailbox.offer("5|4|320|180"))
        XCTAssertNil(mailbox.drain(stale))
        XCTAssertEqual(mailbox.drain(resized), .init(clear: false, payload: "5|4|320|180"))
        XCTAssertEqual(mailbox.currentID, 5)
        XCTAssertNil(mailbox.drain(resized))
    }

    func testCueOwnershipRequiresBothPositionsDimensionsAndForwardSequence() throws {
        let timeline = SceneTimeline(times: [0, 3.125, 3.75, 4], duration: 7, small: false)
        let span = try XCTUnwrap(timeline.cue(at: 3.125))
        XCTAssertEqual(span, 3.125..<3.75)
        XCTAssertEqual(timeline.cue(at: 3.75.nextDown), span)
        XCTAssertEqual(timeline.cue(at: 3.75), 3.75..<4)
        XCTAssertNil(timeline.cue(at: 7))
        XCTAssertNil(timeline.cue(at: .nan))
        XCTAssertNil(ScenePreview.cueRange(start: "-1", end: "4", time: 3))
        XCTAssertNil(ScenePreview.cueRange(start: "1", end: "17", time: 3))
        XCTAssertNil(ScenePreview.cueRange(start: "1", end: "nan", time: 3))
        for invalid in ["4||3|160|90", "4|inf|160|90", "4|2|321|180", "0|2|160|90"] {
            XCTAssertNil(ScenePreviewRequest(invalid))
        }
        let original = try request(8, 3.25)
        XCTAssertTrue(EmbeddedPlaybackSession.covers(original, current: try request(9, 3.125), cue: span))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(original, current: try request(7, 3.5), cue: span))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(original, current: try request(8, 3.5), cue: span))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(original, current: try request(9, 3.75), cue: span))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(original, current: try request(9, 3.5, width: 161), cue: span))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(original, current: try request(9, 3.5, height: 91), cue: span))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(original, current: try request(9, 3.5), cue: 3.4..<3.7))
        XCTAssertFalse(EmbeddedPlaybackSession.covers(original, current: try request(9, 3.5), cue: nil))
    }

    func testReversalReplacesOnlyDestinationAndRejectsLateCompletions() throws {
        var hover = SceneHover()
        let first = try request(1, 10)
        XCTAssertTrue(hover.replace(with: first, at: 1))
        XCTAssertEqual(hover.admit(first, ready: true, at: 1), .start)
        for i in 2...120 {
            let target = try request(i, i.isMultiple(of: 2) ? 80 : 3)
            XCTAssertTrue(hover.replace(with: target, at: 1.01))
            XCTAssertEqual(hover.phase, .local)
            XCTAssertEqual(hover.request, target)
            guard case .delay(let seconds) = hover.admit(target, ready: true, at: 1.01) else {
                return XCTFail("Superseding a read must preserve pacing")
            }
            XCTAssertEqual(seconds, 0.07, accuracy: 0.0001)
        }
        let last = try request(120, 80)
        XCTAssertEqual(hover.superseded, 119)
        XCTAssertFalse(hover.replace(with: first, at: 1.1))
        XCTAssertFalse(hover.replace(with: last, at: 1.1))
        XCTAssertEqual(hover.admit(first, ready: true, at: 1.2), .ignore)
        XCTAssertEqual(hover.admit(last, ready: true, at: 1.2), .start)
        XCTAssertFalse(hover.miss(first, reason: .busy, at: 1.3))
        hover.finish(first, at: 1.3)
        XCTAssertEqual(hover.phase, .remote)
        XCTAssertEqual(hover.request, last)
        hover.cancel()
        XCTAssertNil(hover.request)
        XCTAssertFalse(hover.miss(last, reason: .busy, at: 1.4))
        XCTAssertFalse(hover.replace(with: last, at: 1.4))
        XCTAssertEqual(hover.phase, .idle)
    }

    func testStationaryRetryWaitsForReserveAndStopsAfterSecondRefusal() throws {
        let target = try request(4, 10)
        var hover = SceneHover()
        XCTAssertTrue(hover.replace(with: target, at: 10))
        XCTAssertEqual(hover.admit(target, ready: false, at: 10), .reserve)
        XCTAssertEqual(hover.attempts, 0)
        XCTAssertEqual(hover.admit(target, ready: true, at: 11), .start)
        XCTAssertTrue(hover.miss(target, reason: .busy, at: 11))
        XCTAssertEqual(hover.admit(target, ready: true, at: 11), .delay(0.25))
        XCTAssertEqual(hover.admit(target, ready: false, at: 12), .reserve)
        XCTAssertEqual(hover.admit(target, ready: false, at: 13), .reserve)
        XCTAssertEqual(hover.admit(target, ready: true, at: 14), .start)
        XCTAssertFalse(hover.miss(target, reason: .busy, at: 14))
        for tick in 15...30 {
            XCTAssertEqual(hover.admit(target, ready: tick.isMultiple(of: 2), at: Double(tick)), .ignore)
        }
        XCTAssertEqual(hover.attempts, 2)
        XCTAssertEqual(hover.retries, 1)
        XCTAssertEqual(hover.phase, .settled)
    }

    func testRetryAfterSurvivesReversalAndPermanentMissNeverRetries() throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8888/stream"))
        let throttled = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
                                                     headerFields: ["Retry-After": "30"]))
        var hover = SceneHover()
        let first = try request(1, 30)
        XCTAssertTrue(hover.replace(with: first, at: 0))
        XCTAssertEqual(hover.admit(first, ready: true, at: 0), .start)
        XCTAssertTrue(hover.miss(first, reason: .http(throttled), at: 1))
        hover.cancel()
        let next = try request(2, 1)
        XCTAssertTrue(hover.replace(with: next, at: 3))
        XCTAssertEqual(hover.phase, .local, "A cooldown must not postpone local lookups")
        XCTAssertEqual(hover.admit(next, ready: true, at: 3), .delay(28))
        XCTAssertEqual(hover.admit(next, ready: true, at: 31), .start)
        XCTAssertFalse(hover.miss(next, reason: .unavailable, at: 31))
        XCTAssertEqual(hover.admit(next, ready: true, at: 40), .ignore)
        XCTAssertEqual(hover.attempts, 1)
        for code in [204, 400, 401, 403, 404, 410, 416] {
            let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil))
            XCTAssertNil(PreviewMiss.http(reply).retryDelay)
        }
    }

    func testDiagnosticsOnlyContainCountersAndKnownSourceLabels() throws {
        var hover = SceneHover()
        let target = try request(1, 12.25)
        XCTAssertTrue(hover.replace(with: target, at: 3))
        let privateURL = try XCTUnwrap(URL(string: "https://private.invalid/a-title?account=someone"))
        let frame = ScenePreview.Frame(url: privateURL, bytes: 42, source: privateURL.absoluteString,
                                       cue: 12..<13, requestMS: 1, decodeMS: 2, bytesIn: 123)
        hover.finish(target, at: 3.125)
        let timing = hover.timing(frame: frame, at: 3.125, moves: 300, activity: 150)
        XCTAssertEqual(timing, "1|miss|125|1|2|123|125|0|0|0|0|300|150")
        XCTAssertFalse(timing.contains("private"))
        XCTAssertFalse(timing.contains("someone"))
    }

    private actor OfflineHelper {
        private(set) var paths: [String] = []

        func read(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            guard let url = request.url else { throw URLError(.badURL) }
            paths.append(url.path)
            let status = url.path.contains("/interactive/") ? 202 : 204
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
            else { throw URLError(.badServerResponse) }
            return (Data(), response)
        }
    }

    func testArchiveThenMemoryHitPrecedesHelperAndResizingRendersCorrectPlane() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = ResponseCache.diskDirectoryOverride
        ResponseCache.diskDirectoryOverride = directory
        defer {
            ResponseCache.diskDirectoryOverride = previous
            try? FileManager.default.removeItem(at: directory)
        }
        let key = String(repeating: "a", count: 40) + "/0/555"
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:8800/stream"))
        let other = try XCTUnwrap(URL(string: "http://127.0.0.1:8801/stream"))
        let profile = UUID()
        let cache = ResponseCache()
        let archive = try XCTUnwrap(SceneArchive(profile: profile, item: "fixture", key: key,
                                                 size: 555, duration: 30, cache: cache))
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 9, bitsPerComponent: 8,
                                             bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let saved = await archive.save(image, at: 8.25, cue: 8..<9.5)
        XCTAssertGreaterThan(saved, 0)
        let helper = OfflineHelper()
        let worker = ScenePreview { try await helper.read($0) }
        let status = await worker.configure(proxy: proxy, profile: profile, item: "fixture", duration: 30,
                                            size: 555, key: key, cache: cache)
        XCTAssertEqual(status, "key")
        let first = await worker.localFrame(try request(1, 8), input: .proxy(proxy), sheet: nil)
        XCTAssertEqual(first?.source, "saved")
        XCTAssertEqual(first?.cue, 8..<9.5)
        XCTAssertEqual(first?.bytes, 160 * 90 * 4)
        let second = await worker.localFrame(try request(2, 9.499), input: .proxy(proxy), sheet: nil)
        XCTAssertEqual(second?.source, "memory")
        XCTAssertEqual(second?.bytesIn, 0)
        XCTAssertEqual(second?.url, first?.url)
        let resized = await worker.localFrame(try request(3, 8.5, width: 320, height: 180),
                                              input: .proxy(proxy), sheet: nil)
        XCTAssertEqual(resized?.bytes, 320 * 180 * 4)
        XCTAssertNotEqual(resized?.url, first?.url)
        let wrongSource = await worker.localFrame(try request(4, 8.5), input: .proxy(other), sheet: nil)
        XCTAssertNil(wrongSource)
        let wrongProfile = await worker.configure(proxy: proxy, profile: UUID(), item: "fixture", duration: 30,
                                                  size: 555, key: key, cache: cache)
        XCTAssertEqual(wrongProfile, "disabled")
        let beforeBoundary = await helper.paths
        XCTAssertEqual(beforeBoundary, ["/stream"])
        let boundary = await worker.localFrame(try request(5, 9.5), input: .proxy(proxy), sheet: nil)
        XCTAssertNil(boundary)
        let paths = await helper.paths
        XCTAssertEqual(paths, ["/stream", "/scene-preview/cache/9.5"])
        await worker.close()
        let retained = await worker.cachedBytes()
        XCTAssertEqual(retained, 0)
    }

    func testPlanRejectsStaleSavedIntervalsAndSelectsOnlyTheMatchingRendition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = ResponseCache.diskDirectoryOverride
        ResponseCache.diskDirectoryOverride = directory
        defer {
            ResponseCache.diskDirectoryOverride = previous
            try? FileManager.default.removeItem(at: directory)
        }
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:8800/stream"))
        let key = String(repeating: "b", count: 40) + "/0/555"
        let profile = UUID(), cache = ResponseCache()
        let archive = try XCTUnwrap(SceneArchive(profile: profile, item: "fixture", key: key,
                                                 size: 555, duration: 30, cache: cache))
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 9, bitsPerComponent: 8,
                                             bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        await archive.save(image, at: 9.5, cue: 8..<10)
        await archive.save(image, at: 9.5, cue: 9.5..<12, planned: true, small: true)
        let worker = ScenePreview { request in
            guard let url = request.url else { throw URLError(.badURL) }
            let plan = url.path == "/scene-preview/plan/main"
            let json = #"{"times":[0,8,9.5,12,24],"duration":30,"small":false}"#
            guard let http = HTTPURLResponse(url: url, statusCode: plan ? 200 : 204, httpVersion: nil, headerFields: nil)
            else { throw URLError(.badServerResponse) }
            return (plan ? Data(json.utf8) : Data(), http)
        }
        _ = await worker.configure(proxy: proxy, profile: profile, item: "fixture", duration: 30,
                                   size: 555, key: key, cache: cache)
        let old = await worker.localFrame(try request(1, 9.5), input: .proxy(proxy), sheet: nil)
        XCTAssertEqual(old?.source, "saved")
        let coverage = await worker.prepareTimeline(proxy, position: 0, token: nil, indexOnly: true)
        XCTAssertEqual(coverage, "0|5|main|0")
        let stale = await worker.localFrame(try request(2, 9.5), input: .proxy(proxy), sheet: nil)
        XCTAssertNil(stale, "The old memory and disk interval and the other rendition must all miss")
        await archive.save(image, at: 9.5, cue: 9.5..<12, planned: true, small: false)
        let exact = await worker.localFrame(try request(3, 9.5), input: .proxy(proxy), sheet: nil)
        XCTAssertEqual(exact?.source, "timeline")
        XCTAssertEqual(exact?.cue, 9.5..<12)
        await worker.close()
    }

    func testOneHelperCallPerAdmissionAndNoImplicitBusyLoop() async throws {
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:8800/stream"))
        let helper = OfflineHelper()
        let worker = ScenePreview { try await helper.read($0) }
        let target = try request(1, 11.5)
        var hover = SceneHover()
        XCTAssertTrue(hover.replace(with: target, at: 0))
        let local = await worker.localFrame(target, input: .proxy(proxy), sheet: nil)
        XCTAssertNil(local)
        for attempt in 1...2 {
            let now = Double(attempt)
            XCTAssertEqual(hover.admit(target, ready: true, at: now), .start)
            do {
                _ = try await worker.remoteFrame(target, input: .proxy(proxy), sheet: nil)
                XCTFail("An explicit 202 must be distinguishable from a permanent miss")
            } catch let reason as PreviewMiss {
                XCTAssertEqual(reason, .busy)
                XCTAssertEqual(hover.miss(target, reason: reason, at: now), attempt == 1)
            }
        }
        XCTAssertEqual(hover.admit(target, ready: true, at: 10), .ignore)
        let paths = await helper.paths
        XCTAssertEqual(paths, ["/scene-preview/cache/11.5", "/scene-preview/interactive/11.5",
                               "/scene-preview/interactive/11.5"])
        await worker.close()
    }

    func testLateHelperRefusalAfterCloseCannotScheduleAnotherAttempt() async throws {
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:8800/stream"))
        let target = try request(1, 6)
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let worker = ScenePreview { request in
            started.continuation.yield(())
            for await _ in resume.stream { break }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: nil)
            else { throw URLError(.badServerResponse) }
            return (Data(), response)
        }
        let task = Task {
            defer { started.continuation.finish() }
            return try await worker.remoteFrame(target, input: .proxy(proxy), sheet: nil)
        }
        for await _ in started.stream { break }
        await worker.close()
        resume.continuation.finish()
        let late = try await task.value
        XCTAssertNil(late)
        let after = await worker.localFrame(target, input: .proxy(proxy), sheet: nil)
        XCTAssertNil(after)
    }

    @MainActor
    private final class RenewalFixture {
        var count = 0
        func renew() -> Bool { count += 1; return true }
    }

    @MainActor
    func testExpiredLinkNeedsVerifiedRenewalAndHonorsCooldownOnNextTarget() async throws {
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:8800/stream"))
        let worker = ScenePreview { request in
            guard let url = request.url,
                  let http = HTTPURLResponse(url: url, statusCode: 410, httpVersion: nil, headerFields: nil)
            else { throw URLError(.badServerResponse) }
            return (Data(), http)
        }
        let renewal = RenewalFixture()
        let first = try request(1, 21.5)
        do {
            _ = try await worker.remoteFrame(first, input: .proxy(proxy), sheet: nil) { renewal.renew() }
            XCTFail("Renewal must return to the admission gate before another read")
        } catch let reason as PreviewMiss {
            XCTAssertEqual(reason, .renewed)
        }
        let retry = try await worker.remoteFrame(first, input: .proxy(proxy), sheet: nil) { renewal.renew() }
        let next = try await worker.remoteFrame(try request(2, 1.5), input: .proxy(proxy), sheet: nil) { renewal.renew() }
        XCTAssertNil(retry)
        XCTAssertNil(next)
        XCTAssertEqual(renewal.count, 1)
        await worker.close()
    }

    func testNewDestinationDisownsAnInFlightReplyAndSurvivesEarlierCancellation() async throws {
        let proxy = try XCTUnwrap(URL(string: "http://127.0.0.1:8800/stream"))
        let old = try request(1, 21.5)
        let resized = try request(2, 4.5, width: 320, height: 180)
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let worker = ScenePreview { request in
            guard let url = request.url else { throw URLError(.badURL) }
            if url.path.hasSuffix("/21.5") {
                started.continuation.yield(())
                for await _ in resume.stream { break }
            }
            let code = url.path.contains("/interactive/") ? 202 : 204
            guard let http = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)
            else { throw URLError(.badServerResponse) }
            return (Data(), http)
        }
        let flight = Task {
            defer { started.continuation.finish() }
            return try await worker.remoteFrame(old, input: .proxy(proxy), sheet: nil)
        }
        for await _ in started.stream { break }
        _ = await worker.localFrame(resized, input: .proxy(proxy), sheet: nil)
        await worker.cancelOutstanding(through: old.id)
        resume.continuation.finish()
        let late = try await flight.value
        XCTAssertNil(late)
        do {
            _ = try await worker.remoteFrame(resized, input: .proxy(proxy), sheet: nil)
            XCTFail("The current request should still reach the helper")
        } catch let reason as PreviewMiss {
            XCTAssertEqual(reason, .busy)
        }
        await worker.cancelOutstanding(through: resized.id)
        let replay = try await worker.remoteFrame(resized, input: .proxy(proxy), sheet: nil)
        XCTAssertNil(replay)
        await worker.close()
    }

    func testMediaHeadersCannotOverrideRangesOrReachExternalSubtitlesAndRedirects() throws {
        let media = try XCTUnwrap(URL(string: "https://media.invalid/movie.mkv"))
        let track = try XCTUnwrap(URL(string: "https://subtitles.invalid/english.vtt"))
        let headers = [
            "User-Agent": "Fixture/1.0", "Referer": "https://example.invalid/", "Authorization": "Bearer test",
            "X-Profile-Id": "fixture", "Range": "bytes=0-", "Host": "bad.invalid", "accept-Encoding": "gzip",
            "If-Range": "wrong", "Content-Length": "9999", "Connection": "keep-alive", "Transfer-Encoding": "chunked",
            "X-Malformed": "value\r\nX-Injected: yes", "bad name": "no"
        ]
        let request = try SubtitleSyncFetch.request(media, range: 19..<35, requestHeaders: headers)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=19-34")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        for key in ["User-Agent", "Referer", "Authorization", "X-Profile-Id"] {
            XCTAssertEqual(request.value(forHTTPHeaderField: key), headers[key])
        }
        for key in ["Host", "If-Range", "Content-Length", "Connection", "Transfer-Encoding", "X-Malformed", "X-Injected"] {
            XCTAssertNil(request.value(forHTTPHeaderField: key))
        }
        let sidecar = try SubtitleSyncFetch.request(track, requestHeaders: headers)
        XCTAssertNil(sidecar.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(sidecar.value(forHTTPHeaderField: "X-Profile-Id"))
        XCTAssertNil(sidecar.value(forHTTPHeaderField: "Range"))
        let local = try SubtitleSyncFetch.request(URL(fileURLWithPath: "/movie.mkv"), range: 0..<4, requestHeaders: headers)
        XCTAssertNil(local.value(forHTTPHeaderField: "Authorization"))
        XCTAssertThrowsError(try SubtitleSyncFetch.request(media, range: 1..<1))
        XCTAssertThrowsError(try SubtitleSyncFetch.request(media, range: -2..<3))
        let redirected = try XCTUnwrap(SubtitleSyncFetch.redirected(URLRequest(url: media.appendingPathComponent("next")),
                                                                   original: request))
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Authorization"), "Bearer test")
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Range"), "bytes=19-34")
        for different in ["https://other.invalid/sub", "http://media.invalid/movie", "https://media.invalid:444/movie",
                          "https://user@media.invalid/movie"] {
            let url = try XCTUnwrap(URL(string: different))
            XCTAssertNil(SubtitleSyncFetch.redirected(URLRequest(url: url), original: request))
        }
    }

    private actor OfflineIndex {
        private let bytes: Data
        private(set) var requests: [URLRequest] = []

        init(_ bytes: Data) { self.bytes = bytes }

        func read(_ request: URLRequest, range: Range<Int64>) throws -> Data {
            requests.append(request)
            guard range.lowerBound >= 0, range.upperBound <= Int64(bytes.count) else { throw SubtitleSyncError.noReference }
            return bytes.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
        }
    }

    /// The Cues element is just beyond the 64 KiB prefix. Its header and
    /// payload each require a separate authenticated spot read.
    private func indexedMovie(_ starts: [Int]) -> Data {
        func element(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] {
            let size = body.count
            let length: [UInt8] = size < 127 ? [UInt8(0x80 | size)]
                : [UInt8(0x40 | (size >> 8)), UInt8(size & 0xff)]
            return id + length + body
        }
        let segment: [UInt8] = [0x18, 0x53, 0x80, 0x67, 0xff]
        var prefix = element([0x1a, 0x45, 0xdf, 0xa3], []) + segment
        let offset = 65_536 - prefix.count
        let cuesID: [UInt8] = [0x1c, 0x53, 0xbb, 0x6b]
        let pointer = element([0x53, 0xab], cuesID)
            + element([0x53, 0xac], [UInt8(offset >> 8), UInt8(offset & 0xff)])
        prefix += element([0x11, 0x4d, 0x9b, 0x74], element([0x4d, 0xbb], pointer))
        prefix += element([0x15, 0x49, 0xa9, 0x66], []) // Default time scale is one millisecond.
        let track = element([0xd7], [3]) + element([0x83], [17])
        prefix += element([0x16, 0x54, 0xae, 0x6b], element([0xae], track))
        prefix += [0x1f, 0x43, 0xb6, 0x75, 0xff]
        var data = Data(prefix)
        data.append(Data(count: 65_536 - prefix.count))
        var cues: [UInt8] = []
        for start in starts {
            let ticks = [UInt8(start >> 16), UInt8((start >> 8) & 0xff), UInt8(start & 0xff)]
            let time = element([0xb3], ticks)
            let position = element([0xb7], element([0xf7], [3]))
            cues += element([0xbb], time + position)
        }
        data.append(contentsOf: element(cuesID, cues))
        return data
    }

    @MainActor
    func testAutoSyncForwardsHeadersToEverySpotReadAndForgetsReplacedMedia() async throws {
        var tick = 10_000
        let starts = (0..<180).map { index -> Int in
            tick += 1_700 + ((index * index * 31 + index * 17) % 113) * 77
            return tick
        }
        let index = OfflineIndex(indexedMovie(starts.map { $0 + 2_500 }))
        let controller = SubtitleSyncController { request, range in
            try await index.read(request, range: range)
        }
        let media = try XCTUnwrap(URL(string: "https://media.invalid/movie.mkv"))
        let headers = ["Authorization": "Bearer fixture", "Referer": "https://provider.invalid/", "X-Test": "yes"]
        controller.setMedia(media, requestHeaders: headers)
        controller.connected = true
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vtt")
        defer { try? FileManager.default.removeItem(at: file) }
        func timestamp(_ ms: Int) -> String {
            String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1_000 % 60, ms % 1_000)
        }
        var vtt = "WEBVTT\n\nNOTE a comment\n00:01.000 --> 00:02.000\nIgnore me\n\n"
        for time in starts { vtt += "\(timestamp(time)) --> \(timestamp(time + 1000))\nCaption\n\n" }
        let data = Data(vtt.utf8)
        XCTAssertEqual(try SubtitleCueParser.starts(in: data).count, starts.count)
        try data.write(to: file)
        controller.track = SubtitleSyncTrack(id: 1, filename: file.path)
        controller.autoSync()
        await controller.syncTask?.value
        XCTAssertFalse(controller.busy)
        XCTAssertEqual(controller.delay, 2.5, accuracy: 0.001)
        let requests = await index.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Range"), "bytes=0-65535")
        XCTAssertEqual(requests.dropFirst().first?.value(forHTTPHeaderField: "Range"), "bytes=65536-65551")
        XCTAssertTrue(requests.last?.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=65542-") == true)
        for request in requests {
            XCTAssertEqual(request.url, media)
            for (name, value) in headers { XCTAssertEqual(request.value(forHTTPHeaderField: name), value) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        }
        XCTAssertNotNil(controller.indexTask)
        controller.setMedia(media, requestHeaders: ["Authorization": "Bearer changed"])
        XCTAssertNil(controller.indexTask)
        XCTAssertNil(controller.syncTask)
        controller.detach()
        XCTAssertTrue(controller.requestHeaders.isEmpty)
        XCTAssertNil(controller.mediaURL)
    }

    private func nameTable(_ names: [(id: Int, language: Int, value: String)]) -> Data {
        func word(_ value: Int) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 255)] }
        var records = word(0) + word(names.count) + word(6 + 12 * names.count)
        var strings: [UInt8] = []
        for name in names {
            let bytes = name.value.utf16.flatMap { word(Int($0)) }
            records += word(3) + word(1) + word(name.language)
            records += word(name.id) + word(bytes.count) + word(strings.count)
            strings += bytes
        }
        return Data(records + strings)
    }

    func testImportedFontReadsLegacyAndTypographicNamesAndRejectsBadTables() throws {
        let table = nameTable([(1, 0x0409, "Fixture Condensed"), (16, 0x040c, "Exemple"), (16, 0x0409, "Fixture")])
        let parsed = try XCTUnwrap(SubtitleFontNames.parse(table))
        XCTAssertEqual(parsed.family, "Fixture")
        XCTAssertEqual(parsed.legacyFamily, "Fixture Condensed")
        let older = nameTable([(1, 0x0409, "Older Family")])
        XCTAssertEqual(SubtitleFontNames.parse(older)?.family, "Older Family")
        XCTAssertNil(SubtitleFontNames.parse(Data(older.dropLast())))
        XCTAssertNil(SubtitleFontNames.parse(Data([0, 0, 0xff, 0xff, 0, 6])))
        XCTAssertNil(SubtitleFontNames.parse(nameTable([(1, 0x0409, "bad\nname")])))
        XCTAssertNil(SubtitleFontNames.parse(nameTable([(4, 0x0409, "Only a full name")])))
    }

    private func font(_ id: String, family: String, legacy: String?) -> ImportedSubtitleFont {
        ImportedSubtitleFont(file: URL(fileURLWithPath: "/private/fixture/\(id)/face.ttf"),
                             names: SubtitleFontNames(family: family, legacyFamily: legacy), displayName: family)
    }

    func testFontMatchingPrefersIdentityThenFamilyThenLegacyAcrossAllFiles() {
        let first = font("one", family: "Cinema", legacy: "Cinema Narrow")
        let second = font("two", family: "Cinema Narrow", legacy: "Old Narrow")
        let third = font("three", family: "Cinema", legacy: nil)
        let fonts = [first, second, third]
        XCTAssertEqual(ImportedSubtitleFont.matching("three", among: fonts), third)
        XCTAssertEqual(ImportedSubtitleFont.matching(" cinema narrow ", among: fonts), second)
        XCTAssertEqual(ImportedSubtitleFont.matching("OLD narrow", among: fonts), second)
        XCTAssertEqual(ImportedSubtitleFont.matching("Cinema Narrow", among: [first]), first)
        XCTAssertNil(ImportedSubtitleFont.matching("Cinema Extra", among: fonts))
        XCTAssertNil(ImportedSubtitleFont.matching("  ", among: fonts))
        XCTAssertNil(ImportedSubtitleFont.matching(nil, among: fonts))
    }

    func testSwitchingSameFamilyImportsClearsOldDirectoryBeforeLoadingAndDefaultRestoresCleanly() {
        let first = font("one", family: "Cinema", legacy: "Cinema Light")
        let second = font("two", family: "Cinema", legacy: "Cinema Bold")
        let unload: [ImportedSubtitleFont.Property] = [
            .init(name: "sub-font", value: "sans-serif"),
            .init(name: "sub-fonts-dir", value: "")
        ]
        let load: [ImportedSubtitleFont.Property] = [
            .init(name: "sub-fonts-dir", value: "/private/fixture/two"),
            .init(name: "sub-font", value: "Cinema")
        ]
        XCTAssertEqual(ImportedSubtitleFont.reload(from: nil, to: second), load)
        XCTAssertEqual(ImportedSubtitleFont.reload(from: first, to: second), unload + load)
        XCTAssertTrue(ImportedSubtitleFont.reload(from: second, to: second).isEmpty)
        XCTAssertEqual(ImportedSubtitleFont.reload(from: second, to: nil), unload)
        XCTAssertTrue(ImportedSubtitleFont.reload(from: nil, to: nil).isEmpty)
        let directory = FileManager.default.temporaryDirectory
        XCTAssertNotEqual(SubtitleFontLibrary(profile: UUID(), directory: directory).root,
                          SubtitleFontLibrary(profile: UUID(), directory: directory).root)
    }

    func testFailedImportedFontChangeRestoresPreviousFaceWithoutChangingTracks() {
        let current = font("one", family: "Cinema", legacy: nil)
        let next = font("two", family: "Other", legacy: nil)
        var properties = ["sid": "3", "secondary-sid": "8", "sub-delay": "1.25", "osd-font": "UI"]
        let result = ImportedSubtitleFont.apply(from: current, to: next) { change in
            if change.name == "sub-font" && change.value == "Other" { return false }
            properties[change.name] = change.value
            return true
        }
        XCTAssertFalse(result)
        XCTAssertEqual(properties["sub-font"], "Cinema")
        XCTAssertEqual(properties["sub-fonts-dir"], "/private/fixture/one")
        XCTAssertEqual(properties["sid"], "3")
        XCTAssertEqual(properties["secondary-sid"], "8")
        XCTAssertEqual(properties["sub-delay"], "1.25")
        XCTAssertEqual(properties["osd-font"], "UI")
    }
}
