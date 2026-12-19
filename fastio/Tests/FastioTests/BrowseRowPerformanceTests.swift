import Foundation
import Testing
@testable import Fastio

struct BrowseRowPerformanceTests {
    private func addon(_ catalogs: [AddonCatalog]) -> InstalledAddon {
        InstalledAddon(name: "Fixture", manifestURL: "https://fixture.invalid/manifest.json",
                       manifest: AddonManifest(id: "fixture", name: "Fixture", catalogs: catalogs))
    }

    private func title(_ index: Int) -> MediaItem {
        MediaItem(id: String(index), type: .movie, name: "Title \(index)")
    }

    @Test func previewStopsAtTheLastEligibleCard() {
        let items = (0..<1_500).map(title)
        for limit in [10, 18] {
            var inspected = 0
            let preview = BrowseRowItems.preview(items, limit: limit) { _ in
                inspected += 1
                return inspected.isMultiple(of: 2)
            }
            #expect(inspected == limit * 2)
            let expectedIDs: [String] = (0..<limit).map { index in String(index * 2 + 1) }
            let actualIDs = preview.map(\.id)
            #expect(actualIDs == expectedIDs)
        }
        let empty = BrowseRowItems.preview(items, limit: 0) { _ in
            Issue.record("A zero-length shelf should not inspect any item")
            return true
        }
        #expect(empty.isEmpty)
    }

    @Test func realReleaseFilterKeepsOriginalOrderAndUnknownDates() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var preferences = HomePreferences()
        preferences.hideUnreleased = true
        let items = [
            MediaItem(id: "future", type: .movie, name: "Future", year: 2100),
            title(1), MediaItem(id: "past", type: .movie, name: "Past", year: 2017), title(2)
        ]
        let preview = BrowseRowItems.preview(items, limit: 10) { preferences.permits($0, now: now) }
        #expect(preview.map(\.id) == ["1", "past", "2"])
        #expect(BrowseRowItems.preview(items, limit: 18) { _ in false }.isEmpty)
    }

    @Test func geometryChangesOnlyAtEdgesAndPaddingThreshold() {
        func viewport(_ x: CGFloat, width: CGFloat = 1_204) -> BrowseRowViewport {
            BrowseRowViewport(offset: x, width: width, contentWidth: 2_000)
        }
        #expect(viewport(-24) == viewport(1))
        #expect(!viewport(1).leading)
        #expect(viewport(2).leading)
        #expect(viewport(2) == viewport(430))
        #expect(viewport(794).trailing)
        #expect(!viewport(795).trailing)
        #expect(viewport(795) == viewport(880))
        #expect(viewport(10, width: 1_203).trailingPadding == 32)
        #expect(viewport(10).trailingPadding == 48)
        let short = BrowseRowViewport(offset: 0, width: 900, contentWidth: 600)
        #expect(!short.leading && !short.trailing)
    }

    @Test func keyboardMovesKeepTheirColumnAndStopAtRealBounds() {
        #expect(BrowseRowItems.target(from: 3, by: -1, count: 6) == 2)
        #expect(BrowseRowItems.target(from: 3, by: 1, count: 6) == 4)
        #expect(BrowseRowItems.target(from: 5, by: 7, count: 13) == 12)
        #expect(BrowseRowItems.target(from: 12, by: -7, count: 13) == 5)
        #expect(BrowseRowItems.target(from: 6, by: 7, count: 13) == nil)
        #expect(BrowseRowItems.target(from: 0, by: -1, count: 6) == nil)
        #expect(BrowseRowItems.target(from: 5, by: 1, count: 6) == nil)
        #expect(BrowseRowItems.target(from: 0, by: 1, count: 0) == nil)
        #expect(BrowseRowItems.target(from: 12, by: -7, count: 10) == nil)
    }

    @Test func hiddenSourcesDoNotRequestOrClearAndVisibleSourcesUseTheirFullIdentity() throws {
        let movie = AddonCatalog(type: "movie", id: "top")
        var source = addon([movie])
        let section = try #require(HomeCatalogSection.sections(addons: [source]).first)
        #expect(BrowseRowRequest(visible: false, section: section) == .hidden)
        #expect(BrowseRowRequest(visible: false, section: nil) == .hidden)
        #expect(BrowseRowRequest(visible: true, section: nil) == .removed)
        #expect(BrowseRowRequest(visible: true, section: section) == .catalog(section.requestIdentity))
        source.manifestURL = "https://other.invalid/manifest.json"
        source.manifest?.catalogs = [AddonCatalog(type: "series", id: "top"),
            AddonCatalog(type: "movie", id: "top", extra: [CatalogExtra(name: "skip")])]
        let fresh = try #require(section.current(in: [addon([movie]), source]))
        #expect(fresh.catalog.type == "movie")
        #expect(fresh.supportsSkip)
        #expect(fresh.addon.manifestURL == source.manifestURL)
        #expect(BrowseRowRequest(visible: true, section: fresh) != .catalog(section.requestIdentity))
    }

    @Test func removedDisabledAndUndiscoverableSourcesAreRejected() throws {
        let catalog = AddonCatalog(type: "movie", id: "top")
        var source = addon([catalog])
        let section = try #require(HomeCatalogSection.sections(addons: [source]).first)
        #expect(section.current(in: [addon([catalog])]) == nil)
        source.enabled = false
        #expect(section.current(in: [source]) == nil)
        source.enabled = true
        source.catalogsEnabled = ["series/top"]
        #expect(section.current(in: [source]) == nil)
        source.catalogsEnabled = nil
        source.manifest?.catalogs = [AddonCatalog(type: "movie", id: "top",
                                                  extra: [CatalogExtra(name: "lastVideosIds", isRequired: true)])]
        #expect(section.current(in: [source]) == nil)
    }

    @Test func topAndBottomBounceDoNotChangeTheRestoredOffset() {
        func offset(_ y: CGFloat, height: CGFloat = 1_600) -> CGFloat {
            BrowseRowScrollMemory.offset(y, top: 30, bottom: 16, height: height, viewport: 900)
        }
        #expect(offset(-60) == 0)
        #expect(offset(-30) == 0)
        #expect(offset(350.5) == 380.5)
        #expect(offset(716) == 746)
        #expect(offset(800) == 746)
        #expect(offset(15, height: 600) == 0)
    }

    @Test @MainActor func interruptedScrollRestoresOnceWithoutReloadingOrPublishingOffsets() async throws {
        let source = addon([AddonCatalog(type: "movie", id: "top", extra: [CatalogExtra(name: "skip")])])
        let section = try #require(HomeCatalogSection.sections(addons: [source]).first)
        var offsets = [Int]()
        let loader = CatalogGridLoader { _, skip in
            offsets.append(skip)
            return [title(skip)]
        }
        let memory = BrowseRowScrollMemory()
        await loader.loadFirst(section: section)
        await loader.loadMore(section: section)
        loader.scrollOffset = 512
        memory.observe(0)
        #expect(memory.restore(from: loader) == 512)
        memory.observe(685.25)
        memory.observe(.infinity)
        #expect(loader.scrollOffset == 512)
        #expect(memory.restore(from: loader) == nil)
        memory.save(to: loader)
        await loader.loadFirst(section: section)
        #expect(memory.restore(from: loader) == 685.25)
        memory.observe(-24)
        memory.save(to: loader)
        #expect(loader.scrollOffset == 0)
        #expect(offsets == [0, 1])
    }
}
