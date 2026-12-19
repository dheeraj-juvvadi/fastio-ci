import XCTest
@testable import Fastio

final class SharedRequestTests: XCTestCase {
    private actor Gate {
        var count = 0
        var waiting: CheckedContinuation<Data, Never>?
        func read() async -> Data {
            count += 1
            return await withCheckedContinuation { waiting = $0 }
        }
        func release() { waiting?.resume(returning: Data([42])); waiting = nil }
    }

    func testCancelledScreenReleasesItsWaiterAndNextRequestCanStart() async throws {
        let flight = SingleFlight()
        let gate = Gate()
        let old = Task { try await flight.run(key: "movie") { await gate.read() } }
        while await gate.count == 0 { await Task.yield() }
        old.cancel()
        do { _ = try await old.value; XCTFail() } catch is CancellationError {}
        let new = try await flight.run(key: "movie") { Data([7]) }
        XCTAssertEqual(new, Data([7]))
        await gate.release()
    }

    func testConcurrentScreensShareOneRead() async throws {
        let flight = SingleFlight()
        let gate = Gate()
        let all = Task {
            try await withThrowingTaskGroup(of: Data.self) { group in
                for _ in 0..<12 { group.addTask { try await flight.run(key: "poster") { await gate.read() } } }
                var results: [Data] = []
                for try await value in group { results.append(value) }
                return results
            }
        }
        while await gate.count == 0 { await Task.yield() }
        // Wait for all callers to register before releasing the in-flight read.
        while await flight.waiterCount(for: "poster") < 12 { await Task.yield() }
        await gate.release()
        let values = try await all.value
        let count = await gate.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(values, Array(repeating: Data([42]), count: 12))
    }
}
