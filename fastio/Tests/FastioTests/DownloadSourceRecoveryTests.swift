import XCTest
@testable import Fastio

@MainActor
final class DownloadSourceRecoveryTests: XCTestCase {
    private var root: URL!
    private var queue: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("download-source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        queue = root.appendingPathComponent("downloads.json")
    }

    override func tearDown() async throws {
        StubURLProtocol.uninstall()
        try? FileManager.default.removeItem(at: root)
    }

    func testReselectAfterRelaunchResumesSameFileWithRequiredHeaders() async throws {
        let url = URL(string: "https://stub.invalid/video.mkv?token=private")!
        let original = DownloadItem(title: "Movie", sourceURL: url.absoluteString,
                                    requestHeaders: ["Authorization": "Bearer private"],
                                    itemID: "tt1", mediaType: "movie", fileName: "Movie.mkv",
                                    bytesReceived: 4, bytesTotal: 8, state: .paused)
        try JSONEncoder().encode([original]).write(to: queue)
        try Data("HEAD".utf8).write(to: root.appendingPathComponent("Movie.mkv.part"))
        let disk = try String(contentsOf: queue, encoding: .utf8)
        XCTAssertFalse(disk.contains("private"))
        XCTAssertFalse(disk.contains("Authorization"))
        StubURLProtocol.install { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=4-")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://source.invalid/")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "SourceAgent")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer refreshed")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
            return StubURLProtocol.Reply(status: 206,
                headers: ["Content-Range": "bytes 4-7/8", "Content-Length": "4"], body: Data("TAIL".utf8))
        }
        let manager = makeManager()
        manager.resume(original.id)
        XCTAssertEqual(manager.items.first?.state, .failed)
        manager.enqueue(title: "Movie", subtitle: nil, poster: nil, url: url,
                        requestHeaders: ["Referer": "https://source.invalid/", "User-Agent": "SourceAgent",
                                         "Authorization": "Bearer refreshed", "Range": "bytes=999-", "Accept-Encoding": "gzip"],
                        itemID: "tt1", mediaType: "movie")
        try await waitUntilSettled(manager)
        XCTAssertEqual(manager.items.count, 1)
        XCTAssertEqual(manager.items.first?.id, original.id)
        XCTAssertEqual(manager.items.first?.fileName, "Movie.mkv")
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Movie.mkv"), encoding: .utf8), "HEADTAIL")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testDifferentSourceRestartsExistingRowWithoutMixingPartialBytes() async throws {
        let original = DownloadItem(title: "Movie", sourceURL: "https://stub.invalid/old.mkv",
                                    itemID: "tt1", mediaType: "movie", fileName: "Movie.mkv",
                                    bytesReceived: 4, bytesTotal: 8, state: .failed)
        try JSONEncoder().encode([original]).write(to: queue)
        let part = root.appendingPathComponent("Movie.mkv.part")
        let stripes = ParallelFileTransfer.folder(part)
        try FileManager.default.createDirectory(at: stripes, withIntermediateDirectories: true)
        try Data("old-segment".utf8).write(to: stripes.appendingPathComponent("1"))
        try Data(#""v1""#.utf8).write(to: part.appendingPathExtension("etag"))
        try Data("OLD!".utf8).write(to: part)
        StubURLProtocol.install { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Range"))
            return StubURLProtocol.Reply(headers: ["Content-Length": "4"], body: Data("NEW!".utf8))
        }
        let manager = makeManager()
        manager.enqueue(title: "Movie", subtitle: nil, poster: nil,
                        url: URL(string: "https://stub.invalid/new.mkv"), itemID: "tt1", mediaType: "movie")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stripes.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.appendingPathExtension("etag").path))
        try await waitUntilSettled(manager)
        XCTAssertEqual(manager.items.count, 1)
        XCTAssertEqual(manager.items.first?.id, original.id)
        XCTAssertEqual(manager.items.first?.state, .completed)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Movie.mkv"), encoding: .utf8), "NEW!")
    }

    private func makeManager() -> DownloadManager {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return DownloadManager(configuration: configuration, rootURL: root, file: queue)
    }

    private func waitUntilSettled(_ manager: DownloadManager) async throws {
        for _ in 0..<100 where manager.items.first?.state == .queued || manager.items.first?.state == .downloading {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
