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

    func testMovieRetriesInPlaceExactlyOnceWhenTransportReallyGoesIdle() {
        let session = movie()
        session.handle("playback-restart", nil)
        session.handle("time-pos", 1320.875)
        session.handle("paused-for-cache", true)
        for second in stride(from: 0, through: 120, by: 3) {
            session.sampleRecovery(now: Double(second), health: health())
        }
        XCTAssertEqual(commands, [["seek", "1320.875", "absolute+exact"]])
        XCTAssertEqual(states.last, .buffering)
        session.handle("paused-for-cache", false)
        XCTAssertEqual(states.last, .playing)
        XCTAssertEqual(session.playbackControlSample?.position, 1320.875)
        session.handle("user-data/fastio-source", "another")
        XCTAssertEqual(sourceRequests, 1)
        XCTAssertEqual(WatchHistory.shared.entry(itemID: "buffer-fixture", season: nil, episode: nil)?.positionSeconds, 1320.875)
        session.stop()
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
