import Combine
import XCTest
@testable import Fastio

@MainActor final class HomeCatalogPaginationTests: XCTestCase {
    private actor Client: HomeCatalogClient {
        enum Page: Sendable {
            case values([MediaItem])
            case delayed([MediaItem], XCTestExpectation)
            case offline
        }

        private var pages: [Page]
        private var gate: CheckedContinuation<Void, Never>?
        private(set) var skips: [Int?] = []
        private(set) var requests: [String] = []

        init(_ pages: [Page]) { self.pages = pages }

        func catalog(type: String, id: String, skip: Int?, limit: Int?) async throws -> CatalogResponse {
            skips.append(skip)
            requests.append("\(type)/\(id)")
            guard limit == nil, !pages.isEmpty else { throw AddonError.invalidURL("unexpected page") }
            switch pages.removeFirst() {
            case .values(let values): return CatalogResponse(metas: values)
            case .offline: throw AddonError.offline(url: URL(string: "https://fixture.invalid")!)
            case .delayed(let values, let ready):
                // Simulate an addon that returns data even after cancellation.
                await withCheckedContinuation { gate = $0; ready.fulfill() }
                return CatalogResponse(metas: values)
            }
        }

        func release() { gate?.resume(); gate = nil }
    }

    private let owner = UUID()

    private func source(skip: Bool = true, host: String = "fixture", id: String = "popular") -> HomeCatalogSection {
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://\(host).invalid/manifest.json")
        var extras = [CatalogExtra(name: "genre", isRequired: true, options: ["Comedy"])]
        if skip { extras.append(CatalogExtra(name: "skip")) }
        let catalog = AddonCatalog(type: "movie", id: id, extra: extras)
        return HomeCatalogSection(id: "home", title: "Films", addon: addon, catalog: catalog)
    }

    private func request(_ section: HomeCatalogSection, visible: Bool = true, top: Bool = false,
                         hide: Bool = false, profile: UUID? = nil, retry: Int = 0) -> HomeCatalogShelfRequest {
        HomeCatalogShelfRequest(visible: visible, section: section, profile: profile ?? owner,
                                isTop10: top, hideUnreleased: hide, retryID: retry)
    }

    private func movie(_ number: Int) -> MediaItem {
        MediaItem(id: String(number), type: .movie, name: "Film \(number)")
    }

    func testFirstPageIsPublishedBeforeTheNextAndOverlapsAdvanceByRawCount() async {
        let ready = expectation(description: "Second page requested")
        let series = MediaItem(id: "1", type: .series, name: "Series 1")
        let client = Client([
            .values([movie(1), movie(1), series, movie(2)]),
            .delayed([2, 3, 3, 4].map(movie), ready),
            .values((5...30).map(movie))
        ])
        let loader = HomeCatalogLoader { _ in client }
        let section = source()
        var updates: [Int?] = []
        let observation = loader.$items.dropFirst().sink { updates.append($0?.count) }
        defer { observation.cancel() }
        let load = Task { await loader.load(section, shelf: request(section)) }
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(loader.items, [movie(1), series, movie(2)])
        await client.release()
        await load.value
        XCTAssertEqual(updates, [3, 5, 18])
        XCTAssertEqual(loader.items?.last, movie(17))
        let skips = await client.skips
        let paths = await client.requests
        XCTAssertEqual(skips, [nil, 4, 8])
        XCTAssertEqual(paths, Array(repeating: "movie/popular?genre=Comedy", count: 3))
    }

    func testFullFirstPageRemainsAvailableToShuffleAndSinglePageCallersNeverFill() async {
        for (section, count, legacy) in [(source(), 48, false), (source(), 0, false),
                                         (source(skip: false), 4, false), (source(), 4, true)] {
            let initial = (0..<count).map(movie)
            let client = Client([.values(initial)])
            let loader = HomeCatalogLoader { _ in client }
            if legacy {
                await loader.load(section)
                await loader.load(section)
            } else {
                await loader.load(section, shelf: request(section))
                await loader.load(section, shelf: request(section, visible: false))
                await loader.load(section, shelf: request(section))
            }
            let skips = await client.skips
            XCTAssertEqual(skips, [nil])
            XCTAssertEqual(loader.items, initial)
            XCTAssertNil(loader.failure)
        }
    }

