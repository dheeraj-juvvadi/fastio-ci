import FastioRecs
import FastioRecsBridge
import Foundation
import Testing

@testable import Fastio

struct SpotlightBridgeIntegrationTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let backdrop = "https://images.example.org/scene.jpg"
    private let logo = "https://images.example.org/title.png"
    private let cutout = "https://images.example.org/figure.png"

    @Test func artworkRequiresBothTMDBNumberAndMediaType() {
        let movie = RecsPage.Card(id: TitleID(.movie, 48), name: "Movie", poster: nil, backdrop: backdrop)
        let other = MediaItem(id: "tmdb:48", type: .series, name: "Series", logo: logo, genres: ["Anime"])
        let facts = HomeSpotlightFacts.from(card: movie, known: [other], history: [])
        #expect(facts.logo == nil)
        #expect(facts.treatment == nil)
    }

    @Test func onlyApprovedTemplatesRender() {
        func treatment(_ template: String, cutout: String? = nil) -> HomeSpotlightTreatment? {
            let card = RecsPage.Card(id: TitleID(.tv, 48), name: "Series", poster: nil, backdrop: backdrop,
                                     template: template, logo: logo, cutout: cutout)
            return HomeSpotlightFacts.from(card: card, known: [], history: []).treatment
        }
        #expect(treatment("anime-of-the-week", cutout: cutout) == .animeBreakout)
        #expect(treatment("anime-of-the-week") == .animeTypeTitle)
        #expect(treatment("unknown") == nil)
        #expect(treatment("film-title-art") == nil)
        let film = RecsPage.Card(id: TitleID(.movie, 48), name: "Movie", poster: nil, backdrop: backdrop,
                                 template: "film-title-art", logo: logo)
        #expect(HomeSpotlightFacts.from(card: film, known: [], history: []).treatment == .filmTitleArt)
    }

    @Test func newEpisodeExpiresAndHonoursFurthestViewing() {
        let card = RecsPage.Card(id: TitleID(.tv, 48), name: "Series", poster: nil, backdrop: backdrop,
                                 template: "new-episode", season: 2, episode: 5,
                                 episodeID: "178674", episodeRelease: now)
        func visible(_ delta: TimeInterval, history: [WatchHistoryEntry] = []) -> Bool {
            HomeSpotlightFacts.from(card: card, known: [], history: history,
                                    now: now.addingTimeInterval(delta)).treatment == .newEpisode
        }
        #expect(!visible(-1))
        #expect(visible(0))
        #expect(!visible(15 * 86_400))
        let seen = WatchHistoryEntry(id: "tmdb:48:2:5", itemID: "tmdb:48", mediaType: "series",
                                     title: "Series", positionSeconds: 120, durationSeconds: 2_090,
                                     season: 2, episode: 5)
        #expect(!visible(1, history: [seen]))
        let target = HomeSpotlightFacts.Episode(season: 2, episode: 5)
        #expect(card.sourceVideo(for: target, in: card.mediaItem).id == "tmdb:48:2:5")
        var item = card.mediaItem
        item.videos = [Video(id: "tt1234567:2:5", season: 2, episode: 5)]
        #expect(card.sourceVideo(for: target, in: item).id == "tt1234567:2:5")
    }

    @Test func mappedHistoryAndPlaybackRequireTheMatchingKindAndEpisode() {
        let ids = ForYouSpotlightIdentity(["tv:tt0000012": 48, "movie:tt0000012": 52])
        let card = RecsPage.Card(id: TitleID(.tv, 48), name: "Series", poster: nil, backdrop: backdrop,
                                 template: "new-episode", season: 2, episode: 5,
                                 episodeID: "tt0000012:2:5", episodeRelease: now)
        let episode = HomeSpotlightFacts.Episode(season: 2, episode: 5)
        let history = WatchHistoryEntry(id: "tt0000012:2:5", itemID: "imdb:tt0000012", mediaType: "series",
                                        title: "Series", positionSeconds: 80, durationSeconds: 2100,
                                        season: 2, episode: 5)
        let facts = HomeSpotlightFacts.from(card: card, known: [], history: [history], now: now, identities: ids)
        #expect(facts.newEpisode == nil)
        #expect(card.sourceVideo(for: episode, in: card.mediaItem, identities: ids).id == "tt0000012:2:5")
        #expect(card.sourceVideo(for: episode, in: card.mediaItem).id == "tmdb:48:2:5")
        let different = HomeSpotlightFacts.Episode(season: 2, episode: 6)
        #expect(card.sourceVideo(for: different, in: card.mediaItem, identities: ids).id == "tmdb:48:2:6")
        let movie = RecsPage.Card(id: TitleID(.movie, 52), name: "Movie", poster: "poster", backdrop: nil,
                                  template: "premium-home", premiumUntil: now.addingTimeInterval(500))
        let watched = WatchHistoryEntry(id: "tt0000012", itemID: "tt0000012", mediaType: "movie", title: "Film")
        #expect(movie.premiumEligible(at: now, history: [history], identities: ids))
        #expect(!movie.premiumEligible(at: now, history: [watched], identities: ids))
    }

    @Test func premiumPickNeedsCurrentProofAndNoLocalMoviePlay() {
        let card = RecsPage.Card(id: TitleID(.movie, 48), name: "Movie", poster: "poster", backdrop: nil,
                                 template: "premium-home", premiumUntil: now)
        let play = WatchHistoryEntry(id: "tmdb:48", itemID: "tmdb:48", mediaType: "movie",
                                     title: "Movie", positionSeconds: 100, durationSeconds: 8_020)
        #expect(card.premiumEligible(at: now.addingTimeInterval(-1), history: []))
        #expect(!card.premiumEligible(at: now, history: []))
        #expect(!card.premiumEligible(at: now.addingTimeInterval(-1), history: [play]))
    }
}
