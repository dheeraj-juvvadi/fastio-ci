import XCTest
@testable import Fastio

@MainActor
final class DiscoverCatalogStoreTests: XCTestCase {
    private func addon(catalogs: Bool = true) -> InstalledAddon {
        let catalog = AddonCatalog(type: "movie", id: "fixture", name: "Fixture",
                                   extra: [CatalogExtra(name: "skip")])
        return InstalledAddon(name: "Fixture", manifestURL: "https://example.invalid/manifest.json",
                              manifest: AddonManifest(id: "fixture", name: "Fixture", types: ["movie"],
                                                      resources: [], catalogs: catalogs ? [catalog] : []))
    }
    private func item(_ id: Int) -> MediaItem { MediaItem(id: "\(id)", type: .movie, name: "Title") }
    private func settle(_ store: DiscoverStore) async {
        while store.isLoading { await Task.yield() }
    }

    func testShortAndDuplicatePagesReachLaterTitles() async {
        var offsets: [Int] = []
        let store = DiscoverStore { _, _, skip in
            offsets.append(skip)
            switch skip {
            case 0: return [self.item(1), self.item(1)]
            case 2: return [self.item(1)]
            case 3: return [self.item(2)]
            default: return []
            }
        }
        store.refresh(addons: [addon()]); await settle(store)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertTrue(store.canLoadMore)
        store.loadMore(); await settle(store)
        XCTAssertTrue(store.canLoadMore)
        store.loadMore(); await settle(store)
        XCTAssertEqual(store.items.map(\.id), ["1", "2"])
        store.loadMore(); await settle(store)
        XCTAssertFalse(store.canLoadMore)
        XCTAssertEqual(offsets, [0, 2, 3, 4])
    }

    func testSkipIgnoringAddonTerminates() async {
        var calls = 0
        let store = DiscoverStore { _, _, _ in calls += 1; return [self.item(1)] }
        store.refresh(addons: [addon()]); await settle(store)
        for _ in 0..<4 { store.loadMore(); await settle(store) }
        XCTAssertFalse(store.canLoadMore)
        XCTAssertEqual(calls, 4) // first page plus three duplicate-only pages
    }

    func testRemovingSourcesClearsTitlesAndSelectors() async {
        let store = DiscoverStore { _, _, _ in [self.item(1)] }
        store.refresh(addons: [addon()]); await settle(store)
        XCTAssertFalse(store.items.isEmpty)
        store.refresh(addons: [])
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.typeOptions.isEmpty)
        XCTAssertTrue(store.catalogOptions.isEmpty)
        XCTAssertNil(store.selectedType)
        XCTAssertNil(store.selectedCatalogKey)
        XCTAssertNil(store.selectedGenre)
        XCTAssertEqual(store.emptyReason, .noActiveAddons)
        XCTAssertFalse(store.canLoadMore)
        store.refresh(addons: [addon()]); await settle(store)
        XCTAssertEqual(store.items.count, 1)
        store.refresh(addons: [addon(catalogs: false)])
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNil(store.selectedCatalogKey)
        XCTAssertEqual(store.emptyReason, .noDiscoverCatalogs)
    }

    func testCancelledSourceCannotRestoreClearedFeed() async {
        var pending: CheckedContinuation<[MediaItem], Error>?
        var returned = false
        let store = DiscoverStore { _, _, _ in
            let metas = try await withCheckedThrowingContinuation { pending = $0 }
            returned = true
            return metas
        }
        store.refresh(addons: [addon()])
        while pending == nil { await Task.yield() }
        store.refresh(addons: [])
        pending?.resume(returning: [item(1)])
        while !returned { await Task.yield() }
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNil(store.selectedCatalogKey)
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(store.emptyReason, .noActiveAddons)
    }
}
