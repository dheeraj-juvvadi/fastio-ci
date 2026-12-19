import XCTest
@testable import Fastio

final class LibraryStoreSaveTests: XCTestCase {
    private var directory: URL!
    private var originalURL: URL!

    override func setUp() async throws {
        originalURL = LibraryStore.fileURL
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-library-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        LibraryStore.fileURL = directory.appendingPathComponent("library.json")
    }

    override func tearDown() async throws {
        LibraryStore.shared.flushSavesForTests()
        LibraryStore.fileURL = originalURL
        try? FileManager.default.removeItem(at: directory)
    }

    func testSavePersistsThroughTheBackgroundWriter() throws {
        let item = MediaItem(id: "tt-\(UUID().uuidString)", type: .movie, name: "Async Save")
        let store = LibraryStore.shared
        store.save(item)
        store.flushSavesForTests()
        XCTAssertTrue(try persisted().contains { $0.id == item.id },
                      "the queued save must land on disk")

        store.remove(id: item.id, type: MediaType.movie.rawValue)
        store.flushSavesForTests()
        XCTAssertFalse(try persisted().contains { $0.id == item.id },
                       "the queued removal must win after the queued save")
    }

    private func persisted() throws -> [Fastio.LibraryItem] {
        let data = try Data(contentsOf: LibraryStore.fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([Fastio.LibraryItem].self, from: data)
    }
}
