import Dispatch
import Foundation
import XCTest
@testable import Fastio

final class TitleIndexPerformanceTests: XCTestCase {
    private func manifest(_ n: Int) -> String { "https://catalog-\(n).invalid/manifest.json" }
    private func source(_ n: Int) -> String { TitleIndex.source(manifest(n)) }

    private func movie(_ id: String, _ name: String, year: Int? = nil, details: String? = nil) -> MediaItem {
        MediaItem(id: id, type: .movie, name: name, year: year, description: details)
    }

    func testScoreOwnershipRankYearAndStableTies() {
        let index = TitleIndex(file: nil)
        func add(_ id: String, _ name: String, rank: Int, year: Int? = nil) {
            index.ingest([movie(id, name, year: year)], manifestURL: manifest(0), firstRank: rank)
        }
        add("words", "Trek Among Stars", rank: 0)
        add("phrase", "Inside Star Trek", rank: 0)
        add("prefix", "Star Trek Beyond", rank: 0)
        add("lower", "Star Trek", rank: 8, year: 2025)
        add("old", "Star Trek", rank: 2, year: 1970)
        add("first", "The Stár Trek", rank: 2, year: 2020)
        add("second", "Star Trek", rank: 2, year: 2020)
        let own = [movie("own-prefix", "Star Trek Voyager"), movie("own", "Star Trek")]
        let expected = ["own", "first", "second", "old", "lower", "own-prefix", "prefix", "phrase", "words"]
        for limit in [1, 2, 4, 8, 18] {
            let actual = index.matches("star trek", sources: [source(0)], own: own, limit: limit)
            XCTAssertEqual(actual.map(\.id), Array(expected.prefix(limit)))
        }
    }

    func testFuzzyFallbackCountsRawMatchesBeforeDeduplication() {
        let index = TitleIndex(file: nil)
        let exact = movie("exact", "Severance")
        let prefix = movie("prefix", "Severance Stories")
        let near = movie("near", "Severence")
        index.ingest([near, prefix, exact], manifestURL: manifest(0), firstRank: 0)
        index.ingest([exact], manifestURL: manifest(1), firstRank: 10)
        XCTAssertEqual(index.matches("severance", sources: [source(0)]), [exact, prefix, near])
        XCTAssertEqual(index.matches("severance", sources: [source(0), source(1)]), [exact, prefix])
        XCTAssertEqual(index.matches("severance", sources: [source(0)], own: [exact]), [exact, prefix])
        XCTAssertTrue(index.matches("severance", sources: [], own: [near]).isEmpty)
        for slip in ["sevrance", "seevrance", "severrance", "severence"] {
            XCTAssertEqual(index.matches(slip, sources: [source(1)]), [exact], slip)
        }
    }

    func testBackfillSurvivesEvictionAndUsesOnlyEligibleMatchingCopies() {
        let index = TitleIndex(file: nil)
        let rich = movie("same", "Star Archive", details: "Archive")
        let better = movie("same", "Star Witness", details: "Preferred details")
        let series = MediaItem(id: "same", type: .series, name: "Star")
        let others = (0..<50).map { movie("f\($0)", "Star Voyage \($0)") }
        // Both rich copies fall out of the heap before the winning row arrives.
        index.ingest([rich], manifestURL: manifest(0), firstRank: 900)
        index.ingest([better], manifestURL: manifest(1), firstRank: 500)
        index.ingest(others, manifestURL: manifest(2), firstRank: 1)
        index.ingest([movie("same", "Star"), series], manifestURL: manifest(2), firstRank: 30)
        index.ingest([movie("same", "Stadium", details: "Unrelated")], manifestURL: manifest(3), firstRank: 0)
        index.ingest([movie("same", "Star", details: "Disabled")], manifestURL: manifest(4), firstRank: 0)
        let enabled: Set<String> = [source(0), source(1), source(2), source(3)]
        XCTAssertEqual(index.matches("star", sources: enabled, limit: 3), [better, series, others[0]])
        XCTAssertEqual(index.matches("star", sources: enabled, limit: 1), [better])
        XCTAssertEqual(index.matches("star", sources: [source(0), source(2)], limit: 1), [rich])

        let own = movie("same", "Star")
        let ownDetails = movie("same", "Star Stories", details: "Library")
        XCTAssertEqual(index.matches("star", sources: enabled, own: [own, ownDetails], limit: 1), [ownDetails])
        XCTAssertEqual(index.matches("star", sources: [], own: [own, ownDetails], limit: 1), [ownDetails])
        let empty = TitleIndex(file: nil)
        XCTAssertEqual(empty.matches("star", sources: [], own: [own, ownDetails], limit: 1), [ownDetails])
    }

