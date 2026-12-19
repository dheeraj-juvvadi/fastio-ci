import XCTest
@testable import Fastio

@MainActor
final class DownloadRelaunchTests: XCTestCase {
    private var root: URL!
    private var queue: URL!

    override func setUp() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-relaunch-\(UUID().uuidString)")
        root = base.appendingPathComponent("Movies", isDirectory: true)
        queue = base.appendingPathComponent("downloads.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: queue.deletingLastPathComponent(), withIntermediateDirectories: true
        )
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private func decodeItems() throws -> [DownloadItem] {
        try JSONDecoder().decode([DownloadItem].self, from: Data(contentsOf: queue))
    }

    func testRelaunchPausesEverythingAndStripsURLFromDisk() throws {
        var downloading = DownloadItem(
            title: "A", sourceURL: "https://cdn/token", fileName: "a.mp4",
            infoHash: "hash", bytesReceived: 4, bytesTotal: 10, state: .downloading
        )
        downloading.id = UUID()
        var queued = DownloadItem(
            title: "B", fileName: "b.mp4", infoHash: "hash2", state: .queued
        )
        queued.id = UUID()
        try Data("abcd".utf8).write(to: root.appendingPathComponent("a.mp4"))
        try Data("ab".utf8).write(to: root.appendingPathComponent("b.mp4"))

        var raw = try JSONEncoder().encode([downloading, queued])
        var objects = try JSONSerialization.jsonObject(with: raw) as! [[String: Any]]
        objects[0]["sourceURL"] = "https://cdn/token"
        raw = try JSONSerialization.data(withJSONObject: objects)
        try raw.write(to: queue)

        let manager = DownloadManager(rootURL: root, file: queue)

        XCTAssertEqual(manager.items.count, 2)
        for item in manager.items {
            XCTAssertEqual(item.state, .paused, "\(item.title) must be paused on relaunch")
            XCTAssertEqual(item.sourceURL, "", "token URL must not be restored")
        }
        let stored = try decodeItems()
        XCTAssertEqual(stored.count, 2)
        let disk = try String(contentsOf: queue, encoding: .utf8)
        XCTAssertFalse(disk.contains("http"), "queue JSON must not persist a token URL")
        let mode = try FileManager.default.attributesOfItem(atPath: queue.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
}
