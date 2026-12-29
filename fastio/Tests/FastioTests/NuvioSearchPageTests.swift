import XCTest
@testable import Fastio

@MainActor
final class NuvioSearchPageTests: XCTestCase {
    private func provider(_ name: String) -> InstalledAddon {
        let search = AddonCatalog(type: "movie", id: name, extra: [CatalogExtra(name: "search"), CatalogExtra(name: "skip")])
        return InstalledAddon(name: name, manifestURL: "https://\(name).invalid/manifest.json",
            manifest: AddonManifest(id: name, name: name, types: ["movie"], resources: [], catalogs: [search]))
    }

    func testDesktopGridUsesContentWidthAndUserScale() {
        for density in [0.8, 1.0, 1.18, 2.0] {
            let grid = NuvioSearchGrid(viewport: 1240 * density, poster: 110, scale: density)
            XCTAssertEqual(grid.columns, 7)
            XCTAssertEqual(grid.spacing, 12 * density)
            XCTAssertEqual(grid.inset, 16 * density)
            XCTAssertEqual(grid.width * 7 + 6 * grid.spacing + 2 * grid.inset, 1240 * density, accuracy: 0.001)
        }
        XCTAssertEqual(NuvioSearchGrid(viewport: 390, poster: 126, scale: 1).columns, 3)
        XCTAssertTrue(NuvioSearchGrid(viewport: .nan, poster: .infinity, scale: 0).width.isFinite)
    }

    func testDesktopProviderOrderKeepsEarlyResultsAndFiltersUpcoming() async {
        actor Gate {
            var continuation: CheckedContinuation<Void, Never>?
            var done = false
            func park() async { if !done { await withCheckedContinuation { continuation = $0 } } }
            func resume() { done = true; continuation?.resume(); continuation = nil }
        }
        let gate = Gate()
        let store = DiscoverSearchStore(index: TitleIndex(file: nil)) { request, _, _ in
            if request.addon.name == "first" { await gate.park() }
            var future = MediaItem(id: "later", type: .movie, name: "Film 3")
            future.releaseInfo = "2999-10-10"
            let title = MediaItem(id: request.addon.name, type: .movie, name: "Film")
            return SearchPageResult(items: [title, future], error: nil)
        }
        store.own = { [] }
        store.search(query: "f", addons: [provider("first"), provider("second")], hideUnreleased: true)
        for _ in 0..<10000 where store.desktopSections.isEmpty { await Task.yield() }
        XCTAssertEqual(store.desktopSections.map(\.addonName), ["second"])
        await gate.resume()
        for _ in 0..<10000 where store.isLoading { await Task.yield() }
        XCTAssertEqual(store.desktopSections.map(\.addonName), ["first", "second"])
        XCTAssertEqual(store.sections.map(\.addonName), ["second", "first"])
        XCTAssertEqual(store.desktopSections.flatMap { $0.items.map(\.id) }, ["first", "second"])
        XCTAssertFalse(store.best.contains { $0.id == "later" })
        store.clear()
        XCTAssertTrue(store.desktopSections.isEmpty)
    }

    func testCoverAndRestoreResumesOnlyInterruptedPagination() async {
        var calls = [Int]()
        let store = DiscoverStore { _, _, skip in
            calls.append(skip)
            if calls.count == 2 { try await Task.sleep(for: .seconds(10)) }
            return [MediaItem(id: "\(skip)", type: .movie, name: "Title")]
        }
        let providers = [provider("fixture")]
        store.refresh(addons: providers)
        for _ in 0..<10000 where store.isLoading { await Task.yield() }
        XCTAssertEqual(calls, [0])
        store.loadMore()
        for _ in 0..<10000 where calls.count == 1 { await Task.yield() }
        store.suspendPage()
        XCTAssertEqual(store.items.map(\.id), ["0"])
        store.refresh(addons: providers)
        store.resumeInterruptedPage()
        store.resumeInterruptedPage()
        for _ in 0..<10000 where store.isLoading { await Task.yield() }
        XCTAssertEqual(calls, [0, 1, 1])
        XCTAssertEqual(store.items.map(\.id), ["0", "1"])
        store.suspendPage()
        store.resumeInterruptedPage()
        XCTAssertFalse(store.isLoading)
    }
}
