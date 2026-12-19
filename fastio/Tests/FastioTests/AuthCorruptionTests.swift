import XCTest
@testable import Fastio

@MainActor
final class AuthCorruptionTests: XCTestCase {
    func testUnreadableAuthFileFallsBackAndIsKeptAside() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("auth.json")
        let garbage = Data(#"{"accessToken":"unterminated""#.utf8)
        try garbage.write(to: file)

        let stored = AuthStore.load(from: file)

        XCTAssertNil(stored.accessToken)
        XCTAssertNil(stored.refreshToken)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try CorruptFileAssertions.preservedCopy(named: "auth.json", in: directory), garbage)
    }
}
