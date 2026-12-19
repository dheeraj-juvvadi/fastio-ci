import XCTest
@testable import Fastio

final class SubtitleMkvIndexTests: XCTestCase {
    private func element(_ id: [UInt8], _ payload: [UInt8]) -> [UInt8] {
        let size = payload.count
        let encoded: [UInt8] = size < 127 ? [UInt8(0x80 | size)] : [UInt8(0x40 | (size >> 8)), UInt8(size & 0xff)]
        return id + encoded + payload
    }

    private func integer(_ value: Int) -> [UInt8] {
        if value < 256 { return [UInt8(value)] }
        if value < 65_536 { return [UInt8(value >> 8), UInt8(value & 0xff)] }
        return [UInt8(value >> 16), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
    }

    private func fixture(trackType: UInt8 = 17) -> [UInt8] {
        let track = element([0xae], element([0xd7], [3]) + element([0x83], [trackType]))
        let tracks = element([0x16, 0x54, 0xae, 0x6b], track)
        let info = element([0x15, 0x49, 0xa9, 0x66], element([0x2a, 0xd7, 0xb1], integer(1_000_000)))
        let cues = (0..<50).flatMap { index -> [UInt8] in
            let time = element([0xb3], integer(index * 2_350 + 1_200))
            return element([0xbb], time + element([0xb7], element([0xf7], [3])))
        }
        let segment = element([0x18, 0x53, 0x80, 0x67], info + tracks + element([0x1c, 0x53, 0xbb, 0x6b], cues))
        return element([0x1a, 0x45, 0xdf, 0xa3], []) + segment
    }

    func testReadSubtitleCueTimesWithoutMedia() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        try Data(fixture()).write(to: path)
        let references = try await SubtitleMkvIndex(url: path).read()
        XCTAssertEqual(references.count, 1)
        XCTAssertEqual(references[0].count, 50)
        XCTAssertEqual(references[0][0], 1.2, accuracy: 0.001)
        XCTAssertEqual(references[0][49], 116.35, accuracy: 0.001)
    }

    func testRejectVideoOnlyIndex() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        try Data(fixture(trackType: 1)).write(to: path)
        do { _ = try await SubtitleMkvIndex(url: path).read(); XCTFail("Video timing must not be used as dialogue") }
        catch { XCTAssertTrue(error is SubtitleSyncError) }
    }

    func testMalformedEBMLAndOversizeSidecar() async throws {
        XCTAssertThrowsError(try SubtitleEBML.header([0]))
        XCTAssertThrowsError(try SubtitleEBML.header([0x1a, 0x45]))
        XCTAssertTrue(SubtitleEBML.children([0x81, 0x88, 0]).isEmpty)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        try Data(repeating: 0, count: 33).write(to: path)
        do { _ = try await SubtitleSyncFetch.read(path, limit: 32); XCTFail("The read must be bounded") }
        catch { XCTAssertTrue(error is SubtitleSyncError) }
    }
}
