import Darwin
import Foundation
import XCTest
@testable import Fastio

/// Offline only. No provider, real daemon, decoder, display, or playback clock.
@MainActor
final class Wave6PerformanceTests: XCTestCase {
    private let proxy = "http://127.0.0.1:43817/stream"
    private let remux = EmbeddedPlaybackMemory(sizeBytes: 91_668_692_116, durationSeconds: 10_020)

    func testOwnedProxyCapsRemuxAndUnknownSizeWithoutLosingResumeOrLavfOptions() throws {
        for memory in [remux, .init(sizeBytes: nil, durationSeconds: nil),
                       .init(sizeBytes: 2_000_000_000, durationSeconds: 100)] {
            let load = EmbeddedMPV.playbackLoad(url: proxy, start: 17.25, proxyMemory: memory, supplyBps: 8_000_000)
            XCTAssertTrue(load.proxy)
            XCTAssertEqual(Array(load.command.prefix(4)), ["loadfile", proxy, "replace", "-1"])
            let options = try XCTUnwrap(load.command.last)
            XCTAssertTrue(options.hasPrefix("start=17.250,cache=yes,cache-secs=10,"))
            XCTAssertTrue(options.contains("demuxer-max-bytes=32MiB"))
            XCTAssertTrue(options.contains("demuxer-max-back-bytes=12MiB"))
            XCTAssertEqual(options.components(separatedBy: "demuxer-max-bytes=").count, 2)
            XCTAssertEqual(options.components(separatedBy: "demuxer-max-back-bytes=").count, 2)
            XCTAssertTrue(options.contains(#"stream-lavf-o="reconnect=0,reconnect_streamed=0,max_redirects=0""#))
            XCTAssertEqual(options.contains("cache-pause-initial=yes,cache-pause-wait=2"),
                           memory.needsStartingReserve(start: 17.25, supplyBps: 8_000_000))
        }
    }

    func testDirectRemoteAndUnownedLoopbackPreserveOriginalLimits() {
        for url in ["https://media.invalid/movie.mkv", "http://127.0.0.1:43817/other",
                    "http://127.0.0.1.example:43817/stream", proxy + "?signed=1",
                    "http://localhost:43817/stream", "file:///movie.mp4", proxy] {
            let memory = url == proxy ? nil : remux
            let load = EmbeddedMPV.playbackLoad(url: url, start: 1.25, proxyMemory: memory, supplyBps: nil)
            XCTAssertFalse(load.proxy)
            XCTAssertEqual(load.command, ["loadfile", url, "replace", "-1", "start=1.250"])
        }
    }

    func testAdaptiveRestoresStayBoundedAndSmallStreamsStaySmall() throws {
        let small = EmbeddedPlaybackMemory(sizeBytes: 100_000_000, durationSeconds: 100)
        let load = EmbeddedMPV.playbackLoad(url: proxy, start: 0, proxyMemory: small, supplyBps: nil)
        let options = try XCTUnwrap(load.command.last)
        XCTAssertTrue(options.contains("demuxer-max-bytes=12MiB,demuxer-max-back-bytes=8MiB"))
        XCTAssertEqual(EmbeddedMPV.proxyPacketValue("demuxer-max-bytes", "120MiB"), "32MiB")
        XCTAssertEqual(EmbeddedMPV.proxyPacketValue("demuxer-max-back-bytes", "48MiB"), "12MiB")
        XCTAssertEqual(EmbeddedMPV.proxyPacketValue("demuxer-max-bytes", "16MiB"), "16MiB")
        XCTAssertEqual(EmbeddedMPV.proxyPacketValue("cache-secs", "3"), "3")
    }

    func testWarmPreparationCoalescesAndDoesNotRetainItsOwner() async {
        let started = expectation(description: "One connection attempt")
        started.assertForOverFulfill = true
        let cancelled = expectation(description: "Connection released on deinit")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var warmer: WarmPlayer? = WarmPlayer {
            started.fulfill()
            for await _ in gate.stream { break }
            if Task.isCancelled { cancelled.fulfill() }
        }
        weak var owner = warmer
        warmer?.prepare()
        for _ in 0..<20 { warmer?.touch() }
        await fulfillment(of: [started], timeout: 2)
        warmer = nil
        XCTAssertNil(owner)
        await fulfillment(of: [cancelled], timeout: 2)
    }

    // MARK: Wire protocol

    /// A scripted peer on a private socket pair, with a bounded read for each
    /// expected request. A sentinel stats reply exposes unexpected extra ops.
    private func exchange(_ replies: [String], run: @MainActor (NvpDaemonClient) async -> Void) async throws
        -> [[String: Any]] {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.EIO) }
        let client = await NvpDaemonClient.connectedForTests(pair[0])
        let peer = pair[1]
        defer { Darwin.close(peer) }
        var one: Int32 = 1
        setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let trace = Task.detached { () throws -> [Data] in
            var requests: [Data] = []
            for reply in replies {
                var line = Data()
                var byte: UInt8 = 0
                repeat {
                    var input = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
                    guard Darwin.poll(&input, 1, 2000) > 0, Darwin.read(peer, &byte, 1) == 1,
                          line.count < 8192 else { throw POSIXError(.ETIMEDOUT) }
                    if byte != 10 { line.append(byte) }
                } while byte != 10
                requests.append(line)
                let response = Data((reply + "\n").utf8)
                let sent = response.withUnsafeBytes { Darwin.write(peer, $0.baseAddress, $0.count) }
                guard sent == response.count else { throw POSIXError(.EIO) }
            }
            return requests
        }
        await run(client)
        await client.shutdown()
        let lines = try await trace.value
        return try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    }

