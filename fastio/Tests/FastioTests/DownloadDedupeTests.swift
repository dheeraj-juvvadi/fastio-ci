import XCTest
@testable import Fastio

@MainActor
final class DownloadDedupeTests: XCTestCase {
    private var directory: URL!
    private var manager: DownloadManager!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-dedupe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StubURLProtocol.install { _ in
            StubURLProtocol.Reply(headers: ["Content-Length": "4"], body: Data("data".utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        manager = DownloadManager(
            configuration: configuration,
            mintOverride: { _, _ in throw DownloadError.message("no provider in tests") },
            rootURL: directory,
            file: directory.appendingPathComponent("downloads.json")
        )
    }

    override func tearDownWithError() throws {
        manager = nil
        StubURLProtocol.uninstall()
        try? FileManager.default.removeItem(at: directory)
    }

    func testSecondEnqueueOfTheSameTorrentIsIgnored() {
        manager.enqueue(title: "Show S01E01", subtitle: nil, poster: nil, url: nil,
                        infoHash: "ABC123", fileIdx: 0, sizeBytes: 10)
        manager.enqueue(title: "Show S01E01", subtitle: nil, poster: nil, url: nil,
                        infoHash: "abc123", fileIdx: 0, sizeBytes: 10)
        XCTAssertEqual(manager.items.count, 1)
    }

    func testDifferentFileOfTheSameTorrentIsAllowed() {
        manager.enqueue(title: "Pack", subtitle: nil, poster: nil, url: nil,
                        infoHash: "abc123", fileIdx: 0)
        manager.enqueue(title: "Pack", subtitle: nil, poster: nil, url: nil,
                        infoHash: "abc123", fileIdx: 1)
        XCTAssertEqual(manager.items.count, 2)
    }

    func testSameEpisodeFromAnotherSourceIsIgnored() {
        manager.enqueue(title: "Show S01E02", subtitle: nil, poster: nil,
                        url: URL(string: "https://stub.invalid/first"),
                        infoHash: nil, itemID: "tt9", mediaType: "series", season: 1, episode: 2)
        manager.enqueue(title: "Show S01E02", subtitle: nil, poster: nil,
                        url: URL(string: "https://stub.invalid/second"),
                        infoHash: nil, itemID: "tt9", mediaType: "series", season: 1, episode: 2)
        XCTAssertEqual(manager.items.count, 1)
    }

    func testACompletedDownloadMayBeFetchedAgain() {
        let completed = item("T.mkv", state: .completed)
        let candidate = item("T (2).mkv", state: .queued)
        XCTAssertFalse(DownloadManager.isDuplicate(completed, candidate))
        XCTAssertTrue(DownloadManager.isDuplicate(item("T.mkv", state: .paused), candidate))
    }

    private func item(_ name: String, state: DownloadState) -> DownloadItem {
        var item = DownloadItem(title: "T", subtitle: nil, poster: nil, itemID: nil,
                                mediaType: nil, season: nil, episode: nil, fileName: name,
                                infoHash: "abc123", fileIdx: 0, sizeBytes: nil,
                                torrentID: nil, fileID: nil, bytesTotal: nil, error: nil)
        item.state = state
        return item
    }
}