    func testFuzzyBackfillOnlyWhenFallbackIsActive() {
        let index = TitleIndex(file: nil)
        let exact = movie("film", "Winter")
        let near = movie("film", "Wintre", details: "Alternate listing")
        index.ingest([exact], manifestURL: manifest(0), firstRank: 0)
        index.ingest([near], manifestURL: manifest(1), firstRank: 50)
        let sources: Set<String> = [source(0), source(1)]
        XCTAssertEqual(index.matches("winter", sources: sources, limit: 1), [near])
        let extra = [movie("sun", "Winter Sun"), movie("rain", "Winter Rain")]
        index.ingest(extra, manifestURL: manifest(0), firstRank: 1)
        XCTAssertEqual(index.matches("winter", sources: sources, limit: 1), [exact])
    }

    func testSourceFilteringAcrossBit63AndAfterClear() {
        let index = TitleIndex(file: nil)
        let sources = (0..<96).map { source($0) }
        for i in sources.indices {
            index.ingest([movie("id\(i)", "Signal")], manifestURL: manifest(i), firstRank: i)
        }
        for selected in [[0], [63], [64], [95], [1, 63, 64, 65, 95], Array(0..<96)] {
            let allowed = Set(selected.map { sources[$0] }).union([source(1000)])
            let matches = index.matches("signal", sources: allowed, limit: 100)
            XCTAssertEqual(matches.map(\.id), selected.map { "id\($0)" })
        }
        XCTAssertTrue(index.matches("signal", sources: [source(1000)]).isEmpty)
        index.clear()
        index.ingest([movie("fresh", "Signal")], manifestURL: manifest(95), firstRank: 0)
        XCTAssertTrue(index.matches("signal", sources: [sources[0]]).isEmpty)
        XCTAssertEqual(index.matches("signal", sources: [sources[95]]).map(\.id), ["fresh"])
    }

    func testRepeatedIngestUpgradesRankDetailsAndRenamedKeys() {
        let index = TitleIndex(file: nil)
        let url = manifest(0), sources: Set<String> = [source(0)]
        let original = movie("a", "Moon")
        let other = movie("b", "Moon", year: 2001)
        index.ingest([original], manifestURL: url, firstRank: TitleIndex.searchRank)
        index.ingest([other], manifestURL: url, firstRank: 5)
        XCTAssertEqual(index.matches("moon", sources: sources), [other, original])
        index.ingest([original], manifestURL: url, firstRank: 1)
        XCTAssertEqual(index.matches("moon", sources: sources), [original, other])
        let detailed = movie("a", "Moon", details: "New description")
        index.ingest([detailed], manifestURL: url, firstRank: 90)
        XCTAssertEqual(index.matches("moon", sources: sources), [detailed, other])
        index.ingest([detailed], manifestURL: url, firstRank: 100)
        XCTAssertEqual(index.count, 2)
        XCTAssertEqual(index.matches("moon", sources: sources), [detailed, other])

        // Force several arena compactions while the neighboring key stays live.
        let revisions = (0..<400).map { movie("a", "An Exceptionally Long Revision Number \($0)") }
        let renamed = movie("a", "An Écho")
        index.ingest(revisions + [renamed], manifestURL: url, firstRank: 50)
        XCTAssertEqual(index.count, 2)
        XCTAssertEqual(index.matches("moon", sources: sources), [other])
        XCTAssertEqual(index.matches("echo", sources: sources), [renamed])
        XCTAssertTrue(index.matches("revision", sources: sources).isEmpty)
    }

