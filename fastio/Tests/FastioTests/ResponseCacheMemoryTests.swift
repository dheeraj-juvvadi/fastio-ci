import XCTest
@testable import Fastio

final class ResponseCacheMemoryTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        ResponseCache.diskDirectoryOverride = directory
        await ResponseCache.shared.resetForTests()
        await ResponseCache.shared.setMemoryLimitForTests(1_000)
    }

    override func tearDown() async throws {
        await ResponseCache.shared.resetForTests()
        ResponseCache.diskDirectoryOverride = nil
        try? FileManager.default.removeItem(at: directory)
    }

    func testMemoryStaysUnderTheByteCap() async {
        await ResponseCache.shared.store("a", data: Data(repeating: 1, count: 600))
        await ResponseCache.shared.store("b", data: Data(repeating: 2, count: 600))
        let bytes = await ResponseCache.shared.memoryBytesCountForTests
        let count = await ResponseCache.shared.memoryEntryCountForTests
        XCTAssertLessThanOrEqual(bytes, 1_000, "the byte cap must evict, not just count entries")
        XCTAssertEqual(count, 1)
    }

    func testReplacingAKeyDoesNotDoubleCountBytes() async {
        await ResponseCache.shared.store("a", data: Data(repeating: 1, count: 600))
        await ResponseCache.shared.store("a", data: Data(repeating: 2, count: 600))
        let bytes = await ResponseCache.shared.memoryBytesCountForTests
        XCTAssertEqual(bytes, 600)
    }

    func testDiskOnlyResponseStaysOffHeapAcrossReads() async {
        let bytes = Data(repeating: 1, count: 600)
        await ResponseCache.shared.store("catalog", data: bytes, retainInMemory: false)
        let entry = await ResponseCache.shared.lookup("catalog", retainInMemory: false)
        let resident = await ResponseCache.shared.memoryBytesCountForTests
        XCTAssertEqual(entry?.data, bytes)
        XCTAssertEqual(resident, 0)
    }

    func testMemoryEvictionPreservesResponsesAfterDiskWriteFailure() async throws {
        let bytes = Data(repeating: 1, count: 600)
        await ResponseCache.shared.store("disk", data: bytes)
        let invalid = directory.appendingPathComponent("not-a-directory")
        try bytes.write(to: invalid)
        ResponseCache.diskDirectoryOverride = invalid
        await ResponseCache.shared.store("fallback", data: bytes, retainInMemory: false)
        await ResponseCache.shared.evictMemory()
        let retained = await ResponseCache.shared.lookup("fallback", retainInMemory: false)
        let resident = await ResponseCache.shared.memoryBytesCountForTests
        XCTAssertEqual(retained?.data, bytes)
        XCTAssertEqual(resident, bytes.count)

        ResponseCache.diskDirectoryOverride = directory
        let disk = await ResponseCache.shared.lookup("disk", retainInMemory: false)
        XCTAssertEqual(disk?.data, bytes)
    }
}
