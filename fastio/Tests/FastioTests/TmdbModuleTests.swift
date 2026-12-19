import Foundation
import XCTest
@testable import Fastio

final class TmdbModuleTests: XCTestCase {
    func testOldSettingsAndEmptySelectionRoundTrip() throws {
        let old = try JSONDecoder().decode(EnrichmentSettings.self, from: Data(#"{"tmdbAPIKey":"local-key"}"#.utf8))
        XCTAssertEqual(old.tmdbModules, Set(TmdbModule.allCases))
        var edited = old
        edited.tmdbModules = []
        let decoded = try JSONDecoder().decode(EnrichmentSettings.self, from: JSONEncoder().encode(edited))
        XCTAssertEqual(decoded.tmdbModules, [])
        XCTAssertEqual(decoded.tmdbAPIKey, "local-key")
    }

    func testDisabledModulesCreateNoOptionalRequests() async throws {
        let client = TmdbClient(settings: EnrichmentSettings(tmdbAPIKey: "fixture", tmdbModules: []))
        XCTAssertTrue(client.enrichmentQuery(kind: "movie").isEmpty)
        let result = try await client.enrichment(imdbID: nil, tmdbID: nil, mediaType: .movie)
        XCTAssertFalse(result.hasAnyContent)
        let item = MediaItem(id: "unknown", type: .movie, name: "Title")
        let banner = try await client.bannerTrailerKey(for: item)
        XCTAssertNil(banner)
        let episodes = try await client.episodeMetadata(seriesID: 1, season: 1)
        XCTAssertTrue(episodes.isEmpty)
    }

    func testSeasonOnlySettingsDoNotFetchMovieDataOrUnneededSeriesDetails() async throws {
        let client = TmdbClient(settings: EnrichmentSettings(tmdbAPIKey: "fixture", tmdbModules: [.episodes]))
        let movie = try await client.enrichment(imdbID: nil, tmdbID: nil, mediaType: .movie)
        XCTAssertFalse(movie.hasAnyContent)
        let series = try await client.enrichment(imdbID: nil, tmdbID: 10, mediaType: .series)
        XCTAssertEqual(series.tmdbID, 10)
        XCTAssertFalse(series.hasAnyContent)
    }

    func testCollectionRequestRunsOnlyWhenModuleIsEnabled() async throws {
        let previousCache = ResponseCache.diskDirectoryOverride
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        ResponseCache.diskDirectoryOverride = temp
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let previousSession = HTTP.sessionOverride
        HTTP.sessionOverride = URLSession(configuration: config)
        StubURLProtocol.install { request in
            let json = request.url?.path.contains("/collection/") == true
                ? #"{"id":9,"name":"Movie collection"}"#
                : #"{"id":99,"title":"Movie","belongs_to_collection":{"id":9}}"#
            return .init(body: Data(json.utf8))
        }
        defer {
            StubURLProtocol.uninstall()
            HTTP.sessionOverride = previousSession
            ResponseCache.diskDirectoryOverride = previousCache
            try? FileManager.default.removeItem(at: temp)
        }
        let id = Int.random(in: 900_000_000...999_999_999)
        var settings = EnrichmentSettings(tmdbAPIKey: "fixture", tmdbModules: [.basicInfo])
        let basic = try await TmdbClient(settings: settings).enrichment(imdbID: nil, tmdbID: id, mediaType: .movie, forceRefresh: true)
        XCTAssertNil(basic.collection)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        settings.tmdbModules = [.collections]
        let withCollection = try await TmdbClient(settings: settings).enrichment(imdbID: nil, tmdbID: id, mediaType: .movie, forceRefresh: true)
        XCTAssertEqual(withCollection.collection?.name, "Movie collection")
        XCTAssertEqual(StubURLProtocol.requests.compactMap { $0.url?.path }, ["/3/movie/\(id)", "/3/movie/\(id)", "/3/collection/9"])
    }

    func testRequestsFollowModulesAndMediaKind() {
        let client = TmdbClient(settings: EnrichmentSettings(tmdbLanguage: "fr-FR", tmdbModules: [.credits, .details, .artwork]))
        let tv = client.enrichmentQuery(kind: "tv")
        XCTAssertEqual(tv.first?.value, "images,credits,content_ratings,external_ids")
        XCTAssertEqual(tv.last?.value, "fr,en,null")
        let movie = client.enrichmentQuery(kind: "movie")
        XCTAssertEqual(movie.first?.value, "images,credits,release_dates,external_ids")
    }

    func testEachSectionUsesOnlyItsOwnFields() throws {
        let json = #"""
        {"id":12,"title":"Localized","overview":"Summary","status":"Released","poster_path":"/p.jpg","backdrop_path":"/b.jpg",
         "seasons":[{"season_number":2,"poster_path":"/s.jpg"}],"images":{"logos":[{"file_path":"/en.png","iso_639_1":"en"},{"file_path":"/fr.png","iso_639_1":"fr"}]},
         "genres":[{"name":"Drama"}],"credits":{"cast":[{"id":3,"name":"Actor"}]},"videos":{"results":[{"id":"t","key":"video"}]},
         "production_companies":[{"id":1,"name":"Studio"}],"networks":[{"id":2,"name":"Network"}],
         "recommendations":{"results":[{"id":9,"title":"Another"}]}}
        """#
        let details = try JSONDecoder().decode(TMDBDetailsResponse.self, from: Data(json.utf8))
        let collection = try JSONDecoder().decode(TMDBCollectionResponse.self, from: Data(#"{"id":1,"name":"Group"}"#.utf8))
        let base = MediaItem(id: "tt123", type: .series, name: "Addon title", poster: "addon.jpg")
        for module in TmdbModule.allCases {
            let result = TmdbMapping.enrichment(details: details, collection: collection, mediaType: .series,
                                                tmdbID: 12, modules: [module], language: "fr-FR")
            let item = result.applying(to: base)
            XCTAssertEqual(item.name, module == .basicInfo ? "Localized" : base.name)
            XCTAssertEqual(item.id, base.id)
            XCTAssertEqual(item.poster, module == .artwork ? TMDBImage.poster("/p.jpg") : base.poster)
            XCTAssertEqual(item.logo, module == .artwork ? TMDBImage.logo("/fr.png") : nil)
            XCTAssertEqual(result.extra.status != nil, module == .details)
            XCTAssertEqual(!result.cast.isEmpty, module == .credits)
            XCTAssertEqual(!result.trailers.isEmpty, module == .trailers)
            XCTAssertEqual(!result.extra.companies.isEmpty, module == .productions)
            XCTAssertEqual(!result.extra.networks.isEmpty, module == .networks)
            XCTAssertEqual(!result.seasonPosters.isEmpty, module == .seasonPosters)
            XCTAssertEqual(!result.moreLikeThis.isEmpty, module == .recommendations)
            XCTAssertEqual(result.collection != nil, module == .collections)
        }
    }

    func testEpisodeEnrichmentPreservesPlayableIdentityAndReleaseDate() throws {
        let response = try JSONDecoder().decode(TMDBSeasonEpisodes.self, from: Data(#"{"episodes":[{"episode_number":3,"name":"Localized episode","overview":"","still_path":"/still.jpg"}]}"#.utf8))
        let base = Video(id: "tt123:2:3", title: "Addon episode", released: "2030-02-02", overview: "Addon summary")
        let result = try XCTUnwrap(response.episodes.first).applying(to: base)
        XCTAssertEqual(result.id, base.id)
        XCTAssertEqual(result.released, base.released)
        XCTAssertEqual(result.title, "Localized episode")
        XCTAssertEqual(result.overview, "Addon summary")
        XCTAssertEqual(result.thumbnail, TMDBImage.backdrop("/still.jpg"))
    }
}
