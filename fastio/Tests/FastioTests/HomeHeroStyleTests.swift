import FastioRecs
import FastioRecsBridge
import Foundation
import XCTest

@testable import Fastio

/// Home / For You (Wave D): hero style preference, Classic edge fade, Gallery
/// depth, shared selection and progress, and the approved Spotlight treatments.
/// Pure data only: no profile, network, images or app state.
final class HomeHeroStyleTests: XCTestCase {

    // MARK: Hero style preference

    func testNewPreferencesUseClassic() {
        XCTAssertEqual(HomePreferences().heroStyle, .classic)
        XCTAssertNil(HomePreferences().heroStyleName)
    }

    func testOlderProfileWithoutStyleDecodesAsClassic() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(HomePreferences())) as? [String: Any])
        object.removeValue(forKey: "heroStyleName")
        let decoded = try JSONDecoder().decode(HomePreferences.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded.heroStyle, .classic)
    }

    func testUnknownStyleFromNewerBuildKeepsTheRestAndFallsBackToClassic() throws {
        var preferences = HomePreferences()
        preferences.showHero = false
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? [String: Any])
        object["heroStyleName"] = "stage"
        let decoded = try JSONDecoder().decode(HomePreferences.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded.heroStyle, .classic)
        XCTAssertFalse(decoded.showHero, "an unknown style must not cost the rest of the document")
    }

    func testGalleryPersistsAndClassicClearsTheStoredName() throws {
        var preferences = HomePreferences()
        preferences.heroStyle = .gallery
        let decoded = try JSONDecoder().decode(HomePreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(decoded.heroStyle, .gallery)
        var back = decoded
        back.heroStyle = .classic
        XCTAssertNil(back.heroStyleName)
        XCTAssertEqual(back, HomePreferences(), "switching back leaves the document as it was")
    }

    func testStylesAreOnlyClassicAndGallery() {
        XCTAssertEqual(HomeHeroStyle.allCases.map(\.title), ["Classic", "Gallery"])
    }

    // MARK: Shared selection

    @MainActor
    func testSelectionFindsTheRememberedTitleOnlyWhileItIsPresent() {
        let selection = HomeHeroSelection()
        XCTAssertNil(selection.index(in: ["movie/a", "movie/b"]))
        selection.id = "movie/b"
        XCTAssertEqual(selection.index(in: ["movie/a", "movie/b", "series/c"]), 1)
        XCTAssertNil(selection.index(in: ["movie/a"]))
    }

    // MARK: Classic edge

    func testClassicFadeIsGoneExactlyAtTheHeroFrame() throws {
        let stops = HomeHeroFade.stops(height: 603)
        XCTAssertEqual(stops.first, HomeHeroFade.Stop(location: 0, opacity: 1))
        let last = try XCTUnwrap(stops.last)
        XCTAssertEqual(last.location, 1, accuracy: 1e-9)
        XCTAssertEqual(last.opacity, 0, accuracy: 1e-9)
    }

    func testClassicFadeIsSmoothAndKeepsTheTopOpaque() {
        let height = 603.0
        let stops = HomeHeroFade.stops(height: height)
        let start = (HomeHeroFade.overscan + HomeHeroFade.start * height) / (HomeHeroFade.overscan + height)
        for stop in stops where stop.location <= start + 1e-9 {
            XCTAssertEqual(stop.opacity, 1, "the picture is untouched above the fade")
        }
        for (previous, next) in zip(stops, stops.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next.location, previous.location)
            XCTAssertLessThanOrEqual(next.opacity, previous.opacity)
            XCTAssertLessThanOrEqual(previous.opacity - next.opacity, 0.2, "no visible band inside the fade")
        }
    }

    func testClassicFadeHandlesAnEmptyFrame() {
        XCTAssertEqual(HomeHeroFade.stops(height: 0).last?.opacity, 0)
    }

    // MARK: Gallery depth

    func testSelectedCoverIsFlatAndFull() {
        XCTAssertEqual(HomeGalleryDepth.effect(distance: 0), .init(turn: 0, scale: 1, opacity: 1))
    }

    func testSidesTurnTowardTheCentreSymmetrically() {
        let left = HomeGalleryDepth.effect(distance: -1)
        let right = HomeGalleryDepth.effect(distance: 1)
        XCTAssertLessThan(left.turn, 0)
        XCTAssertEqual(left.turn, -right.turn)
        XCTAssertEqual(left.scale, right.scale)
        XCTAssertEqual(right.scale, HomeGalleryDepth.sideScale, accuracy: 1e-9)
        XCTAssertLessThan(right.opacity, 1)
    }

    func testFarCoversStayVisibleAndClamped() {
        for distance in [3.0, 9.0, -40.0] {
            let effect = HomeGalleryDepth.effect(distance: distance)
            XCTAssertGreaterThanOrEqual(effect.scale, HomeGalleryDepth.farScale)
            XCTAssertGreaterThanOrEqual(effect.opacity, HomeGalleryDepth.minOpacity)
            XCTAssertEqual(abs(effect.turn), HomeGalleryDepth.maxTurn, accuracy: 1e-9)
        }
        XCTAssertEqual(HomeGalleryDepth.effect(distance: .nan), HomeGalleryDepth.effect(distance: 0))
    }

    func testReducedMotionDropsTheTurn() {
        XCTAssertEqual(HomeGalleryDepth.effect(distance: 1, reduceMotion: true).turn, 0)
        XCTAssertEqual(HomeGalleryDepth.effect(distance: 1, reduceMotion: true).scale,
                       HomeGalleryDepth.effect(distance: 1).scale)
    }

    func testDepthShrinksSteadilyWithDistance() {
        let scales = stride(from: 0.0, through: 3.0, by: 0.25).map { HomeGalleryDepth.effect(distance: $0).scale }
        for (near, far) in zip(scales, scales.dropFirst()) { XCTAssertLessThanOrEqual(far, near) }
    }

    func testSteppingStopsAtTheEnds() {
        XCTAssertEqual(HomeGalleryDepth.step(from: 0, by: -1, count: 6), 0)
        XCTAssertEqual(HomeGalleryDepth.step(from: 5, by: 1, count: 6), 5)
        XCTAssertEqual(HomeGalleryDepth.step(from: 2, by: 1, count: 6), 3)
        XCTAssertEqual(HomeGalleryDepth.step(from: 0, by: 1, count: 0), 0)
    }

    func testCoversFitTheClassicHeroHeight() {
        for viewport in [680.0, 900.0, 1100.0, 1400.0] {
            let hero = Double(HeroMetrics.height(viewport: CGFloat(viewport)))
            let cover = HomeGalleryDepth.coverHeight(heroHeight: hero)
            XCTAssertGreaterThanOrEqual(cover, 220)
            XCTAssertLessThanOrEqual(cover, 460)
            XCTAssertLessThanOrEqual(cover + 24 + 14 + 124 + Double(HeroMetrics.bottom), hero + 1e-9,
                                     "track, title, facts and actions fit inside the hero at \(viewport)")
            XCTAssertEqual(HomeGalleryDepth.coverWidth(heroHeight: hero), (cover * 2 / 3).rounded())
        }
    }

    // MARK: Play label progress (shared by both styles)

    func testMovieWithoutHistoryShowsRuntime() {
        let movie = MediaItem(id: "tt0816692", type: .movie, name: "Interstellar", runtime: "169 min")
        XCTAssertEqual(HomeHeroProgress.progress(for: movie, entries: []).runtimeMinutes, 169)
    }

    func testMovieInProgressResumes() {
        let movie = MediaItem(id: "tt0816692", type: .movie, name: "Interstellar", runtime: "169 min")
        let entry = WatchHistoryEntry(id: "tt0816692", itemID: "tt0816692", mediaType: "movie", title: "Interstellar",
                                      positionSeconds: 3_600, durationSeconds: 10_140)
        let progress = HomeHeroProgress.progress(for: movie, entries: [entry])
        XCTAssertEqual(progress.minutesLeft, 109)
        XCTAssertEqual(progress.fraction ?? 0, 3_600 / 10_140, accuracy: 1e-9)
        XCTAssertTrue(progress.hasStarted)
    }

    func testFinishedEpisodePointsAtTheNextOne() {
        let show = MediaItem(id: "tt12637874", type: .series, name: "Fallout", videos: [
            Video(id: "tt12637874:1:1", season: 1, episode: 1),
            Video(id: "tt12637874:1:2", season: 1, episode: 2),
            Video(id: "tt12637874:2:1", season: 2, episode: 1)
        ])
        let entry = WatchHistoryEntry(id: "tt12637874:1:2", itemID: "tt12637874", mediaType: "series", title: "Fallout",
                                      positionSeconds: 3_300, durationSeconds: 3_400, season: 1, episode: 2)
        let progress = HomeHeroProgress.progress(for: show, entries: [entry])
        XCTAssertTrue(progress.lastEpisodeFinished)
        XCTAssertEqual(progress.nextSeason, 2)
        XCTAssertEqual(progress.nextEpisode, 1)
    }

    // MARK: Spotlight treatments

    private let backdrop = URL(string: "https://image.tmdb.org/t/p/w1280/backdrop.jpg")
    private let logo = URL(string: "https://image.tmdb.org/t/p/w500/logo.png")
    private let cutout = URL(fileURLWithPath: "/private/tmp/fixture-cutout.png")

    func testOnlyApprovedTreatmentsWithRealData() {
        XCTAssertNil(HomeSpotlightFacts(backdrop: nil, logo: logo).treatment, "no art, no card")
        XCTAssertNil(HomeSpotlightFacts(backdrop: backdrop).treatment, "plain backdrop fallback was not kept")
        XCTAssertEqual(HomeSpotlightFacts(backdrop: backdrop, logo: logo).treatment, .filmTitleArt)
        XCTAssertEqual(HomeSpotlightFacts(backdrop: backdrop, isAnime: true).treatment, .animeTypeTitle)
        XCTAssertEqual(HomeSpotlightFacts(backdrop: backdrop, cutout: cutout, isAnime: true).treatment, .animeBreakout)
        XCTAssertEqual(HomeSpotlightFacts(backdrop: backdrop, logo: logo,
                                          newEpisode: .init(season: 3, episode: 4)).treatment, .newEpisode)
        XCTAssertEqual(Set(HomeSpotlightTreatment.allCases.map(\.rawValue)), ["A", "B", "C", "D"])
    }

    func testCardAloneHasNoApprovedTreatment() {
        let card = RecsPage.Card(id: TitleID(.movie, 872585), name: "Oppenheimer", poster: nil, backdrop: "https://image.tmdb.org/t/p/w1280/a.jpg")
        let facts = HomeSpotlightFacts.from(card: card, known: [], history: [])
        XCTAssertNotNil(facts.backdrop)
        XCTAssertNil(facts.treatment)
    }

    func testKnownSeriesSuppliesLogoAnimeAndNewEpisode() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-14T12:00:00Z"))
        let card = RecsPage.Card(id: TitleID(.tv, 94605), name: "Arcane", poster: nil, backdrop: "https://image.tmdb.org/t/p/w1280/b.jpg")
        let known = MediaItem(id: "tmdb:94605", type: .series, name: "Arcane",
                              logo: "https://image.tmdb.org/t/p/w500/arcane.png", genres: ["Animation", "Action"],
                              videos: [Video(id: "tmdb:94605:2:8", season: 2, episode: 8, released: "2026-12-04"),
                                       Video(id: "tmdb:94605:2:9", season: 2, episode: 9, released: "2026-12-11")])
        let watched = WatchHistoryEntry(id: "tmdb:94605:2:8", itemID: "tmdb:94605", mediaType: "series", title: "Arcane",
                                        positionSeconds: 2_400, durationSeconds: 2_460, season: 2, episode: 8, watched: true)
        let facts = HomeSpotlightFacts.from(card: card, known: [known], history: [watched], now: now)
        XCTAssertEqual(facts.logo?.absoluteString, "https://image.tmdb.org/t/p/w500/arcane.png")
        XCTAssertFalse(facts.isAnime, "Animation alone is not anime")
        XCTAssertEqual(facts.newEpisode, .init(season: 2, episode: 9))
        XCTAssertEqual(facts.treatment, .newEpisode)

        let later = now.addingTimeInterval(20 * 86_400)
        let stale = HomeSpotlightFacts.from(card: card, known: [known], history: [watched], now: later)
        XCTAssertNil(stale.newEpisode, "older than a fortnight is not new")
        XCTAssertEqual(stale.treatment, .filmTitleArt)
    }

    func testUnreleasedEpisodeIsNotNew() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-14T12:00:00Z"))
        let show = MediaItem(id: "tmdb:1399", type: .series, name: "Show",
                             videos: [Video(id: "tmdb:1399:1:2", season: 1, episode: 2, released: "2026-12-20")])
        let watched = WatchHistoryEntry(id: "tmdb:1399:1:1", itemID: "tmdb:1399", mediaType: "series", title: "Show",
                                        season: 1, episode: 1, watched: true)
        XCTAssertNil(HomeSpotlightFacts.newEpisode(for: show, history: [watched], now: now))
    }
}
