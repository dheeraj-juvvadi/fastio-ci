import FastioRecs
import FastioRecsBridge
import Foundation
import Testing
@testable import Fastio

@MainActor
struct HomeWideShelfTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func film(_ number: Int, logo: Bool = true) -> RecsPage.Card {
        let base = "https://art.example.invalid/\(number)"
        return RecsPage.Card(id: TitleID(.movie, number), name: "Film \(number)", poster: base + "/poster",
                             backdrop: base + "/still", template: "film-title-art", logo: logo ? base + "/logo" : nil)
    }

    @Test func severalFullCardsAndANextCardAtRealMacWindowSizes() {
        for (window, count) in [(1024, 3), (1440, 4), (1920, 6)] {
            let width = CGFloat(window) - 76
            let layout = HomeSpotlightLayout(width: width, padding: 24, count: 10)
            let gap = HomeSpotlightLayout.gap
            let peek = width - 24 - CGFloat(count) * (layout.size.width + gap)
            #expect(peek > 70 && peek < layout.size.width * 0.55)
            #expect(abs(layout.size.width * 9 / 16 - layout.size.height) <= 0.5)
            #expect(!layout.panorama)
        }
    }

    @Test func shortShelvesReachTheTrailingInsetWithoutOverflow() {
        for count in 1...4 {
            let layout = HomeSpotlightLayout(width: 1364, padding: 24, count: count)
            let total = CGFloat(count) * layout.size.width + CGFloat(count - 1) * HomeSpotlightLayout.gap
            #expect(total <= 1316)
            #expect(1316 - total < CGFloat(count))
            #expect(layout.panorama == (count == 1))
            #expect(layout.size.height <= 252)
        }
        for proposal in [CGFloat.zero, -1, .infinity, .nan] {
            let layout = HomeSpotlightLayout(width: proposal, padding: 24, count: 7)
            #expect(layout.size.width.isFinite && layout.size.width > 0)
        }
    }

    @Test func missingArtworkAndStaleEpisodesDoNotLeaveHoles() {
        func episode(_ age: Double) -> RecsPage.Card {
            RecsPage.Card(id: TitleID(.tv, 4), name: "Series", poster: "https://art.example.invalid/poster",
                          backdrop: "https://art.example.invalid/still", template: "new-episode",
                          season: 1, episode: 3, episodeRelease: now.addingTimeInterval(-age))
        }
        let items = [episode(10), film(3, logo: false), film(4), film(5)]
        let valid = HomeSpotlightPick.eligible(items, known: [:], history: [], identities: .init(), now: now)
        #expect(valid.map(\.card.id) == [TitleID(.tv, 4), TitleID(.movie, 4), TitleID(.movie, 5)])
        #expect(Set(valid.map(\.focusID)).count == 3)
        #expect(valid.allSatisfy { $0.focusID.hasPrefix("for-you/spotlight/") })
        let expired = HomeSpotlightPick.eligible([episode(15 * 86_400), film(5)], known: [:],
                                               history: [], identities: .init(), now: now)
        #expect(expired.map(\.card.id) == [TitleID(.movie, 5)])
    }

    @Test func returningToTheSameShelfRestoresOnlyItsVisibleOrder() throws {
        let memory = HomeForYouMemory()
        let row = HomeSpotlightLayout.rowID
        let page = RecsPage(hero: nil, rows: [], spotlights: [film(4), film(5), film(6)])
        let first = try #require(memory.positions(for: page)[row])
        first.recordPage(2)
        #expect(memory.positions(for: page)[row]?.restorePage(count: 3) == 2)
        let filtered = try #require(memory.positions(for: page, visibleSpotlights: [film(4).id, film(6).id])[row])
        #expect(filtered !== first)
        #expect(filtered.restorePage(count: 2) == 0)
        #expect(memory.positions(for: page, visibleSpotlights: [])[row] == nil)
    }

    @Test func populatedCaptureHasDistinctMoviesAndShows() {
        let movies = SnapshotSpotlightFixture.catalog(series: false)
        let series = SnapshotSpotlightFixture.catalog(series: true)
        #expect(movies.count == 18 && series.count == 11)
        #expect(movies.allSatisfy { $0.type == .movie })
        #expect(series.allSatisfy { $0.type == .series })
        let items = movies + series
        #expect(Set(items.map(\.id)).count == items.count)
        #expect(Set(items.map(\.name)).count == items.count)
        #expect(Set(items.compactMap(\.poster)).count == items.count)
    }
}
