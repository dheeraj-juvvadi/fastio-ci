import XCTest
@testable import Fastio

/// Mock TorBox: records every call so the tests can prove the zero-wait path
/// never adds, checks or deletes anything on the account.
private actor PackStub: DebridProvider {
    nonisolated let id = "stub"
    nonisolated let displayName = "Stub"
    private(set) var createCalls = 0
    private(set) var checkCalls = 0
    private(set) var listCalls = 0
    private(set) var dlFiles: [Int?] = []
    private let files: [DebridFile]

    init(files: [DebridFile]) { self.files = files }

    func validateCredentials() async throws -> DebridAccount { DebridAccount() }
    func listTorrents() async throws -> [DebridTorrent] { [] }
    func checkCached(hashes: [String]) async throws -> [String: Bool] {
        checkCalls += 1
        return [:]
    }
    func addMagnet(_ magnet: String, name: String?) async throws -> DebridTorrent {
        createCalls += 1
        throw DebridError.emptyResponse
    }
    func torrent(torrentID: String) async throws -> DebridTorrent? {
        listCalls += 1
        return DebridTorrent(id: torrentID, name: "pack", hash: nil, status: .queued, files: files)
    }
    func requestDownloadURL(torrentID: String, fileID: Int?) async throws -> URL {
        dlFiles.append(fileID)
        return URL(string: "https://cdn.test/\(torrentID)/\(fileID ?? -1)/\(dlFiles.count)")!
    }
}

