import Foundation
import Testing
@testable import FastioRecs

@Suite struct HomeSpotlightRailTests {
    private let now = Date(timeIntervalSince1970: 1_768_478_400)

    private struct Cache: RecommendationArtwork {
        var missing = Set<TitleID>()

        func hasPoster(for title: Title, metadata: SpotlightMetadata?) -> Bool {
            (metadata?.poster ?? title.poster)?.isEmpty == false
        }

        func hasSpotlight(_ subject: Page.Spotlight, for title: Title, metadata: SpotlightMetadata?, now: Date) -> Bool {
            guard title.id == subject.title, !missing.contains(title.id), hasPoster(for: title, metadata: metadata),
                  let backdrop = metadata?.backdrop ?? title.backdrop, !backdrop.isEmpty else { return false }
            if subject.template == "new-episode" { return subject.episode?.isRecent(at: now) == true }
            guard let logo = metadata?.logo ?? title.logo else { return false }
            return !logo.isEmpty && logo != backdrop && logo != title.poster
        }
    }

    private func film(_ id: Int) -> Title {
        var title = Title(id: TitleID(.movie, id), name: "Film \(id)", language: "en")
        title.release = now.addingTimeInterval(-400 * 86_400)
        title.genres = ["Drama"]
        title.vote = 8.5
        title.votes = 500
        title.credits = [Credit(id: id, name: "Director \(id)", role: .director)]
        title.poster = "/poster-\(id).jpg"
        title.backdrop = "/backdrop-\(id).jpg"
        title.logo = "/logo-\(id).png"
        return title
    }

    private func snapshot(_ titles: [Title], events: [Event] = []) -> Snapshot {
        var data = Snapshot(titles: Dictionary(uniqueKeysWithValues: titles.map { ($0.id, $0) }), events: events)
        data.controls.pinnedPeople = Set(titles.flatMap { $0.credits.map(\.id) })
        return data
    }

    private func event(_ title: Title, _ signal: Signal, daysAgo: Int = 1, source: Event.Source = .app) -> Event {
        Event(key: "\(title.id)-\(signal)", profile: "fixture", title: title.id,
              date: now.addingTimeInterval(-Double(daysAgo) * 86_400), source: source, signal: signal)
    }

    @Test func fillsOnlyAfterTheHeroAndAllPosterRowsAreFinal() async throws {
        let data = snapshot((1...50).map(film))
        let engine = Recommender()
        let original = await engine.page(data, now: now, requiresPoster: true)
        let page = await engine.page(data, now: now, requiresPoster: true, artwork: Cache())
        let hero = try #require(original.hero)
        #expect(original.spotlights.count == 1)
        #expect(!original.rows.isEmpty)
        #expect(page.hero == hero)
        #expect(page.rows.map(\.template) == original.rows.map(\.template))
        #expect(page.rows.map(\.titles) == original.rows.map(\.titles))
        #expect(page.spotlights.first?.title == original.spotlights.first?.title)
        #expect(page.spotlights.count == 12)
        #expect(Set(page.spotlights.map(\.title)).count == 12)
        let taken = Set(original.rows.flatMap(\.titles) + [hero] + original.spotlights.map(\.title))
        let additions = page.spotlights.dropFirst()
        #expect(additions.allSatisfy { $0.template == "film-title-art" && !taken.contains($0.title) })
        let again = await engine.page(data, now: now, currentHero: hero, savedSpotlights: page.spotlights,
                                      requiresPoster: true, artwork: Cache())
        #expect(again.hero == hero)
        #expect(again.spotlights.map(\.title) == page.spotlights.map(\.title))
    }

