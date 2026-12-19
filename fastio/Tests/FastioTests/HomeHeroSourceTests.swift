import XCTest
@testable import Fastio

final class HomeHeroSourceTests: XCTestCase {
    private func shelf(_ id: String, hero: Bool) -> HomeShelfPreference {
        HomeShelfPreference(id: id, hero: hero)
    }

    func testRegisteringShelvesKeepsEveryChosenHeroSource() {
        let preferences = HomePreferences(shelves: [
            shelf("a", hero: true),
            shelf("b", hero: true),
            shelf("c", hero: true),
            shelf("d", hero: false)
        ])

        let next = preferences.registeringShelves(ids: ["a", "b", "c", "d", "e"])

        XCTAssertEqual(next.shelves.map(\.id), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(next.shelves.filter(\.hero).map(\.id), ["a", "b", "c"])
    }

    func testRegisteringShelvesIsIdempotent() {
        let preferences = HomePreferences(shelves: [shelf("a", hero: true)])
        let once = preferences.registeringShelves(ids: ["a", "b"])
        let twice = once.registeringShelves(ids: ["a", "b"])
        XCTAssertEqual(once, twice)
    }

    func testInterleavedHeroEntriesKeepEachCatalogRank() {
        func item(_ id: String) -> MediaItem {
            MediaItem(id: id, type: .movie, name: id)
        }
        let entries = HomeHeroEntry.interleave([
            (name: "Top movies", items: [item("a1"), item("a2"), item("a3")]),
            (name: "Trending series", items: [item("b1"), item("b2"), item("b3")])
        ])

        XCTAssertEqual(entries.map(\.item.id), ["a1", "b1", "a2", "b2", "a3", "b3"])
        XCTAssertEqual(entries.map(\.rank), [1, 1, 2, 2, 3, 3])
        XCTAssertEqual(entries.map(\.catalogName),
                       ["Top movies", "Trending series", "Top movies",
                        "Trending series", "Top movies", "Trending series"])
    }

    /// A Cinemeta-style catalog that answers 200 only when the request carries
    /// no `limit` extra. The hero must still yield entries against it.
    private actor LimitRejectingClient: HomeCatalogClient {
        let metas: [MediaItem]
        private(set) var sawLimit = false

        init(metas: [MediaItem]) { self.metas = metas }

        func catalog(type: String, id: String, skip: Int?, limit: Int?) async throws -> CatalogResponse {
            if limit != nil {
                sawLimit = true
                throw AddonError.invalidURL("limit")
            }
            return CatalogResponse(metas: metas)
        }
    }

    @MainActor
    func testHeroFetchesWithoutLimitExtra() async {
        let item = MediaItem(id: "tt1", type: .movie, name: "One",
                             background: "https://example.invalid/a.jpg")
        let client = LimitRejectingClient(metas: [item])
        let addon = InstalledAddon(name: "Cinemeta",
                                   manifestURL: "https://example.invalid/manifest.json")
        let section = HomeCatalogSection(
            id: "cinemeta/movie/top",
            title: "Popular",
            addon: addon,
            catalog: AddonCatalog(type: "movie", id: "top", name: "Popular")
        )

        let loader = HomeHeroLoader(clientFactory: { _ in client })
        await loader.load(sections: [section], key: "test")

        XCTAssertEqual(loader.entries?.map(\.item.id), ["tt1"])
        let rejected = await client.sawLimit
        XCTAssertFalse(rejected)
    }

    // MARK: - Load races

    private func heroSection() -> HomeCatalogSection {
        HomeCatalogSection(
            id: "cinemeta/movie/top",
            title: "Popular",
            addon: InstalledAddon(name: "Cinemeta",
                                  manifestURL: "https://example.invalid/manifest.json"),
            catalog: AddonCatalog(type: "movie", id: "top", name: "Popular")
        )
    }

    private func heroItem() -> MediaItem {
        MediaItem(id: "tt1", type: .movie, name: "One",
                  background: "https://example.invalid/a.jpg")
    }

    /// Holds both catalog calls open so a second load can start before the
    /// first finishes.
    private actor SuspendingClient: HomeCatalogClient {
        let metas: [MediaItem]
        private var started = 0
        private var startWaiters: [CheckedContinuation<Void, Never>] = []
        private var gates: [CheckedContinuation<Void, Never>] = []

        init(metas: [MediaItem]) { self.metas = metas }

        func catalog(type: String, id: String, skip: Int?, limit: Int?) async throws -> CatalogResponse {
            started += 1
            let waiters = startWaiters
            startWaiters = []
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { gates.append($0) }
            return CatalogResponse(metas: metas)
        }

        func waitUntilStarted(_ count: Int) async {
            if started >= count { return }
            await withCheckedContinuation { startWaiters.append($0) }
        }

        func release() {
            let waiting = gates
            gates = []
            for gate in waiting { gate.resume() }
        }
    }

    private actor CountingClient: HomeCatalogClient {
        let metas: [MediaItem]
        private(set) var calls = 0

        init(metas: [MediaItem]) { self.metas = metas }

        func catalog(type: String, id: String, skip: Int?, limit: Int?) async throws -> CatalogResponse {
            calls += 1
            return CatalogResponse(metas: metas)
        }
    }

    @MainActor
    func testCancelledInFlightLoadDoesNotStrandTheSkeleton() async {
        let client = SuspendingClient(metas: [heroItem()])
        let loader = HomeHeroLoader(clientFactory: { _ in client })

        let first = Task { await loader.load(sections: [heroSection()], key: "hero") }
        await client.waitUntilStarted(1)

        let second = Task { await loader.load(sections: [heroSection()], key: "hero") }
        first.cancel()
        await client.waitUntilStarted(2)

        await client.release()
        await second.value
        await first.value

        XCTAssertEqual(loader.entries?.map(\.item.id), ["tt1"])
    }

    @MainActor
    func testReloadAfterSuccessDoesNotRefetchTheSameKey() async {
        let client = CountingClient(metas: [heroItem()])
        let loader = HomeHeroLoader(clientFactory: { _ in client })

        await loader.load(sections: [heroSection()], key: "hero")
        await loader.load(sections: [heroSection()], key: "hero")

        XCTAssertEqual(loader.entries?.map(\.item.id), ["tt1"])
        let calls = await client.calls
        XCTAssertEqual(calls, 1)
    }
}
