import FastioRecs
import FastioRecsBridge
import Foundation
import XCTest
@testable import Fastio

final class ForYouSpotlightTests: XCTestCase {
    private let cache = ForYouSpotlightCache(settings: EnrichmentSettings(tmdbLanguage: "fr-FR", tmdbModules: [.artwork]))
    private let poster = "https://image.tmdb.org/t/p/w500/poster.jpg"
    private let backdrop = "https://image.tmdb.org/t/p/w780/backdrop.jpg"
    private let logo = "https://image.tmdb.org/t/p/w300/title.png"
    private let still = "https://image.tmdb.org/t/p/w780/still.jpg"

    func testMovieAndSeriesWithTheSameNumberStaySeparateAndMergeOnlyExactMatches() async throws {
        let now = try Date("2026-04-15T12:00:00Z", strategy: .iso8601)
        let episode = Video(id: "tt0000007:2:1", released: "2026-04-15T10:45:23.500Z", thumbnail: still)
        let show = MediaItem(id: "tt0000007", type: .series, name: "Show", poster: poster, videos: [episode])
        let film = LibraryItem(id: "tmdb:7", type: "movie", name: "Film", poster: poster, logo: logo)
        let extra = LibraryItem(id: "tmdb:7", type: "movie", name: "Duplicate", banner: backdrop)
        let input = ForYouSpotlight(series: [show.id: show], library: [film, extra], recent: [], page: nil)
        let cached = Data(#"{"id":7,"seasons":[{"season_number":1,"episode_count":9}]}"#.utf8)
        let facts = await input.metadata(resolved: ["tv:tt0000007": 7], cache: cache, now: now) { key in
            key.hasPrefix("tmdb:v1:tv/7?") ? cached : nil
        }
        XCTAssertEqual(facts.count, 2)
        let movie = try XCTUnwrap(facts.first { $0.id == TitleID(.movie, 7) })
        XCTAssertEqual(movie.logo, logo)
        XCTAssertEqual(movie.backdrop, backdrop)
        XCTAssertTrue(movie.episodes.isEmpty)
        let series = try XCTUnwrap(facts.first { $0.id == TitleID(.tv, 7) })
        XCTAssertEqual(series.poster, poster)
        XCTAssertNil(series.logo)
        XCTAssertNil(series.cutout)
        let next = try XCTUnwrap(series.episodes.first)
        XCTAssertEqual(next.id, episode.id)
        XCTAssertEqual(next.still, still)
        XCTAssertEqual(next.previousSeasonCount, 9)
        XCTAssertEqual(next.released, now.addingTimeInterval(-4_476.5))
    }

    func testNoFuzzyIdentityOrGuessedSeasonCountAndOnlyAiredUnambiguousEpisodes() async throws {
        let now = try Date("2026-04-15T12:00:00Z", strategy: .iso8601)
        let videos = [
            Video(id: "tmdb:7:1:4", released: "2025-03-31"),
            Video(id: "tmdb:7:2:1", released: "2026-04-15", thumbnail: still),
            Video(id: "tmdb:7:2:2", released: "2026-04-15T12:00:00.001Z"),
            Video(id: "tmdb:7:2:3", released: "2026"),
            Video(id: "tmdb:7:2:4", released: "2026-04-15Tinvalid"),
            Video(id: "tmdb:7:0:9", released: "2026-04-12"),
            Video(id: "tmdb:7:2:6", released: "2026-04-14"),
            Video(id: "tmdb:7:2:6", released: "2026-05-14"),
            Video(id: "tmdb:99:2:7", released: "2026-04-15"),
            Video(id: "tmdb:7:2:9", season: 2, episode: 8, released: "2026-04-15")
        ]
        let item = MediaItem(id: "tmdb:7", type: .series, name: "Same name", videos: videos)
        let unknown = LibraryItem(id: "tt0000007", type: "movie", name: item.name, poster: poster)
        let input = ForYouSpotlight(series: [item.id: item], library: [unknown], recent: [], page: nil)
        let result = await input.metadata(resolved: ["tv:tt0000007": 7], cache: cache, now: now) { _ in nil }
        XCTAssertEqual(result.map(\.id), [TitleID(.tv, 7)])
        let facts = try XCTUnwrap(result.first)
        XCTAssertEqual(facts.episodes.map(\.id), ["tmdb:7:2:1"])
        XCTAssertNil(facts.episodes.first?.previousSeasonCount)
    }

    func testEpisodeRoutingUsesOnlyTheExactMappedProfileAndSeries() {
        let ids = ForYouSpotlightIdentity(["tv:tt0000031": 7, "movie:tt0000031": 9])
        let episode = Video(id: "tt0000031:2:1", released: "2026-04-15", thumbnail: still)
        let card = RecsPage.Card(id: TitleID(.tv, 7), name: "Fixture", poster: poster, backdrop: still,
            template: "new-episode", season: 2, episode: 1, episodeID: episode.id)
        let item = MediaItem(id: "imdb:tt0000031", type: .series, name: "Fixture", videos: [episode])
        let known = [item.id: item]
        XCTAssertEqual(ids.title(item.id, type: .movie), TitleID(.movie, 9))
        XCTAssertEqual(ids.title(item.id, type: .series), card.id)
        XCTAssertNil(ids.title(item.id, type: .channel))
        XCTAssertNil(ids.title("7", type: .series))
        XCTAssertEqual(ids.series(for: card, in: known), item)
        XCTAssertNil(ForYouSpotlightIdentity().series(for: card, in: known))
        let wrongType = MediaItem(id: item.id, type: .movie, name: "Fixture")
        XCTAssertNil(ids.series(for: card, in: [item.id: wrongType]))
        let numeric = RecsPage.Card(id: card.id, name: card.name, poster: poster, backdrop: still,
            template: "new-episode", season: 2, episode: 1, episodeID: "31")
        XCTAssertNil(ids.series(for: numeric, in: known))
    }

    func testPreviousPageUsesTheExistingTMDBKeyAndOnlyItsOwnTitleLogo() async throws {
        let id = TitleID(.movie, 23)
        let hero = RecsPage.Card(id: id, name: "Fixture", poster: poster, backdrop: backdrop)
        let page = RecsPage(hero: hero, rows: [], spotlight: nil)
        let input = ForYouSpotlight(series: [:], library: [], recent: [], page: page)
        let key = "tmdb:v1:movie/23?append_to_response=images&include_image_language=fr,en,null&language=fr-FR"
        XCTAssertEqual(cache.key(for: id), key)
        let bytes = Data("""
        {"id":23,"poster_path":"/poster.jpg","backdrop_path":"/backdrop.jpg",
         "production_companies":[{"logo_path":"/studio.png"}],
         "images":{"logos":[{"iso_639_1":"en","file_path":"/english.png"},
                            {"iso_639_1":"fr","file_path":"/title.png"}]}}
        """.utf8)
        let hit = await input.metadata(resolved: [:], cache: cache) { $0 == key ? bytes : nil }
        let film = try XCTUnwrap(hit.first)
        XCTAssertEqual(film.id, id)
        XCTAssertEqual(film.logo, logo)
        XCTAssertEqual(film.poster, poster)
        XCTAssertEqual(film.backdrop, backdrop)
        XCTAssertNil(film.cutout)
        let mismatch = await input.metadata(resolved: [:], cache: cache) { _ in
            Data(#"{"id":24,"poster_path":"/poster.jpg"}"#.utf8)
        }
        XCTAssertTrue(mismatch.isEmpty)
        let disabled = ForYouSpotlightCache(settings: EnrichmentSettings(tmdbEnabled: false))
        let miss = await input.metadata(resolved: [:], cache: disabled) { _ in
            XCTFail("Disabled enrichment cannot probe the response cache")
            return nil
        }
        XCTAssertTrue(miss.isEmpty)
    }

    func testPublicArtworkAndEpisodeIdentifiersCannotLeakPrivatePaths() async throws {
        let now = try Date("2026-04-15T12:00:00Z", strategy: .iso8601)
        let logo = "https://images.metahub.space/logo/medium/tt0000042/img"
        let episode = Video(id: "tt0000042:3:2", released: "2026-04-15", thumbnail: "https://example.invalid/private/key")
        let item = MediaItem(id: "tt0000042", type: .series, name: "Not forwarded",
            poster: poster + "?key=private", background: "file:///private/still", logo: logo,
            description: "Not forwarded", videos: [episode, Video(id: "https://example.invalid/private:3:3",
                                                                  released: "2026-04-14")])
        let input = ForYouSpotlight(series: [item.id: item], library: [], recent: [], page: nil)
        let facts = await input.metadata(resolved: ["tv:tt0000042": 42], cache: cache, now: now) { _ in nil }
        let result = try XCTUnwrap(facts.first)
        XCTAssertNil(result.poster)
        XCTAssertNil(result.backdrop)
        XCTAssertEqual(result.logo, logo)
        XCTAssertEqual(result.episodes.count, 1)
        XCTAssertNil(result.episodes.first?.still)
        let encoded = String(decoding: try JSONEncoder().encode(facts), as: UTF8.self)
        XCTAssertFalse(encoded.contains("private"))
        XCTAssertFalse(encoded.contains("Not forwarded"))
    }

    func testBoundedDistinctTitlesAndCacheReads() async {
        let films = (1...200).map { LibraryItem(id: "tmdb:\($0)", type: "movie", name: "Fixture", poster: poster) }
        let input = ForYouSpotlight(series: [:], library: films, recent: [], page: nil)
        let reads = ReadCount()
        let facts = await input.metadata(resolved: [:], cache: cache) { _ in
            await reads.increment()
            return nil
        }
        let count = await reads.value
        XCTAssertEqual(count, ForYouSpotlight.lookupLimit)
        XCTAssertEqual(facts.count, ForYouSpotlight.titleLimit)
        XCTAssertEqual(Set(facts.map(\.id)).count, facts.count)
        let large = Data(repeating: 32, count: 1_024 * 1_024 + 1)
        let oversized = ReadCount()
        let fallback = await input.metadata(resolved: [:], cache: cache) { _ in
            await oversized.increment()
            return large
        }
        let attempts = await oversized.value
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(fallback.map(\.id), facts.map(\.id))
    }

    private actor ReadCount {
        var value = 0
        func increment() { value += 1 }
    }

    func testProfileMappingIsIsolatedAndOversizedFilesAreIgnored() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let owner = UUID()
        let folder = root.appendingPathComponent(owner.uuidString.lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = folder.appendingPathComponent("ids.json")
        let ids = ["movie:tt0000011": 11, "tv:tt0000011": 71]
        try JSONEncoder().encode(ids).write(to: file)
        XCTAssertEqual(ForYouSpotlightCache.identities(in: root, profile: owner), ids)
        XCTAssertTrue(ForYouSpotlightCache.identities(in: root, profile: UUID()).isEmpty)
        try (JSONEncoder().encode(ids) + Data(repeating: 32, count: 512 * 1_024)).write(to: file)
        XCTAssertTrue(ForYouSpotlightCache.identities(in: root, profile: owner).isEmpty)
    }

    func testPreparedPageKeepsCurrentNostalgiaEpisodeAndExpiringPremiumFields() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pixel = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBADs="))
        for art in [poster, backdrop, logo, still] {
            try pixel.write(to: root.appendingPathComponent(RecsPage.artworkCacheKey(art)))
        }
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        func row(_ number: Int, _ template: String, _ era: TastePeriod) -> RecsPage.Row {
            let cards = (1...10).map { index in
                RecsPage.Card(id: TitleID(.movie, number * 100 + index), name: "Film", poster: poster,
                              backdrop: nil, lane: .love, propensity: 0.7, era: era)
            }
            return RecsPage.Row(id: "\(number):\(template)", label: template, cards: cards)
        }
        let spotlight = RecsPage.Card(id: TitleID(.tv, 7), name: "Series", poster: poster, backdrop: still,
            template: "new-episode", logo: logo, season: 2, episode: 3, episodeID: "tmdb:7:2:3", episodeRelease: now)
        let premium = RecsPage.Card(id: TitleID(.movie, 7), name: "Film", poster: poster, backdrop: backdrop,
            template: "premium-home", premiumUntil: now.addingTimeInterval(60))
        let rows = [row(1, "current-era", .current), row(2, "nostalgia", .nostalgia)]
        let page = RecsPage(hero: nil, rows: rows, spotlight: spotlight, premium: premium)
        XCTAssertEqual(page.cached(in: root, now: now), page)
        let expired = try XCTUnwrap(page.cached(in: root, now: now.addingTimeInterval(60)))
        XCTAssertNil(expired.premium)
        XCTAssertEqual(expired.rows, rows)
        XCTAssertEqual(expired.spotlight, spotlight)
    }
}