    func testTopTenCountsOnlyPermittedTitlesAndReusesPageOneWhenPreferencesChange() async throws {
        let section = source()
        let future = MediaItem(id: "future", type: .movie, name: "Later", year: 9999)
        let next = MediaItem(id: "next", type: .movie, name: "Next", releaseInfo: "9999-01-01")
        let initial = (1...9).map(movie) + [future]
        let client = Client([.values(initial), .values([next]), .values((10...40).map(movie))])
        let loader = HomeCatalogLoader { _ in client }
        await loader.load(section, shelf: request(section, top: true))
        XCTAssertEqual(loader.items, initial)
        await loader.load(section, shelf: request(section, top: true, hide: true))
        let all = try XCTUnwrap(loader.items)
        let prefs = HomePreferences(hideUnreleased: true)
        XCTAssertEqual(all.filter { prefs.permits($0) }, (1...10).map(movie))
        XCTAssertEqual(Array(all.prefix(initial.count)), initial)
        let skips = await client.skips
        XCTAssertEqual(skips, [nil, 10, 11])
    }

    func testBoundAndTerminalPagesLeavePublishedItemsIntact() async {
        let section = source()
        let tails: [([Client.Page], [Int?], [String])] = [
            ([.values([])], [nil, 1], ["1"]),
            ([.values([movie(1)])], [nil, 1], ["1"]),
            ([.values([movie(2)]), .offline], [nil, 1, 2], ["1", "2"]),
            ((2...5).map { .values([movie($0)]) }, [nil, 1, 2, 3], ["1", "2", "3", "4"])
        ]
        for (tail, expected, titles) in tails {
            let client = Client([.values([movie(1)])] + tail)
            let loader = HomeCatalogLoader { _ in client }
            await loader.load(section, shelf: request(section))
            await loader.load(section, shelf: request(section))
            let skips = await client.skips
            XCTAssertEqual(skips, expected)
            XCTAssertEqual(loader.items?.map(\.id), titles)
            XCTAssertNil(loader.failure)
        }
    }

    func testHiddenRowResumesAtTheCancelledRawOffsetWithoutReloadingPageOne() async {
        let ready = expectation(description: "Held second page")
        let client = Client([.values([movie(1)]), .delayed([movie(99)], ready), .values((2...20).map(movie))])
        let section = source()
        let loader = HomeCatalogLoader { _ in client }
        await loader.load(section, shelf: request(section, visible: false))
        let old = Task { await loader.load(section, shelf: request(section)) }
        await fulfillment(of: [ready], timeout: 3)
        await loader.load(section, shelf: request(section, visible: false))
        XCTAssertEqual(loader.items, [movie(1)])
        await loader.load(section, shelf: request(section))
        await client.release()
        await old.value
        XCTAssertEqual(loader.items, (1...18).map(movie))
        let skips = await client.skips
        XCTAssertEqual(skips, [nil, 1, 1])
    }

    func testCancellationAndProfileOrTransportReplacementRejectStaleResponses() async {
        let ready = expectation(description: "Held first page")
        let section = source(skip: false)
        let replacement = source(skip: false, host: "replacement")
        let client = Client([.delayed([movie(99)], ready), .values([movie(1)]),
                             .values([movie(2)]), .values([movie(3)])])
        let loader = HomeCatalogLoader { _ in client }
        let old = Task { await loader.load(section, shelf: request(section)) }
        await fulfillment(of: [ready], timeout: 3)
        old.cancel()
        await loader.load(section, shelf: request(section))
        XCTAssertEqual(loader.items, [movie(1)])
        let other = UUID()
        await loader.load(section, shelf: request(section, profile: other))
        XCTAssertEqual(loader.items, [movie(2)])
        await loader.load(replacement, shelf: request(replacement, profile: other))
        await client.release()
        await old.value
        XCTAssertEqual(loader.items, [movie(3)])
        XCTAssertNil(loader.failure)
    }

    func testExplicitRetryRestartsFailedPageOneAndKeepsOriginalAPIs() async {
        let section = source(skip: false)
        let client = Client([.offline, .values([movie(1)]), .offline, .values([movie(2)])])
        let loader = HomeCatalogLoader { _ in client }
        await loader.load(section, shelf: request(section))
        await loader.load(section, shelf: request(section))
        XCTAssertEqual(loader.failure, .offline)
        await loader.load(section, shelf: request(section, retry: 1))
        XCTAssertEqual(loader.items, [movie(1)])
        XCTAssertNil(loader.failure)
        await loader.load(section)
        XCTAssertEqual(loader.failure, .offline)
        await loader.retry(section)
        XCTAssertEqual(loader.items, [movie(2)])
        XCTAssertNil(loader.failure)
    }

