import XCTest

enum CorruptFileAssertions {
    static func preservedCopy(named name: String, in directory: URL) throws -> Data {
        let matches = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("\(name).bak-") }
        XCTAssertEqual(matches.count, 1, "expected exactly one preserved copy of \(name)")
        return try Data(contentsOf: try XCTUnwrap(matches.first))
    }
}