    @Test func preservesEpisodeAndUpcomingCampaignOrderWithoutPinningTheRail() async throws {
        var show = Title(id: TitleID(.tv, 42), name: "Returning series", language: "en")
        show.release = now.addingTimeInterval(-400 * 86_400)
        show.vote = 8.5
        show.votes = 500
        show.genres = ["Drama"]
        show.poster = "/show.jpg"
        show.backdrop = "/show-wide.jpg"
        show.lastAiredEpisode = SpotlightEpisode(season: 1, episode: 5, released: now.addingTimeInterval(-86_400))
        var played = event(show, .finish, daysAgo: 4)
        played.season = 1
        played.episode = 4
        var upcoming = film(20)
        upcoming.release = now.addingTimeInterval(30 * 86_400)
        let data = snapshot((1...7).map(film) + [show, upcoming], events: [played])
        let engine = Recommender()
        let base = await engine.page(data, now: now, requiresPoster: true)
        let page = await engine.page(data, now: now, requiresPoster: true, artwork: Cache())
        #expect(base.spotlights.map(\.template) == ["new-episode", "film-title-art", "coming-soon"])
        #expect(page.spotlights.prefix(base.spotlights.count).map(\.title) == base.spotlights.map(\.title))
        #expect(page.spotlights.count > base.spotlights.count)
        #expect(page.spotlights.filter { $0.title == upcoming.id }.count == 1)

        let store = try RecsStore()
        try await store.recordPage(page, profile: "fixture", week: "week")
        let saved = try #require(try await store.spotlights(profile: "fixture", week: "week"))
        #expect(saved.map(\.title) == base.spotlights.dropFirst().map(\.title))
        let next = await engine.page(data, now: now, currentHero: page.hero, savedSpotlights: saved,
                                     requiresPoster: true, artwork: Cache())
        #expect(next.spotlights.map(\.title) == page.spotlights.map(\.title))
        try await store.recordPage(next, profile: "fixture", week: "week")
        let storedAgain = try await store.spotlights(profile: "fixture", week: "week")
        #expect(storedAgain?.map(\.title) == saved.map(\.title))
    }

    @Test func unavailableArtAndIneligibleFilmsNeverPadTheRail() async throws {
        let good = (1...6).map(film)
        var plain = film(7)
        plain.logo = nil
        var kids = film(8)
        kids.genres = ["Drama", "Family"]
        var low = film(9)
        low.vote = 2
        var future = film(10)
        future.release = now.addingTimeInterval(365 * 86_400)
        var anime = film(11)
        anime.anime = true
        var rejected = film(12)
        rejected.genres = ["Horror"]
        let snoozed = film(13), excluded = film(14), muted = film(15)
        var noFit = film(16)
        noFit.credits = []
        var sameArt = film(17)
        sameArt.logo = sameArt.backdrop
        var averse = film(18)
        averse.genres = ["Horror"]
        let others = [plain, kids, low, future, anime, rejected, snoozed, excluded, muted, noFit, sameArt, averse]
        var data = snapshot(good + others, events: [event(rejected, .notInterested), event(snoozed, .notNow)])
        data.controls.set(person: muted.id.tmdb, .mute)
        let engine = Recommender()
        let cached = Cache(missing: [good[2].id])
        let page = await engine.page(data, now: now, requiresPoster: true, excluding: [excluded.id], artwork: cached)
        let allowed = Set(good.map(\.id)).subtracting(cached.missing)
        #expect(page.spotlights.count >= 2)
        #expect(Set(page.spotlights.map(\.title)).isSubset(of: allowed))
        let winner = try #require(page.spotlights.first)
        let unavailable = Cache(missing: Set(data.titles.keys).subtracting([winner.title]))
        let reduced = await engine.page(data, now: now, currentHero: page.hero, savedSpotlights: page.spotlights,
                                        requiresPoster: true, excluding: [excluded.id], artwork: unavailable)
        #expect(reduced.spotlights.map(\.title) == [winner.title])
    }

    @Test func aRetainedWinnerDoesNotWaivePersonalFitForOtherFilms() async {
        let titles = (1...8).map(film)
        var data = snapshot(titles)
        data.controls.pinnedPeople = []
        let held = Page.Spotlight(template: "film-title-art", title: titles[0].id, subject: titles[0].name)
        let page = await Recommender().page(data, now: now, savedSpotlights: [held],
                                             requiresPoster: true, artwork: Cache())
        #expect(page.spotlights.map(\.title) == [held.title])
    }

    @Test func theTailHonoursNostalgiaAndTheSeparatePremiumPick() async {
        let history = (1...4).map(film)
        let nostalgic = film(5)
        var premium = film(6)
        premium.genres = ["Action"]
        premium.release = now.addingTimeInterval(-60 * 86_400)
        let current = (10...15).map { number in
            var candidate = film(number)
            candidate.genres = ["Crime"]
            return candidate
        }
        var proof = event(premium, .availability)
        proof.cached = true
        proof.premium = true
        let diary = history.map { event($0, .finish, daysAgo: 100, source: .letterboxd) }
        let visit = event(premium, .finish, daysAgo: 58, source: .letterboxd)
        let data = snapshot(history + current + [nostalgic, premium], events: diary + [visit, proof])
        let index = FeatureIndex(data, now: now, tuning: Tuning())
        #expect(index.periods[nostalgic.id] == .nostalgia)
        let page = await Recommender().page(data, now: now, requiresPoster: true, artwork: Cache())
        #expect(page.premium?.title == premium.id)
        #expect(page.spotlights.count > 1)
        #expect(Set(page.spotlights.map(\.title)).isSubset(of: Set(current.map(\.id))))
    }
}
