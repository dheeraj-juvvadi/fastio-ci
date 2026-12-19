import XCTest
@testable import Fastio

@MainActor
final class CatalogGridLoaderTests: XCTestCase {
    private func section(_ id: String = "a", paginates: Bool = true) -> HomeCatalogSection {
        let catalog = AddonCatalog(type: "movie", id: id, name: id,
                                   extra: paginates ? [CatalogExtra(name: "skip")] : [])
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://example.invalid/manifest.json")
        return HomeCatalogSection(id: id, title: id, addon: addon, catalog: catalog)
    }
    private func item(_ id: Int) -> MediaItem { MediaItem(id: "\(id)", type: .movie, name: "Title \(id)") }

    func testNavigationHistoryRetainsOffsetOnlyForSameRequestAndProfile() {
        let history = CatalogGridHistory(), owner = UUID()
        let first = section("a")
        let loader = history.loader(for: first, profile: owner)
        loader.scrollOffset = 850
        XCTAssertEqual(history.loader(for: first, profile: owner).scrollOffset, 850)
        XCTAssertEqual(history.loader(for: section("b"), profile: owner).scrollOffset, 0)
        XCTAssertEqual(history.loader(for: first, profile: UUID()).scrollOffset, 0)
    }

    func testReturningToSecondPageReusesLoadedCardsAndNextServerOffset() async {
        var offsets: [Int] = []
        let history = CatalogGridHistory {
            CatalogGridLoader { _, skip in offsets.append(skip); return [self.item(skip)] }
        }
        let catalog = section(), owner = UUID()
        let first = history.loader(for: catalog, profile: owner)
        await first.loadFirst(section: catalog)
        await first.loadMore(section: catalog)
        first.scrollOffset = 540
        _ = history.loader(for: section("other"), profile: owner)
        let returned = history.loader(for: catalog, profile: owner)
        await returned.loadFirst(section: catalog)
        XCTAssertEqual(returned.scrollOffset, 540)
        XCTAssertEqual(returned.items.map(\.id), ["0", "1"])
        await returned.loadMore(section: catalog)
        XCTAssertEqual(offsets, [0, 1, 2])
    }

    func testShortPagesContinueUntilEmpty() async {
        var offsets: [Int] = []
        let loader = CatalogGridLoader { _, skip in
            offsets.append(skip)
            switch skip {
            case 0: return (0..<20).map(self.item)
            case 20: return (20..<70).map(self.item)
            default: return []
            }
        }
        await loader.loadFirst(section: section())
        XCTAssertFalse(loader.reachedEnd)
        await loader.loadMore(section: section())
        XCTAssertFalse(loader.reachedEnd)
        XCTAssertEqual(loader.items.count, 70)
        await loader.loadMore(section: section())
        XCTAssertTrue(loader.reachedEnd)
        await loader.loadMore(section: section())
        XCTAssertEqual(offsets, [0, 20, 70])
    }

    func testDuplicatesAdvanceRawOffsetAndRepeatedPageStops() async {
        var offsets: [Int] = []
        let loader = CatalogGridLoader { _, skip in
            offsets.append(skip)
            return (skip == 0 ? [1, 1, 2] : [2, 2]).map(self.item)
        }
        await loader.loadFirst(section: section())
        XCTAssertEqual(loader.items.map(\.id), ["1", "2"])
        await loader.loadMore(section: section())
        XCTAssertFalse(loader.reachedEnd)
        await loader.loadMore(section: section())
        await loader.loadMore(section: section())
        XCTAssertEqual(offsets, [0, 3, 5, 7])
        XCTAssertTrue(loader.reachedEnd)
        XCTAssertEqual(loader.items.count, 2)
    }

    func testDuplicateOnlyMiddlePageDoesNotHideLaterTitles() async {
        var offsets: [Int] = []
        let loader = CatalogGridLoader { _, skip in
            offsets.append(skip)
            return [self.item(skip < 2 ? 1 : 2)]
        }
        await loader.loadFirst(section: section())
        await loader.loadMore(section: section())
        XCTAssertFalse(loader.reachedEnd)
        await loader.loadMore(section: section())
        XCTAssertEqual(offsets, [0, 1, 2])
        XCTAssertEqual(loader.items.map(\.id), ["1", "2"])
        XCTAssertFalse(loader.reachedEnd)
    }

