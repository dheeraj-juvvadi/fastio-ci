import XCTest
@testable import Fastio

final class SearchCostTests: XCTestCase {
    private let words = [
        "the", "river", "Dune", "of", "winter", "A", "あお", "夜空", "Àǵā", "कहानी",
        "தமிழ்", "జీవితం", "Amélie", "Björk", "SİNYAL", "é", "ß", "Ʃ", "İ", "Ｆｉｌｍ",
        "2026", "22", "One's", "?", "🚀", "&", "an", "co-op", "1", "AX4", "abac", "cold"
    ]

    // Independent, deliberately slow version of the earlier slice/array
    // matcher. It defines the ordering and fallback expected by existing users.
    private func referenceNear(_ q: [UInt8], title: [UInt8]) -> Bool {
        let titles = title.split(separator: 32)
        return q.split(separator: 32).allSatisfy { word in
            titles.contains { candidate in
                if candidate.starts(with: word) { return true }
                guard word.count >= 4, candidate.count + 1 >= word.count, candidate.first == word.first else { return false }
                return [word.count - 1, word.count, word.count + 1].contains {
                    referenceSlip(Array(word), Array(candidate.prefix($0)))
                }
            }
        }
    }

    private func referenceSlip(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard abs(a.count - b.count) <= 1 else { return false }
        var i = 0
        while i < a.count && i < b.count && a[i] == b[i] { i += 1 }
        if i == min(a.count, b.count) { return true }
        if a.dropFirst(i+1).elementsEqual(b.dropFirst(i+1)) ||
            a.dropFirst(i+1).elementsEqual(b.dropFirst(i)) ||
            a.dropFirst(i).elementsEqual(b.dropFirst(i+1)) { return true }
        return i+1 < min(a.count, b.count) && a[i] == b[i+1] && a[i+1] == b[i]
            && a.dropFirst(i+2).elementsEqual(b.dropFirst(i+2))
    }

    private func referenceScore(_ q: TitleMatcher.Query, title: [UInt8], start: Int) -> Int? {
        guard !q.isEmpty else { return nil }
        func contains(_ pattern: [UInt8]) -> Bool {
            title.indices.contains { title[$0...].starts(with: pattern) }
        }
        guard q.words.allSatisfy(contains) else { return nil }
        if title.starts(with: q.key) { return title.count == q.key.count ? 0 : 1 }
        if start > 0, title.dropFirst(start).starts(with: q.key) { return title.count-start == q.key.count ? 0 : 1 }
        return contains(q.key) ? 2 : 3
    }

    func testAcceleratedScoringPreservesMatchingAndTypos() {
        for i in 0..<120 {
            let name = [words[i % words.count], words[(i*13+1) % words.count], words[(i+5) % words.count]].joined(separator: " ")
            let title = TitleMatcher.fold(name)
            let start = TitleMatcher.start(of: title)
            for term in words + ["", "é", "空", "Dune cold", "film", "wintre", "witer", "nig", "of &", "x", "EXTRA"] {
                let q = TitleMatcher.Query(term)
                let score = referenceScore(q, title: title, start: start)
                let near = referenceNear(q.key, title: title)
                XCTAssertEqual(TitleMatcher.score(q, key: title, start: start), score, "\(term) in \(name)")
                XCTAssertEqual(TitleMatcher.nearly(q, key: title), near, "\(term) in \(name)")
                if score != nil || near {
                    XCTAssertEqual(TitleMatcher.initialMask(title) & q.mask, q.mask)
                }
            }
        }
    }

    func testDuplicateEnrichmentAndStableRankingAtLimit() {
        let index = TitleIndex(file: nil)
        let first = "https://a.invalid/manifest.json", second = "https://b.invalid/manifest.json"
        let own = MediaItem(id: "own", type: .movie, name: "Night")
        var richer = own
        richer.description = "First source"
        let other = MediaItem(id: "other", type: .movie, name: "Night")
        index.ingest([other, richer], manifestURL: first, firstRank: 0)
        richer.description = "Second source"
        index.ingest([richer], manifestURL: second, firstRank: 10)
        let sources = Set([TitleIndex.source(first), TitleIndex.source(second)])
        XCTAssertEqual(index.matches("n", sources: sources, own: [own], limit: 1).first?.description, "First source")
        XCTAssertEqual(index.matches("n", sources: sources, own: [own]).map(\.id), ["own", "other"])
        XCTAssertEqual(index.matches("n", sources: [TitleIndex.source(second)], own: [own]).first?.description, "Second source")
        XCTAssertTrue(index.matches("n", sources: [], own: [], limit: 1).isEmpty)
        XCTAssertTrue(index.matches("n", sources: sources, own: [own], limit: 0).isEmpty)
    }
}
