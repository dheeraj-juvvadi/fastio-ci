import CryptoKit
import os
import XCTest
@testable import Fastio

/// Ways an addon's links went missing although the addon had answered, or
/// would have answered had it been asked again.
final class AddonLinkRecoveryTests: XCTestCase {
    private var directory: URL!
    private var previousDirectory: URL?
    private var previousSession: URLSession?
    private var session: URLSession!

    override func setUp() async throws {
        await RateLimiter.shared.resetForTests()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        previousDirectory = ResponseCache.diskDirectoryOverride
        previousSession = HTTP.sessionOverride
        ResponseCache.diskDirectoryOverride = directory
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: config)
        HTTP.sessionOverride = session
    }

    override func tearDown() async throws {
        HTTP.sessionOverride = previousSession
        ResponseCache.diskDirectoryOverride = previousDirectory
        StubURLProtocol.uninstall()
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: directory)
        await RateLimiter.shared.resetForTests()
    }

    private func makeClient() throws -> AddonClient {
        try XCTUnwrap(AddonClient(urlString: "https://links-\(UUID().uuidString.lowercased()).invalid"))
    }

    private static func rows(_ count: Int) -> Data {
        let list = (0..<count).map { #"{"url":"https://media.invalid/\#($0)"}"# }.joined(separator: ",")
        return Data(#"{"streams":[\#(list)]}"#.utf8)
    }

    // MARK: Never sent

    func testOneServerErrorBlocksAnAddonForSecondsNotMinutes() async throws {
        let client = try makeClient()
        StubURLProtocol.install { _ in .init(status: 500) }
        do { _ = try await client.streams(type: "movie", id: "tt1"); XCTFail("HTTP 500 must fail") } catch {}
        let blocked = await RateLimiter.shared.blockedFor(host: client.baseURL.host!)
        XCTAssertGreaterThan(blocked, 0)
        XCTAssertLessThan(blocked, 8, "an addon that names no delay must not inherit TorBox's 300 s")
    }

    func testARequestedDelayIsStillHonoured() async throws {
        let client = try makeClient()
        StubURLProtocol.install { _ in .init(status: 503, headers: ["Retry-After": "90"]) }
        do { _ = try await client.streams(type: "movie", id: "tt1"); XCTFail("HTTP 503 must fail") } catch {}
        let host = client.baseURL.host!
        await RateLimiter.shared.allowManualRetry(host: host)
        let blocked = await RateLimiter.shared.blockedFor(host: host)
        XCTAssertGreaterThan(blocked, 80, "Refresh must not override a delay the server asked for")
    }

    func testARateLimitIsNotLiftedByRefresh() async throws {
        let host = "limited-\(UUID().uuidString).invalid"
        await RateLimiter.shared.recordFailure(host: host, status: 429, retryAfter: nil, kind: .addon)
        await RateLimiter.shared.allowManualRetry(host: host)
        let blocked = await RateLimiter.shared.isBlocked(host: host)
        XCTAssertTrue(blocked)
    }

    func testTorBoxServerErrorsStartAtTwoSecondsAndAllowRefresh() async throws {
        let host = "torbox-\(UUID().uuidString.lowercased()).invalid"
        StubURLProtocol.install { _ in .init(status: 500) }
        _ = try await HTTP.data(for: HTTP.request(url: URL(string: "https://\(host)/x")!), kind: .torbox)
        let initial = await RateLimiter.shared.blockedFor(host: host)
        XCTAssertGreaterThan(initial, 0)
        XCTAssertLessThanOrEqual(initial, 2)
        await RateLimiter.shared.allowManualRetry(host: host)
        let blocked = await RateLimiter.shared.blockedFor(host: host)
        XCTAssertEqual(blocked, 0)
    }

    func testTorBoxFailuresAndAddonLimitsCountOneStrikePerParallelBatch() async {
        let time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let limiter = RateLimiter(clock: { time.withLock { $0 } })
        for (kind, status) in [(RateLimiter.Kind.torboxRequestDL, 503), (.addon, 429)] {
            let host = "\(kind.rawValue).invalid"
            let steps: [TimeInterval] = [2, 5, 15, 30, 30]
            for delay in steps {
                for _ in 0..<8 {
                    await limiter.recordFailure(host: host, status: status, retryAfter: nil, kind: kind)
                }
                await limiter.recordSuccess(host: host) // an older parallel request
                let blocked = await limiter.blockedFor(host: host)
                XCTAssertEqual(blocked, delay, "\(kind) must advance only once per batch")
                time.withLock { $0.addTimeInterval(delay) }
                await limiter.recordSuccess(host: host)
            }
            time.withLock { $0.addTimeInterval(30) } // 60 s since the last strike
            await limiter.recordFailure(host: host, status: status, retryAfter: nil, kind: kind)
            let restarted = await limiter.blockedFor(host: host)
            XCTAssertEqual(restarted, 2)
            await limiter.recordFailure(host: host, status: status, retryAfter: 75, kind: kind)
            let advertised = await limiter.blockedFor(host: host)
            XCTAssertEqual(advertised, 75)
        }
    }

    func testAddon429RespectsRetryAfterEvenOnRefresh() async throws {
        let client = try makeClient()
        StubURLProtocol.install { _ in .init(status: 429, headers: ["Retry-After": "42"]) }
        let host = try XCTUnwrap(client.baseURL.host)
        _ = try await HTTP.data(for: HTTP.request(url: client.baseURL), kind: .addon)
        await RateLimiter.shared.allowManualRetry(host: host)
        let remaining = await RateLimiter.shared.blockedFor(host: host)
        XCTAssertEqual(remaining, 42, accuracy: 1)
    }

    func testRateLimitOutlastingDeadlineFailsImmediately() async throws {
        let limiter = RateLimiter()
        let host = "blocked.invalid"
        await limiter.recordFailure(host: host, status: 429, retryAfter: 90, kind: .addon)
        let start = ContinuousClock.now
        do {
            try await limiter.acquire(host: host, kind: .addon)
            XCTFail("An unreachable deadline must fail")
        } catch RateLimiter.WaitError.exceeded {
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        }
    }

    @MainActor
    func testRefreshAsksAgainRightAfterAServerError() async throws {
        let client = try makeClient()
        nonisolated(unsafe) var requests = 0
        StubURLProtocol.install { _ in
            requests += 1
            return requests == 1 ? .init(status: 500) : .init(body: Self.rows(3))
        }
        let savedStore = StoreLocation.overrideDirectory
        StoreLocation.overrideDirectory = directory
        let settings = Settings.shared, savedAddons = AddonStore.shared.addons
        let savedDebrid = settings.debrid
        defer {
            settings.debrid = savedDebrid
            AddonStore.shared.addons = savedAddons
            StoreLocation.overrideDirectory = savedStore
        }
        settings.debrid = DebridSettings(enabled: true, torboxAPIKey: "fixture")
        AddonStore.shared.addons = [InstalledAddon(
            name: "Links", manifestURL: client.manifestURL.absoluteString,
            manifest: AddonManifest(id: "test.links", name: "Links", types: ["movie"],
                                    resources: [AddonResource(name: "stream")]))]
        let item = MediaItem(id: "tt9000005", type: .movie, name: "Links")
        let loader = StreamsLoader()
        await loader.load(item: item, video: nil, settings: settings)
        XCTAssertEqual(loader.streams.count, 0)
        XCTAssertEqual(loader.failedAddons, ["Links"])
        let api = try XCTUnwrap(TorBoxClient.defaultBaseURL.host)
        await RateLimiter.shared.recordFailure(host: api, status: 503, retryAfter: 75, kind: .torbox)
        let before = await RateLimiter.shared.blockedFor(host: api)
        XCTAssertGreaterThan(before, 70)
        let started = Date()
        await loader.retry(item: item, video: nil, settings: settings)
        let after = await RateLimiter.shared.blockedFor(host: api)
        XCTAssertEqual(after, 0, "An explicit source refresh also retries the TorBox API")
        XCTAssertEqual(loader.streams.count, 3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "Refresh must not wait out our own backoff")
    }

    // MARK: Slow or empty

    func testReopeningAfterAFailedAnswerAsksAgain() async throws {
        let client = try makeClient()
        // A dropped connection takes the same path as a timeout.
        StubURLProtocol.install { _ in .init(body: Self.rows(2), dropAfter: 1) }
        do { _ = try await client.streams(type: "movie", id: "tt1"); XCTFail("a dropped answer must fail") } catch {}
        StubURLProtocol.handler = { _ in .init(body: Self.rows(2)) }
        let again = try await client.streams(type: "movie", id: "tt1")
        XCTAssertEqual(again.streams?.count, 2)
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testAnEmptyListIsNotReusedLikeAFullOne() async throws {
        let client = try makeClient()
        try seed(client, id: "tt1", age: 60, body: Self.rows(0))
        try seed(client, id: "tt2", age: 60, body: Self.rows(1))
        StubURLProtocol.install { _ in .init(body: Self.rows(4)) }
        let empty = try await client.streams(type: "movie", id: "tt1")
        XCTAssertEqual(empty.streams?.count, 4)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        let full = try await client.streams(type: "movie", id: "tt2")
        XCTAssertEqual(full.streams?.count, 1, "a list with links keeps its three minutes")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testAnEmptyListIsNotAskedForTwiceInARow() async throws {
        let client = try makeClient()
        StubURLProtocol.install { _ in .init(body: Self.rows(0)) }
        _ = try await client.streams(type: "movie", id: "tt1")
        _ = try await client.streams(type: "movie", id: "tt1")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    private func seed(_ client: AddonClient, id: String, age: TimeInterval, body: Data) throws {
        struct DiskRecord: Encodable { let key: String; let fetchedAt: Date; let data: Data }
        let key = try XCTUnwrap(client.makeURL(path: "stream/movie/\(id).json")).absoluteString
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
        try JSONEncoder().encode(DiskRecord(key: key, fetchedAt: Date().addingTimeInterval(-age), data: body))
            .write(to: directory.appendingPathComponent(name))
    }

    // MARK: Rows dropped

    func testOneBadRowKeepsTheOthers() throws {
        let body = Data(#"""
        {"streams":[{"url":"https://media.invalid/a"},{"url":42},"text",null,
                    {"infoHash":"abc","fileIdx":2}]}
        """#.utf8)
        let rows = try XCTUnwrap(JSONDecoder().decode(StreamResponse.self, from: body).streams)
        XCTAssertEqual(rows.map(\.id), ["https://media.invalid/a", "abc#2"])
    }

    func testWronglyTypedHintsKeepTheRowAndItsSize() throws {
        let body = Data(#"""
        {"streams":[{"url":"https://media.invalid/a","subtitles":[{"id":"1"},{"lang":"en","url":"https://s.invalid/1"}],
          "behaviorHints":{"videoSize":"4000000001","fileIdx":"3","cached":"yes","filename":"a.mkv","countryWhitelist":"in"}}]}
        """#.utf8)
        let row = try XCTUnwrap(JSONDecoder().decode(StreamResponse.self, from: body).streams?.first)
        XCTAssertEqual(row.behaviorHints?.videoSize, 4_000_000_001)
        XCTAssertEqual(row.behaviorHints?.fileIdx, 3)
        XCTAssertEqual(row.behaviorHints?.filename, "a.mkv")
        XCTAssertNil(row.behaviorHints?.cached)
        XCTAssertEqual(row.subtitles?.count, 1)
    }

    func testAnAnswerWithNoReadableRowIsAnErrorNotAnEmptyList() {
        XCTAssertThrowsError(try JSONDecoder().decode(StreamResponse.self, from: Data(#"{"streams":[{"url":1}]}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(StreamResponse.self, from: Data(#"{"streams":"none"}"#.utf8)))
        XCTAssertEqual(try JSONDecoder().decode(StreamResponse.self, from: Data(#"{"streams":[]}"#.utf8)).streams?.count, 0)
        XCTAssertNil(try JSONDecoder().decode(StreamResponse.self, from: Data("{}".utf8)).streams)
    }
}