    func testLaterFailureRetriesSamePageWithoutLosingItems() async {
        var offsets: [Int] = []
        var fail = true
        let loader = CatalogGridLoader { _, skip in
            offsets.append(skip)
            if skip > 0 && fail { fail = false; throw URLError(.timedOut) }
            return [self.item(skip)]
        }
        await loader.loadFirst(section: section())
        await loader.loadMore(section: section())
        XCTAssertTrue(loader.failed)
        XCTAssertEqual(loader.items.map(\.id), ["0"])
        await loader.loadMore(section: section())
        XCTAssertFalse(loader.failed)
        XCTAssertEqual(offsets, [0, 1, 1])
        XCTAssertEqual(loader.items.map(\.id), ["0", "1"])
    }

    func testFullUndeclaredPageContinuesUsingRawOffsetUntilShortPage() async {
        let catalog = section(paginates: false)
        var offsets: [Int] = []
        let loader = CatalogGridLoader { _, skip in
            offsets.append(skip)
            if skip == 0 { return (0..<99).map(self.item) + [self.item(0)] }
            return [self.item(100)]
        }
        await loader.loadFirst(section: catalog)
        XCTAssertFalse(loader.reachedEnd)
        await loader.loadMore(section: catalog)
        XCTAssertTrue(loader.reachedEnd)
        await loader.loadMore(section: catalog)
        XCTAssertEqual(offsets, [0, 100])
        XCTAssertEqual(loader.items.last?.id, "100")
    }

    func testNonPaginatingCatalogDoesNotRequestMore() async {
        var calls = 0
        let loader = CatalogGridLoader { _, _ in calls += 1; return [self.item(1)] }
        await loader.loadFirst(section: section(paginates: false))
        await loader.loadMore(section: section(paginates: false))
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(loader.reachedEnd)
    }

    func testOldCatalogCannotPublishAfterSwitch() async {
        var pending: CheckedContinuation<[MediaItem], Error>?
        let loader = CatalogGridLoader { section, _ in
            if section.id == "a" { return try await withCheckedThrowingContinuation { pending = $0 } }
            return [self.item(2)]
        }
        let old = Task { await loader.loadFirst(section: section("a")) }
        let deadline = Date().addingTimeInterval(2)
        while pending == nil && Date() < deadline { await Task.yield() }
        guard let pending else {
            old.cancel()
            XCTFail("Initial catalog request did not reach the injected fetch within two seconds")
            return
        }
        await loader.loadFirst(section: section("b"))
        pending.resume(returning: [item(1)])
        await old.value
        XCTAssertEqual(loader.items.map(\.id), ["2"])
        XCTAssertFalse(loader.loading)
        XCTAssertFalse(loader.failed)
    }

    func testFirstFailureCanRetry() async {
        var calls = 0
        let loader = CatalogGridLoader { _, _ in
            calls += 1
            if calls == 1 { throw URLError(.notConnectedToInternet) }
            return [self.item(1)]
        }
        await loader.loadFirst(section: section())
        XCTAssertTrue(loader.failed)
        await loader.retry(section: section())
        XCTAssertFalse(loader.failed)
        XCTAssertEqual(loader.items.count, 1)
    }

    func testConcurrentLoadMoreIsCoalesced() async {
        var pending: CheckedContinuation<[MediaItem], Error>?
        var offsets: [Int] = []
        let loader = CatalogGridLoader { _, skip in
            offsets.append(skip)
            if skip == 0 { return [self.item(1)] }
            return try await withCheckedThrowingContinuation { pending = $0 }
        }
        await loader.loadFirst(section: section())
        let page = Task { await loader.loadMore(section: section()) }
        let deadline = Date().addingTimeInterval(2)
        while pending == nil && Date() < deadline { await Task.yield() }
        guard let pending else {
            page.cancel()
            XCTFail("Pagination did not reach the injected fetch within two seconds")
            return
        }
        await loader.loadMore(section: section())
        pending.resume(returning: [])
        await page.value
        XCTAssertEqual(offsets, [0, 1])
    }
}
