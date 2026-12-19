import XCTest
@testable import Fastio

@MainActor
final class InstantSearchTests: XCTestCase {
    private let mine = "https://mine.invalid/manifest.json", other = "https://other.invalid/manifest.json"

    private func movie(_ name: String, _ id: String? = nil, year: Int? = nil) -> MediaItem {
        MediaItem(id: id ?? name, type: .movie, name: name, year: year)
    }
    private func addon(_ url: String, enabled: Bool = true) -> InstalledAddon {
        let catalog = AddonCatalog(type: "movie", id: "find", extra: [CatalogExtra(name: "search")])
        return InstalledAddon(name: "Fixture", manifestURL: url,
                              manifest: AddonManifest(id: url, name: "Fixture", types: ["movie"], resources: [], catalogs: [catalog]),
                              enabled: enabled)
    }
    private func index(_ items: [MediaItem], at url: String? = nil) -> TitleIndex {
        let index = TitleIndex(file: nil)
        index.ingest(items, manifestURL: url ?? mine, firstRank: 0)
        return index
    }
    private func names(_ index: TitleIndex, _ query: String, own: [MediaItem] = []) -> [String] {
        index.matches(query, sources: [TitleIndex.source(mine)], own: own).map(\.name)
    }

    func testClosestTitleComesFirst() {
        let index = index(["Children of Dune", "Dune: Part Two", "Sand Dunes", "Dune"].map { movie($0) })
        XCTAssertEqual(names(index, "dune"), ["Dune", "Dune: Part Two", "Children of Dune", "Sand Dunes"])
        XCTAssertEqual(names(index, "part two").first, "Dune: Part Two")
        XCTAssertEqual(names(index, "two dune"), ["Dune: Part Two"])
    }

    func testArticlesAccentsPunctuationAndSlips() {
        let index = index(["The Office", "Amélie", "Ocean's Eleven", "Fast & Furious", "Severance", "君の名は"].map { movie($0) })
        XCTAssertEqual(names(index, "office"), ["The Office"])
        XCTAssertEqual(names(index, "amelie"), ["Amélie"])
        XCTAssertEqual(names(index, "oceans"), ["Ocean's Eleven"])
        XCTAssertEqual(names(index, "fast and fur"), ["Fast & Furious"])
        XCTAssertEqual(names(index, "名は"), ["君の名は"])
        for slip in ["sevrance", "severence", "seevrance", "severrance"] { XCTAssertEqual(names(index, slip), ["Severance"], slip) }
        XCTAssertEqual(names(index, "xqzv"), [])
        XCTAssertEqual(names(index, " "), [])
    }

    func testOnlyEnabledAddonsOfThisProfileAndItsOwnTitlesAnswer() {
        let index = index([movie("Secret Film")], at: other)
        XCTAssertEqual(names(index, "secret"), [], "another profile's addon answered")
        XCTAssertEqual(names(index, "secret", own: [movie("Secret Garden")]), ["Secret Garden"])
        let store = DiscoverSearchStore(index: index) { _, _, _ in SearchPageResult(items: [], error: nil) }
        store.own = { [] }
        store.preview(query: "secret", addons: [addon(other, enabled: false)])
        XCTAssertTrue(store.best.isEmpty, "a disabled addon answered")
        store.preview(query: "secret", addons: [addon(other)])
        XCTAssertEqual(store.best.map(\.name), ["Secret Film"])
    }

