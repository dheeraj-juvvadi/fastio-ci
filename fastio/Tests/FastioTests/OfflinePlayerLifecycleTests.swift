import XCTest
@testable import Fastio

/// Run this suite in its own process: the shared stores are bootstrapped only
/// after redirecting persistence to a disposable fixture directory.
@MainActor
final class OfflinePlayerLifecycleTests: XCTestCase {
    private var root: URL!
    private var first: Profile!
    private var second: Profile!
    private let itemID = "offline-player-fixture"

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("offline-player-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = root
        first = Profile(name: "Fixture A", avatarEmoji: "A", avatarColorHex: "#111111")
        second = Profile(name: "Fixture B", avatarEmoji: "B", avatarColorHex: "#222222")
        let settings = Settings.shared
        settings.profiles = [first, second]
        settings.perProfile = [first.id.uuidString: ProfileData(), second.id.uuidString: ProfileData()]
        settings.perProfile[first.id.uuidString]?.watchHistory = []
        settings.activateProfile(id: first.id)
    }

    override func tearDown() async throws {
        Settings.shared.flushPersistence()
        PersistenceWriter.shared.perform {}
        // Keep the override pointing at fixture state until the test process exits.
        try? FileManager.default.removeItem(at: root)
    }

    private func seed(position: Double = 70, watched: Bool = false) {
        WatchHistory.shared.replaceEntries([WatchHistoryEntry(id: itemID, itemID: itemID,
            mediaType: "movie", title: "Fixture", positionSeconds: position,
            durationSeconds: 240, watched: watched)])
    }

    private func session() -> EmbeddedPlaybackSession {
        EmbeddedPlaybackSession(url: URL(fileURLWithPath: "/fixture.mp4"),
            identity: PlaybackIdentity(itemID: itemID, mediaType: .movie, title: "Fixture",
                resumeSeconds: 0, durationSeconds: 240),
            source: nil, torrentID: nil, fileID: nil, torboxKey: "",
            properties: [:], script: nil, timeline: nil,
            onState: { _ in }, onTelemetry: { _ in }, onNext: {}, onAnotherSource: {},
            hooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
    }

    func testFileEntryForcesEmbeddedAcrossAllPreferencesAndHonorsIntent() {
        seed()
        Settings.shared.playback.alwaysResume = false
        for external in [false, true] {
            for embedded in [false, true] {
                Settings.shared.playback.externalPlayerEnabled = external
                Settings.shared.playback.embeddedPlayerEnabled = embedded
                let bridge = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
                bridge.play(stream: Stream(url: "file:///fixture.mp4"), title: "Fixture",
                    itemID: itemID, mediaType: .movie, resumeOverride: true)
                XCTAssertEqual(bridge.state, .buffering, "Must reach the embedded session hook")
                XCTAssertEqual(bridge.nowPlaying?.resumeSeconds, 70)
                bridge.play(stream: Stream(url: "file:///fixture.mp4"), title: "Fixture",
                    itemID: itemID, mediaType: .movie, startFromBeginning: true, resumeOverride: true)
                XCTAssertEqual(bridge.nowPlaying?.resumeSeconds, 0)
                bridge.stop()
                XCTAssertEqual(Settings.shared.playback.externalPlayerEnabled, external)
                XCTAssertEqual(Settings.shared.playback.embeddedPlayerEnabled, embedded)
            }
        }
    }

    func testExplicitlyWatchedTitleDoesNotResume() {
        seed(watched: true)
        let bridge = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        bridge.play(stream: Stream(url: "file:///fixture.mp4"), title: "Fixture",
            itemID: itemID, mediaType: .movie, resumeOverride: true)
        XCTAssertEqual(bridge.nowPlaying?.resumeSeconds, 0)
        let item = DownloadItem(title: "Fixture", sourceURL: "", itemID: itemID, mediaType: "movie",
            fileName: "fixture.mp4", state: .completed)
        XCTAssertNil(OfflinePlaybackCoordinator.resumePosition(item))
        bridge.stop()
    }

    func testPlayerEventsSeekAndClosePersistLatestPosition() throws {
        let player = session()
        player.start()
        player.handle("time-pos", 12.0)
        player.flushProgress()
        XCTAssertTrue(WatchHistory.shared.entries.isEmpty, "No progress before decoder readiness")
        player.handle("playback-restart", nil)
        player.handle("time-pos", 72.0)
        player.handle("pause", true)
        player.handle("time-pos", 35.0) // backwards seek must replace, not maximize
        player.stop()
        PersistenceWriter.shared.perform {}
        let rows = try XCTUnwrap(WatchHistory.read(from: WatchHistory.shared.fileURL))
        XCTAssertEqual(rows.first?.positionSeconds, 35)
        XCTAssertEqual(rows.first?.itemID, itemID)
    }

    func testProfileSwitchNeverExposesOldResumeAndRejectsOldSessionWrites() throws {
        seed()
        Settings.shared.stashActiveWatchHistory()
        let player = session()
        player.start()
        player.handle("playback-restart", nil)
        player.handle("time-pos", 90.0)
        Settings.shared.activateProfile(id: second.id)
        XCTAssertNil(WatchHistory.shared.entry(itemID: itemID), "Pending history read must not expose A in B")
        player.flushProgress()
        player.stop()
        PersistenceWriter.shared.perform {}
        let firstRows = try XCTUnwrap(WatchHistory.read(from: Settings.historyFile(profileKey: first.id.uuidString)))
        XCTAssertEqual(firstRows.first?.positionSeconds, 70)
        let secondRows = WatchHistory.read(from: Settings.historyFile(profileKey: second.id.uuidString)) ?? []
        XCTAssertTrue(secondRows.isEmpty, "A's late player events must never write to B")
    }
}