    func testRowFileCompatibilityAndClearDuringLoad() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("titles-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let row = TitleIndex.Row(item: movie("film", "The River"), source: source(0), rank: 42)
        try JSONEncoder().encode([row]).write(to: file)
        let loaded = TitleIndex(file: file)
        loaded.load()
        XCTAssertEqual(loaded.matches("river", sources: [row.source]), [row.item])
        loaded.save()
        let saved = try Data(contentsOf: file)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [[String: Any]])
        let record = try XCTUnwrap(json.first)
        XCTAssertEqual(Set(record.keys), ["item", "source", "rank"])
        let rows = try JSONDecoder().decode([TitleIndex.Row].self, from: saved)
        XCTAssertEqual(rows.map(\.item), [row.item])
        XCTAssertEqual(rows.first?.source, row.source)
        XCTAssertEqual(rows.first?.rank, row.rank)

        let index = TitleIndex(file: file)
        var didRead = false
        index.load(read: { url in
            let data = try Data(contentsOf: url)
            didRead = true
            // Exactly between the epoch check and publication, without sleeps
            // or a race against the speed of the local filesystem.
            index.clear()
            return data
        })
        XCTAssertTrue(didRead)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(index.count, 0)
        XCTAssertTrue(index.matches("river", sources: [row.source]).isEmpty)
    }

    func testFullIndexCapacityAndWarmSearchLatency() {
        let index = TitleIndex(file: nil)
        let url = manifest(0), sources: Set<String> = [source(0)]
        XCTAssertEqual(TitleIndex.capacity, 20_000)
        let items = (0..<TitleIndex.capacity).map { movie("m\($0)", "The Star Runner at \($0)") }
        // Appending one page at a time must not rebuild every previous page.
        for start in stride(from: 0, to: items.count, by: 100) {
            let page = items[start..<min(start + 100, items.count)]
            index.ingest(Array(page), manifestURL: url, firstRank: start)
        }
        index.ingest([movie("overflow", "Overflow")], manifestURL: manifest(1), firstRank: 0)
        XCTAssertEqual(index.count, TitleIndex.capacity)
        XCTAssertTrue(index.matches("overflow", sources: [source(1)]).isEmpty)

        let expected = Array(items.prefix(18))
        for term in ["the", "a", "star", "runner", "runnre", "zzzzzz"] {
            let wanted = term == "zzzzzz" ? [] : expected
            XCTAssertEqual(index.matches(term, sources: sources), wanted, term)
            var samples: [Double] = []
            for _ in 0..<5 {
                let start = DispatchTime.now().uptimeNanoseconds
                let actual = index.matches(term, sources: sources)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                samples.append(Double(elapsed) / 1_000_000)
                XCTAssertEqual(actual, wanted, term)
            }
            let median = samples.sorted()[samples.count / 2]
            print(String(format: "TITLE-INDEX-BENCH %@ median %.3f ms", term, median))
            #if DEBUG
            // Unoptimized CI also runs correctness checks under contention.
            XCTAssertLessThan(median, 500, term)
            #else
            XCTAssertLessThan(median, 16, term)
            #endif
        }
        let updated = movie("m19999", "The Star Runner at 19999", details: "Updated at capacity")
        index.ingest([updated], manifestURL: url, firstRank: 0)
        XCTAssertEqual(index.count, TitleIndex.capacity)
        XCTAssertEqual(index.matches("star", sources: sources, limit: 2), [items[0], updated])
    }

    // The original array matcher, full stable sort and scan are the reference
    // for the bounded heap, the arena overloads and the details pass.
    private func reference(_ term: String, rows: [TitleIndex.Row], sources: Set<String>, own: [MediaItem]) -> [MediaItem] {
        struct Match {
            let item: MediaItem
            let score, rank: Int
            let owned: Bool
        }
        let query = TitleMatcher.Query(term)
        guard !query.isEmpty else { return [] }
        var hits: [Match] = []
        func add(_ item: MediaItem, rank: Int, owned: Bool) {
            let key = TitleMatcher.fold(item.name)
            if let score = TitleMatcher.score(query, key: key, start: TitleMatcher.start(of: key)) {
                hits.append(Match(item: item, score: score, rank: rank, owned: owned))
            }
        }
        for item in own { add(item, rank: 0, owned: true) }
        let allowed = rows.filter { sources.contains($0.source) }
        for row in allowed { add(row.item, rank: row.rank, owned: false) }
        if hits.count < 3, query.key.count > 4 {
            for row in allowed where TitleMatcher.nearly(query, key: TitleMatcher.fold(row.item.name)) {
                hits.append(Match(item: row.item, score: 4, rank: row.rank, owned: false))
            }
        }
        hits.sort {
            if $0.score != $1.score { return $0.score < $1.score }
            if $0.owned != $1.owned { return $0.owned }
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            return ($0.item.year ?? 0) > ($1.item.year ?? 0)
        }
        var result: [MediaItem] = []
        for hit in hits {
            if let i = result.firstIndex(where: { $0.id == hit.item.id && $0.type == hit.item.type }) {
                if result[i].description == nil, hit.item.description != nil { result[i] = hit.item }
            } else {
                result.append(hit.item)
            }
        }
        return result
    }

    func testArenaAndTopKMatchFullSortAcrossQueriesAndLimits() {
        let names = [
            "The Night Shift", "An Evening", "A Night", "The Night", "Night of Glass",
            "Glass at Night", "The Night Sky", "Signal", "The Signal", "SİGNAL", "Sand Dunes",
            "Ocean's Eleven", "Fast & Furious", "Amélie", "Ｆｉｌｍ", "君の名は", "夜空", "Winter"
        ]
        let index = TitleIndex(file: nil)
        var rows: [TitleIndex.Row] = []
        for s in 0..<4 {
            let firstRank = (3 - s) * 7
            let sourceID = source(s)
            var items: [MediaItem] = []
            for i in 0..<47 {
                // A permutation within each source and duplicates across sources.
                let n = (i * 17 + s * 11) % 47
                let name = names[(n + s * 3) % names.count]
                let type: MediaType = (n + s) % 9 == 0 ? .series : .movie
                let details = (i + s) % 3 == 0 ? "Details \(s)-\(i)" : nil
                let item = MediaItem(id: "id\(n)", type: type, name: name, year: 1990 + i % 7, description: details)
                items.append(item)
                rows.append(TitleIndex.Row(item: item, source: sourceID, rank: firstRank + i))
            }
            index.ingest(items, manifestURL: manifest(s), firstRank: firstRank)
        }
        let own = [movie("id4", "Night"), movie("id4", "Night Shift", details: "Saved"), movie("local", "Winter")]
        let terms = ["", " ", "a", "the", "n", "night", "night glass", "night night", "glass night",
                     "s", "signal", "signla", "witer", "wintter", "wintar", "oceans", "fast and fur",
                     "amelie", "film", "名は", "空", "evening", "dune", "xqzv"]
        let sourceSets: [Set<String>] = [[source(0)], [source(1), source(3)], Set((0..<4).map { source($0) })]
        for sources in sourceSets {
            for term in terms {
                let expected = reference(term, rows: rows, sources: sources, own: own)
                for limit in [0, 1, 3, 8, 18, 33, 100] {
                    let actual = index.matches(term, sources: sources, own: own, limit: limit)
                    XCTAssertEqual(actual, Array(expected.prefix(limit)), "\(term), limit \(limit)")
                }
            }
        }
    }
}
