import CryptoKit
import Foundation
import XCTest
import os
@testable import Fastio

private final class DiskOnlyProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("A disk-only request started a URL loading task")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

/// Hold a decode past cancellation, just as a synchronous ImageIO call can
/// finish after its last consumer disappears. No timer controls the ordering.
private actor DiskReadLatch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private extension ArtworkRequests where Value == Int {
    /// Submit on this actor up to the request's first suspension. Tests can
    /// then cancel a known queued waiter without sleeping or polling.
    func submit(_ key: String, epoch: UInt64 = 0, suspended: Bool = false, large: Bool = false,
                operation: @escaping @Sendable () async -> Int?) -> Task<Int?, Never> {
        Task.immediate {
            await self.run(key: key, generation: 1, epoch: epoch, suspended: suspended,
                           large: large, operation: operation)
        }
    }
}

private extension ImagePipeline {
    enum ReadTransition { case purge, hide, resume, profile }

    func read(_ url: URL, during transition: ReadTransition) async -> CGImageBox? {
        let task = Task.immediate {
            await self.diskArtwork(for: url, targetSize: CGSize(width: 64, height: 96), scale: 1)
        }
        switch transition {
        case .purge: purgeDecoded()
        case .hide: await setBrowseSuspended(true)
        case .resume: await setBrowseSuspended(false)
        case .profile: await profileChanged()
        }
        return await task.value
    }
}

@MainActor final class DiskArtworkRequestsTests: XCTestCase {
    func testOneWaiterMayLeaveASharedReadAndCompletionIsNotCached() async {
        let requests = ArtworkRequests<Int>(parallelism: 3)
        let latch = DiskReadLatch()
        let started = expectation(description: "First decode is in progress")
        let first = await requests.submit("same|200") {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            await latch.wait()
            return 1
        }
        await fulfillment(of: [started], timeout: 3)
        let second = await requests.submit("same|200") {
            XCTFail("The second visible copy launched another decode")
            return 2
        }
        first.cancel()
        let cancelled = await first.value
        XCTAssertNil(cancelled)
        await latch.open()
        let shared = await second.value
        XCTAssertEqual(shared, 1)
        let fresh = await requests.run(key: "same|200", generation: 1) { 3 }
        XCTAssertEqual(fresh, 3)
    }

    func testBackdropsLeaveRoomForPostersAndCancelledQueuedWorkNeverStarts() async {
        let requests = ArtworkRequests<Int>(parallelism: 3)
        let latch = DiskReadLatch()
        let started = expectation(description: "One backdrop and two posters started")
        started.expectedFulfillmentCount = 3
        let order = OSAllocatedUnfairLock(initialState: [Int]())
        var tasks: [Task<Int?, Never>] = []
        for n in 1...5 {
            let task = await requests.submit("image-\(n)", large: n <= 2) {
                order.withLock { $0.append(n) }
                if n == 1 || n == 3 || n == 4 { started.fulfill() }
                await latch.wait()
                return n
            }
            tasks.append(task)
        }
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(order.withLock { $0.sorted() }, [1, 3, 4])
        tasks[4].cancel()
        let cancelled = await tasks[4].value
        XCTAssertNil(cancelled)
        await latch.open()
        for n in 1...4 {
            let result = await tasks[n - 1].value
            XCTAssertEqual(result, n)
        }
        XCTAssertEqual(order.withLock { $0.sorted() }, [1, 2, 3, 4])
    }

    func testHidingDropsPendingReadsAndLateCompletionCannotRemoveTheReplacement() async {
        let requests = ArtworkRequests<Int>(parallelism: 1)
        let started = expectation(description: "Outgoing read started")
        let latch = DiskReadLatch()
        let old = await requests.submit("poster") {
            started.fulfill()
            await latch.wait()
            return 1
        }
        await fulfillment(of: [started], timeout: 3)
        let queued = await requests.submit("hidden") { XCTFail("Hidden row started"); return 2 }
        await requests.advance(to: 1, suspended: true)
        let replacement = await requests.submit("poster", epoch: 1, suspended: true) { 3 }
        let stale = await requests.submit("late", epoch: 0) { XCTFail("Old epoch started"); return 4 }
        await latch.open()
        let oldResult = await old.value
        let hiddenResult = await queued.value
        let staleResult = await stale.value
        let current = await replacement.value
        XCTAssertNil(oldResult)
        XCTAssertNil(hiddenResult)
        XCTAssertNil(staleResult)
        XCTAssertEqual(current, 3)
    }

    func testSuspensionSerializesReadsAndResumeExpandsCapacityWithoutDroppingTheShelf() async {
        let requests = ArtworkRequests<Int>(parallelism: 3)
        let latch = DiskReadLatch()
        let firstStarted = expectation(description: "Playback read started")
        let shelfStarted = expectation(description: "Shelf reads began on resume")
        shelfStarted.expectedFulfillmentCount = 2
        await requests.advance(to: 1, suspended: true)
        let first = await requests.submit("still", epoch: 1, suspended: true) {
            firstStarted.fulfill()
            await latch.wait()
            return 1
        }
        await fulfillment(of: [firstStarted], timeout: 3)
        let poster = await requests.submit("poster", epoch: 1, suspended: true) {
            shelfStarted.fulfill()
            await latch.wait()
            return 2
        }
        await requests.advance(to: 1, suspended: false)
        let logo = await requests.submit("logo", epoch: 1) {
            shelfStarted.fulfill()
            await latch.wait()
            return 3
        }
        await fulfillment(of: [shelfStarted], timeout: 3)
        await latch.open()
        let still = await first.value
        let resumedPoster = await poster.value
        let resumedLogo = await logo.value
        XCTAssertEqual([still, resumedPoster, resumedLogo], [1, 2, 3])
    }

    func testDiskReadsSurvivePressureAndResumeButRespectHideProfileAndDeletion() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiskOnlyProtocol.self]
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: folder)
        }
        let pipeline = ImagePipeline(directory: folder, session: session)
        let url = try XCTUnwrap(URL(string: "https://fixture.invalid/poster.gif?size=small"))
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = folder.appendingPathComponent(digest)
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        try gif.write(to: file)
        let visible = await pipeline.read(url, during: .purge)
        XCTAssertNotNil(visible)
        let hidden = await pipeline.read(url, during: .hide)
        XCTAssertNil(hidden)
        let still = await pipeline.diskArtwork(for: url, targetSize: .init(width: 160, height: 90), scale: 1)
        XCTAssertNotNil(still)
        let resumed = await pipeline.read(url, during: .resume)
        XCTAssertNotNil(resumed)
        let switched = await pipeline.read(url, during: .profile)
        XCTAssertNil(switched)
        try FileManager.default.removeItem(at: file)
        let removed = await pipeline.diskArtwork(for: url, targetSize: .init(width: 64, height: 96), scale: 1)
        XCTAssertNil(removed)
        let usage = await pipeline.decodedUsage
        XCTAssertEqual(usage.bytes, 0)
    }
}
