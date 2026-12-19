import XCTest
@testable import Fastio

@MainActor
final class TMDBEntityCatalogTests: XCTestCase {
    let entity = MetaCompany(id: 42, name: "Studio", logoPath: nil, country: "US")

    func testCompanyFiltersAndSortMatchMovieAndSeriesQueries() throws {
        let catalog = TMDBEntityCatalog(entity: entity, kind: .company)
        let movie = try CollectionSourceResolver.tmdbPlan(catalog.source(series: false, sort: .topRated, country: "JP"), page: 2)
        XCTAssertEqual(movie.path, "discover/movie")
        XCTAssertEqual(movie.query["with_companies"], "42")
        XCTAssertEqual(movie.query["with_origin_country"], "JP")
        XCTAssertEqual(movie.query["vote_count.gte"], "200")
        XCTAssertEqual(movie.query["sort_by"], "vote_average.desc")
        XCTAssertEqual(movie.query["page"], "2")
        let series = try CollectionSourceResolver.tmdbPlan(catalog.source(series: true, sort: .recent, country: ""), page: 1)
        XCTAssertEqual(series.path, "discover/tv")
        XCTAssertEqual(series.query["sort_by"], "first_air_date.desc")
        XCTAssertNil(series.query["with_origin_country"])
    }

    func testNetworkAlwaysLoadsTelevision() throws {
        let catalog = TMDBEntityCatalog(entity: entity, kind: .network)
        let plan = try CollectionSourceResolver.tmdbPlan(catalog.source(series: false, sort: .popular, country: ""), page: 1)
        XCTAssertEqual(plan.path, "discover/tv")
        XCTAssertEqual(plan.query["with_networks"], "42")
        XCTAssertNil(plan.query["with_companies"])
    }

    func testPageFailureKeepsVisibleItemsAndRetriesSamePage() async {
        let source = TMDBEntityCatalog(entity: entity, kind: .company).source(series: false, sort: .popular, country: "")
        let first = MediaItem(id: "tmdb:1", type: .movie, name: "First")
        let second = MediaItem(id: "tmdb:2", type: .movie, name: "Second")
        var pages: [Int] = []
        let loader = CollectionSourceLoader { selected, page in
            XCTAssertEqual(selected, source)
            pages.append(page)
            if pages.count == 2 { throw URLError(.timedOut) }
            return page == 0 ? .init(items: [first], next: 2) : .init(items: [first, second], next: nil)
        }
        await loader.load(source)
        await loader.load(source)
        XCTAssertEqual(loader.items, [first])
        XCTAssertNotNil(loader.error)
        await loader.load(source)
        XCTAssertEqual(pages, [0, 2, 2])
        XCTAssertEqual(loader.items, [first, second])
        XCTAssertNil(loader.error)
        XCTAssertFalse(loader.hasMore)
    }
}
