import XCTest
@testable import Fastio

@MainActor
final class EmbeddedBufferRecoveryTests: XCTestCase {
    private var root: URL!
    private var commands = [[String]]()
    private var states = [PlaybackState]()
    private var sourceRequests = 0

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("buffer-fixture-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = root
    }

    override func tearDown() async throws {
        Settings.shared.flushPersistence()
        PersistenceWriter.shared.perform {}
        try? FileManager.default.removeItem(at: root)
    }

    private func health(bytes: Int = 1024, key: String = "fixture", fields: [String: Any] = [:]) -> NvpOriginHealth {
        NvpOriginHealth(["key": key, "bytes_fetched": bytes, "origin_conns": 0, "origin_waits_observed": true]
            .merging(fields) { _, next in next })
    }

    private func movie() -> EmbeddedPlaybackSession {
        let identity = PlaybackIdentity(itemID: "buffer-fixture", mediaType: .movie, title: "Movie",
            resumeSeconds: 456.125, cacheKey: "fixture", durationSeconds: 7200)
        let session = EmbeddedPlaybackSession(url: URL(string: "https://fixture.invalid/film")!,
            identity: identity, source: nil, torrentID: nil, fileID: nil, torboxKey: "",
            properties: [:], script: nil, timeline: nil, onState: { self.states.append($0) },
            onTelemetry: { _ in }, onNext: {}, onAnotherSource: { self.sourceRequests += 1 },
            hooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }, embeddedCommand: { self.commands.append($0) }))
        session.start()
        return session
    }

    func testMovieRetriesInPlaceThreeTimesWhenTransportReallyGoesIdle() {
        let session = movie()
        session.handle("playback-restart", nil)
        session.handle("time-pos", 1320.875)
        session.handle("paused-for-cache", true)
        for second in stride(from: 0, through: 120, by: 3) {
            session.sampleRecovery(now: Double(second), health: health())
        }
        XCTAssertEqual(commands, Array(repeating: ["seek", "1320.875", "absolute+exact"], count: 3))
        XCTAssertEqual(states.last, .buffering)
        session.handle("paused-for-cache", false)
        XCTAssertEqual(states.last, .playing)
        XCTAssertEqual(session.playbackControlSample?.position, 1320.875)
        session.handle("user-data/fastio-source", "another")
        XCTAssertEqual(sourceRequests, 1)
        XCTAssertEqual(WatchHistory.shared.entry(itemID: "buffer-fixture", season: nil, episode: nil)?.positionSeconds, 1320.875)
        session.stop()
    }

    func testQuietTransportOffersChoicesAtTenAndRetriesAfterTwelveTwentyAndThirtySeconds() {
        var monitor = EmbeddedBufferRecovery()
        var retries: [Int] = []
        var choices: [Int] = []
        var lastSample = -TimeInterval.infinity
        for t in 0...180 {
            guard Double(t) - lastSample >= monitor.sampleInterval else { continue }
            lastSample = Double(t)
            if monitor.sample(now: Double(t), position: 100, seeking: false, health: health()) {
                retries.append(t)
                XCTAssertEqual(monitor.status, .retrying)
            }
            if t == 9 { XCTAssertEqual(monitor.status, .waiting) }
            if monitor.status == .choices { choices.append(t) }
        }
        XCTAssertEqual(retries, [12, 32, 62])
        XCTAssertEqual(choices.first, 10)
        XCTAssertTrue([22, 42, 72].allSatisfy(choices.contains))
    }

    func testCleanPlaybackHeartbeatExcludesPausedTimeBetweenStalls() {
        for duration in [59, 60] {
            var monitor = EmbeddedBufferRecovery()
            for t in 0...62 {
                monitor.observePlayback(clean: false, at: Double(t))
                _ = monitor.sample(now: Double(t), position: 100, seeking: false, health: health())
            }
            monitor.reset()
            monitor.observePlayback(clean: true, at: 63)
            monitor.observePlayback(clean: false, at: 110)
            monitor.observePlayback(clean: true, at: 160)
            let stalled = Double(160 + duration)
            monitor.observePlayback(clean: false, at: stalled)
            for t in 0...12 {
                let retry = monitor.sample(now: stalled + Double(t), position: 206, seeking: false, health: health())
                XCTAssertEqual(retry, duration == 60 && t == 12)
            }
        }
    }

    func testResetsAndSeekJumpsDoNotRefillTheLadder() {
        var monitor = EmbeddedBufferRecovery()
        for t in 0...62 {
            _ = monitor.sample(now: Double(t), position: 100, seeking: false, health: health())
        }
        monitor.reset()
        monitor.observePlayback(clean: false, at: 63)
        monitor.reset()
        for t in 180...300 {
            XCTAssertFalse(monitor.sample(now: Double(t), position: 800, seeking: false, health: health()))
        }
    }

    func testManualRetryOwnsTheNextWindowAndHealthyTrafficInterruptsIt() {
        var monitor = EmbeddedBufferRecovery()
        for t in 0...10 {
            XCTAssertFalse(monitor.sample(now: Double(t), position: 100, seeking: false, health: health()))
        }
        XCTAssertTrue(monitor.requestRetry(now: 10))
        XCTAssertFalse(monitor.requestRetry(now: 10))
        for t in 11..<50 {
            let reading = t == 29
            XCTAssertFalse(monitor.sample(now: Double(t), position: 100, seeking: false,
                health: health(fields: ["origin_conns": reading ? 1 : 0])))
        }
        XCTAssertTrue(monitor.sample(now: 50, position: 100, seeking: false, health: health()))
    }

    func testPauseExplicitSeekAndProgressNeverTriggerRecovery() {
        let session = movie()
        session.handle("paused-for-cache", true)
        for t in 0..<50 { session.sampleRecovery(now: Double(t), health: health()) }
        XCTAssertTrue(states.allSatisfy { $0 == .buffering })
        session.handle("playback-restart", nil)
        let beforeTransient = states
        session.handle("paused-for-cache", true)
        session.sampleRecovery(now: 51, health: health())
        session.handle("paused-for-cache", false)
        XCTAssertEqual(states, beforeTransient)
        session.handle("paused-for-cache", true)
        session.handle("pause", true)
        for t in 52..<102 { session.sampleRecovery(now: Double(t), health: health()) }
        session.handle("pause", false)
        session.handle("seeking", true)
        for t in 102..<155 { session.sampleRecovery(now: Double(t), health: health()) }
        session.handle("user-data/fastio-source", "retry-1")
        session.handle("seeking", false)
        for t in 155..<210 {
            session.handle("time-pos", Double(t))
            session.sampleRecovery(now: Double(t), health: health())
        }
        XCTAssertTrue(commands.isEmpty)
        session.stop()
    }

    func testRateLimitSlowReadAndOriginRecoveryAreDistinguishedAndStayPassive() {
        for (fields, expected) in [
            (["origin_budget_wait_remaining_s": 9], EmbeddedBufferRecovery.Status.requestWait(9)),
            (["origin_throttle_remaining_s": 42], .providerWait(42)),
            (["origin_down": true], .reconnecting)
        ] as [([String: Any], EmbeddedBufferRecovery.Status)] {
            var monitor = EmbeddedBufferRecovery()
            for t in stride(from: 0, through: 90, by: 3) {
                XCTAssertFalse(monitor.sample(now: Double(t), position: 456, seeking: false, health: health(fields: fields)))
            }
            XCTAssertEqual(monitor.status, expected)
            XCTAssertFalse(monitor.requestRetry(now: 90))
        }
        var slow = EmbeddedBufferRecovery()
        for t in stride(from: 0, through: 90, by: 3) {
            XCTAssertFalse(slow.sample(now: Double(t), position: 456, seeking: false, health: health(bytes: 1024 + t)))
        }
        XCTAssertEqual(slow.status, .receiving)
        XCTAssertFalse(slow.requestRetry(now: 90))
    }

    func testNoDuplicateManualRetriesOnOlderHelperOrAfterClose() {
        let session = movie()
        session.handle("playback-restart", nil)
        session.handle("paused-for-cache", true)
        let older = NvpOriginHealth(["key": "fixture", "bytes_fetched": 9000, "origin_conns": 0])
        for t in stride(from: 0, through: 90, by: 3) { session.sampleRecovery(now: Double(t), health: older) }
        XCTAssertTrue(commands.isEmpty)
        session.handle("user-data/fastio-source", "retry-1")
        session.handle("user-data/fastio-source", "retry-2")
        XCTAssertEqual(commands, [["seek", "456.125", "absolute+exact"]])
        session.stop()
        session.handle("user-data/fastio-source", "another")
        session.handle("user-data/fastio-source", "retry-3")
        XCTAssertEqual(sourceRequests, 0)
        XCTAssertEqual(commands.count, 1)
    }

    func testReplacementUsesExactPlayheadEvenWithResumeDisabledAndStartOverWins() {
        let bridge = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        let stream = Stream(url: "file:///isolated-fixture.mp4")
        Settings.shared.playback.alwaysResume = false
        bridge.play(stream: stream, title: "Fixture", itemID: "buffer-fixture", mediaType: .movie, replacementPosition: 6910.125)
        XCTAssertEqual(bridge.nowPlaying?.resumeSeconds, 6910.125)
        bridge.stop()
        bridge.play(stream: stream, title: "Fixture", itemID: "buffer-fixture", mediaType: .movie,
                    startFromBeginning: true, replacementPosition: 6910.125)
        XCTAssertEqual(bridge.nowPlaying?.resumeSeconds, 0)
        bridge.stop()
    }

    func testForeignTitleAndProfileCannotTriggerAnAction() {
        let session = movie()
        session.handle("playback-restart", nil)
        session.handle("paused-for-cache", true)
        for t in stride(from: 0, through: 90, by: 3) { session.sampleRecovery(now: Double(t), health: health(key: "other")) }
        let peer = Profile(name: "Other fixture", avatarEmoji: "B", avatarColorHex: "#333333")
        Settings.shared.profiles.append(peer)
        Settings.shared.activateProfile(id: peer.id)
        session.handle("user-data/fastio-source", "retry-1")
        session.handle("user-data/fastio-source", "another")
        for t in 91..<150 { session.sampleRecovery(now: Double(t), health: health()) }
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(sourceRequests, 0)
        session.stop()
    }
}
