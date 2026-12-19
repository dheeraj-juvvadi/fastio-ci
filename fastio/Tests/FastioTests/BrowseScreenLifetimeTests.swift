import Combine
import XCTest
@testable import Fastio

@MainActor
final class BrowseScreenLifetimeTests: XCTestCase {
    private func addon() -> InstalledAddon {
        let catalogs = ["movie", "series"].map {
            AddonCatalog(type: $0, id: "feed", name: $0, extra: [CatalogExtra(name: "skip")])
        }
        return InstalledAddon(name: "Fixture", manifestURL: "https://one.invalid/manifest.json",
            manifest: AddonManifest(id: "fixture", name: "Fixture", types: ["movie", "series"],
                                    resources: [], catalogs: catalogs))
    }

    private func page(_ store: DiscoverStore, _ load: () -> Void) async {
        let finished = expectation(description: "Catalog page committed")
        let subscription = store.$isLoading.dropFirst().first { !$0 }.sink { _ in finished.fulfill() }
        defer { subscription.cancel() }
        load()
        await fulfillment(of: [finished], timeout: 3)
    }

    func testInitialSeriesRetainsPagesUntilTransportChangeOrExplicitRefresh() async {
        var fixture = addon()
        var requests: [String] = []
        let store = DiscoverStore { catalog, _, skip in
            requests.append("\(catalog.type)/\(skip)")
            return [MediaItem(id: "\(skip)", type: .series, name: "Chapter \(skip)")]
        }
        await page(store) { store.refresh(addons: [fixture], initialType: "series") }
        await page(store) { store.loadMore() }
        store.refresh(addons: [fixture], initialType: "series")
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(store.items.map(\.id), ["0", "1"])
        XCTAssertEqual(requests, ["series/0", "series/1"])

        fixture.manifestURL = "https://two.invalid/manifest.json"
        await page(store) { store.refresh(addons: [fixture], initialType: "series") }
        XCTAssertEqual(store.selectedCatalog?.manifestURL, fixture.manifestURL)
        XCTAssertEqual(store.items.map(\.id), ["0"])
        await page(store) { store.refresh(addons: [fixture], force: true) }
        XCTAssertEqual(requests, ["series/0", "series/1", "series/0", "series/0"])
    }

    func testRouteHonoursManualSelectionAndNeverRequestsMissingType() throws {
        let catalogs = DiscoverStore.buildSources([addon()])
        let movie = try XCTUnwrap(catalogs.first { $0.type == "movie" })
        let show = try XCTUnwrap(catalogs.first { $0.type == "series" })
        XCTAssertEqual(DiscoverStore.initialSource(catalogs, initialType: "series",
                                                   preferred: movie.key, current: nil), show)
        XCTAssertEqual(DiscoverStore.initialSource(catalogs, initialType: "series",
                                                   preferred: show.key, current: movie), movie)
        XCTAssertNil(DiscoverStore.initialSource([movie], initialType: "series",
                                                 preferred: movie.key, current: nil))
    }

    func testSearchStateKeepsEachVisibleOffsetAndRejectsOldInspectorCallbacks() {
        let pane = SearchPaneMemory()
        pane.selectionID = "series/14"
        pane.list.record(188.75, userInitiated: true)
        let old = pane.inspector(for: "series/14")
        old.record(80.5, userInitiated: true)
        XCTAssertEqual(pane.list.beginRestore(), 188.75)
        XCTAssertEqual(pane.inspector(for: "series/14").beginRestore(), 80.5)
        XCTAssertEqual(pane.selectionID, "series/14")
        let current = pane.inspector(for: "movie/14")
        old.record(28, userInitiated: false)
        XCTAssertNil(current.beginRestore())
        pane.resetSelection()
        XCTAssertNil(pane.selectionID)
        XCTAssertNil(pane.list.beginRestore())
    }

    func testRankedResultsKeepFirstProviderAndDistinctTypes() {
        let best = MediaItem(id: "1", type: .movie, name: "Existing choice")
        let prefix = MediaItem(id: "2", type: .movie, name: "Lake Road")
        let other = MediaItem(id: "3", type: .movie, name: "Blue Lake")
        let exact = MediaItem(id: "1", type: .series, name: "LAKE")
        let duplicate = MediaItem(id: "2", type: .movie, name: "Lake")
        let section = DiscoverSearchSection(id: "feed", title: "Fixture", addonName: "Fixture", type: "movie",
            catalogID: "fixture", manifestURL: "https://fixture.invalid/manifest.json",
            items: [other, prefix, best, exact, duplicate])
        XCTAssertEqual(DiscoverSearchStore.orderedItems(best: [best], sections: [section], combinedQuery: "Lake"),
                       [best, exact, prefix, other])
        XCTAssertEqual(DiscoverSearchStore.orderedItems(best: [best], sections: [section], combinedQuery: nil),
                       [best, other, prefix, exact])
    }

    func testTypedHistoryAndSavedMenuKeysStaySeparateFromPosterAliases() {
        let show = MediaItem(id: "one", type: .series, name: "Show")
        let movie = MediaItem(id: "one", type: .movie, name: "Film")
        let saved = Fastio.LibraryItem(id: "one", type: "MOVIE", name: "Film")
        let episode = WatchedItem(id: "tv:one:1:1", itemID: "one", type: "tv", name: "Show", season: 1, episode: 1)
        let progress = WatchHistoryEntry(id: "one:1:2", itemID: "one", mediaType: "tv", title: "Show",
            positionSeconds: 600, durationSeconds: 1800, season: 1, episode: 2)
        let marks = DiscoverPosterMarks(watched: [episode], history: [progress])
        XCTAssertTrue(marks.contains(show))
        XCTAssertFalse(marks.contains(movie))
        XCTAssertEqual(BrowseTitleKey(saved), BrowseTitleKey(movie))
        XCTAssertNotEqual(BrowseTitleKey(saved), BrowseTitleKey(id: " one", type: "movie"))
        let index = SearchPlaybackIndex(history: [progress], watched: [episode], library: [saved])
        let seriesState = index.state(for: show, facts: [:])
        XCTAssertTrue(seriesState.watched)
        XCTAssertFalse(seriesState.saved)
        XCTAssertEqual(seriesState.progress.episode, 2)
        let filmState = index.state(for: movie, facts: [:])
        XCTAssertTrue(filmState.saved)
        XCTAssertFalse(filmState.watched)
        XCTAssertNil(filmState.progress.fraction)
    }

    func testWallFilterAndSavedChangesDoNotInvalidatePlaybackInputs() {
        let playback = LibraryWallInputs.Playback(watched: [], entries: [], overrides: [:], remoteWatched: [],
                                                  dismissed: [:], furthest: false)
        let original = LibraryWallInputs(playback: playback, local: [], remote: [], hidden: [])
        let saved = Fastio.LibraryItem(id: "id", type: "movie", name: "Title")
        let changed = LibraryWallInputs(playback: playback, local: [saved], remote: [], hidden: [saved.displayKey])
        XCTAssertNotEqual(original, changed)
        XCTAssertEqual(original.playback, changed.playback)
        let remote = LibraryWallInputs.Playback(watched: [], entries: [], overrides: [:],
                                                remoteWatched: [saved.displayKey], dismissed: [:], furthest: false)
        XCTAssertNotEqual(remote, playback)
    }
}
