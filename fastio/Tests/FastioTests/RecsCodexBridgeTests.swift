import FastioRecs
import Foundation
import XCTest
@testable import FastioRecsBridge

final class RecsCodexBridgeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_768_478_400)
    private let poster = "https://image.tmdb.org/t/p/w342/poster.jpg"
    private let still = "https://image.tmdb.org/t/p/w780/still.jpg"
    private let backdrop = "https://image.tmdb.org/t/p/w1280/backdrop.jpg"
    private let logo = "https://image.tmdb.org/t/p/w300/title.png"
    private let subject = "file:///art/subject.png"

    private func title(_ kind: TitleID.Kind, anime: Bool = false) -> Title {
        var title = Title(id: TitleID(kind, 11), name: "Fixture", language: anime ? "ja" : "en")
        title.anime = anime
        title.poster = "/poster.jpg"
        title.backdrop = "/backdrop.jpg"
        return title
    }

    private func cache(_ available: Set<String>, transparent: Set<String> = []) -> RecsArtworkCache {
        RecsArtworkCache { key, check in
            available.contains(key) && (check != .transparentSubject || transparent.contains(key))
        }
    }

    func testOldWireDocumentsAndInitializersStillWork() throws {
        let old = Data("""
        {"version":2,"rows":[],"hero":{"id":{"kind":"movie","tmdb":11},"name":"Fixture",
         "poster":"\(poster)","backdrop":"\(backdrop)","lane":"love","propensity":0.75}}
        """.utf8)
        let page = try JSONDecoder().decode(RecsPage.self, from: old)
        let card = RecsPage.Card(id: TitleID(.movie, 11), name: "Fixture", poster: poster, backdrop: backdrop,
                                 lane: .love, propensity: 0.75)
        XCTAssertEqual(page, RecsPage(hero: card, rows: [], spotlight: nil))
        XCTAssertEqual(cache([poster, backdrop]).prepare(page, now: now), page)
        XCTAssertNil(page.hero?.template)
        XCTAssertNil(page.hero?.episodeRelease)
        XCTAssertNil(page.premium)
        let config = Data("""
        {"root":"file:///fixture/","imageDirectory":"file:///fixture/images","history":"file:///fixture/events",
         "credential":"","profile":"p","nightly":false}
        """.utf8)
        let work = try JSONDecoder().decode(RecsWork.self, from: config)
        XCTAssertNil(work.spotlightMetadata)
    }

    func testAvailabilityRoundTripAndIDResolutionPreserveBothFlagsAndObservationTime() throws {
        let media = RecsMedia(id: "imdb:tt0000011", kind: .movie)
        let positive = RecsRecord.availability(media: media, profile: "p", cached: true, premium: true, at: now)
        let gone = RecsRecord.availability(media: media, profile: "p", cached: false, premium: false, at: now)
        let data = try JSONEncoder().encode([positive, gone])
        let events = try JSONDecoder().decode([RecsRecord].self, from: data).map { $0.resolved(to: 11) }
        XCTAssertEqual(events.map(\.title), [TitleID(.movie, 11), TitleID(.movie, 11)])
        XCTAssertEqual(events.map(\.cached), [true, false])
        XCTAssertEqual(events.map(\.premium), [true, false])
        XCTAssertNotEqual(events[0].key, events[1].key)
        XCTAssertTrue(events.allSatisfy { $0.date == now && $0.profile == "p" && $0.source == .app })
        XCTAssertTrue(events.allSatisfy { $0.signal == .availability && $0.text == nil && $0.tags == nil })
    }

    func testTransparentSubjectNeedsBothClearAndVisiblePixels() {
        let opaque = [UInt8](repeating: 255, count: 400)
        let empty = [UInt8](repeating: 0, count: 400)
        XCTAssertFalse(RecsArtworkCache.hasSubjectAlpha(opaque))
        XCTAssertFalse(RecsArtworkCache.hasSubjectAlpha(empty))
        XCTAssertFalse(RecsArtworkCache.hasSubjectAlpha([UInt8](repeating: 128, count: 400)))
        XCTAssertFalse(RecsArtworkCache.hasSubjectAlpha(Array(opaque.prefix(4)) + empty))
        XCTAssertTrue(RecsArtworkCache.hasSubjectAlpha(opaque + empty))
    }

    func testAnimeUsesOnlyItsOwnVerifiedCutoutAndFallsBackToTypeAfterEviction() throws {
        let anime = title(.tv, anime: true)
        let selection = Page.Spotlight(template: "anime-of-the-week", title: anime.id, subject: anime.name)
        let metadata = RecsSpotlightMetadata(id: anime.id, logo: logo, cutout: subject)
        let bytes: Set<String> = [poster, backdrop, logo, subject]
        let available = cache(bytes, transparent: [subject])
        let card = try XCTUnwrap(available.spotlight(selection, title: anime, metadata: metadata,
                                                    lane: .love, propensity: 0.65, era: .current, now: now))
        XCTAssertEqual(card.spotlightStyle, .animeBreakout)
        XCTAssertEqual(card.template, "anime-of-the-week")
        XCTAssertEqual(card.cutout, subject)
        XCTAssertEqual(card.logo, logo)
        XCTAssertEqual(card.backdrop, backdrop, "use the existing 1280 key if 780 is absent")
        XCTAssertEqual(card.era, .current)
        let page = RecsPage(hero: nil, rows: [], spotlight: card)
        let roundTrip = try JSONDecoder().decode(RecsPage.self, from: JSONEncoder().encode(page))
        XCTAssertEqual(available.prepare(roundTrip, now: now), page)
        let evicted = cache([poster, backdrop]).prepare(roundTrip, now: now)?.spotlight
        XCTAssertEqual(evicted?.spotlightStyle, .animeTypeTitle)
        XCTAssertNil(evicted?.cutout)
        XCTAssertNil(evicted?.logo)
        XCTAssertEqual(evicted?.propensity, 0.65)
        XCTAssertEqual(evicted?.lane, .love)
        XCTAssertEqual(cache(bytes).spotlight(selection, title: anime, metadata: metadata)?.spotlightStyle, .animeTypeTitle)
        let wrong = RecsSpotlightMetadata(id: TitleID(.movie, 11), logo: logo, cutout: subject)
        XCTAssertEqual(available.spotlight(selection, title: anime, metadata: wrong)?.spotlightStyle, .animeTypeTitle)
        XCTAssertNil(available.spotlight(selection, title: title(.tv), metadata: metadata))
        XCTAssertNil(available.spotlight(selection, title: anime, metadata: metadata, era: .nostalgia))
        XCTAssertNil(cache([poster, logo, subject]).prepare(roundTrip, now: now))
    }

    func testFilmRequiresDistinctTitleArtAndRejectsPeoplePlainAndMismatchedTemplates() throws {
        var movie = title(.movie)
        movie.logo = "/title.png"
        let available = cache([poster, backdrop, logo, "https://image.tmdb.org/t/p/w300/backdrop.jpg"])
        for template in ["film-title-art", "big-screen-night", "new-in-language", "coming-soon"] {
            let selection = Page.Spotlight(template: template, title: movie.id, subject: movie.name)
            let card = try XCTUnwrap(available.spotlight(selection, title: movie))
            XCTAssertEqual(card.spotlightStyle, .filmTitleArt)
            XCTAssertEqual(card.logo, logo)
            XCTAssertEqual(card.template, template)
            XCTAssertNil(cache([poster, backdrop]).prepare(RecsPage(hero: nil, rows: [], spotlight: card), now: now))
        }
        for template in ["from-person", "fallback", "anime-of-the-week", "new-episode", "unknown"] {
            let selection = Page.Spotlight(template: template, title: movie.id, subject: movie.name)
            XCTAssertNil(available.spotlight(selection, title: movie))
        }
        let selected = Page.Spotlight(template: "film-title-art", title: movie.id, subject: movie.name)
        movie.logo = "/backdrop.jpg"
        XCTAssertNil(available.spotlight(selected, title: movie), "a smaller backdrop is not a logo")
        movie.logo = nil
        let collision = RecsSpotlightMetadata(id: TitleID(.tv, 11), logo: logo)
        XCTAssertNil(available.spotlight(selected, title: movie, metadata: collision))
        let unsafe = RecsSpotlightMetadata(id: movie.id, logo: logo + "?private=value")
        XCTAssertNil(cache([poster, backdrop, logo + "?private=value"]).spotlight(selected, title: movie, metadata: unsafe))
    }

    func testNewEpisodeKeepsRealIdentifiersStillAndAirDateButExpiresOnReload() throws {
        let show = title(.tv)
        let released = now.addingTimeInterval(-86_400)
        let episode = SpotlightEpisode(season: 3, episode: 8, released: released, id: "tt003:3:8", still: "/still.jpg")
        let selection = Page.Spotlight(template: "new-episode", title: show.id, subject: show.name, episode: episode)
        let metadata = RecsSpotlightMetadata(id: show.id, logo: logo, episodes: [episode])
        let config = RecsWork(root: URL(fileURLWithPath: "/fixture"), imageDirectory: URL(fileURLWithPath: "/fixture/images"),
                              profile: "p", history: URL(fileURLWithPath: "/fixture/history"), letterboxd: nil,
                              credential: "", nightly: false, spotlightMetadata: [metadata])
        let decoded = try JSONDecoder().decode(RecsWork.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.spotlightMetadata?.first?.episodes, [episode])
        let available = cache([poster, backdrop, logo, still])
        let card = try XCTUnwrap(available.spotlight(selection, title: show, metadata: decoded.spotlightMetadata?.first, now: now))
        XCTAssertEqual(card.spotlightStyle, .newEpisode)
        XCTAssertEqual(card.season, 3)
        XCTAssertEqual(card.episode, 8)
        XCTAssertEqual(card.episodeID, "tt003:3:8")
        XCTAssertEqual(card.episodeRelease, released)
        XCTAssertEqual(card.backdrop, still)
        let page = RecsPage(hero: nil, rows: [], spotlight: card)
        let decodedPage = try JSONDecoder().decode(RecsPage.self, from: JSONEncoder().encode(page))
        XCTAssertEqual(available.prepare(decodedPage, now: now), page)
        XCTAssertNil(available.prepare(decodedPage, now: now.addingTimeInterval(14 * 86_400)))
        XCTAssertNil(available.prepare(decodedPage, now: released.addingTimeInterval(-1)))
        XCTAssertNil(available.spotlight(selection, title: title(.movie), now: now))
        let noStill = cache([poster, backdrop]).spotlight(selection, title: show, now: now)
        XCTAssertEqual(noStill?.backdrop, backdrop)
        XCTAssertEqual(noStill?.episodeID, episode.id)
    }

    func testPremiumIsIndependentOfRailsAndExpiredCardsAreRemoved() throws {
        let available = cache([poster, backdrop])
        let film = title(.movie)
        let selected = RecsPage.Card(id: film.id, name: film.name, poster: poster, backdrop: backdrop,
                                     template: "premium-home", premiumUntil: now.addingTimeInterval(3600))
        let page = RecsPage(hero: nil, rows: [], spotlight: nil, premium: selected)
        XCTAssertFalse(page.isEmpty)
        let decoded = try JSONDecoder().decode(RecsPage.self, from: JSONEncoder().encode(page))
        XCTAssertEqual(available.prepare(decoded, now: now), page)
        XCTAssertNil(available.prepare(decoded, now: now.addingTimeInterval(3600)))
        XCTAssertNil(cache([]).prepare(decoded, now: now))
        XCTAssertNil(selected.spotlightStyle)
    }

    func testPreparedEraCardsKeepTheExistingShelfMinimums() throws {
        let available = cache([poster])
        let cards = try (1...20).map { id -> RecsPage.Card in
            var film = Title(id: TitleID(.movie, id), name: "Film \(id)")
            film.poster = "/poster.jpg"
            return try XCTUnwrap(available.eraCard(film, era: .current, lane: .love, propensity: 0.6))
        }
        let rows = [
            RecsPage.Row(id: "0:top", label: "Top picks", cards: Array(cards.prefix(19))),
            RecsPage.Row(id: "1:nostalgia", label: "Nostalgia", cards: Array(cards.prefix(9))),
            RecsPage.Row(id: "2:current-era", label: "Right now", cards: Array(cards.suffix(10)))
        ]
        let prepared = try XCTUnwrap(available.prepare(RecsPage(hero: nil, rows: rows, spotlight: nil), now: now))
        XCTAssertEqual(prepared.rows, [rows[2]])
        XCTAssertTrue(prepared.rows[0].cards.allSatisfy { $0.era == .current && $0.propensity == 0.6 })
    }
}