final class ZeroWaitEpisodesTests: XCTestCase {
    private var directory: URL!
    private let packHash = String(repeating: "a", count: 40)
    private let files = (1...4).map { DebridFile(id: $0, name: "Show.S01/Show.S01E0\($0).1080p.mkv", sizeBytes: 1_000_000 + Int64($0)) }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-zerowait-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = directory
    }

    override func tearDown() {
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func plan() throws -> NextEpisodePlan {
        let videos = (1...4).map { Video(id: "tt1:1:\($0)", season: 1, episode: $0) }
        let item = MediaItem(id: "tt1", type: .series, name: "Show", poster: nil, videos: videos)
        return try XCTUnwrap(NextEpisodePlan.make(videos: videos, matchingID: "tt1:1:1", season: 1, episode: 1,
                                                   item: item, manifests: ["https://addon.test/manifest.json"]))
    }

    private func row(hash: String? = nil, fileIdx: Int? = 1) -> ScoredStream {
        ScoredStream(stream: Fastio.Stream(infoHash: hash ?? self.packHash, fileIdx: fileIdx, name: "[TB+] Show S01 pack"),
                     addonName: "Fixture", addonLogo: nil, sourceOrder: 0)
    }

    private var current: ZeroWaitPlan.Current {
        ZeroWaitPlan.Current(hash: packHash, fileIdx: 0, season: 1, episode: 1)
    }

    /// The playing episode's link, as the click path stored it.
    private func seedCurrent(_ cache: DebridLinkCache) async {
        let key = DebridResolveKey.make(hash: packHash, fileIdx: 0, season: 1, episode: 1, account: nil)
        await cache.store(DebridLinkEntry(torrentID: "pack1", fileID: 1, url: "https://cdn.test/now",
                                          mintedAt: Date(), playbackKey: "tt1:1:1"), for: key)
    }

    func testDaemonKeyParsesOnlyTorrentKeys() {
        XCTAssertEqual(ZeroWaitPlan.current(daemonKey: "\(packHash)/3/1234", season: 1, episode: 2),
                       ZeroWaitPlan.Current(hash: packHash, fileIdx: 3, season: 1, episode: 2))
        XCTAssertEqual(ZeroWaitPlan.current(daemonKey: "\(packHash)/-/-", season: 1, episode: 2)?.fileIdx, nil)
        XCTAssertNil(ZeroWaitPlan.current(daemonKey: "tt1:1:2", season: 1, episode: 2))
        XCTAssertNil(ZeroWaitPlan.current(daemonKey: nil, season: 1, episode: 2))
    }

    func testBatchTargetsNextTwoEpisodesWithTheRowsIndexOnlyOnTheFirst() throws {
        let targets = ZeroWaitPlan.targets(try plan(), row: row(fileIdx: 1))
        XCTAssertEqual(targets.map(\.episode), [2, 3])
        XCTAssertEqual(targets.map(\.fileIdx), [1, nil])
        XCTAssertEqual(targets.map(\.playbackKey), [WatchHistory.key(itemID: "tt1", season: 1, episode: 2),
                                                    WatchHistory.key(itemID: "tt1", season: 1, episode: 3)])
    }

    func testRefreshFiresFifteenMinutesBeforeTheReuseWindowCloses() {
        let now = Date()
        let lifetime = DebridLinkCache.linkLifetime
        func entry(age: TimeInterval) -> DebridLinkEntry {
            DebridLinkEntry(torrentID: "t", fileID: 1, url: "https://cdn.test/x", mintedAt: now.addingTimeInterval(-age))
        }
        XCTAssertTrue(ZeroWaitPlan.needsMint(nil, now: now, lifetime: lifetime))
        XCTAssertFalse(ZeroWaitPlan.needsMint(entry(age: lifetime - 16 * 60), now: now, lifetime: lifetime))
        XCTAssertTrue(ZeroWaitPlan.needsMint(entry(age: lifetime - 14 * 60), now: now, lifetime: lifetime))
    }

    func testSeasonPackMintsTheNextTwoEpisodesWithoutTouchingTheAccount() async throws {
        let cache = DebridLinkCache()
        await seedCurrent(cache)
        let stub = PackStub(files: files)
        let targets = ZeroWaitPlan.targets(try plan(), row: row())
        let (outcome, list) = await ZeroWaitPlan.run(current: current, row: row(), targets: targets, provider: stub,
                                                     account: nil, linkCache: cache,
                                                     resolver: SpeculativeResolver(linkCache: cache), files: nil)
        XCTAssertEqual(outcome.minted, 2)
        let dlFiles = await stub.dlFiles
        XCTAssertEqual(dlFiles, [2, 3])
        let calls = await (stub.createCalls, stub.checkCalls, stub.listCalls)
        XCTAssertEqual(calls.0, 0, "never createtorrent")
        XCTAssertEqual(calls.1, 0, "no checkcached needed for a pack in the account")
        XCTAssertEqual(calls.2, 1, "one read-only file list")
        XCTAssertEqual(list?.count, 4)
        XCTAssertEqual(outcome.warmKey, "\(packHash)/1/-")

        // The click path's key for the next episode finds the link: 0 calls on Next.
        let clickKey = DebridResolveKey.make(hash: packHash, fileIdx: 1, season: 1, episode: 2, account: nil)
        let hit = await cache.entry(for: clickKey)
        XCTAssertEqual(hit?.fileID, 2)
        XCTAssertEqual(hit?.url, outcome.warmURL)
    }

    func testFreshLinksAreReusedAndNearExpiryLinksAreRefreshedOnce() async throws {
        let cache = DebridLinkCache()
        await seedCurrent(cache)
        let stub = PackStub(files: files)
        let resolver = SpeculativeResolver(linkCache: cache)
        let targets = ZeroWaitPlan.targets(try plan(), row: row())
        _ = await ZeroWaitPlan.run(current: current, row: row(), targets: targets, provider: stub, account: nil,
                                   linkCache: cache, resolver: resolver, files: files)
        let again = await ZeroWaitPlan.run(current: current, row: row(), targets: targets, provider: stub, account: nil,
                                           linkCache: cache, resolver: resolver, files: files)
        XCTAssertEqual(again.0.minted + again.0.refreshed, 0)
        var count = await stub.dlFiles.count
        XCTAssertEqual(count, 2)

        // Two hours later the next episode's link is due for a refresh.
        let later: @Sendable () -> Date = { Date().addingTimeInterval(DebridLinkCache.linkLifetime - 10 * 60) }
        let refreshed = await ZeroWaitPlan.run(current: current, row: row(), targets: targets, provider: stub, account: nil,
                                               linkCache: cache, resolver: resolver, files: files, now: later)
        XCTAssertEqual(refreshed.0.refreshed, 2, "refresh skips the per-episode gate but not the global budget")
        count = await stub.dlFiles.count
        XCTAssertEqual(count, 4)
    }

    func testEpisodeMintedByNameIsReusedForTheExactKeyWithoutANewMint() async throws {
        let cache = DebridLinkCache()
        await seedCurrent(cache)
        let byName = DebridResolveKey.make(hash: packHash, fileIdx: nil, season: 1, episode: 2, account: nil)
        await cache.store(DebridLinkEntry(torrentID: "pack1", fileID: 2, url: "https://cdn.test/e2", mintedAt: Date()), for: byName)
        let stub = PackStub(files: files)
        let targets = Array(ZeroWaitPlan.targets(try plan(), row: row()).prefix(1))
        let (outcome, _) = await ZeroWaitPlan.run(current: current, row: row(), targets: targets, provider: stub, account: nil,
                                                  linkCache: cache, resolver: SpeculativeResolver(linkCache: cache), files: files)
        XCTAssertEqual(outcome.reused, 1)
        XCTAssertEqual(outcome.minted, 0)
        let count = await stub.dlFiles.count
        XCTAssertEqual(count, 0)
        XCTAssertEqual(outcome.warmURL, "https://cdn.test/e2")
    }

    func testOtherTorrentsOrAnUnknownPackMakeNoCallsAtAll() async throws {
        let cache = DebridLinkCache()
        let stub = PackStub(files: files)
        let other = row(hash: String(repeating: "b", count: 40))
        await seedCurrent(cache)
        let a = await ZeroWaitPlan.run(current: current, row: other, targets: ZeroWaitPlan.targets(try plan(), row: other),
                                       provider: stub, account: nil, linkCache: cache,
                                       resolver: SpeculativeResolver(linkCache: cache), files: nil)
        XCTAssertEqual(a.0, ZeroWaitPlan.Outcome())

        // No link for the playing episode: the pack's torrent id is unknown.
        StoreLocation.overrideDirectory = directory.appendingPathComponent("empty")
        let fresh = DebridLinkCache()
        let b = await ZeroWaitPlan.run(current: current, row: row(), targets: ZeroWaitPlan.targets(try plan(), row: row()),
                                       provider: stub, account: nil, linkCache: fresh,
                                       resolver: SpeculativeResolver(linkCache: fresh), files: nil)
        XCTAssertEqual(b.0, ZeroWaitPlan.Outcome())
        let calls = await (stub.createCalls, stub.checkCalls, stub.listCalls, stub.dlFiles.count)
        XCTAssertTrue(calls == (0, 0, 0, 0))
    }

    func testPreMintsShareTheGlobalSixPerMinuteBudgetAndThePerEpisodeGate() async {
        let cache = DebridLinkCache()
        let resolver = SpeculativeResolver(linkCache: cache)
        let stub = PackStub(files: files)
        var accepted = 0
        for episode in 1...8 {
            if await resolver.prepareKnown(key: "k\(episode)", torrentID: "pack1", fileID: episode, budgetKey: "tt1:1:\(episode)",
                                           playbackKey: nil, refresh: false, provider: stub) != nil { accepted += 1 }
        }
        XCTAssertEqual(accepted, 6)

        let gated = SpeculativeResolver(linkCache: cache)
        let first = await gated.prepareKnown(key: "g", torrentID: "pack1", fileID: 1, budgetKey: "tt1:1:2",
                                             playbackKey: nil, refresh: false, provider: stub)
        let second = await gated.prepareKnown(key: "g", torrentID: "pack1", fileID: 1, budgetKey: "tt1:1:2",
                                              playbackKey: nil, refresh: false, provider: stub)
        XCTAssertNotNil(first)
        XCTAssertNil(second, "one first mint per episode per window")
    }
}

