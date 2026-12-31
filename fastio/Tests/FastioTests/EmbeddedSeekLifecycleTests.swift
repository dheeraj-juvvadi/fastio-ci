import XCTest
@testable import Fastio

/// Replay the event pump against the real session and its history writer.
/// The test hooks replace both mpv and the helper. No socket is opened.
@MainActor
final class EmbeddedSeekLifecycleTests: XCTestCase {
    private let duration = 10_606.944
    private let target = 2_145.429
    private let item = "seek-fixture-" + UUID().uuidString
    private let proxy = "http://127.0.0.1:43817/stream"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var previousDirectory: URL?
    private var commands: [[String]] = []
    private var states: [PlaybackState] = []
    private var completions = 0

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        previousDirectory = StoreLocation.overrideDirectory
        StoreLocation.overrideDirectory = directory
    }

    override func tearDown() async throws {
        WatchHistory.shared.removeRemote(itemID: item, season: nil, episode: nil)
        Settings.shared.flushPersistence()
        PersistenceWriter.shared.perform {}
        StoreLocation.overrideDirectory = previousDirectory
        try? FileManager.default.removeItem(at: directory)
    }

    private func movie(url: String? = nil, headers: [String: String] = [:],
                       lookup: (@MainActor () async -> ProviderSourceIssue?)? = nil) throws -> EmbeddedPlaybackSession {
        let identity = PlaybackIdentity(itemID: item, mediaType: .movie, title: "Fixture", resumeSeconds: 0,
                                        cacheKey: "fixture", durationSeconds: duration)
        let player = EmbeddedPlaybackSession(url: try XCTUnwrap(URL(string: url ?? proxy)), identity: identity,
            source: nil, torrentID: nil, fileID: nil, torboxKey: "", properties: [:], script: nil, timeline: nil,
            requestHeaders: headers, onState: { self.states.append($0) }, onTelemetry: { _ in },
            onNext: { XCTFail("Unexpected automatic advance") }, onAnotherSource: {},
            hooks: PlaybackTestHooks(events: AsyncStream { $0.finish() },
                                     embeddedCommand: { self.commands.append($0) }, sourceIssue: lookup))
        player.onNaturalEnd = { self.completions += 1 }
        player.start()
        player.handle("duration", duration)
        player.handle("playback-restart", 120.5)
        return player
    }

    private func failSeek(_ player: EmbeddedPlaybackSession) {
        player.handle("seek", target)
        player.handle("seeking", true)
        player.handle("time-pos", target)
        // The first restart can already read back the final position.
        player.handle("playback-restart", duration, atEOF: true)
        player.handle("seek", duration, atEOF: true)
        player.handle("time-pos", duration)
        player.handle("seeking", false)
    }

    private func waitForRetry() async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while commands.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(commands, [["seek", "2145.429", "absolute+exact"]])
    }

    func testKeepOpenFailurePreservesHistoryUntilTheRealLanding() async throws {
        let player = try movie()
        defer { player.stop() }
        failSeek(player)
        player.handle("eof-reached", true)
        player.handle("eof-reached", true)
        try await waitForRetry()
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(states.last, .buffering)
        XCTAssertEqual(player.playbackControlSample?.paused, false)
        player.flushProgress()
        let entry = try XCTUnwrap(WatchHistory.shared.entry(itemID: item))
        XCTAssertEqual(entry.positionSeconds, 120.5)
        XCTAssertFalse(entry.watched)
        player.handle("seek", target)
        player.handle("pause", true)
        player.handle("eof-reached", false)
        player.handle("playback-restart", 2_145.45)
        XCTAssertEqual(states.last, .playing)
        XCTAssertEqual(player.playbackControlSample?.position, 2_145.45)
        XCTAssertEqual(player.playbackControlSample?.paused, true)
        XCTAssertEqual(commands.count, 1)
        player.handle("pause", false)
        player.handle("time-pos", duration - 0.1)
        player.handle("eof-reached", true)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(states.last, .idle)
    }

    func testEarlyEOFWaitsForProofAndUsesOneRetryOnly() async throws {
        let player = try movie()
        defer { player.stop() }
        player.handle("seek", target)
        player.handle("eof-reached", true)
        XCTAssertTrue(commands.isEmpty)
        player.handle("playback-restart", target, atEOF: true)
        player.handle("seek", duration, atEOF: true)
        try await waitForRetry()
        XCTAssertEqual(completions, 0)
    }

    func testRealPauseDoesNotTriggerARecoveryReadOrUnpause() throws {
        let player = try movie()
        player.handle("pause", true)
        player.handle("seek", 600.0)
        player.handle("playback-restart", 600.0)
        XCTAssertEqual(player.playbackControlSample?.paused, true)
        failSeek(player)
        player.handle("eof-reached", true)
        guard case .failed = states.last else { return XCTFail("Paused read failure must stay visible") }
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(completions, 0)
    }

    func testASecondFailureSurfacesTheErrorWithoutReloadingOrMarkingWatched() async throws {
        let player = try movie()
        failSeek(player)
        player.handle("eof-reached", true)
        try await waitForRetry()
        player.handle("eof-reached", false)
        failSeek(player)
        player.handle("eof-reached", true)
        player.handle("end-file", "eof")
        player.handle("playback-restart", duration)
        guard case .failed = states.last else { return XCTFail("Expected a visible read failure") }
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(commands.count, 1)
        let entry = try XCTUnwrap(WatchHistory.shared.entry(itemID: item))
        XCTAssertEqual(entry.positionSeconds, 120.5)
        XCTAssertFalse(entry.watched)
    }

    func testRealEndFileNeverRetriesEvenAfterTheLastFrameJump() throws {
        let player = try movie()
        failSeek(player)
        // A terminal event supersedes even a queued keep-open check.
        player.handle("eof-reached", true)
        player.handle("end-file", "eof")
        guard case .failed = states.last else { return XCTFail("A closed file cannot be recovered in place") }
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(completions, 0)
    }

    func testDeliberateEndSeekSupersedesAnEarlierSeek() throws {
        let player = try movie()
        player.handle("seek", target)
        player.handle("seek", duration)
        player.handle("time-pos", duration)
        player.handle("playback-restart", duration, atEOF: true)
        player.handle("eof-reached", true)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(states.last, .idle)
        XCTAssertTrue(commands.isEmpty)
    }

    func testNewerGestureWhileCheckingTheHelperWins() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let started = expectation(description: "Checking the helper")
        let finished = expectation(description: "Released the old check")
        let player = try movie {
            started.fulfill()
            for await _ in gate.stream { break }
            finished.fulfill()
            return nil
        }
        defer { player.stop() }
        failSeek(player)
        player.handle("eof-reached", true)
        await fulfillment(of: [started], timeout: 2)
        player.handle("seek", 600.0)
        player.handle("playback-restart", 600.25)
        gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(player.playbackControlSample?.position, 600.25)
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(completions, 0)
    }

    func testDirectAndUnownedURLsKeepTheirExistingEndBehavior() throws {
        let sources: [(String, [String: String])] = [(proxy, ["X-Profile-Id": "fixture"]),
            (proxy + "?file=1", [:]), ("https://example.invalid/video.mkv", [:])]
        for (url, headers) in sources {
            let player = try movie(url: url, headers: headers)
            failSeek(player)
            player.handle("eof-reached", true)
            XCTAssertEqual(states.last, .idle)
        }
        XCTAssertEqual(completions, 3)
        XCTAssertTrue(commands.isEmpty)
    }
}
