import FastioRecs
import FastioRecsBridge
import Foundation
import Testing
@testable import Fastio

@MainActor
struct HomeCardLifetimeTests {
    @Test func onlyAnInactiveMeasuredShelfCanRelease() {
        let extent = HomeCardExtent()
        let posters = PosterCustomization()
        func replacement(mounted: Bool = false, focused: Bool = false, voiceOver: Bool = false) -> CGSize? {
            extent.replacement(mounted: mounted, focused: focused, voiceOver: voiceOver,
                               surface: .home, style: posters)
        }
        #expect(replacement() == nil)
        let frame = CGSize(width: 3_158.5, height: 312.25)
        extent.record(frame)
        #expect(replacement(mounted: true) == nil)
        #expect(replacement(focused: true) == nil)
        #expect(replacement(voiceOver: true) == nil)
        #expect(replacement() == frame)
        #expect(replacement(mounted: true) == nil)
        let grid = CGSize(width: 1_032, height: 6_112.5)
        extent.record(grid)
        extent.record(.zero)
        extent.record(CGSize(width: CGFloat.nan, height: 32))
        extent.record(CGSize(width: 300, height: CGFloat.infinity))
        #expect(replacement() == grid)
    }

    @Test func visibleContentDoesNotReadPosterSettingsToDecideAboutRetirement() {
        let extent = HomeCardExtent()
        extent.record(CGSize(width: 140, height: 40))
        var reads = 0
        func settings() -> PosterCustomization {
            reads += 1
            return PosterCustomization()
        }
        _ = extent.replacement(mounted: true, focused: false, voiceOver: false,
                               surface: .home, style: settings())
        #expect(reads == 0)
        _ = extent.replacement(mounted: false, focused: false, voiceOver: false,
                               surface: .home, style: settings())
        #expect(reads == 1)
    }

    @Test func aProviderWithPrivateOrUncachedRequestsKeepsItsCardState() {
        let extent = HomeCardExtent()
        let size = CGSize(width: 768, height: 252)
        extent.record(size)
        var style = PosterCustomization()
        func replacement() -> CGSize? {
            extent.replacement(mounted: false, focused: false, voiceOver: false,
                               surface: .home, style: style)
        }
        style.posterArt = .pictorium
        #expect(replacement() == nil)
        style.posterArt = .tmdb
        style.templateRevision = UUID()
        #expect(replacement() == nil)
        style.templateSurfaces = [.home]
        #expect(replacement() == nil)
        style.templateSurfaces = [.search]
        #expect(replacement() == size)
    }

    @Test func aReturningRailRestoresOnlyItsOwnTitlesAndPage() throws {
        let memory = HomeForYouMemory()
        let movie = TitleID(.movie, 70)
        let series = TitleID(.tv, 70)
        func row(_ id: String, _ ids: [TitleID]) -> RecsPage.Row {
            RecsPage.Row(id: id, label: id, cards: ids.map {
                RecsPage.Card(id: $0, name: $0.description, poster: nil, backdrop: nil)
            })
        }
        func positions(_ rows: [RecsPage.Row]) -> [String: BrowseHorizontalScrollMemory] {
            memory.positions(for: RecsPage(hero: nil, rows: rows, spotlight: nil))
        }

        let a = row("a", [movie, series])
        let b = row("b", [movie])
        let initial = positions([a, b])
        let first = try #require(initial["a"])
        let second = try #require(initial["b"])
        let sample = try #require(BrowseHorizontalScrollMemory.Sample(
            x: 121.25, leading: 0, trailing: 0, width: 400, viewport: 236))
        _ = first.record(sample, previous: nil, userInitiated: true)
        first.recordPage(1)
        memory.record(height: 1_243.75)
        memory.record(height: .infinity)
        memory.record(height: 0)
        #expect(memory.height == 1_243.75)
        let restored = positions([b, a])
        #expect(restored["a"] === first)
        #expect(restored["b"] === second)
        #expect(restored["a"]?.beginRestore() == 121.25)
        #expect(restored["a"]?.restorePage(count: 2) == 1)
        #expect(restored["b"]?.beginRestore() == nil)

        let replaced = positions([row("a", [series, movie])])
        #expect(replaced["a"] !== first)
        #expect(replaced["a"]?.beginRestore() == nil)
        #expect(replaced["b"] == nil)
        let readded = positions([b])
        #expect(readded["b"] !== second)
        #expect(memory.positions(for: nil).isEmpty)
        #expect(memory.height == nil)
        #expect(positions([b])["b"] !== readded["b"])
    }
}