/// Followed shows: an episode that airs after the viewer caught up is queued
/// at the top of Continue Watching by its air date.
@MainActor
final class ZeroWaitFollowedShowQueueTests: XCTestCase {
    private func day(_ value: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.date(from: value)!
    }

    func testNewlyAiredEpisodeOfACaughtUpShowSortsByItsAirDate() {
        let history = WatchHistory(startsTracking: false)
        history.setSavesSuspended(true)
        history.mergeRemote([
            WatchHistoryEntry(id: "fresh:1:1", itemID: "fresh", mediaType: "series", title: "Fresh",
                              updatedAt: day("2026-11-20"), season: 1, episode: 1, watched: true),
            WatchHistoryEntry(id: "old:1:1", itemID: "old", mediaType: "series", title: "Old",
                              updatedAt: day("2026-11-25"), season: 1, episode: 1, watched: true),
            WatchHistoryEntry(id: "film", itemID: "film", mediaType: "movie", title: "Film",
                              positionSeconds: 600, durationSeconds: 6000, updatedAt: day("2026-12-01"))
        ])
        var preferences = HomePreferences()
        preferences.seriesMetadata = [
            "fresh": MediaItem(id: "fresh", type: .series, name: "Fresh", videos: [
                Video(id: "fresh:1:1", season: 1, episode: 1, released: "2026-11-01"),
                Video(id: "fresh:1:2", season: 1, episode: 2, released: "2026-12-08")
            ]),
            "old": MediaItem(id: "old", type: .series, name: "Old", videos: [
                Video(id: "old:1:1", season: 1, episode: 1, released: "2020-01-01"),
                Video(id: "old:1:2", season: 1, episode: 2, released: "2020-01-08")
            ])
        ]
        let rows = history.homeContinueWatching(preferences: preferences, now: day("2026-12-10"))
        XCTAssertEqual(rows.map(\.itemID), ["fresh", "film", "old"])
        XCTAssertEqual(rows.first?.episode, 2)
        XCTAssertEqual(rows.first?.updatedAt, day("2026-12-08"), "queued at its air date")
        XCTAssertEqual(rows.last?.updatedAt, day("2026-11-25"), "an old next episode keeps the viewer's own date")
    }
}
