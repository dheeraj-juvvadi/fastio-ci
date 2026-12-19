import XCTest
@testable import Fastio

@MainActor
final class DownloadQueueRecoveryTests: XCTestCase {
    func testUnreadableQueueFallsBackAndIsKeptAside() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-downloads-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("downloads.json")
        let garbage = Data(#"[{"title": 7}]"#.utf8)
        try garbage.write(to: file)

        let items = DownloadManager.readItems(from: file)

        XCTAssertTrue(items.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try CorruptFileAssertions.preservedCopy(named: "downloads.json", in: directory), garbage)
    }
}
