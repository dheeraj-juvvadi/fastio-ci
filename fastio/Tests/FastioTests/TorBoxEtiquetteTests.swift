import os
import XCTest
@testable import Fastio

private actor MintStub: DebridProvider {
    nonisolated let id = "stub"
    nonisolated let displayName = "Stub"
    private(set) var checkCalls = 0
    private(set) var createCalls = 0
    private(set) var dlCalls = 0
    private(set) var dlKeys: [String] = []
    private let slowCheckMs: UInt64
    private var remainingCheckFailures: Int
    private var remainingMintFailures: Int

    init(slowCheckMs: UInt64 = 0, checkFailures: Int = 0, mintFailures: Int = 0) {
        self.slowCheckMs = slowCheckMs
        remainingCheckFailures = checkFailures
        remainingMintFailures = mintFailures
    }

    func validateCredentials() async throws -> DebridAccount { DebridAccount() }
    func listTorrents() async throws -> [DebridTorrent] { [] }
    func checkCached(hashes: [String]) async throws -> [String: Bool] {
        checkCalls += 1
        if remainingCheckFailures > 0 {
            remainingCheckFailures -= 1
            throw DebridError.emptyResponse
        }
        if slowCheckMs > 0 { try? await Task.sleep(nanoseconds: slowCheckMs * 1_000_000) }
        return Dictionary(uniqueKeysWithValues: hashes.map { ($0, true) })
    }
    func addMagnet(_ magnet: String, name: String?) async throws -> DebridTorrent {
        createCalls += 1
        return DebridTorrent(id: "t\(createCalls)", name: name ?? "t", hash: nil, status: .queued,
                             files: [DebridFile(id: 1, name: "f.mp4", sizeBytes: 10)])
    }
    func requestDownloadURL(torrentID: String, fileID: Int?) async throws -> URL {
        dlCalls += 1
        dlKeys.append(torrentID)
        if remainingMintFailures > 0 {
            remainingMintFailures -= 1
            throw DebridError.emptyResponse
        }
        return URL(string: "https://cdn.test/\(torrentID)")!
    }
}

private actor AcquireCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

final class TorBoxEtiquetteTests: XCTestCase {
    private var cacheDirectory: URL!

    override func setUp() async throws {
        await RateLimiter.shared.resetForTests()
        cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-torbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = cacheDirectory
    }

