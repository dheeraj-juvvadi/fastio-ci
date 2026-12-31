import CryptoKit
import Foundation
import XCTest
@testable import Fastio

final class ResponseCacheAsyncAndLRUTests: XCTestCase {
    private actor CommitGate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var arrivals = 0

        func pause(_ first: XCTestExpectation) async {
            arrivals += 1
            if arrivals == 1 { first.fulfill() }
            guard !open else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            open = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }

    private struct Fixture: Sendable {
        let root: URL
        let cache: ResponseCache
        let gate: CommitGate

        func file(_ key: String) -> URL {
            let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            return root.appendingPathComponent(hash + ".json")
        }

        func finish() async {
            await gate.release()
            await cache.flushDiskWrites()
        }
    }

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("responses-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private enum FixtureError: Error { case storeDidNotReturnBeforeCommit }

    // Wait for both events, in either order. The timeout only guards against a
    // regression that would deadlock the test by awaiting the paused commit.
    private func staged(retain: Bool = false, replacing: Bool = false) async throws -> Fixture {
        let root = try folder(), gate = CommitGate()
        if replacing {
            await ResponseCache(directory: root).store("first", data: Data([0]))
        }
        let paused = XCTestExpectation(description: "First response staged")
        let returned = XCTestExpectation(description: "Store returned")
        let cache = ResponseCache(directory: root, waitForDisk: false, beforeDiskCommit: { await gate.pause(paused) })
        let fixture = Fixture(root: root, cache: cache, gate: gate)
        let task = Task {
            await cache.store("first", data: Data([1]), retainInMemory: retain)
            returned.fulfill()
        }
        addTeardownBlock {
            await gate.release()
            await task.value
            await cache.flushDiskWrites()
        }
        let outcome = await XCTWaiter.fulfillment(of: [paused, returned], timeout: 5)
        guard outcome == .completed else { throw FixtureError.storeDidNotReturnBeforeCommit }
        return fixture
    }

    func testLookupProtectsOlderEntryFromLRUTrimWithoutChangingFetchDate() async throws {
        let cache = ResponseCache(directory: try folder())
        await cache.store("older", data: Data([1, 2]))
        let original = await cache.lookup("older")
        await cache.store("newer", data: Data([3, 4]))
        let hot = await cache.lookup("older", retainInMemory: false)
        await cache.setMemoryLimitForTests(2)

        let kept = await cache.isResidentForTests("older")
        let evicted = await cache.isResidentForTests("newer")
        let bytes = await cache.memoryBytesCountForTests
        XCTAssertTrue(kept)
        XCTAssertFalse(evicted)
        XCTAssertEqual(bytes, 2)
        XCTAssertEqual(hot?.data, Data([1, 2]))
        XCTAssertEqual(hot?.fetchedAt, original?.fetchedAt)
        let restored = await cache.lookup("newer", retainInMemory: false)
        XCTAssertEqual(restored?.data, Data([3, 4]))
    }

    func testDiskOnlyLookupAndReopenedCacheReadPendingBytesBeforeCommit() async throws {
        let fixture = try await staged()
        let hit = await fixture.cache.lookup("first", retainInMemory: false)
        let equivalent = fixture.root.appendingPathComponent(".", isDirectory: true)
        let other = ResponseCache(directory: equivalent)
        let reopened = await other.lookup("first", retainInMemory: false)
        let resident = await fixture.cache.memoryBytesCountForTests
        let otherResident = await other.memoryBytesCountForTests
        XCTAssertEqual(hit?.data, Data([1]))
        XCTAssertEqual(reopened?.data, hit?.data)
        XCTAssertEqual(reopened?.fetchedAt, hit?.fetchedAt)
        XCTAssertEqual(resident, 0)
        XCTAssertEqual(otherResident, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file("first").path))

        await fixture.finish()
        let persisted = await other.lookup("first", retainInMemory: false)
        XCTAssertEqual(persisted?.data, hit?.data)
        XCTAssertEqual(persisted?.fetchedAt, hit?.fetchedAt)
    }

    func testInvalidateDuringReplacementRemovesOldFileAndDiscardsStagedWrite() async throws {
        let fixture = try await staged(retain: true, replacing: true)
        let other = ResponseCache(directory: fixture.root)
        let replacement = await other.lookup("first")
        XCTAssertEqual(replacement?.data, Data([1]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.file("first").path))
        await fixture.cache.store("unrelated", data: Data([9]), retainInMemory: false)
        await other.invalidate("first")
        let immediate = await fixture.cache.lookup("first")
        XCTAssertNil(immediate)
        await fixture.finish()

        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        XCTAssertEqual(files, [fixture.file("unrelated").lastPathComponent])
        let missing = await ResponseCache(directory: fixture.root).lookup("first")
        XCTAssertNil(missing)
    }

