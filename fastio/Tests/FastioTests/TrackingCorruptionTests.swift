import XCTest
@testable import Fastio

final class TrackingCorruptionTests: XCTestCase {
    func testUnreadableTrackingFileFallsBackAndIsKeptAside() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-tracking-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("tracking.json")
        let garbage = Data("[not a tracking document]".utf8)
        try garbage.write(to: file)

        let document = TrackingCredentialStore.load(from: file)

        XCTAssertTrue(document.profiles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try CorruptFileAssertions.preservedCopy(named: "tracking.json", in: directory), garbage)
    }
}