    func testConfiguredSkipAdvancesFromItsBaseWithoutDuplicatingOrLosingExtras() async {
        let section = source(id: "popular?skip=20&tag=A%26B%20C")
        let client = Client([.values([1, 1, 2, 2].map(movie)), .values([2, 3, 3].map(movie)),
                             .values((4...25).map(movie))])
        let loader = HomeCatalogLoader { _ in client }
        await loader.load(section, shelf: request(section))
        let paths = await client.requests
        let skips = await client.skips
        XCTAssertEqual(paths, ["movie/popular?skip=20&tag=A%26B%20C&genre=Comedy",
                               "movie/popular?tag=A%26B%20C&genre=Comedy",
                               "movie/popular?tag=A%26B%20C&genre=Comedy"])
        XCTAssertEqual(skips, [nil, 24, 27])
        XCTAssertEqual(loader.items, (1...18).map(movie))
    }

    func testUnsafeOrAmbiguousBaseSkipsRetainTheFirstPageOnly() async {
        for query in ["skip=", "skip=-1", "skip=1.5", "skip=bad", "skip=1&skip=2", "skip=1&SKIP=2",
                      "skip=\(Int.max)", "skip=\(Int.max)0"] {
            let section = source(id: "popular?" + query)
            let client = Client([.values([movie(1)])])
            let loader = HomeCatalogLoader { _ in client }
            await loader.load(section, shelf: request(section))
            let skips = await client.skips
            XCTAssertEqual(skips, [nil], query)
            XCTAssertEqual(loader.items, [movie(1)], query)
            XCTAssertFalse(loader.isFilling, query)
            XCTAssertNil(loader.failure, query)
        }
    }

    func testLastRepresentableSkipKeepsTheReplyAndStops() async {
        let section = source(id: "popular?skip=\(Int.max - 1)")
        let client = Client([.values([movie(1)]), .values([movie(2)])])
        let loader = HomeCatalogLoader { _ in client }
        await loader.load(section, shelf: request(section))
        let skips = await client.skips
        XCTAssertEqual(skips, [nil, Int.max])
        XCTAssertEqual(loader.items, [movie(1), movie(2)])
        XCTAssertFalse(loader.isFilling)
        XCTAssertNil(loader.failure)
    }

    func testAllFilteredFirstPageIsPendingUntilPermittedTitlesArrive() async throws {
        let section = source()
        let ready = expectation(description: "Awaiting the first permitted title")
        let first = MediaItem(id: "future", type: .movie, name: "Later", year: 9999)
        let next = MediaItem(id: "upcoming", type: .movie, name: "Upcoming", year: 9999)
        let client = Client([.values([first]), .delayed([next], ready), .values((1...25).map(movie))])
        let loader = HomeCatalogLoader { _ in client }
        var changes: [Bool] = []
        let subscription = loader.$isFilling.dropFirst().sink { changes.append($0) }
        defer { subscription.cancel() }
        let load = Task { await loader.load(section, shelf: request(section, hide: true)) }
        await fulfillment(of: [ready], timeout: 3)
        let home = HomePreferences(hideUnreleased: true)
        XCTAssertEqual(loader.items, [first])
        XCTAssertTrue(loader.items?.filter { home.permits($0) }.isEmpty == true)
        XCTAssertTrue(loader.isFilling)
        await client.release()
        await load.value
        let final = try XCTUnwrap(loader.items)
        XCTAssertEqual(final.filter { home.permits($0) }, (1...18).map(movie))
        XCTAssertEqual(changes, [true, false])
    }

    func testSuspendingAndResumingAnEmptyPreviewRetainsTheConfiguredOffset() async {
        let section = source(id: "popular?skip=20")
        let ready = expectation(description: "Holding filtered continuation")
        let future = MediaItem(id: "future", type: .movie, name: "Later", year: 9999)
        let client = Client([.values([future]), .delayed([movie(99)], ready), .offline])
        let loader = HomeCatalogLoader { _ in client }
        let load = Task { await loader.load(section, shelf: request(section, hide: true)) }
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertTrue(loader.isFilling)
        await loader.load(section, shelf: request(section, visible: false, hide: true))
        XCTAssertFalse(loader.isFilling)
        await loader.load(section, shelf: request(section, hide: true))
        await client.release()
        await load.value
        let skips = await client.skips
        XCTAssertEqual(skips, [nil, 21, 21])
        XCTAssertEqual(loader.items, [future])
        XCTAssertFalse(loader.isFilling)
        XCTAssertNil(loader.failure)
    }
}
