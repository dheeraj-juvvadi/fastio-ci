import XCTest
@testable import Fastio

final class HomeCatalogSectionTests: XCTestCase {
    private func addon(_ catalogs: [AddonCatalog]) -> InstalledAddon {
        InstalledAddon(
            name: "Cinemeta",
            manifestURL: "https://example.invalid/manifest.json",
            manifest: AddonManifest(id: "cinemeta", name: "Cinemeta",
                                    types: ["movie", "series"], resources: [], catalogs: catalogs)
        )
    }

    private func section(_ key: String, catalogID: String = "top") -> HomeCatalogSection {
        let catalog = AddonCatalog(type: "movie", id: catalogID, name: "X")
        return HomeCatalogSection(id: key, title: key, addon: addon([catalog]), catalog: catalog)
    }

    func testShelfTitleJoinsNameAndTypeInSentenceCase() {
        XCTAssertEqual(homeShelfTitle(name: "Popular", type: "movie"), "Popular movies.")
        XCTAssertEqual(homeShelfTitle(name: "Popular", type: "series"), "Popular series.")
        XCTAssertEqual(homeShelfTitle(name: "New", type: "movie"), "New movies.")
        XCTAssertEqual(homeShelfTitle(name: "Featured", type: "series"), "Featured series.")
        XCTAssertEqual(homeShelfTitle(name: "IMDb Rating", type: "movie"), "IMDb Rating movies.")
        XCTAssertEqual(homeShelfTitle(name: "New movies", type: "movie"), "New movies.")
    }

    func testSectionsDropCatalogsWithUnsatisfiableRequiredExtra() {
        let popular = AddonCatalog(type: "movie", id: "top", name: "Popular")
        let lastVideos = AddonCatalog(type: "movie", id: "last-videos", name: "Last videos",
                                      extra: [CatalogExtra(name: "lastVideosIds", isRequired: true)])
        let calendar = AddonCatalog(type: "series", id: "calendar-videos", name: "Calendar videos",
                                    extra: [CatalogExtra(name: "calendarVideosIds", isRequired: true)])

        let sections = HomeCatalogSection.sections(addons: [addon([popular, lastVideos, calendar])])

        XCTAssertEqual(sections.map(\.catalog.id), ["top"])
    }

    func testMovieAndSeriesCatalogsGetDistinctTitles() {
        let movie = AddonCatalog(type: "movie", id: "top", name: "Popular")
        let series = AddonCatalog(type: "series", id: "top", name: "Popular")
        let sections = HomeCatalogSection.sections(addons: [addon([movie, series])])
        XCTAssertEqual(sections.map(\.title), ["Popular movies.", "Popular series."])
    }

    func testHeroOnlyReturnsMarkedShelvesNotEveryUnsavedSection() {
        let all = [section("a"), section("b"), section("c")]
        let prefs = HomePreferences(shelves: [
            HomeShelfPreference(id: "a", hero: true),
            HomeShelfPreference(id: "b", hero: false)
        ])
        XCTAssertEqual(prefs.ordered(all, heroOnly: true).map(\.id), ["a"])
    }

    func testHeroOnlyFallsBackToTwoHighestRanked() {
        let all = [section("z", catalogID: "year"),
                   section("a", catalogID: "top"),
                   section("f", catalogID: "featured")]
        XCTAssertEqual(HomePreferences().ordered(all, heroOnly: true).map(\.catalog.id),
                       ["featured", "top"])
    }

    private let cinemetaCatalogs = [
        AddonCatalog(type: "movie", id: "top", name: "Popular"),
        AddonCatalog(type: "movie", id: "imdbRating", name: "Featured"),
        AddonCatalog(type: "movie", id: "year", name: "New"),
        AddonCatalog(type: "movie", id: "last-videos", name: "Last videos",
                     extra: [CatalogExtra(name: "lastVideosIds", isRequired: true)]),
        AddonCatalog(type: "movie", id: "calendar-videos", name: "Calendar videos",
                     extra: [CatalogExtra(name: "calendarVideosIds", isRequired: true)]),
        AddonCatalog(type: "series", id: "top", name: "Popular"),
        AddonCatalog(type: "series", id: "imdbRating", name: "Featured"),
        AddonCatalog(type: "series", id: "year", name: "New")
    ]

    func testCinemetaManifestYieldsExactlyOneTop10Shelf() throws {
        let sections = HomeCatalogSection.sections(addons: [addon(cinemetaCatalogs)])
        let topID = try XCTUnwrap(HomeCatalogSection.top10ID(among: sections))

        XCTAssertEqual(sections.filter { $0.id == topID }.count, 1)
        let shelf = sections.first { $0.id == topID }
        XCTAssertEqual(shelf?.catalog.id, "top")
        XCTAssertEqual(shelf?.catalog.type, "movie")
    }

    func testTrendingCatalogWinsTheTop10Slot() throws {
        let catalogs = [
            AddonCatalog(type: "movie", id: "top", name: "Popular"),
            AddonCatalog(type: "series", id: "trending", name: "Trending")
        ]
        let sections = HomeCatalogSection.sections(addons: [addon(catalogs)])
        let topID = try XCTUnwrap(HomeCatalogSection.top10ID(among: sections))
        XCTAssertEqual(sections.first { $0.id == topID }?.catalog.id, "trending")
    }
}