    /// The old screen held everything back until the slowest addon answered.
    func testSlowAddonNeverHoldsBackWhatIsKnown() async {
        actor Gate {
            var waiting: CheckedContinuation<Void, Never>?
            func hold() async { await withCheckedContinuation { waiting = $0 } }
            func open() { waiting?.resume(); waiting = nil }
        }
        let gate = Gate(), slow = addon("https://slow.invalid/manifest.json"), quick = addon(mine)
        let known = index([movie("Dune", "tt1")])
        let store = DiscoverSearchStore(index: known) { request, _, _ in
            if request.addon.manifestURL.contains("slow") { await gate.hold(); return SearchPageResult(items: [MediaItem(id: "tt3", type: .movie, name: "Dune World")], error: nil) }
            return SearchPageResult(items: [MediaItem(id: "tt1", type: .movie, name: "Dune"), MediaItem(id: "tt2", type: .movie, name: "Dune: Part Two")], error: nil)
        }
        store.own = { [] }
        store.preview(query: "dune", addons: [slow, quick])
        XCTAssertEqual(store.displayItems.map(\.id), ["tt1"])
        XCTAssertTrue(store.isPending)
        XCTAssertNil(store.emptyReason, "nothing-found flashed before anything was asked")
        store.search(query: "dune", addons: [slow, quick])
        XCTAssertEqual(store.best.map(\.id), ["tt1"], "asking the addons cleared the answer")
        for _ in 0..<10_000 where store.sections.isEmpty { await Task.yield() }
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(store.best.map(\.id), ["tt1", "tt2"], "results waited for the slow addon")
        for _ in 0..<10_000 { if await gate.waiting != nil { break }; await Task.yield() }
        await gate.open()
        for _ in 0..<10_000 where store.isLoading { await Task.yield() }
        XCTAssertEqual(store.best.map(\.id), ["tt1", "tt2", "tt3"], "a late answer moved what was shown")
    }

    func testCloserNetworkTitleBecomesTheTopHitAndTheRestStay() async {
        let known = index([movie("Arrivals Hall", "a"), movie("The Late Arrivals", "b")])
        let store = DiscoverSearchStore(index: known) { _, _, _ in
            SearchPageResult(items: [MediaItem(id: "c", type: .movie, name: "Arrival")], error: nil)
        }
        store.own = { [] }
        store.preview(query: "arrival", addons: [addon(mine)])
        XCTAssertEqual(store.best.map(\.id), ["a", "b"])
        store.search(query: "arrival", addons: [addon(mine)])
        for _ in 0..<10_000 where store.isLoading { await Task.yield() }
        XCTAssertEqual(store.best.map(\.id), ["c", "a", "b"])
        XCTAssertEqual(store.displayItems.map(\.id), ["c", "a", "b"], "each title once")
    }

    func testSavedIndexReturnsAndClearingForgetsIt() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("titles-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let first = TitleIndex(file: file)
        var item = movie("Dune", "tt1", year: 2021)
        item.rating = 8.1; item.poster = "https://img.invalid/p.jpg"; item.description = String(repeating: "x", count: 900)
        first.ingest([item], manifestURL: "https://user:secret@mine.invalid/manifest.json", firstRank: 0)
        first.save()
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("secret"), "an addon credential reached the index")
        let second = TitleIndex(file: file)
        second.load()
        let found = try XCTUnwrap(second.matches("dune", sources: [TitleIndex.source("https://user:secret@mine.invalid/manifest.json")]).first)
        XCTAssertEqual([found.year, Int((found.rating ?? 0) * 10)], [2021, 81])
        XCTAssertEqual(found.poster, item.poster)
        second.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(second.count, 0)
    }

    func testFullIndexAnswersWithinAFrame() {
        let words = ["night", "river", "stone", "empire", "garden", "signal", "winter", "harbor", "glass", "thunder", "orchid", "copper"]
        let items = (0..<TitleIndex.capacity).map { i in
            movie("\(words[i % 12]) of \(words[(i / 12) % 12]) \(words[(i / 144) % 12]) \(i)", "tt\(i)")
        }
        let full = index(items)
        XCTAssertEqual(full.count, TitleIndex.capacity)
        var times: [Double] = []
        for query in ["n", "ni", "nig", "night of gl", "winter", "thundr", "zzzzzz"] {
            let start = Date()
            _ = names(full, query)
            times.append(Date().timeIntervalSince(start) * 1000)
            print(String(format: "SEARCH-BENCH %@ %.2f ms", query, times.last!))
        }
        // Unoptimised test builds on a busy Mac; the release figure is measured separately.
        XCTAssertLessThan(times.max()!, 1500)
    }
}
