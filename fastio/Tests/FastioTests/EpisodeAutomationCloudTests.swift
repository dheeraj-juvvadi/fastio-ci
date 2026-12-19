import XCTest
@testable import Fastio

final class EpisodeAutomationCloudTests: XCTestCase {
    private typealias F = EpisodeAutomationFixture
    private func fixtureCopy() throws -> EpisodeAutomationCopy {
        let source = try XCTUnwrap(F.source())
        return try XCTUnwrap(EpisodeAutomationQueue.copies(downloads: [F.download()], sources: [source],
                                                          enabled: true, now: F.now).first)
    }

    private func hold(_ board: CloudBoard, downloads: [DownloadItem] = [], active: UUID? = nil,
                      playing: Bool = false, offset: TimeInterval = 0) -> EpisodeAutomationQueue.Hold? {
        EpisodeAutomationQueue.hold(board: board, downloads: downloads, activeID: active, playing: playing,
                                    now: F.now.addingTimeInterval(offset))
    }

    func testOnlyAnIdleCompleteBoardAdmitsASeparateCopy() {
        let board = F.board([F.cloud()])
        XCTAssertEqual(board.slots.capacity, 3)
        XCTAssertNil(hold(board, downloads: [F.download()]))
        XCTAssertEqual(hold(board, playing: true), .playback)
        XCTAssertEqual(hold(board, active: UUID()), .local)
        XCTAssertEqual(hold(board, downloads: [F.download(state: .queued)]), .local)
        XCTAssertEqual(hold(board, downloads: [F.download(state: .downloading)]), .local)
        XCTAssertEqual(hold(board, offset: 120), .refresh)
        XCTAssertEqual(hold(board, offset: -1), .refresh)
        XCTAssertEqual(hold(F.board(plan: nil)), .refresh)
        XCTAssertEqual(hold(F.board(plan: 0)), .refresh)
        XCTAssertEqual(hold(F.board(failures: [.web])), .refresh)
    }

    func testPartialProviderQueueAndTransfersNeverImplySpareCapacity() {
        var board = F.board()
        board.extras.queueFailures = [.usenet]
        XCTAssertEqual(hold(board), .refresh)
        board.extras.queueFailures = []
        board.extras.transfersFailed = true
        XCTAssertEqual(hold(board), .refresh)
        board.extras.transfersFailed = false
        board.activeTransferIDs.insert("export")
        XCTAssertEqual(hold(board), .cloud)
        board.activeTransferIDs.removeAll()
        board.slots.used = 3
        XCTAssertEqual(hold(board), .cloud)
    }

    func testQueuedAndActiveProviderJobsWinEvenWhenThereAreSpareSlots() {
        var job = LibraryCloudItem(kind: .web, providerID: "11", name: "Archive", status: "queued",
                                   ready: false, files: [])
        job.activity.inQueue = true
        let board = F.board([F.cloud()], queued: [job])
        XCTAssertEqual(board.slots.queue, [job.id])
        XCTAssertEqual(hold(board), .cloud)
        job.activity.inQueue = false
        job.activity.active = true
        let live = LibraryCloudItem(kind: .web, providerID: "11", name: "Archive", status: "downloading",
                                    ready: false, files: [], activity: job.activity)
        XCTAssertEqual(hold(F.board([live])), .cloud)
        XCTAssertEqual(F.board([live]).slots.used, 1)
    }

    func testMatchingReadyProviderFileUsesItsIDAndLeavesProviderCountsUntouched() throws {
        let cloud = F.cloud()
        let board = F.board([cloud])
        let file = try XCTUnwrap(EpisodeAutomationQueue.ownedFile(try fixtureCopy(), board: board, now: F.now))
        XCTAssertEqual(file.jobID, cloud.id)
        XCTAssertEqual(file.fileID, "id:9") // The addon's index is 72.
        XCTAssertEqual(file.bytes, 2000)
        XCTAssertEqual(board.slots.used, 0)
        XCTAssertTrue(board.slots.queue.isEmpty)
        XCTAssertEqual(board.jobs.count, 1)
    }

    func testAbsentUnaddressableWrongOrAmbiguousCloudFileNeverFallsBackToMagnet() throws {
        let target = try fixtureCopy()
        XCTAssertNil(EpisodeAutomationQueue.ownedFile(target, board: F.board(), now: F.now))
        let invalid = [
            F.cloud(id: "0"), F.cloud(fileID: "-1"), F.cloud(fileID: "opaque"),
            F.cloud(bytes: 0), F.cloud(bytes: nil), F.cloud(bytes: 1999),
            F.cloud(name: "Harbour.S02E03.720p.mkv"), F.cloud(name: "Harbour.S02E04.1080p.mkv"),
            F.cloud(name: "Harbour.S02E03-E04.1080p.mkv"), F.cloud(name: "Harbour.S02E03.sample.1080p.mkv")
        ]
        for item in invalid {
            XCTAssertNil(EpisodeAutomationQueue.ownedFile(target, board: F.board([item]), now: F.now), item.name)
        }
        let ambiguous = F.board([F.cloud(), F.cloud(id: "24")])
        XCTAssertNil(EpisodeAutomationQueue.ownedFile(target, board: ambiguous, now: F.now))
    }

    func testAirlockedInfectedEvictedExpiredAndWrongHashAreNeverHandedOff() throws {
        let target = try fixtureCopy()
        func match(_ item: LibraryCloudItem) -> EpisodeAutomationQueue.File? {
            EpisodeAutomationQueue.ownedFile(target, board: F.board([item]), now: F.now)
        }
        var item = F.cloud()
        item.activity.airlocked = true
        XCTAssertNil(match(item))
        item = F.cloud()
        item.activity.present = false
        XCTAssertNil(match(item))
        item = F.cloud()
        item.activity.expires = F.now
        XCTAssertNil(match(item))
        item = F.cloud()
        item.hash = F.originalHash
        XCTAssertNil(match(item))
        item = F.cloud()
        var infected = item.files[0]
        infected.infected = true
        let infectedItem = LibraryCloudItem(kind: .torrent, providerID: "23", name: item.name, status: "cached",
                                    ready: true, files: [infected], hash: F.candidateHash)
        XCTAssertNil(match(infectedItem))
    }

    func testConflictingFilePathAndNameCannotIdentifyTheEpisode() throws {
        let target = try fixtureCopy()
        let member = LibraryCloudFile(providerID: "9", name: "Harbour.S02E04.1080p.mkv", size: 2000,
                                      mime: "video/x-matroska", path: "Season 02/Harbour.S02E03.1080p.mkv")
        let cloud = LibraryCloudItem(kind: .torrent, providerID: "23", name: "Harbour", status: "cached",
                                     ready: true, files: [member], hash: F.candidateHash)
        XCTAssertNil(EpisodeAutomationQueue.ownedFile(target, board: F.board([cloud]), now: F.now))
    }
}
