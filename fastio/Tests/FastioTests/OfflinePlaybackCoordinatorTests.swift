import XCTest
@testable import Fastio

@MainActor
final class OfflinePlaybackCoordinatorTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("offline-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func completed() throws -> DownloadItem {
        try Data("video".utf8).write(to: root.appendingPathComponent("Episode #1.mkv"))
        return DownloadItem(title: "Series", poster: "poster", itemID: "tt123", mediaType: "series",
            season: 2, episode: 3, fileName: "Episode #1.mkv", bytesReceived: 5,
            bytesTotal: 5, state: .completed)
    }

    func testCompletedFileDispatchPreservesCatalogIdentityAndResumeIntent() throws {
        let item = try completed()
        var requests: [OfflinePlaybackCoordinator.Request] = []
        let coordinator = OfflinePlaybackCoordinator { requests.append($0) }
        try coordinator.play(item, rootURL: root)
        try coordinator.play(item, rootURL: root, startFromBeginning: true)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].itemID, "tt123")
        XCTAssertEqual(requests[0].mediaType, .series)
        XCTAssertEqual(requests[0].item.season, 2)
        XCTAssertEqual(requests[0].item.episode, 3)
        XCTAssertTrue(requests[0].url.isFileURL)
        XCTAssertEqual(requests[0].url.lastPathComponent, "Episode #1.mkv")
        XCTAssertFalse(requests[0].startFromBeginning)
        XCTAssertTrue(requests[1].startFromBeginning)
    }

    func testPartialMissingTruncatedAndEscapedFilesNeverReachPlayer() throws {
        var item = try completed()
        var calls = 0
        let coordinator = OfflinePlaybackCoordinator { _ in calls += 1 }
        item.state = .paused
        XCTAssertThrowsError(try coordinator.play(item, rootURL: root))
        item.state = .completed
        item.bytesTotal = 6
        XCTAssertThrowsError(try coordinator.play(item, rootURL: root))
        item.fileName = "../outside.mkv"
        XCTAssertThrowsError(try coordinator.play(item, rootURL: root))
        item.fileName = "missing.mkv"
        XCTAssertThrowsError(try coordinator.play(item, rootURL: root))
        XCTAssertEqual(calls, 0)
    }

    func testSymlinkOutsideDownloadsIsRejected() throws {
        var item = try completed()
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID()).mkv")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("video".utf8).write(to: outside)
        item.fileName = "link.mkv"
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(item.fileName), withDestinationURL: outside)
        XCTAssertThrowsError(try OfflinePlaybackCoordinator.localFile(item, rootURL: root))
    }

    func testLegacyItemUsesStableOfflineHistoryIdentity() throws {
        var item = try completed()
        item.itemID = nil
        let request = OfflinePlaybackCoordinator.Request(item: item, url: root, startFromBeginning: false)
        XCTAssertEqual(request.itemID, "offline:\(item.id.uuidString)")
    }

    func testProfileQueuesAreIsolatedAndLegacyMigrationHasOneOwner() throws {
        let item = try completed()
        let queue = root.appendingPathComponent("downloads.json")
        try JSONEncoder().encode([item]).write(to: queue)
        let manager = DownloadManager(rootURL: root, file: queue)
        let first = UUID(), second = UUID()
        manager.selectProfile(first, migrateLegacy: true)
        XCTAssertEqual(manager.items.map(\.id), [item.id])
        let ownedFile = manager.rootURL.appendingPathComponent(item.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownedFile.path))
        manager.selectProfile(second)
        XCTAssertTrue(manager.items.isEmpty)
        manager.delete(item.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownedFile.path))
        manager.selectProfile(first)
        XCTAssertEqual(manager.items.map(\.id), [item.id])
        manager.selectProfile(second, migrateLegacy: true)
        XCTAssertTrue(manager.items.isEmpty)
    }

    func testMissingCompletedFileBecomesRecoverableAfterRelaunch() throws {
        let item = try completed()
        let queue = root.appendingPathComponent("downloads.json")
        try JSONEncoder().encode([item]).write(to: queue)
        try FileManager.default.removeItem(at: root.appendingPathComponent(item.fileName))
        let manager = DownloadManager(rootURL: root, file: queue)
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertNotNil(manager.items.first?.error)
        XCTAssertEqual(manager.items.first?.bytesReceived, 0)
    }
    func testResumeLookupTracksActiveHistorySnapshotAndEpisode() throws {
        let item = try completed()
        let history = WatchHistory.shared
        let saved = history.entries
        defer { history.replaceEntries(saved) }
        let row = WatchHistoryEntry(id: WatchHistory.key(itemID: "tt123", season: 2, episode: 3),
            itemID: "tt123", mediaType: "series", title: "Series", positionSeconds: 240,
            durationSeconds: 1800, season: 2, episode: 3)
        history.replaceEntries([row])
        XCTAssertEqual(OfflinePlaybackCoordinator.resumePosition(item), 240)
        var otherEpisode = item
        otherEpisode.episode = 4
        XCTAssertNil(OfflinePlaybackCoordinator.resumePosition(otherEpisode))
        // Profile activation replaces the snapshot; no resume leaks from A to B.
        history.replaceEntries([])
        XCTAssertNil(OfflinePlaybackCoordinator.resumePosition(item))
        var nearEnd = row
        nearEnd.positionSeconds = 1795
        history.replaceEntries([nearEnd])
        XCTAssertNil(OfflinePlaybackCoordinator.resumePosition(item))
    }

    func testProfileSwitchDuringMintCannotWriteIntoNextProfile() async throws {
        let queue = root.appendingPathComponent("downloads.json")
        var release: CheckedContinuation<URL, Never>?
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.install { _ in
            XCTFail("A cancelled profile must not start an HTTP request")
            return StubURLProtocol.Reply(status: 500)
        }
        defer { StubURLProtocol.uninstall() }
        let manager = DownloadManager(configuration: configuration, mintOverride: { _, _ in
            await withCheckedContinuation { release = $0 }
        }, rootURL: root, file: queue)
        let first = UUID(), second = UUID()
        manager.selectProfile(first)
        manager.enqueue(title: "Old profile", subtitle: nil, poster: nil, url: nil, infoHash: "abc")
        for _ in 0..<100 where release == nil { await Task.yield() }
        let pending = try XCTUnwrap(release)
        let originalID = try XCTUnwrap(manager.items.first?.id)
        manager.selectProfile(second)
        pending.resume(returning: URL(string: "https://stub.invalid/private")!)
        for _ in 0..<100 where manager.activeID != nil { await Task.yield() }
        XCTAssertNil(manager.activeID)
        XCTAssertTrue(manager.items.isEmpty)
        manager.selectProfile(first)
        XCTAssertEqual(manager.items.first?.id, originalID)
        XCTAssertEqual(manager.items.first?.state, .paused)
        XCTAssertEqual(manager.items.first?.bytesReceived, 0)
    }

}
