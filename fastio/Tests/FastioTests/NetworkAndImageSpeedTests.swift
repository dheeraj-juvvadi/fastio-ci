import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import XCTest
import os
@testable import Fastio

/// Only installed on the fixture session. Even an unexpected request ends
/// here. A held reply is released explicitly after all waiters have joined.
private final class SpeedURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Reply: Sendable {
        let data: Data
        let status: Int
        var held: Bool
        var announcesLength = true
    }

    private struct Pending: Sendable {
        let loader: SpeedURLProtocol
        let reply: Reply
    }

    private struct State: Sendable {
        var requests: [URLRequest] = []
        var replies: [String: Reply] = [:]
        var pending: [ObjectIdentifier: Pending] = [:]
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func plan(_ path: String, data: Data, status: Int = 200, held: Bool = true, announcesLength: Bool = true) {
        state.withLock {
            $0.replies[path] = Reply(data: data, status: status, held: held, announcesLength: announcesLength)
        }
    }

    static func requests(_ path: String) -> [URLRequest] {
        state.withLock { $0.requests.filter { $0.url?.path == path } }
    }

    static var count: Int { state.withLock { $0.requests.count } }
    static var pendingCount: Int { state.withLock { $0.pending.count } }

    static func release(_ path: String) {
        let pending = state.withLock { state in
            state.replies[path]?.held = false
            let ready = state.pending.filter { $0.value.loader.request.url?.path == path }
            for key in ready.keys { state.pending.removeValue(forKey: key) }
            return Array(ready.values)
        }
        for item in pending { item.loader.respond(item.reply) }
    }

    static func reset() { state.withLock { $0 = State() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let reply = Self.state.withLock { state -> Reply? in
            state.requests.append(request)
            guard let reply = state.replies[request.url?.path ?? ""] else {
                return Reply(data: Data(), status: 404, held: false)
            }
            guard reply.held else { return reply }
            state.pending[ObjectIdentifier(self)] = Pending(loader: self, reply: reply)
            return nil
        }
        if let reply { respond(reply) }
    }

    override func stopLoading() {
        Self.state.withLock { $0.pending[ObjectIdentifier(self)] = nil }
    }

    private func respond(_ reply: Reply) {
        let headers = reply.announcesLength ? ["Content-Length": String(reply.data.count)] : [:]
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil,
                                             headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor ArtworkSpeedGate {
    private var released = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        guard !released else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        released = true
        for waiter in waiting { waiter.resume() }
        waiting.removeAll()
    }
}

@MainActor
final class NetworkAndImageSpeedTests: XCTestCase {
    private struct Deadline: Error {}

    /// Synchronize on state instead of relying on the relative speed of CI
    /// workers. The deadline only prevents a regression from hanging the suite.
    private func eventually(_ message: String, file: StaticString = #filePath, line: UInt = #line,
                            _ ready: @MainActor () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(4)
        while !(await ready()) {
            guard ContinuousClock.now < end else {
                XCTFail(message, file: file, line: line)
                throw Deadline()
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func withFixture(_ body: @MainActor (URLSession, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("speed-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpeedURLProtocol.self]
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 16
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        let previousSession = HTTP.sessionOverride
        let previousDirectory = ResponseCache.diskDirectoryOverride
        SpeedURLProtocol.reset()
        HTTP.sessionOverride = session
        ResponseCache.diskDirectoryOverride = directory
        defer {
            session.invalidateAndCancel()
            HTTP.sessionOverride = previousSession
            ResponseCache.diskDirectoryOverride = previousDirectory
            SpeedURLProtocol.reset()
            try? FileManager.default.removeItem(at: directory)
        }
        try await body(session, directory)
    }

    private func addon() throws -> AddonClient {
        try XCTUnwrap(AddonClient(urlString: "https://speed-\(UUID().uuidString.lowercased()).invalid"))
    }

    func testTwentyFourGETsUseOneRequestAndCancelledWaiterLeavesImmediately() async throws {
        try await withFixture { session, _ in
            let url = try XCTUnwrap(try addon().makeURL(path: "shared"))
            let request = HTTP.request(url: url)
            let key = try XCTUnwrap(HTTP.GETKey(request, kind: .addon, session: session))
            let bytes = Data("one response".utf8)
            SpeedURLProtocol.plan(url.path, data: bytes)
            let readers = (0..<24).map { _ in Task { try await HTTP.data(for: request, kind: .addon) } }
            defer { for reader in readers { reader.cancel() } }
            try await eventually("All 24 GET callers should be waiting on one transport") {
                let count = await SingleFlight.shared.waiterCount(for: key, as: (Data, HTTPURLResponse).self)
                return count == readers.count && SpeedURLProtocol.pendingCount == 1
            }
            readers[0].cancel()
            try await eventually("A cancelled waiter must leave before the response arrives") {
                await SingleFlight.shared.waiterCount(for: key, as: (Data, HTTPURLResponse).self) == 23
            }
            do { _ = try await readers[0].value; XCTFail("Cancelled waiter received data") }
            catch is CancellationError {}
            XCTAssertEqual(SpeedURLProtocol.pendingCount, 1)
            SpeedURLProtocol.release(url.path)
            for reader in readers.dropFirst() {
                let (data, response) = try await reader.value
                XCTAssertEqual(data, bytes)
                XCTAssertEqual(response.statusCode, 200)
            }
            XCTAssertEqual(SpeedURLProtocol.count, 1)
            _ = try await HTTP.data(for: request, kind: .addon)
            XCTAssertEqual(SpeedURLProtocol.count, 2, "Completed flights must retire")
        }
    }

    func testGETIdentitySeparatesHeadersSessionCachePolicyAndWrites() async throws {
        try await withFixture { session, _ in
            let url = try XCTUnwrap(try addon().makeURL(path: "resource"))
            var a = HTTP.request(url: url)
            a.setValue("Bearer fixture-a", forHTTPHeaderField: "Authorization")
            var b = a
            b.setValue("Bearer fixture-b", forHTTPHeaderField: "Authorization")
            var range = a
            range.setValue("bytes=10-20", forHTTPHeaderField: "Range")
            var refresh = a
            refresh.cachePolicy = .reloadIgnoringLocalCacheData
            var write = a
            write.httpMethod = "POST"
            write.httpBody = Data([1])
            let other = URLSession(configuration: session.configuration)
            defer { other.invalidateAndCancel() }
            XCTAssertNotEqual(HTTP.GETKey(a, kind: .general, session: session),
                              HTTP.GETKey(a, kind: .general, session: other))
            XCTAssertNil(HTTP.GETKey(write, kind: .general, session: session))
            XCTAssertNil(HTTP.GETKey(a, kind: .torboxRequestDL, session: session))
            SpeedURLProtocol.plan(url.path, data: Data([9]))
            let requests = [a, b, range, refresh, write, write]
            let readers = requests.map { request in Task { try await HTTP.data(for: request) } }
            defer { for reader in readers { reader.cancel() } }
            try await eventually("Distinct headers, refresh policies and POSTs must be independent") {
                SpeedURLProtocol.pendingCount == requests.count
            }
            SpeedURLProtocol.release(url.path)
            for reader in readers { _ = try await reader.value }
            XCTAssertEqual(SpeedURLProtocol.count, requests.count)
        }
    }

    func testSlowHostDoesNotBlockAnotherAndLastCancellationAllowsRetry() async throws {
        try await withFixture { _, _ in
            let slow = try XCTUnwrap(try addon().makeURL(path: "slow"))
            let fast = try XCTUnwrap(try addon().makeURL(path: "fast"))
            SpeedURLProtocol.plan(slow.path, data: Data([1]))
            SpeedURLProtocol.plan(fast.path, data: Data([2]), held: false)
            let pending = Task { try await HTTP.data(for: HTTP.request(url: slow)) }
            defer { pending.cancel() }
            try await eventually("The first host should be in flight") { SpeedURLProtocol.pendingCount == 1 }
            let (fastData, _) = try await HTTP.data(for: HTTP.request(url: fast))
            XCTAssertEqual(fastData, Data([2]))
            XCTAssertEqual(SpeedURLProtocol.pendingCount, 1)
            pending.cancel()
            do { _ = try await pending.value; XCTFail("The last waiter ignored cancellation") }
            catch is CancellationError {}
            try await eventually("The transport should stop when its last caller leaves") {
                SpeedURLProtocol.pendingCount == 0
            }
            SpeedURLProtocol.plan(slow.path, data: Data([3]), held: false)
            let (retry, _) = try await HTTP.data(for: HTTP.request(url: slow))
            XCTAssertEqual(retry, Data([3]))
            XCTAssertEqual(SpeedURLProtocol.requests(slow.path).count, 2)
        }
    }

    private func sharedAddonRead<Value: Sendable>(
        _ url: URL, firstRank: Int? = nil, json: String,
        read: @escaping @Sendable () async throws -> Value
    ) async throws -> [Value] {
        let key = AddonClient.ResourceKey(url: url, stage: .lookup(firstRank: firstRank))
        SpeedURLProtocol.plan(url.path, data: Data(json.utf8))
        let readers = (0..<16).map { _ in Task { try await read() } }
        defer { for reader in readers { reader.cancel() } }
        try await eventually("All addon views should join before the response is decoded") {
            let count = await SingleFlight.shared.waiterCount(for: key, as: Value.self)
            return count == readers.count && SpeedURLProtocol.pendingCount == 1
        }
        SpeedURLProtocol.release(url.path)
        var values: [Value] = []
        for reader in readers { values.append(try await reader.value) }
        values.append(try await read())
        XCTAssertEqual(SpeedURLProtocol.requests(url.path).count, 1, "The next read should hit the response cache")
        await ResponseCache.shared.invalidate(url.absoluteString)
        return values
    }

    func testIndependentAddonClientsShareCatalogSearchMetadataAndStreams() async throws {
        try await withFixture { _, _ in
            let client = try addon()
            let manifest = client.manifestURL
            let page = #"{"metas":[{"id":"tt001","type":"movie","name":"One"}]}"#
            let catalog = try XCTUnwrap(client.makeURL(path: "catalog/movie/popular/skip=20.json"))
            let catalogs = try await sharedAddonRead(catalog, firstRank: 20, json: page) {
                try await AddonClient(manifestURL: manifest).catalog(type: "movie", id: "popular", skip: 20)
            }
            XCTAssertTrue(catalogs.allSatisfy { $0.metas.first?.id == "tt001" })

            let search = try XCTUnwrap(client.makeURL(path: "catalog/movie/popular/search=One.json"))
            let searches = try await sharedAddonRead(search, firstRank: TitleIndex.searchRank, json: page) {
                try await AddonClient(manifestURL: manifest).search(type: "movie", id: "popular", query: "One")
            }
            XCTAssertTrue(searches.allSatisfy { $0.metas.first?.name == "One" })

            let meta = try XCTUnwrap(client.makeURL(path: "meta/movie/tt001.json"))
            let details = try await sharedAddonRead(meta, json: #"{"meta":{"id":"tt001","name":"Full title"}}"#) {
                try await AddonClient(manifestURL: manifest).meta(type: "movie", id: "tt001")
            }
            XCTAssertTrue(details.allSatisfy { $0.meta?.name == "Full title" })

            let streams = try XCTUnwrap(client.makeURL(path: "stream/movie/tt001.json"))
            let listings = try await sharedAddonRead(streams, json: #"{"streams":[{"url":"https://media.invalid/one"}]}"#) {
                try await AddonClient(manifestURL: manifest).streams(type: "movie", id: "tt001")
            }
            XCTAssertTrue(listings.allSatisfy { $0.streams?.first?.url == "https://media.invalid/one" })
            XCTAssertEqual(SpeedURLProtocol.count, 4)
        }
    }

    func testForceAndOrdinaryStreamMissJoinButPreviewNeverWaitsForNetwork() async throws {
        try await withFixture { _, _ in
            let client = try addon()
            let url = try XCTUnwrap(client.makeURL(path: "stream/movie/tt2.json"))
            let key = AddonClient.ResourceKey(url: url, stage: .network)
            SpeedURLProtocol.plan(url.path, data: Data(#"{"streams":[{"url":"https://media.invalid/current"}]}"#.utf8))
            let ordinary = Task { try await client.streams(type: "movie", id: "tt2") }
            defer { ordinary.cancel() }
            try await eventually("Ordinary miss should start loading") { SpeedURLProtocol.pendingCount == 1 }
            let forced = Task { try await client.streams(type: "movie", id: "tt2", forceRefresh: true) }
            defer { forced.cancel() }
            try await eventually("Refresh should join the network part of the ordinary request") {
                await SingleFlight.shared.waiterCount(for: key, as: StreamResponse.self) == 2
            }
            let preview = await client.cachedMovieStreams(id: "tt2")
            XCTAssertNil(preview)
            forced.cancel()
            do { _ = try await forced.value; XCTFail("Cancelled refresh did not leave") }
            catch is CancellationError {}
            SpeedURLProtocol.release(url.path)
            let listing = try await ordinary.value
            XCTAssertEqual(listing.streams?.first?.url, "https://media.invalid/current")
            XCTAssertEqual(SpeedURLProtocol.requests(url.path).count, 1)
            await ResponseCache.shared.invalidate(url.absoluteString)
        }
    }

    func testConcurrentMalformedStreamRefreshCannotReplaceLastGoodBytesOrTimestamp() async throws {
        try await withFixture { _, _ in
            let client = try addon()
            let url = try XCTUnwrap(client.makeURL(path: "stream/movie/tt3.json"))
            let key = AddonClient.ResourceKey(url: url, stage: .network)
            let good = Data(#"{"streams":[{"url":"https://media.invalid/keep"}]}"#.utf8)
            await ResponseCache.shared.store(url.absoluteString, data: good)
            let original = await ResponseCache.shared.lookup(url.absoluteString)
            XCTAssertNotNil(original)
            for bad in [#"{"streams":false}"#, #"{"streams":[{"url":42}]}"#, "{"] {
                SpeedURLProtocol.plan(url.path, data: Data(bad.utf8))
                let readers = (0..<8).map { _ in
                    Task { try await client.streams(type: "movie", id: "tt3", forceRefresh: true) }
                }
                defer { for reader in readers { reader.cancel() } }
                try await eventually("All refreshers should wait for one network response") {
                    let waiters = await SingleFlight.shared.waiterCount(for: key, as: StreamResponse.self)
                    return waiters == readers.count && SpeedURLProtocol.pendingCount == 1
                }
                let cached = try await client.streams(type: "movie", id: "tt3")
                XCTAssertEqual(cached.streams?.first?.url, "https://media.invalid/keep")
                SpeedURLProtocol.release(url.path)
                for reader in readers {
                    do { _ = try await reader.value; XCTFail("Malformed stream response was accepted") }
                    catch AddonError.decoding {}
                }
                let after = await ResponseCache.shared.lookup(url.absoluteString)
                XCTAssertEqual(after?.data, good)
                XCTAssertEqual(after?.fetchedAt, original?.fetchedAt)
            }
            XCTAssertEqual(SpeedURLProtocol.count, 3)
            await ResponseCache.shared.invalidate(url.absoluteString)
        }
    }

    func testStaleMetadataReturnsWhileOneRevalidationIsHeld() async throws {
        struct DiskEntry: Encodable { let key: String; let fetchedAt: Date; let data: Data }
        try await withFixture { _, directory in
            let client = try addon()
            let url = try XCTUnwrap(client.makeURL(path: "meta/movie/tt4.json"))
            let key = url.absoluteString
            let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
            let old = DiskEntry(key: key, fetchedAt: Date().addingTimeInterval(-CacheKind.meta.ttl - 60),
                                data: Data(#"{"meta":{"id":"tt4","name":"Old"}}"#.utf8))
            try JSONEncoder().encode(old).write(to: directory.appendingPathComponent(name))
            let updated = Data(#"{"meta":{"id":"tt4","name":"New"}}"#.utf8)
            SpeedURLProtocol.plan(url.path, data: updated)
            let first = try await client.meta(type: "movie", id: "tt4")
            XCTAssertEqual(first.meta?.name, "Old")
            try await eventually("Stale metadata should trigger a refresh") { SpeedURLProtocol.pendingCount == 1 }
            for _ in 0..<5 {
                let next = try await client.meta(type: "movie", id: "tt4")
                XCTAssertEqual(next.meta?.name, "Old")
            }
            XCTAssertEqual(SpeedURLProtocol.count, 1)
            SpeedURLProtocol.release(url.path)
            try await eventually("The fresh response should replace the stale cache entry") {
                await ResponseCache.shared.lookup(key, retainInMemory: false)?.data == updated
            }
            let fresh = try await client.meta(type: "movie", id: "tt4")
            XCTAssertEqual(fresh.meta?.name, "New")
            XCTAssertEqual(SpeedURLProtocol.count, 1)
            await ResponseCache.shared.invalidate(key)
        }
    }

    func testHostBackoffSkipsMetadataWithoutPoisoningTheNextRetry() async throws {
        try await withFixture { _, _ in
            let client = try addon()
            let host = try XCTUnwrap(client.baseURL.host)
            let url = try XCTUnwrap(client.makeURL(path: "meta/movie/tt5.json"))
            await RateLimiter.shared.recordFailure(host: host, status: 503, retryAfter: 60, kind: .addon)
            do { _ = try await client.meta(type: "movie", id: "tt5"); XCTFail("Blocked provider was contacted") }
            catch AddonError.transport {}
            let negative = await ResponseCache.shared.isNegative(url.absoluteString)
            XCTAssertFalse(negative)
            XCTAssertEqual(SpeedURLProtocol.count, 0)
            let blocked = await RateLimiter.shared.isBlocked(host: host)
            XCTAssertTrue(blocked)
            await RateLimiter.shared.recordSuccess(host: host)
            SpeedURLProtocol.plan(url.path, data: Data(#"{"meta":{"id":"tt5","name":"Ready"}}"#.utf8), held: false)
            let retry = try await client.meta(type: "movie", id: "tt5")
            XCTAssertEqual(retry.meta?.name, "Ready")
            XCTAssertEqual(SpeedURLProtocol.count, 1)
            await ResponseCache.shared.invalidate(url.absoluteString)
        }
    }

    func testTMDBFindAndEnrichmentShareWorkAndUseExistingCredentialFreeKeys() async throws {
        try await withFixture { _, _ in
            let id = Int.random(in: 700_000_000...799_999_999)
            let imdb = "tt\(id)"
            let client = TmdbClient(settings: EnrichmentSettings(tmdbAPIKey: "fixture-v3", tmdbModules: [.basicInfo]))
            let find = "/3/find/\(imdb)", details = "/3/movie/\(id)"
            SpeedURLProtocol.plan(find, data: Data(#"{"movie_results":[{"id":\#(id)}],"tv_results":[]}"#.utf8))
            SpeedURLProtocol.plan(details, data: Data(#"{"id":\#(id),"title":"Resolved"}"#.utf8))
            let readers = (0..<18).map { _ in
                Task { try await client.enrichment(imdbID: imdb, tmdbID: nil, mediaType: .movie) }
            }
            defer { for reader in readers { reader.cancel() } }
            try await eventually("The IMDb lookup should reach the fixture") {
                !SpeedURLProtocol.requests(find).isEmpty
            }
            SpeedURLProtocol.release(find)
            try await eventually("The TMDB lookup should follow ID resolution") {
                !SpeedURLProtocol.requests(details).isEmpty
            }
            SpeedURLProtocol.release(details)
            for reader in readers {
                let item = try await reader.value
                XCTAssertEqual(item.tmdbID, id)
                XCTAssertEqual(item.localizedTitle, "Resolved")
            }
            let again = try await client.enrichment(imdbID: imdb, tmdbID: nil, mediaType: .movie)
            XCTAssertEqual(again.localizedTitle, "Resolved")
            XCTAssertEqual(SpeedURLProtocol.requests(find).count, 1)
            XCTAssertEqual(SpeedURLProtocol.requests(details).count, 1)
            let keys = ["tmdb:v1:find/\(imdb)?external_source=imdb_id&language=en-US",
                        "tmdb:v1:movie/\(id)?language=en-US"]
            for key in keys {
                let cached = await ResponseCache.shared.lookup(key)
                XCTAssertNotNil(cached)
                await ResponseCache.shared.invalidate(key)
            }
        }
    }

    func testTMDBSeasonDecodeHasOneOwnerAndLosingAWaiterDoesNotDiscardTheResult() async throws {
        try await withFixture { _, _ in
            let id = Int.random(in: 800_000_000...899_999_999)
            let client = TmdbClient(settings: EnrichmentSettings(tmdbAPIKey: "eyJfixture", tmdbModules: [.episodes]))
            let path = "tv/\(id)/season/2"
            let key = TmdbClient.RequestKey(path: path, query: [], language: "en-US",
                                            credential: "eyJfixture", forceRefresh: false)
            let body = #"{"episodes":[{"episode_number":3,"name":"First"},{"episode_number":3,"name":"Duplicate"}]}"#
            SpeedURLProtocol.plan("/3/" + path, data: Data(body.utf8))
            let tasks = (0..<12).map { _ in Task { try await client.episodeMetadata(seriesID: id, season: 2) } }
            defer { for task in tasks { task.cancel() } }
            try await eventually("All season readers should be waiting on a single decode") {
                let count = await SingleFlight.shared.waiterCount(for: key, as: TMDBSeasonEpisodes.self)
                return count == tasks.count && SpeedURLProtocol.pendingCount == 1
            }
            tasks[0].cancel()
            do { _ = try await tasks[0].value; XCTFail("Cancelled metadata caller received data") }
            catch is CancellationError {}
            SpeedURLProtocol.release("/3/" + path)
            for task in tasks.dropFirst() {
                let episodes = try await task.value
                XCTAssertEqual(episodes[3]?.name, "First")
            }
            let request = try XCTUnwrap(SpeedURLProtocol.requests("/3/" + path).first)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer eyJfixture")
            XCTAssertFalse(request.url?.absoluteString.contains("eyJfixture") ?? true)
            XCTAssertEqual(SpeedURLProtocol.count, 1)
            await ResponseCache.shared.invalidate("tmdb:v1:\(path)?language=en-US")
        }
    }

    func testForcedTMDBWorkIsolatedByLanguageAndCredential() async throws {
        try await withFixture { _, _ in
            let id = Int.random(in: 600_000_000...699_999_999)
            let path = "/3/movie/\(id)"
            SpeedURLProtocol.plan(path, data: Data(#"{"id":\#(id),"title":"Title"}"#.utf8))
            let requests = [("en-US", "eyJfirst"), ("fr-FR", "eyJfirst"), ("en-US", "eyJsecond")]
            let tasks = requests.map { language, credential in
                let settings = EnrichmentSettings(tmdbAPIKey: credential, tmdbLanguage: language, tmdbModules: [.basicInfo])
                return Task {
                    try await TmdbClient(settings: settings).enrichment(
                        imdbID: nil, tmdbID: id, mediaType: .movie, forceRefresh: true)
                }
            }
            defer { for task in tasks { task.cancel() } }
            try await eventually("Different TMDB configurations must not share an authenticated request") {
                SpeedURLProtocol.pendingCount == 3
            }
            SpeedURLProtocol.release(path)
            for task in tasks { _ = try await task.value }
            XCTAssertEqual(SpeedURLProtocol.count, 3)
            for language in ["fr-FR", "en-US"] {
                await ResponseCache.shared.invalidate("tmdb:v1:movie/\(id)?language=\(language)")
            }
        }
    }

    private func png(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.1, green: 0.3, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return bytes as Data
    }

    private func taskPriority(_ session: URLSession) async -> Float? {
        await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                continuation.resume(returning: tasks.count == 1 ? tasks.first?.priority : nil)
            }
        }
    }

    func testImageTransferEnforcesTheLimitWithAndWithoutContentLength() async throws {
        try await withFixture { session, _ in
            let url = try XCTUnwrap(try addon().makeURL(path: "bounded"))
            for announcesLength in [true, false] {
                SpeedURLProtocol.plan(url.path, data: Data(repeating: 7, count: 17),
                                      held: false, announcesLength: announcesLength)
                do {
                    _ = try await ArtworkTransfer(limit: 16, visible: true).load(URLRequest(url: url), using: session)
                    XCTFail("An oversized image reached the decoder")
                } catch ArtworkTransfer.Failure.oversized {}
            }
            let valid = Data(repeating: 7, count: 16)
            SpeedURLProtocol.plan(url.path, data: valid, held: false, announcesLength: false)
            let (response, _) = try await ArtworkTransfer(limit: 16, visible: true).load(URLRequest(url: url), using: session)
            XCTAssertEqual(response, valid)
        }
    }

    func testVisibleCopiesAndPrefetchShareOneTransferAndOneDecodedImage() async throws {
        try await withFixture { session, directory in
            let pipeline = ImagePipeline(directory: directory, session: session)
            let url = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/original/Portrait.jpg"))
            let sizedPath = "/t/p/w342/Portrait.jpg"
            let size = CGSize(width: 150, height: 225)
            SpeedURLProtocol.plan(sizedPath, data: try png(width: 600, height: 900))
            let prefetch = Task { await pipeline.prefetch(urls: [url, url], targetSize: size, scale: 2) }
            defer { prefetch.cancel() }
            try await eventually("Prefetch must choose the width tier of the 300-pixel poster") {
                SpeedURLProtocol.pendingCount == 1
            }
            let initialPriority = await taskPriority(session)
            let tasks = (0..<20).map { _ in
                Task { await pipeline.imageBox(for: url, targetSize: size, scale: 2) }
            }
            defer { for task in tasks { task.cancel() } }
            try await eventually("All visible tiles should share one operation and join the existing transfer") {
                let counts = await pipeline.waiterCounts(for: url, targetSize: size, scale: 2)
                return counts.visible == tasks.count && counts.encoded == 2
            }
            let raisedPriority = await taskPriority(session)
            XCTAssertGreaterThan(try XCTUnwrap(raisedPriority), try XCTUnwrap(initialPriority))
            tasks[0].cancel()
            prefetch.cancel()
            let retired = await tasks[0].value
            XCTAssertNil(retired)
            await prefetch.value
            XCTAssertEqual(SpeedURLProtocol.pendingCount, 1)
            SpeedURLProtocol.release(sizedPath)
            let first = await tasks[1].value
            let box = try XCTUnwrap(first)
            XCTAssertEqual(box.image.width, 300)
            XCTAssertEqual(box.image.height, 450)
            for task in tasks.dropFirst(2) {
                let shared = await task.value
                XCTAssertTrue(shared === box)
            }
            let warm = await pipeline.imageBox(for: url, targetSize: size, scale: 2)
            XCTAssertTrue(warm === box)
            let usage = await pipeline.decodedUsage
            XCTAssertEqual(usage.count, 1)
            XCTAssertEqual(usage.bytes, box.cost)
            XCTAssertEqual(SpeedURLProtocol.count, 1)
        }
    }

    func testPrivateDecodeUsesBothPixelBoundsAndNeverReusesDifferentBytes() async throws {
        try await withFixture { session, directory in
            let pipeline = ImagePipeline(directory: directory, session: session)
            let data = try png(width: 1200, height: 600)
            let size = CGSize(width: 60, height: 30)
            let results = await withTaskGroup(of: CGImageBox?.self, returning: [CGImageBox].self) { group in
                for _ in 0..<18 {
                    group.addTask { await pipeline.imageBox(from: data, cacheKey: "poster", targetSize: size, scale: 2) }
                }
                var boxes: [CGImageBox] = []
                for await box in group { if let box { boxes.append(box) } }
                return boxes
            }
            let first = try XCTUnwrap(results.first)
            XCTAssertEqual(results.count, 18)
            XCTAssertTrue(results.allSatisfy { $0 === first })
            XCTAssertEqual(first.image.width, 120)
            XCTAssertEqual(first.image.height, 60)
            let narrow = await pipeline.imageBox(from: data, cacheKey: "poster",
                                                  targetSize: CGSize(width: 60, height: 15), scale: 2)
            XCTAssertFalse(narrow === first)
            XCTAssertEqual(narrow?.image.width, 60)
            XCTAssertEqual(narrow?.image.height, 30)
            let tiny = await pipeline.imageBox(from: data, cacheKey: "poster",
                                                targetSize: CGSize(width: 7, height: 3.5), scale: 2)
            XCTAssertEqual(tiny?.image.width, 14)
            XCTAssertEqual(tiny?.image.height, 7)
            let tall = try png(width: 600, height: 1200)
            let other = await pipeline.imageBox(from: tall, cacheKey: "poster", targetSize: size, scale: 2)
            XCTAssertEqual(other?.image.width, 30)
            XCTAssertEqual(other?.image.height, 60)
            XCTAssertFalse(other === first)
            XCTAssertEqual(SpeedURLProtocol.count, 0)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    func testSuspensionDropsOnlySpeculativeWaitersAndDoesNotRefillDecodedCache() async throws {
        try await withFixture { session, directory in
            let pipeline = ImagePipeline(directory: directory, session: session)
            let joined = try XCTUnwrap(URL(string: "https://art.invalid/visible.png"))
            let speculative = try XCTUnwrap(URL(string: "https://art.invalid/future.png"))
            let bytes = try png(width: 120, height: 60)
            let size = CGSize(width: 60, height: 30)
            for url in [joined, speculative] { SpeedURLProtocol.plan(url.path, data: bytes) }
            let warm = Task { await pipeline.prefetch(urls: [joined, speculative], targetSize: size, scale: 1) }
            defer { warm.cancel() }
            try await eventually("Both speculative transfers should start") { SpeedURLProtocol.pendingCount == 2 }
            let visible = Task { await pipeline.imageBox(for: joined, targetSize: size, scale: 1) }
            defer { visible.cancel() }
            try await eventually("The tile must join the first transfer") {
                let counts = await pipeline.waiterCounts(for: joined, targetSize: size, scale: 1)
                return counts.encoded == 2
            }
            await pipeline.setBrowseSuspended(true)
            try await eventually("Suspension must cancel only the unobserved download") {
                let counts = await pipeline.waiterCounts(for: joined, targetSize: size, scale: 1)
                return counts.encoded == 1 && SpeedURLProtocol.pendingCount == 1
            }
            await warm.value
            SpeedURLProtocol.release(joined.path)
            let decoded = await visible.value
            XCTAssertNotNil(decoded)
            let usage = await pipeline.decodedUsage
            XCTAssertEqual(usage.bytes, 0)
            XCTAssertEqual(SpeedURLProtocol.count, 2)
        }
    }

    func testOneImageIODecodeRunsOffMainForSixteenWaitingViews() async throws {
        let queue = ArtworkRequests<CGImageBox>(parallelism: 3)
        let bytes = try png(width: 720, height: 360)
        let count = OSAllocatedUnfairLock(initialState: 0)
        let gate = ArtworkSpeedGate()
        let tasks = (0..<16).map { _ in
            Task {
                await queue.run(key: "poster|160x80", generation: 1, priority: .userInitiated) {
                    count.withLock { $0 += 1 }
                    await gate.hold()
                    XCTAssertFalse(Thread.isMainThread)
                    return ImagePipeline.decodeArtwork(data: bytes, maxPixel: 160)
                }
            }
        }
        defer {
            for task in tasks { task.cancel() }
            Task { await gate.open() }
        }
        try await eventually("All views should subscribe to one decode") {
            await queue.waiterCount(for: "poster|160x80", generation: 1) == tasks.count
        }
        await gate.open()
        let first = await tasks[0].value
        let box = try XCTUnwrap(first)
        for task in tasks.dropFirst() {
            let result = await task.value
            XCTAssertTrue(result === box)
        }
        XCTAssertEqual(count.withLock { $0 }, 1)
        XCTAssertEqual(box.image.width, 160)
        XCTAssertEqual(box.image.height, 80)
    }

    /// The gate occupies a slot until all the later jobs have registered.
    private func enqueue(_ requests: ArtworkRequests<Int>, key: String, result: Int,
                         order: OSAllocatedUnfairLock<[Int]>, prefetch: Bool = false,
                         gate: ArtworkSpeedGate? = nil, expectedWaiters: Int = 1) async throws -> Task<Int?, Never> {
        let task = Task {
            await requests.run(key: key, generation: 0, priority: prefetch ? .utility : .userInitiated,
                               prefetch: prefetch) {
                order.withLock { $0.append(result) }
                await gate?.hold()
                return result
            }
        }
        try await eventually("A known queued waiter should register for \(key)") {
            await requests.waiterCount(for: key, generation: 0) == expectedWaiters
        }
        return task
    }

    func testQueuePromotesJoinedPrefetchAndDemotesItWhenVisibleWaiterLeaves() async throws {
        let queue = ArtworkRequests<Int>(parallelism: 1)
        let gate = ArtworkSpeedGate()
        defer { Task { await gate.open() } }
        let order = OSAllocatedUnfairLock(initialState: [Int]())
        let active = try await enqueue(queue, key: "active", result: 0, order: order, gate: gate)
        let prior = try await enqueue(queue, key: "prior", result: 1, order: order, prefetch: true)
        let promoted = try await enqueue(queue, key: "promoted", result: 2, order: order, prefetch: true)
        let demoted = try await enqueue(queue, key: "demoted", result: 3, order: order, prefetch: true)
        let visible = try await enqueue(queue, key: "visible", result: 4, order: order)
        let joined = try await enqueue(queue, key: "promoted", result: 100, order: order, expectedWaiters: 2)
        let leaving = try await enqueue(queue, key: "demoted", result: 101, order: order, expectedWaiters: 2)
        leaving.cancel()
        let cancelled = await leaving.value
        XCTAssertNil(cancelled)
        await gate.open()
        for (index, task) in [active, prior, promoted, demoted, visible].enumerated() {
            let result = await task.value
            XCTAssertEqual(result, index)
        }
        let joinedResult = await joined.value
        XCTAssertEqual(joinedResult, 2)
        XCTAssertEqual(order.withLock { $0 }, [0, 2, 4, 1, 3])
    }

    func testPrefetchLimitLeavesCapacityForAnUnrelatedVisibleRequest() async throws {
        let queue = ArtworkRequests<Int>(parallelism: 2, prefetchLimit: 1)
        let gate = ArtworkSpeedGate()
        defer { Task { await gate.open() } }
        let order = OSAllocatedUnfairLock(initialState: [Int]())
        let first = try await enqueue(queue, key: "first", result: 1, order: order, prefetch: true, gate: gate)
        try await eventually("The first prefetch should start") { order.withLock { $0 == [1] } }
        let second = try await enqueue(queue, key: "second", result: 2, order: order, prefetch: true)
        let visible = Task {
            await queue.run(key: "visible", generation: 0, priority: .userInitiated) {
                order.withLock { $0.append(3) }
                return 3
            }
        }
        try await eventually("The visible request must run while the prefetch is held") {
            order.withLock { $0.contains(3) }
        }
        XCTAssertEqual(order.withLock { $0 }, [1, 3])
        await gate.open()
        _ = await first.value
        _ = await second.value
        _ = await visible.value
        XCTAssertEqual(order.withLock { $0 }, [1, 3, 2])
    }

    func testBoundedCacheTouchesExpiryReplacementAndPurge() throws {
        let bytes = try png(width: 40, height: 20)
        let poster = try XCTUnwrap(ImagePipeline.decodeArtwork(data: bytes, maxPixel: 40))
        let backdrop = CGImageBox(poster.image, animation: nil, encodedBytes: poster.cost)
        var cache = DecodedArtworkCache(posterLimit: 3 * poster.cost, backdropLimit: backdrop.cost,
                                        posterThreshold: poster.cost, posterCount: 3)
        let now = ContinuousClock.now
        for key in ["a", "b", "c"] { cache.insert(poster, for: key, at: now) }
        _ = cache.value(for: "b", at: now + .seconds(1))
        _ = cache.value(for: "a", at: now + .seconds(2))
        cache.insert(poster, for: "d", at: now + .seconds(3))
        XCTAssertFalse(cache.contains("c"))
        XCTAssertTrue(cache.contains("b"))
        cache.insert(backdrop, for: "b", at: now + .seconds(4))
        XCTAssertEqual(cache.usage.posters, 2 * poster.cost)
        XCTAssertEqual(cache.usage.backdrops, backdrop.cost)
        cache.expire(before: now + .seconds(2))
        XCTAssertFalse(cache.contains("a"))
        XCTAssertTrue(cache.contains("d"))
        XCTAssertTrue(cache.value(for: "b", at: now + .seconds(5)) === backdrop)
        cache.removeAll()
        XCTAssertEqual(cache.usage.bytes, 0)
        for index in 0..<200 {
            cache.insert(poster, for: String(index), at: now + .seconds(index))
            XCTAssertLessThanOrEqual(cache.usage.count, 3)
            XCTAssertLessThanOrEqual(cache.usage.bytes, 3 * poster.cost)
        }
        XCTAssertTrue(cache.contains("199"))
        XCTAssertFalse(cache.contains("196"))
    }
}
