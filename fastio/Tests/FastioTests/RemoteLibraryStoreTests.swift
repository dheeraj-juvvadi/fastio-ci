import XCTest
@testable import Fastio

@MainActor
final class RemoteLibraryStoreTests: XCTestCase {
    func testPersistCreatesTheCacheDirectoryAndRoundTrips() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-remote-\(UUID().uuidString)", isDirectory: true)
        let file = directory.appendingPathComponent("nested/snapshot.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        var snapshot = RemoteLibrarySnapshot()
        snapshot.watchedKeys = ["movie:1", "show:2:1:3"]
        snapshot.fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)

        try await RemoteLibraryStore.persist(snapshot, to: file)

        let data = try Data(contentsOf: file)
        let decoded = try JSONDecoder().decode(RemoteLibrarySnapshot.self, from: data)
        XCTAssertEqual(decoded.fetchedAt, snapshot.fetchedAt)
        XCTAssertEqual(decoded.watchedKeys, snapshot.watchedKeys)
    }
}
