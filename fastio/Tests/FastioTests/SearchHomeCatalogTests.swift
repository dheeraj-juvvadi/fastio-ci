import Foundation
import Testing
@testable import Fastio

@Suite(.serialized) @MainActor
struct SearchHomeCatalogTests {
    func item(_ id: String, type: MediaType = .movie) -> MediaItem { MediaItem(id: id, type: type, name: id) }
    func addon(_ type: String = "movie", skip: Bool = true) -> InstalledAddon {
        let catalog = AddonCatalog(type: type, id: "find", extra: [CatalogExtra(name: "search")] + (skip ? [CatalogExtra(name: "skip")] : []))
        return InstalledAddon(name: "Fixture", manifestURL: "https://fixture.invalid/manifest.json",
                              manifest: AddonManifest(id: "fixture", name: "Fixture", types: [type], resources: [], catalogs: [catalog]))
    }
    func settle(_ store: DiscoverSearchStore) async {
        for _ in 0..<10000 {
            if !store.isLoading && store.loadingGroups.isEmpty { return }
            await Task.yield()
        }
        Issue.record("Search did not settle")
    }

    actor Pages {
        var offsets: [String: [Int]] = [:]
        var failed = false
        func fetch(_ request: SearchCatalogRequest, _ query: String, _ skip: Int) -> SearchPageResult {
            offsets[request.id, default: []].append(skip)
            if skip == 3 && !failed { failed = true; return SearchPageResult(items: [], error: "Fixture failure") }
            let ids = skip == 0 ? ["a", "a"] : skip == 2 ? ["a"] : skip == 3 ? ["b"] : []
            return SearchPageResult(items: ids.map { MediaItem(id: $0, type: .movie, name: $0) }, error: nil)
        }
    }

    @Test func shortDuplicatePagesRetryAndSeeAllShareOffsets() async throws {
        let pages = Pages()
        let store = DiscoverSearchStore(fetchPage: { await pages.fetch($0, $1, $2) })
        store.search(query: "needle", addons: [addon()]); await settle(store)
        let section = try #require(store.sections.first)
        let target = store.gridTarget(for: section)
        #expect(target.searchSessionID == store.sessionID)
        #expect(target.searchSectionID == section.id)
        #expect(section.items.count == 1)
        store.loadMore(section.id); await settle(store)
        #expect(store.nextOffsets[section.id] == 3)
        store.loadMore(section.id); await settle(store)
        #expect(store.failures.count == 1)
        #expect(store.sections.first?.items.count == 1)
        store.loadMore(section.id, retry: true); await settle(store)
        #expect(store.sections.first?.items.map(\.id) == ["a", "b"])
        store.loadMore(section.id); await settle(store)
        #expect(store.nextOffsets[section.id] == nil)
        store.loadMore(section.id, retry: true); await settle(store)
        #expect(await pages.offsets[section.id] == [0, 2, 3, 3, 4])
        store.clear()
        #expect(target.searchSessionID != store.sessionID)
        #expect(store.addonFilters.isEmpty)
    }

    @Test func offsetsAreIndependentPerSourceAndTypeAndDuplicatesBounded() async {
        let store = DiscoverSearchStore { request, _, _ in
            SearchPageResult(items: [MediaItem(id: "same", type: request.catalog.type == "series" ? .series : .movie, name: "Same")], error: nil)
        }
        store.search(query: "same", addons: [addon(), addon(), addon("series"), addon(skip: false)])
        await settle(store)
        #expect(store.sections.count == 4)
        #expect(store.combinedItems.count == 2)
        let ids = Array(store.nextOffsets.keys)
        #expect(ids.count == 3)
        let id = ids[0]
        for _ in 0..<3 { store.loadMore(id); await settle(store) }
        #expect(store.nextOffsets[id] == nil)
        for other in ids.dropFirst() { #expect(store.nextOffsets[other] == 1) }
    }

    actor Gate {
        let holdInitial: Bool
        init(holdInitial: Bool = false) { self.holdInitial = holdInitial }
        var pending: CheckedContinuation<SearchPageResult, Never>?
        var calls = 0
        func fetch(_ request: SearchCatalogRequest, _ query: String, _ skip: Int) async -> SearchPageResult {
            calls += 1
            if query == "old" && (skip > 0 || holdInitial) { return await withCheckedContinuation { pending = $0 } }
            return SearchPageResult(items: [MediaItem(id: query, type: .movie, name: query)], error: nil)
        }
        func release() { pending?.resume(returning: SearchPageResult(items: [], error: "Old error")); pending = nil }
    }

    @Test func cancelledOldPageCannotPublishOrClearNewLoadingState() async throws {
        let gate = Gate(), source = addon()
        let store = DiscoverSearchStore { await gate.fetch($0, $1, $2) }
        store.search(query: "old", addons: [source]); await settle(store)
        let id = try #require(store.sections.first?.id)
        store.loadMore(id)
        while await gate.pending == nil { await Task.yield() }
        store.loadMore(id)
        #expect(await gate.calls == 2)
        store.search(query: "new", addons: [source]); await settle(store)
        await gate.release()
        for _ in 0..<20 { await Task.yield() }
        #expect(store.sections.first?.items.first?.id == "new")
        #expect(store.failures.isEmpty)
        #expect(!store.isLoading)
        store.search(query: "new", addons: [])
        #expect(store.sections.isEmpty)
        #expect(store.emptyReason == .noActiveAddons)
    }

    @Test func cancelledInitialSearchCannotOverwriteNewQuery() async {
        let gate = Gate(holdInitial: true), source = addon()
        let store = DiscoverSearchStore { await gate.fetch($0, $1, $2) }
        store.search(query: "old", addons: [source])
        while await gate.pending == nil { await Task.yield() }
        store.search(query: "new", addons: [source]); await settle(store)
        await gate.release()
        for _ in 0..<20 { await Task.yield() }
        #expect(store.sections.first?.items.first?.id == "new")
        #expect(store.failures.isEmpty)
        #expect(!store.isLoading)
    }

    func home(_ genre: String = "Action & Adventure", id: String = "top", required: Bool = true) -> HomeCatalogSection {
        let catalog = AddonCatalog(type: "movie", id: id, extra: [CatalogExtra(name: "genre", isRequired: required, options: [genre]), CatalogExtra(name: "skip")])
        return HomeCatalogSection(id: "home", title: "Home", addon: addon(), catalog: catalog)
    }

    @Test func requiredGenreResolvesStaleSelectionsAndRejectsBlankOptions() {
        #expect(home(id: "top?genre=Gone").resolvedGenre == "Action & Adventure")
        #expect(home(id: "top?genre=Gone", required: false).resolvedGenre == nil)
        #expect(!home("  ").catalog.canDiscover)
        #expect(home().requestCatalogID == "top?genre=Action%20%26%20Adventure")
    }

    @Test func genreChangeResetsGridAndRejectsOldResponse() async {
        var pending: CheckedContinuation<[MediaItem], Error>?
        let loader = CatalogGridLoader { section, _ in
            if section.resolvedGenre == "Old" { return try await withCheckedThrowingContinuation { pending = $0 } }
            return [item("new")]
        }
        let old = Task { await loader.loadFirst(section: home("Old")) }
        while pending == nil { await Task.yield() }
        await loader.loadFirst(section: home("New"))
        pending?.resume(returning: [item("old")]); await old.value
        #expect(loader.items.map(\.id) == ["new"])
        #expect(!loader.loading)
    }
}
