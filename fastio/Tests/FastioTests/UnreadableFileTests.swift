import XCTest
@testable import Fastio

@MainActor
final class UnreadableFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func corrupt(_ name: String, _ text: String, modified: TimeInterval? = nil) throws -> URL {
        let file = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        if let modified {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: modified)],
                ofItemAtPath: file.path
            )
        }
        return file
    }

    func testKeepsFiveBackupsAndArchivesTheOldest() throws {
        for index in 0..<7 {
            let file = try corrupt("auth.json", "copy-\(index)", modified: 1_000_000 + Double(index))
            UnreadableFile.preserve(file)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let backups = names.filter { $0.hasPrefix("auth.json.bak-") }
        XCTAssertEqual(backups.count, UnreadableFile.keepLimit)
        let archivedNames = try FileManager.default.contentsOfDirectory(
            atPath: directory.appendingPathComponent(UnreadableFile.archiveFolderName).path
        )
        XCTAssertEqual(archivedNames.count, 2)

        let kept = try backups.map { try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8) }
        let archived = try archivedNames.map {
            try String(contentsOf: directory
                .appendingPathComponent(UnreadableFile.archiveFolderName)
                .appendingPathComponent($0), encoding: .utf8)
        }
        XCTAssertEqual(Set(kept), Set(["copy-2", "copy-3", "copy-4", "copy-5", "copy-6"]))
        XCTAssertEqual(Set(archived), Set(["copy-0", "copy-1"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("auth.json").path))
    }

    func testMediaServerConnectionsCorruptFileIsKept() throws {
        let garbage = Data("[not connections]".utf8)
        try garbage.write(to: directory.appendingPathComponent("media-servers.json"))
        let loaded = MediaServerStore.loadConnections(
            from: directory.appendingPathComponent("media-servers.json")
        )
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertEqual(
            try CorruptFileAssertions.preservedCopy(named: "media-servers.json", in: directory),
            garbage
        )
    }

    func testPluginRepositoriesCorruptFileIsKept() throws {
        let garbage = Data("[not repositories]".utf8)
        try garbage.write(to: directory.appendingPathComponent("plugins.json"))
        let loaded = PluginStore.loadRepositories(from: directory.appendingPathComponent("plugins.json"))
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertEqual(
            try CorruptFileAssertions.preservedCopy(named: "plugins.json", in: directory),
            garbage
        )
    }

    func testEnrichmentCorruptFileIsKept() throws {
        let file = try corrupt("enrichment.json", "[not enrichment]")
        let loaded = EnrichmentStore.loadSettings(from: file)
        XCTAssertEqual(loaded, EnrichmentSettings())
        XCTAssertEqual(try CorruptFileAssertions.preservedCopy(named: "enrichment.json", in: directory),
                       Data("[not enrichment]".utf8))
    }

    func testBackendCorruptFileIsKept() throws {
        let file = try corrupt("backend.json", "{not backend}")
        XCTAssertNil(BackendConfiguration.read(from: file))
        XCTAssertEqual(try CorruptFileAssertions.preservedCopy(named: "backend.json", in: directory),
                       Data("{not backend}".utf8))
    }
}