    func testClearAllDiscardsStagedAndQueuedWritesAcrossInstances() async throws {
        let fixture = try await staged(retain: true, replacing: true)
        let other = ResponseCache(directory: fixture.root)
        await fixture.cache.store("second", data: Data([2]), retainInMemory: false)
        let queued = await other.lookup("second")
        XCTAssertEqual(queued?.data, Data([2]))
        await fixture.cache.clearAll()
        let missing = await other.lookup("second")
        XCTAssertNil(missing)
        await fixture.finish()

        let arrivals = await fixture.gate.arrivals
        XCTAssertEqual(arrivals, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.path))
        await other.store("first", data: Data([3]))
        let replacement = await fixture.cache.lookup("first")
        XCTAssertEqual(replacement?.data, Data([3]))
    }

    func testCoalescingSkipsQueuedGenerationsAndPersistsOnlyTheLatestPayload() async throws {
        let fixture = try await staged()
        let other = ResponseCache(directory: fixture.root)
        let first = await other.lookup("first")
        XCTAssertEqual(first?.data, Data([1]))
        for byte in UInt8(2)...8 {
            await fixture.cache.store("first", data: Data([byte]), retainInMemory: false)
        }
        let finalGate = CommitGate()
        let stagedLast = XCTestExpectation(description: "Final generation staged")
        let lastWriter = ResponseCache(directory: fixture.root, waitForDisk: false,
                                       beforeDiskCommit: { await finalGate.pause(stagedLast) })
        addTeardownBlock { await finalGate.release() }
        await lastWriter.store("first", data: Data([9]), retainInMemory: false)
        let newest = await other.lookup("first")
        XCTAssertEqual(newest?.data, Data([9]))
        await fixture.gate.release()
        await fulfillment(of: [stagedLast], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file("first").path),
                       "A superseded write must not become visible even briefly")
        await finalGate.release()
        await fixture.finish()

        let arrivals = await fixture.gate.arrivals
        XCTAssertEqual(arrivals, 1, "None of the intermediate queued generations should reach staging")
        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        XCTAssertEqual(files, [fixture.file("first").lastPathComponent])
        let disk = await ResponseCache(directory: fixture.root).lookup("first", retainInMemory: false)
        XCTAssertEqual(disk?.data, Data([9]))
        XCTAssertEqual(disk?.fetchedAt, newest?.fetchedAt)
    }

    func testEvictMemoryProtectsPendingEntryUntilSuccessfulCommit() async throws {
        let fixture = try await staged(retain: true)
        await fixture.cache.evictMemory()
        let before = await fixture.cache.memoryBytesCountForTests
        XCTAssertEqual(before, 1)
        await fixture.finish()
        await fixture.cache.evictMemory()
        let after = await fixture.cache.memoryBytesCountForTests
        let disk = await fixture.cache.lookup("first", retainInMemory: false)
        XCTAssertEqual(after, 0)
        XCTAssertEqual(disk?.data, Data([1]))
    }

    func testFailedRenameKeepsDiskOnlyResponseThroughMemoryEviction() async throws {
        let fixture = try await staged()
        // A directory at the destination makes rename fail even as a privileged user.
        let destination = fixture.file("first")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        await fixture.finish()
        try FileManager.default.removeItem(at: destination)
        await fixture.cache.evictMemory()
        let fallback = await fixture.cache.lookup("first", retainInMemory: false)
        let bytes = await fixture.cache.memoryBytesCountForTests
        XCTAssertEqual(fallback?.data, Data([1]))
        XCTAssertEqual(bytes, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)

        await fixture.cache.store("first", data: Data([2]), retainInMemory: false)
        await fixture.cache.flushDiskWrites()
        await fixture.cache.evictMemory()
        let recovered = await fixture.cache.lookup("first", retainInMemory: false)
        let afterRetry = await fixture.cache.memoryBytesCountForTests
        XCTAssertEqual(recovered?.data, Data([2]))
        XCTAssertEqual(afterRetry, 0)
    }

    func testQueueLimitsPreserveOverflowInMemoryAndCountTheActiveWrite() async throws {
        let fixture = try await staged()
        for index in 1...64 {
            await fixture.cache.store("queued-\(index)", data: Data([2]), retainInMemory: false)
        }
        await fixture.cache.evictMemory()
        let overflow = await fixture.cache.lookup("queued-64", retainInMemory: false)
        let bytes = await fixture.cache.memoryBytesCountForTests
        XCTAssertEqual(overflow?.data, Data([2]))
        XCTAssertEqual(bytes, 1, "One active and 63 queued responses fill the writer")
        await fixture.cache.clearAll()

        // Reuse a single buffer. The cancelled active byte still counts until
        // it retires, so four more 6 MiB jobs cannot all enter the writer.
        let body = Data(repeating: 7, count: 6 * 1024 * 1024)
        for index in 1...4 {
            await fixture.cache.store("large-\(index)", data: body, retainInMemory: false)
        }
        let resident = await fixture.cache.memoryBytesCountForTests
        XCTAssertEqual(resident, body.count)
        await fixture.cache.clearAll()
        await fixture.finish()
        let arrivals = await fixture.gate.arrivals
        XCTAssertEqual(arrivals, 1)
    }

    func testPruneAccountsForWriteBehindFromAnotherCache() async throws {
        let fixture = try await staged()
        let other = ResponseCache(directory: fixture.root)
        let deadline = Date().addingTimeInterval(31 * 86_400)
        async let removed = other.pruneDisk(now: deadline)
        await fixture.gate.release()
        let count = await removed
        XCTAssertEqual(count, 1)
        await fixture.finish()
        let missing = await fixture.cache.lookup("first")
        XCTAssertNil(missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file("first").path))
    }
}