    func testPreheatContractUsesOneCapabilityProbeAndRequiresAdmission() async throws {
        let key = "hash/1/100"
        let requests = try await exchange([
            #"{"ok":true,"capabilities":{"seek_commit":1,"preheat_range":1}}"#,
            #"{"ok":true,"admitted":true}"#,
            #"{"ok":true,"admitted":false,"reason":"already-cached"}"#,
            #"{"ok":true}"#,
            #"{"ok":false,"admitted":true}"#
        ]) { client in
            let first = await client.preheatRange(key: key, atSeconds: 70.125)
            let cached = await client.preheatRange(key: key, atSeconds: 120, durationSeconds: 1.75)
            let missing = await client.preheatRange(key: key, atSeconds: 180)
            let failure = await client.preheatRange(key: key, atSeconds: 240)
            XCTAssertTrue(first)
            XCTAssertFalse(cached || missing || failure)
        }
        XCTAssertEqual(requests.compactMap { $0["op"] as? String },
                       ["capabilities", "preheat_range", "preheat_range", "preheat_range", "preheat_range"])
        XCTAssertEqual(Set(requests[1].keys), ["op", "key", "at_s", "duration_s"])
        XCTAssertEqual(requests[1]["key"] as? String, key)
        XCTAssertEqual(requests[1]["at_s"] as? Double, 70.125)
        XCTAssertEqual(requests[1]["duration_s"] as? Double, 2.5)
        XCTAssertEqual(requests[2]["duration_s"] as? Double, 1.75)
    }

