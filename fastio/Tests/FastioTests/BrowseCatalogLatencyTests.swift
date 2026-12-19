import Combine
import XCTest
@testable import Fastio

/// Exercise the inputs to SwiftUI's EquatableView boundary without opening
/// a window or using a wall-clock threshold for catalogue rendering.
@MainActor final class BrowseCatalogLatencyTests: XCTestCase {
    private func addon(name: String = "Films", genres: [String] = ["Drama", "Comedy"],
                       required: Bool = false) -> InstalledAddon {
        let extras = [CatalogExtra(name: "genre", isRequired: required, options: genres),
                      CatalogExtra(name: "skip")]
        let catalog = AddonCatalog(type: "movie", id: "films", name: name, extra: extras)
        let manifest = AddonManifest(id: "fixture", name: "Fixture", types: ["movie"],
                                     resources: [], catalogs: [catalog])
        return InstalledAddon(name: "Fixture", manifestURL: "https://fixture.invalid/manifest.json",
                              manifest: manifest)
    }

    private func makeStore() -> DiscoverStore {
        DiscoverStore { _, genre, skip in
            [MediaItem(id: "\(skip)", type: .movie, name: genre ?? "All")]
        }
    }

    private func menus(_ owner: DiscoverStore) -> [DiscoverChip] {
        [DiscoverChip(kind: .catalog, owner: owner), DiscoverChip(kind: .genre, owner: owner)]
    }

    @discardableResult
    private func load(_ owner: DiscoverStore, action: () -> Void) async -> [DiscoverChip] {
        let finished = expectation(description: "Synthetic catalogue page delivered")
        let subscription = owner.$isLoading.dropFirst().first { !$0 }.sink { _ in finished.fulfill() }
        defer { subscription.cancel() }
        action()
        let loadingMenus = menus(owner)
        await fulfillment(of: [finished], timeout: 3)
        return loadingMenus
    }

    func testPageDeliveryAndPaginationLeaveBothMenusUnchanged() async {
        let store = makeStore()
        let loading = await load(store) { store.refresh(addons: [addon()], initialType: "movie") }
        let first = menus(store)
        XCTAssertEqual(loading, first)
        XCTAssertEqual(first[1].options.map(\.key), ["", "Drama", "Comedy"])
        let paging = await load(store) { store.loadMore() }
        XCTAssertEqual(store.items.map(\.id), ["0", "1"])
        XCTAssertEqual(paging, first)
        XCTAssertEqual(menus(store), first)
    }

    func testMenuInvalidationTracksSelectionLabelsOptionsAndActionOwner() async {
        let store = makeStore()
        let other = makeStore()
        let initial = await load(store) { store.refresh(addons: [addon()]) }
        let separate = await load(other) { other.refresh(addons: [addon()]) }
        XCTAssertNotEqual(initial[0], separate[0])
        XCTAssertNotEqual(initial[1], separate[1])
        await load(store) { store.selectGenre("Drama") }
        let filtered = menus(store)
        XCTAssertEqual(initial[0], filtered[0])
        XCTAssertNotEqual(initial[1], filtered[1])
        XCTAssertEqual(filtered[1].selectedKey, "Drama")
        XCTAssertTrue(filtered[1].isOn)
        await load(store) { store.refresh(addons: [addon(name: "New", genres: ["Drama"], required: true)]) }
        let changed = menus(store)
        XCTAssertNotEqual(filtered[0], changed[0])
        XCTAssertEqual(changed[0].label, "New")
        XCTAssertNotEqual(filtered[1], changed[1])
        XCTAssertEqual(changed[1].options.map(\.key), ["Drama"])
        XCTAssertTrue(changed[1].enabled)
    }
}