    override func tearDown() {
        StubURLProtocol.uninstall()
        HTTP.sessionOverride = nil
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    private func stubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testRequestDLBudgetIsTwentyNotSix() async throws {
        let host = "budget-\(UUID().uuidString).test"
        for _ in 0..<20 {
            try await RateLimiter.shared.acquire(host: host, kind: .torboxRequestDL)
        }
        let counter = AcquireCounter()
        let extra = Task {
            if (try? await RateLimiter.shared.acquire(host: host, kind: .torboxRequestDL)) != nil {
                await counter.increment()
            }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        let beyond = await counter.value
        extra.cancel()
        await extra.value
        XCTAssertEqual(beyond, 0, "global requestdl budget is 20/min per A5")
    }

    func testPlaybackAndDownloadShareOneMintPerAccountAndFile() async throws {
        let base = URL(string: "https://mint-\(UUID().uuidString).invalid")!
        StubURLProtocol.install { _ in .init(status: 200, headers: [:],
            body: Data(#"{"success":true,"data":"https://cdn.invalid/media"}"#.utf8), stall: 0.04) }
        HTTP.sessionOverride = stubSession()
        let first = TorBoxClient(apiKey: "one", baseURL: base)
        try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<12 { group.addTask { try await first.requestDownloadURL(torrentID: "5", fileID: 3) } }
            for try await url in group { XCTAssertEqual(url.host, "cdn.invalid") }
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        _ = try await first.requestDownloadURL(torrentID: "5", fileID: 4)
        _ = try await TorBoxClient(apiKey: "two", baseURL: base).requestDownloadURL(torrentID: "5", fileID: 3)
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
    }

    func test429WithRetryAfterBlocksAndDoesNotRetry() async throws {
        let base = URL(string: "https://tb-retry-\(UUID().uuidString).test/v1/api")!
        StubURLProtocol.install { _ in
            StubURLProtocol.Reply(status: 429, headers: ["Retry-After": "45"])
        }
        HTTP.sessionOverride = stubSession()
        let client = TorBoxClient(apiKey: "k", baseURL: base)
        do {
            _ = try await client.requestDownloadURL(torrentID: "1", fileID: 1)
            XCTFail("429 must throw")
        } catch {}
        let blocked = await RateLimiter.shared.blockedFor(host: base.host!)
        XCTAssertGreaterThan(blocked, 40)
        XCTAssertLessThanOrEqual(blocked, 60)
        for _ in 0..<5 {
            do { _ = try await client.requestDownloadURL(torrentID: "1", fileID: 1) } catch {}
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1, "no mint storm after 429")
    }

    func test429WithoutRetryAfterUsesThreeHundred() async throws {
        let base = URL(string: "https://tb-plain-\(UUID().uuidString).test/v1/api")!
        StubURLProtocol.install { _ in StubURLProtocol.Reply(status: 429) }
        HTTP.sessionOverride = stubSession()
        let client = TorBoxClient(apiKey: "k", baseURL: base)
        do {
            _ = try await client.requestDownloadURL(torrentID: "1", fileID: 1)
            XCTFail("An unadvertised TorBox 429 must fail")
        } catch DebridError.rateLimited(let wait) {
            XCTAssertEqual(wait, 300, accuracy: 1)
        }
        await RateLimiter.shared.recordFailure(host: base.host!, status: 503, retryAfter: nil, kind: .torbox)
        await RateLimiter.shared.allowManualRetry(host: base.host!)
        await RateLimiter.shared.recordSuccess(host: base.host!)
        let blocked = await RateLimiter.shared.blockedFor(host: base.host!)
        XCTAssertEqual(blocked, 300, accuracy: 1, "Late replies and Refresh must not lift a 429")
    }

    func testTorBoxMintPropagatesShortServerBackoffAndAdvertisedDelay() async throws {
        let base = URL(string: "https://tb-outage-\(UUID().uuidString).test/v1/api")!
        let client = TorBoxClient(apiKey: "k", baseURL: base)
        HTTP.sessionOverride = stubSession()
        StubURLProtocol.install { _ in .init(status: 502) }
        do {
            _ = try await client.requestDownloadURL(torrentID: "1", fileID: 1)
            XCTFail("A gateway failure must surface")
        } catch DebridError.rateLimited(let wait) {
            XCTAssertEqual(wait, 2, accuracy: 0.1)
        }
        await RateLimiter.shared.allowManualRetry(host: base.host!)
        StubURLProtocol.handler = { _ in .init(status: 503, headers: ["Retry-After": "17"]) }
        do {
            _ = try await client.requestDownloadURL(torrentID: "1", fileID: 1)
            XCTFail("A requested delay must surface")
        } catch DebridError.rateLimited(let wait) {
            XCTAssertEqual(wait, 17)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testRegionTransportFallbackOnlyAppliesToTorBox429() throws {
        let url = TorBoxClient.defaultBaseURL
        let outage = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
        let limited = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: nil))
        XCTAssertNil(RetryAfterParser.advertised(by: outage))
        XCTAssertEqual(RetryAfterParser.seconds(from: outage), 0)
        XCTAssertEqual(RetryAfterParser.seconds(from: limited), 300)
        XCTAssertEqual(RetryAfterParser.seconds(from: outage, fallback: 7), 7)
    }

    func testHoverMintsSixAndCallsCreateTorrent() async throws {
        let provider = MintStub()
        let resolver = SpeculativeResolver(linkCache: DebridLinkCache())
        for index in 0..<20 {
            let hash = String(format: "%040d", index)
            await resolver.prepare(
                hash: hash, fileIdx: 1,
                season: 1, episode: index + 1, title: "episode-\(index)",
                playbackKey: "show:1:\(index + 1)", provider: provider
            )
            let key = DebridResolveKey.make(hash: hash, fileIdx: 1, season: 1, episode: index + 1)
            await resolver.finishPreparation(for: key)
        }
        let creates = await provider.createCalls
        let dls = await provider.dlCalls
        XCTAssertEqual(creates + dls, 6, "createtorrent and requestdl share the 6/min speculative budget")
        XCTAssertGreaterThan(creates, 0, "cached hover must still createtorrent to mint")
    }

    func testFinalSlotCanMintAKnownFileButCannotStartACreateAndDownloadPair() async {
        let provider = MintStub()
        let resolver = SpeculativeResolver(linkCache: DebridLinkCache())
        func known(_ file: Int) async -> DebridLinkEntry? {
            await resolver.prepareKnown(key: "key-\(file)", torrentID: "show", fileID: file,
                budgetKey: "episode-\(file)", playbackKey: nil, refresh: false, provider: provider)
        }
        for id in 1...5 {
            let entry = await known(id)
            XCTAssertNotNil(entry)
        }
        let hash = String(repeating: "f", count: 40)
        await resolver.prepare(hash: hash, fileIdx: 1, season: nil, episode: nil, title: "Movie",
                               playbackKey: "movie", provider: provider)
        await resolver.finishPreparation(for: DebridResolveKey.make(hash: hash, fileIdx: 1, season: nil, episode: nil))
        let created = await provider.createCalls
        XCTAssertEqual(created, 0)
        let last = await known(6)
        let excess = await known(7)
        XCTAssertNotNil(last)
        XCTAssertNil(excess)
    }

    func testSameTitlePreparesThreeDistinctRowsEvenAfterTheGlobalWindowRolls() async {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let provider = MintStub()
        let resolver = SpeculativeResolver(linkCache: DebridLinkCache(), clock: { time.withLock { $0 } })
        func hover(_ index: Int) async {
            let hash = String(format: "%040d", index)
            await resolver.prepare(hash: hash, fileIdx: 1, season: nil, episode: nil, title: "Movie",
                                   playbackKey: "movie", budgetKey: " the-title ", provider: provider)
            await resolver.finishPreparation(for: DebridResolveKey.make(hash: hash, fileIdx: 1, season: nil, episode: nil))
        }
        for index in [1, 1, 2, 3] { await hover(index) }
        time.withLock { $0.addTimeInterval(60) }
        await hover(4) // Global budget is full again, but this title already has three rows.
        let checks = await provider.checkCalls
        let creates = await provider.createCalls
        let dls = await provider.dlCalls
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(creates, 3)
        XCTAssertEqual(dls, 3)
        time.withLock { $0.addTimeInterval(8_040) }
        await hover(4)
        let afterExpiry = await provider.dlCalls
        XCTAssertEqual(afterExpiry, 4)
    }

    func testFailedCheckBacksOffOnlyThatFileForThirtyThenOneHundredTwentySeconds() async {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let provider = MintStub(checkFailures: 2)
        let resolver = SpeculativeResolver(linkCache: DebridLinkCache(), clock: { time.withLock { $0 } })
        let hash = String(repeating: "a", count: 40)
        let key = DebridResolveKey.make(hash: hash, fileIdx: 1, season: nil, episode: nil)
        func hover(after delay: TimeInterval, expectedChecks: Int) async {
            time.withLock { $0.addTimeInterval(delay) }
            await resolver.prepare(hash: hash, fileIdx: 1, season: nil, episode: nil, title: "Movie",
                                   playbackKey: "movie", provider: provider)
            await resolver.finishPreparation(for: key)
            let checks = await provider.checkCalls
            XCTAssertEqual(checks, expectedChecks)
        }
        await hover(after: 0, expectedChecks: 1)
        let sibling = await resolver.prepareKnown(key: "other", torrentID: "other", fileID: 2,
            budgetKey: "movie", playbackKey: "movie", refresh: false, provider: provider)
        XCTAssertNotNil(sibling)
        await hover(after: 29, expectedChecks: 1)
        await hover(after: 1, expectedChecks: 2)
        await hover(after: 119, expectedChecks: 2)
        await hover(after: 1, expectedChecks: 3)
        let created = await provider.createCalls
        XCTAssertEqual(created, 1)
    }

    func testFailedDownloadAfterCreateReleasesItsTitleReservation() async {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let provider = MintStub(mintFailures: 1)
        let resolver = SpeculativeResolver(linkCache: DebridLinkCache(), clock: { time.withLock { $0 } })
        let hash = String(repeating: "e", count: 40)
        let key = DebridResolveKey.make(hash: hash, fileIdx: 1, season: nil, episode: nil)
        for (elapsed, expected) in [(0, 1), (29, 1), (1, 2)] {
            time.withLock { $0.addTimeInterval(TimeInterval(elapsed)) }
            await resolver.prepare(hash: hash, fileIdx: 1, season: nil, episode: nil, title: "Movie",
                                   playbackKey: "movie", provider: provider)
            await resolver.finishPreparation(for: key)
            let creates = await provider.createCalls
            let downloads = await provider.dlCalls
            XCTAssertEqual(creates, expected)
            XCTAssertEqual(downloads, expected)
        }
        let entry = await resolver.cachedOrPrepared(for: key, playbackKey: "movie")
        XCTAssertNotNil(entry)
    }

    func testKnownFileMintErrorsBackOffAcrossAliasesAndRefresh() async {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let provider = MintStub(mintFailures: 2)
        let resolver = SpeculativeResolver(linkCache: DebridLinkCache(), clock: { time.withLock { $0 } })
        for (elapsed, expected, refresh) in [(0, 1, false), (29, 1, true), (1, 2, false),
                                             (119, 2, false), (1, 3, true)] {
            time.withLock { $0.addTimeInterval(TimeInterval(elapsed)) }
            let entry = await resolver.prepareKnown(key: refresh ? "indexed" : "by-name", torrentID: "pack",
                fileID: 2, budgetKey: "show:1:2", playbackKey: "show:1:2", refresh: refresh, provider: provider)
            let calls = await provider.dlCalls
            XCTAssertEqual(calls, expected)
            XCTAssertEqual(entry != nil, expected == 3)
        }
    }

    func testRehoveringSameStreamKeepsItsWarm() async throws {
        let provider = MintStub(slowCheckMs: 200)
        let resolver = SpeculativeResolver(linkCache: DebridLinkCache())
        for _ in 0..<2 {
            await resolver.prepare(
                hash: String(repeating: "c", count: 40), fileIdx: 1,
                season: 1, episode: 1, title: "same", playbackKey: "show:1:1",
                provider: provider
            )
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let creates = await provider.createCalls
        let dls = await provider.dlCalls
        XCTAssertEqual(creates, 1, "re-hovering the same stream must not cancel its own warm")
        XCTAssertEqual(dls, 1, "the single warm must complete")
    }

    func testClickJoinsHoverAndReadsItsMintedLink() async throws {
        let provider = MintStub(slowCheckMs: 150)
        let cache = DebridLinkCache()
        let resolver = SpeculativeResolver(linkCache: cache)
        let hash = String(repeating: "d", count: 40)
        let key = DebridResolveKey.make(hash: hash, fileIdx: 1, season: 1, episode: 1)
        await resolver.prepare(hash: hash, fileIdx: 1, season: 1, episode: 1,
            title: "joined", playbackKey: "show:1:1", provider: provider)
        let before = await cache.entry(for: key)
        XCTAssertNil(before)
        await resolver.finishPreparation(for: key)
        let after = await cache.entry(for: key)
        XCTAssertNotNil(after)
        let creates = await provider.createCalls
        let downloads = await provider.dlCalls
        XCTAssertEqual(creates, 1)
        XCTAssertEqual(downloads, 1)
    }

    func testCancelledHoverDoesNotMutate() async throws {
        let provider = MintStub(slowCheckMs: 300)
        let resolver = SpeculativeResolver(linkCache: DebridLinkCache())
        await resolver.prepare(
            hash: String(repeating: "a", count: 40), fileIdx: 1,
            season: 1, episode: 1, title: "stale", playbackKey: "show:1:1",
            provider: provider
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        await resolver.prepare(
            hash: String(repeating: "b", count: 40), fileIdx: 1,
            season: 1, episode: 2, title: "fresh", playbackKey: "show:1:2",
            provider: provider
        )
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let creates = await provider.createCalls
        let dls = await provider.dlCalls
        XCTAssertEqual(creates, 1, "the cancelled hover must send no createtorrent")
        XCTAssertEqual(dls, 1, "the cancelled hover must send no requestdl")
    }
}