    func testLegacyAndUnsupportedCapabilitiesNeverSendPreheat() async throws {
        for reply in [#"{"ok":false,"err":"unknown operation"}"#,
                      #"{"ok":true,"capabilities":{"seek_commit":1}}"#,
                      #"{"ok":true,"capabilities":{"preheat_range":true}}"#,
                      #"{"ok":true,"capabilities":{"preheat_range":2}}"#] {
            let requests = try await exchange([reply, #"{"ok":true}"#]) { client in
                let first = await client.preheatRange(key: "key", atSeconds: 15)
                let second = await client.preheatRange(key: "key", atSeconds: 150)
                let sentinel = await client.stats()
                XCTAssertFalse(first || second)
                XCTAssertTrue(sentinel)
            }
            XCTAssertEqual(requests.compactMap { $0["op"] as? String }, ["capabilities", "stats"])
        }
    }

    func testInvalidRangesSendNothingEvenBeforeCapabilityNegotiation() async throws {
        let requests = try await exchange([#"{"ok":true}"#]) { client in
            let invalid: [(String, Double, Double)] = [
                ("", 1, 2.5), ("key", -1, 2.5), ("key", .nan, 2.5), ("key", 60, .infinity), ("key", 60, 0)
            ]
            for (key, time, duration) in invalid {
                let admitted = await client.preheatRange(key: key, atSeconds: time, durationSeconds: duration)
                XCTAssertFalse(admitted)
            }
            let sentinel = await client.stats()
            XCTAssertTrue(sentinel)
        }
        XCTAssertEqual(requests.first?["op"] as? String, "stats")
    }

    func testOneStatsReadPreservesShortBodyAndRateLimitCounters() async throws {
        let requests = try await exchange([
            #"{"ok":true,"key":"file","origin_waits_observed":true,"ended_early":7,"status_429":2,"origin_cooldown_wait_us":42000,"origin_throttle_remaining_s":19}"#
        ]) { client in
            let sample = await client.linkSample()
            XCTAssertEqual(sample?.health.key, "file")
            XCTAssertEqual(sample?.endedEarly, 7)
            XCTAssertEqual(sample?.status429, 2)
            XCTAssertEqual(sample?.cooldownWaitUS, 42_000)
            XCTAssertEqual(sample?.health.throttleSeconds, 19)
            XCTAssertEqual(sample?.health.budgetWaitSeconds, 0)
        }
        XCTAssertEqual(requests.first?["op"] as? String, "stats")
    }

    // MARK: Session boundaries

    func testCombinedReserveAndSessionScopedSkipAndChapterDeduplication() {
        for _ in 0..<2 {
            let boundaries = PlaybackBoundaries()
            boundaries.setSkipSegments("0|40|Recap\n40|105|Intro\n106|151|Outro")
            boundaries.setChapters([.init(time: 195, title: nil), .init(time: 0, title: "Start"),
                                    .init(time: 55, title: nil), .init(time: 105.0001, title: nil)])
            boundaries.observePackets(3)
            XCTAssertEqual(boundaries.claim(position: 5, duration: 300, nvpAhead: 11.99), [])
            XCTAssertEqual(boundaries.claim(position: 5, duration: 300, nvpAhead: 12), [40, 55])
            XCTAssertFalse(boundaries.hasPending(position: 6, duration: 300))
            XCTAssertEqual(boundaries.claim(position: 41, duration: 300, nvpAhead: 20), [105])
            XCTAssertEqual(boundaries.claim(position: 56, duration: 300, nvpAhead: 20), [])
            XCTAssertEqual(boundaries.claim(position: 106, duration: 300, nvpAhead: 20), [195])
            XCTAssertEqual(boundaries.claim(position: 1, duration: 300, nvpAhead: 20), [])
        }
    }

    func testChapterDerivedSkipAndNextBoundaryWaitForFreshPacketsAfterSeek() {
        let boundaries = PlaybackBoundaries()
        boundaries.setChapters([.init(time: .nan, title: "ignored"), .init(time: 20, title: "Opening"),
                                .init(time: 95, title: nil), .init(time: 200, title: "End")])
        boundaries.observePackets(4)
        boundaries.seeking(true)
        XCTAssertEqual(boundaries.claim(position: 5, duration: 200, nvpAhead: 30), [])
        boundaries.seeking(false)
        XCTAssertEqual(boundaries.claim(position: 5, duration: 200, nvpAhead: 30), [])
        boundaries.observePackets(3)
        XCTAssertEqual(boundaries.claim(position: 5, duration: 200, nvpAhead: .nan), [])
        XCTAssertEqual(boundaries.claim(position: 5, duration: 200, nvpAhead: 12), [95, 20])
        XCTAssertFalse(boundaries.hasPending(position: 95, duration: 200))
    }

    func testAdapterCapturesItsOwnSessionAndIgnoresInvalidSkipSegments() {
        let first = PlaybackBoundaries(), second = PlaybackBoundaries()
        let embedded = PlaybackBoundaries.withCurrent(first) { EmbeddedMPV() }
        let standalone = PlaybackBoundaries.withCurrent(second) { MpvIPC(path: "unused") }
        embedded.scriptMessage("fastio-skip", "0|70|Intro\n0|5|Outro\n3|1|Recap\n0|inf|Intro")
        standalone.scriptMessage("fastio-skip", "10|35|Recap")
        first.observePackets(3)
        second.observePackets(3)
        XCTAssertEqual(first.claim(position: 0, duration: 600, nvpAhead: 12), [70])
        XCTAssertEqual(second.claim(position: 0, duration: 600, nvpAhead: 12), [35])
        embedded.scriptMessage("fastio-skip", "0|70|Intro")
        XCTAssertFalse(first.hasPending(position: 0, duration: 600))
    }

    // MARK: Severe degradation

    func testSevereDetectorNeedsConsecutiveSlowIntervalsOrTwoRecentDrops() {
        var edge = SevereEdgeDetector()
        func check(_ at: Double, _ rate: Double?, _ early: Int64) -> Bool {
            edge.observe(mbps: rate, bitrateMbps: 80, endedEarly: early, now: at)
        }
        XCTAssertFalse(check(0, nil, 20))
        XCTAssertFalse(check(5, 35, 20))
        XCTAssertFalse(check(10, 36, 20), "Exactly 45% breaks the run")
        XCTAssertFalse(check(15, 8, 20))
        XCTAssertTrue(check(20, 8, 20))
        XCTAssertFalse(check(25, 100, 21))
        for second in stride(from: 30, through: 55, by: 5) { XCTAssertFalse(check(Double(second), 100, 21)) }
        XCTAssertFalse(check(60, 100, 22), "A drop 35 seconds ago has expired")
        XCTAssertTrue(check(65, 100, 23))
        XCTAssertFalse(check(70, 100, 0), "Daemon counter reset")
    }

    func testFastDegradedSwitchAvoidsCurrentHostRespects429AndRecoversAfterCleanPlayback() async throws {
        let start = try XCTUnwrap(URL(string: "https://first.eu.tb-cdn.pw/movie"))
        let other = try XCTUnwrap(URL(string: "https://second.eu.tb-cdn.pw/movie"))
        let installed = expectation(description: "One degraded swap")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let environment = LinkRenewalEnvironment(
            mint: { _, _, avoid in XCTAssertEqual(avoid, start.host); return other },
            currentAccount: { "fixture" }, currentProfile: { nil },
            renew: { _, _ in XCTFail("Expected a swap"); return false },
            swap: { key, url in XCTAssertEqual(key, "key"); XCTAssertEqual(url, other.absoluteString); return true },
            remember: { _, _, _ in installed.fulfill() },
            stats: { nil }, events: { AsyncStream { $0.finish() } }, now: { date }, uptime: { 10 })
        let target = LinkRenewalTarget(cacheKey: "key", torrentID: "17", fileID: 2, account: "fixture",
                                       profile: nil, resolveKey: nil, playbackKey: "movie")
        let renewer = PlaybackLinkRenewer(target: target, url: start, mintedAt: date,
            environment: environment, measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        renewer.update(.init(ready: true))
        for time in [0, 5, 10] {
            let sample = NvpLinkSample(["key": "key", "origin_conns": 1, "origin_waits_observed": true,
                "status_429": 0, "ended_early": 0, "bytes_fetched": time * 1_000_000,
                "bitrate_bps": 80_000_000, "ahead_s": 20 - time, "target_ahead_s": 120])
            renewer.observe(sample, now: Double(time))
            if time < 10 { XCTAssertFalse(renewer.renewing) }
        }
        await fulfillment(of: [installed], timeout: 2)
        XCTAssertEqual(renewer.lastOutcome, .renewed(.degraded))
        XCTAssertEqual(renewer.mints, 1)
        var policy = renewer.policy
        let later = date.addingTimeInterval(1_000)
        policy.observePlayback(clean: true, at: 10)
        policy.observePlayback(clean: true, at: 609)
        XCTAssertFalse(policy.allowsFastDegraded(now: later))
        policy.observePlayback(clean: true, at: 610)
        XCTAssertTrue(policy.allowsFastDegraded(now: later))
        policy.block(now: later, for: 300)
        XCTAssertFalse(policy.allowsFastDegraded(now: later.addingTimeInterval(299)))
        XCTAssertTrue(policy.allowsFastDegraded(now: later.addingTimeInterval(300)))
    }
}
