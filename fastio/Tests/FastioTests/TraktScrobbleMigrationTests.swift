import XCTest
@testable import Fastio

final class TraktScrobbleMigrationTests: XCTestCase {
    func testInterruptedMigrationRetainsOneDeliveryAcrossScans() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("pending-scrobble.json")
        let folder = root.appendingPathComponent("pending-scrobble")
        let entry = WatchHistoryEntry(id: "show:1:2", itemID: "show", mediaType: "series",
                                     title: "Show", season: 1, episode: 2)
        let stop = PendingScrobbleStop(entry: entry, percent: 42, profileID: UUID(), provider: .trakt)
        XCTAssertTrue(PendingScrobbleStopStore.save(stop, to: legacy))
        try Data().write(to: folder)
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
        let staged = try XCTUnwrap(PendingScrobbleStopStore.load(from: legacy))
        let id = try XCTUnwrap(staged.deliveryID)
        try FileManager.default.removeItem(at: folder)

        XCTAssertEqual(PendingScrobbleStopStore.loadAll(in: root), [staged])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(PendingScrobbleStopStore.loadAll(in: root), [staged])
        PendingScrobbleStopStore.clearDelivery(id, in: root)
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }
}
