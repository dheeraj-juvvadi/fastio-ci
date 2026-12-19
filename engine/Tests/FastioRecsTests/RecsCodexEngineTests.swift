import Foundation
import Testing
@testable import FastioRecs

@Suite struct RecsCodexEngineTests {
    private let now = Date(timeIntervalSince1970: 1_768_478_400) // 2026-01-15 12:00 UTC

    private func day(_ offset: Double) -> Date { now.addingTimeInterval(offset * 86_400) }

    private func title(_ id: Int, kind: TitleID.Kind = .movie, genre: String = "Drama",
                       tag: String = "town life", age: Double = 400) -> Title {
        var result = Title(id: TitleID(kind, id), name: "Fixture \(id)", language: "en")
        result.release = day(-age)
        result.genres = [genre]
        result.keywords = [tag]
        result.vote = 8.5
        result.votes = 500
        result.poster = "/poster-\(id).jpg"
        result.backdrop = "/backdrop-\(id).jpg"
        return result
    }

    private func event(_ title: Title, _ signal: Signal, _ offset: Double,
                       source: Event.Source = .app, profile: String = "p", value: Double = 1,
                       season: Int? = nil, episode: Int? = nil) -> Event {
        let key = "\(title.id):\(signal):\(source):\(offset):\(season ?? 0):\(episode ?? 0)"
        var result = Event(key: key, profile: profile, title: title.id, date: day(offset),
                           source: source, signal: signal, value: value)
        result.season = season
        result.episode = episode
        result.timezoneOffsetMinutes = 0
        return result
    }

    private func binge(_ show: Title, day: Double, count: Int = 5) -> [Event] {
        (1...count).map { event(show, .finish, day, season: 1, episode: $0) }
    }

    private func snapshot(_ titles: [Title], _ events: [Event]) -> Snapshot {
        Snapshot(titles: Dictionary(uniqueKeysWithValues: titles.map { ($0.id, $0) }), events: events)
    }

    private func proof(_ film: Title, day: Double, cached: Bool? = true, premium: Bool? = true,
                       source: Event.Source = .app, profile: String = "p") -> Event {
        var row = event(film, .availability, day, source: source, profile: profile)
        row.cached = cached
        row.premium = premium
        return row
    }

    private func mayRepeat(_ film: Title, _ events: [Event]) -> Bool {
        let index = FeatureIndex(snapshot([film], events), now: now, tuning: Tuning())
        return Recommender().isRewatch(film.id, in: index)
    }

    private struct AvailableArt: RecommendationArtwork {
        let titles: Set<TitleID>

        func hasPoster(for title: Title, metadata: SpotlightMetadata?) -> Bool {
            titles.contains(title.id)
        }

        func hasSpotlight(_ subject: Page.Spotlight, for title: Title, metadata: SpotlightMetadata?, now: Date) -> Bool {
            title.id == subject.title && titles.contains(title.id)
        }
    }

    private struct Observations: AvailabilitySource {
        let rows: [AvailabilityObservation]
        func checkCached(_ titles: [TitleID]) async throws -> [AvailabilityObservation] { rows }
    }

    @Test func detectedBingesDriveDistinctRowsAndCurrentOrderingInTheStoredEngine() async throws {
        let recent = title(1, kind: .tv, genre: "Crime", tag: "police procedural")
        let past = title(2, kind: .tv, genre: "Comedy", tag: "campus satire")
        let current = (10...74).map { title($0, kind: .tv, genre: "Crime", tag: "police procedural") }
        let nostalgic = (80...95).map { title($0, kind: .tv, genre: "Comedy", tag: "campus satire") }
        let store = try RecsStore()
        try await store.save(titles: [recent, past] + current + nostalgic)
        let events = binge(recent, day: -2) + binge(past, day: -180)
        try await store.record(events + [event(nostalgic[0], .notInterested, -1), event(nostalgic[1], .notNow, -1)])
        let engine = RecommendationEngine(store: store, profile: "p")
        let result = try #require(try await engine.run(now: now, requiresPoster: true, excluding: [nostalgic[2].id]))
        let newIDs = Set(current.map(\.id))
        let oldIDs = Set(nostalgic.dropFirst(3).map(\.id))
        let top = try #require(result.page.rows.first { $0.template == "top" })
        let active = try #require(result.page.rows.first { $0.template == "current-era" })
        let old = try #require(result.page.rows.first { $0.template == "nostalgia" })
        #expect(result.ranked.first?.era == .current)
        #expect(result.ranked.prefix(20).count { $0.era == .nostalgia } <= 2)
        #expect(top.titles.count == 20 && Set(top.titles).isSubset(of: newIDs))
        #expect((10...20).contains(active.titles.count) && Set(active.titles).isSubset(of: newIDs))
        #expect(Set(old.titles) == oldIDs)
        #expect(old.titles.allSatisfy { result.page.periods?[$0] == .nostalgia })
        #expect(active.titles.allSatisfy { result.page.periods?[$0] == .current })
        let all = result.page.rows.flatMap(\.titles)
        #expect(Set(all).count == all.count)
        #expect(Set(result.page.rows.filter { $0.template != "nostalgia" }.flatMap(\.titles)).isDisjoint(with: oldIDs))
        #expect(result.page.hero.map(newIDs.contains) == true)
        #expect(Set(result.page.spotlights.map(\.title)).isDisjoint(with: oldIDs))
        let other = try #require(try await RecommendationEngine(store: store, profile: "other").run(now: now))
        #expect(other.page.periods == nil)
        #expect(!other.page.rows.contains { $0.template == "current-era" || $0.template == "nostalgia" })
    }

    @Test func phaseBoundariesDeduplicatePlaybackAndKeepRemakesSeparate() {
        let first = title(1, kind: .tv)
        var remake = title(2, kind: .tv)
        remake.name = first.name
        let candidate = title(3, kind: .tv)
        let titles = [first, remake, candidate]
        let repeated = binge(first, day: -4, count: 3) + binge(remake, day: -4, count: 2)
            + [event(first, .finish, -4, source: .history, season: 1, episode: 2),
               event(first, .finish, 1, season: 1, episode: 4)]
        let thin = FeatureIndex(snapshot(titles, repeated), now: now, tuning: Tuning())
        #expect(thin.taste.behavior.era.isEmpty)
        #expect(thin.periods.isEmpty)
        let current = FeatureIndex(snapshot(titles, binge(first, day: -45)), now: now, tuning: Tuning())
        let old = FeatureIndex(snapshot(titles, binge(first, day: -46)), now: now, tuning: Tuning())
        #expect(current.periods[candidate.id] == .current)
        #expect(old.periods[candidate.id] == .nostalgia)
        let returnVisit = binge(first, day: -180) + binge(first, day: -4) +
            [event(first, .finish, -4, source: .history, season: 1, episode: 4)]
        let renewed = FeatureIndex(snapshot(titles, returnVisit), now: now, tuning: Tuning())
        #expect(renewed.taste.behavior.era.first?.watches == 5)
        #expect(renewed.periods[candidate.id] == .current)
    }

    @Test func filmErasNeedIndependentPositiveEvidenceAndRespectControls() throws {
        let films = (1...4).map { title($0) }
        let pick = title(5)
        let unrelated = title(6, tag: "space journey")
        let movieEvents = films.map { event($0, .finish, -100, source: .letterboxd) }
        var data = snapshot(films + [pick, unrelated], movieEvents)
        let index = FeatureIndex(data, now: now, tuning: Tuning())
        #expect(index.periods[pick.id] == .nostalgia)
        #expect(index.periods[unrelated.id] == nil)
        let label = try #require(index.taste.behavior.era.first?.label)
        data.controls.set(group: label, .mute)
        #expect(FeatureIndex(data, now: now, tuning: Tuning()).periods.isEmpty)
        data.controls.set(group: label, .clear)
        data.events += films.map { event($0, .rating, -99, source: .letterboxd, value: 1.5) }
        #expect(FeatureIndex(data, now: now, tuning: Tuning()).periods.isEmpty)
    }

    @Test func premiumArrivalIsProfileScopedExpiringAndOutsideUnseenSurfaces() async throws {
        let film = title(10, age: 60)
        let store = try RecsStore()
        try await store.save(titles: [film])
        let diary = event(film, .finish, -58, source: .letterboxd)
        try await store.record([diary, proof(film, day: -1, profile: "someone-else")])
        let engine = RecommendationEngine(store: store, profile: "p")
        let missing = try #require(try await engine.run(now: now))
        #expect(missing.page.premium == nil)
        try await store.record([proof(film, day: -1)])
        let page = try #require(try await engine.run(now: now, requiresPoster: true)).page
        #expect(page.premium?.title == film.id)
        #expect(page.premium?.until == day(1))
        #expect(page.hero != film.id)
        #expect(!page.rows.flatMap(\.titles).contains(film.id))
        #expect(!page.spotlights.contains { $0.title == film.id })
        let expired = try #require(try await engine.run(now: day(1)))
        #expect(expired.page.premium == nil)
        try await store.record([proof(film, day: -0.5, cached: false)])
        let removed = try #require(try await engine.run(now: now))
        #expect(removed.page.premium == nil)
    }

    @Test func copyRequiresConcurrentExplicitProofAfterADatedVisit() {
        let film = title(10, age: 60)
        let diary = event(film, .finish, -58, source: .letterboxd)
        var intent = event(film, .intent, -1, source: .torbox)
        intent.cached = true
        intent.premium = true
        let fresh = proof(film, day: -1)
        #expect(mayRepeat(film, [diary, fresh]))
        let insufficient: [[Event]] = [
            [intent], [proof(film, day: 1)], [proof(film, day: -2)], [proof(film, day: -1, premium: nil)],
            [proof(film, day: -1, cached: nil)], [proof(film, day: -1, source: .letterboxd)],
            [proof(film, day: -1, cached: false), proof(film, day: -0.5, premium: false)],
            [proof(film, day: -59), fresh], [proof(film, day: -31), fresh],
            [fresh, proof(film, day: -0.5, cached: false)], [fresh, proof(film, day: -0.5, premium: false)],
            [fresh, proof(film, day: -1, premium: false, source: .torbox)],
            [fresh, event(film, .alreadySeen, -0.25)], [fresh, event(film, .notInterested, -0.25)],
            [fresh, event(film, .notNow, -0.25)], [fresh, event(film, .rating, -0.5, value: 1)]
        ]
        for events in insufficient { #expect(!mayRepeat(film, [diary] + events)) }
        let returned = [diary, proof(film, day: -35), proof(film, day: -3, premium: false), fresh]
        #expect(mayRepeat(film, returned))
        #expect(!mayRepeat(film, [event(film, .rating, -58, source: .letterboxd, value: 5), fresh]))
        #expect(!mayRepeat(film, [event(film, .finish, -40, source: .letterboxd), fresh]))
        for signal: Signal in [.start, .progress, .watchTime, .seek, .sessionEnd, .finish] {
            #expect(!mayRepeat(film, [diary, fresh, event(film, signal, -0.25, source: .history)]))
        }
    }

    @Test func noPremiumForYearOnlyDatesUnreleasedCopiesOrEditorialExclusions() async {
        var film = title(10, age: 60)
        let observations = [event(film, .finish, -58, source: .letterboxd), proof(film, day: -1)]
        film.releaseIsYearOnly = true
        #expect(!mayRepeat(film, observations))
        film.theatricalIndia = day(-60)
        #expect(mayRepeat(film, observations))
        film.digitalRelease = day(4)
        #expect(!mayRepeat(film, observations))
        film.digitalRelease = day(-4)
        let poor = title(11, age: 60)
        var data = snapshot([film, poor], observations)
        data.titles[film.id]?.vote = 2
        #expect(await Recommender().page(data, now: now).premium == nil)
        data.titles[film.id] = film
        #expect(await Recommender().page(data, now: now, excluding: [film.id]).premium == nil)
    }

    @Test func conflictingBatchProofDoesNotDependOnWhichRowWasStoredLast() async throws {
        let film = title(10, age: 60)
        let store = try RecsStore()
        try await store.save(titles: [film])
        try await store.record([event(film, .finish, -58, source: .letterboxd)])
        let observed = Observations(rows: [
            AvailabilityObservation(title: film.id, cached: false, premium: false),
            AvailabilityObservation(title: film.id, cached: true, premium: true)
        ])
        try await store.checkAvailability(observed, titles: [film.id], profile: "p", at: day(-1))
        let data = try await store.snapshot(profile: "p")
        #expect(data.events.count { $0.signal == .availability } == 2)
        #expect(!mayRepeat(film, data.events))
    }

    @Test func unavailableArtworkAdvancesToTheNextVerifiedFilmAndEpisode() async throws {
        let first = title(1, age: 60)
        let second = title(2, age: 60)
        var showA = title(3, kind: .tv)
        var showB = title(4, kind: .tv)
        showA.lastAiredEpisode = SpotlightEpisode(season: 1, episode: 5, released: day(-1))
        showB.lastAiredEpisode = SpotlightEpisode(season: 1, episode: 5, released: day(-2))
        let observations = [
            event(first, .finish, -58, source: .letterboxd), proof(first, day: -0.5),
            event(second, .finish, -58, source: .letterboxd), proof(second, day: -1),
            event(showA, .finish, -4, season: 1, episode: 4), event(showB, .finish, -4, season: 1, episode: 4)
        ]
        let data = snapshot([first, second, showA, showB], observations)
        let recommender = Recommender()
        let usual = await recommender.page(data, now: now, requiresPoster: true)
        #expect(usual.premium?.title == first.id)
        #expect(usual.spotlights.first?.title == showA.id)
        let loaded = await recommender.page(data, now: now, requiresPoster: true,
                                            artwork: AvailableArt(titles: [second.id, showB.id]))
        #expect(loaded.premium?.title == second.id)
        #expect(loaded.spotlights.first?.title == showB.id)
        let empty = await recommender.page(data, now: now, requiresPoster: true, artwork: AvailableArt(titles: []))
        #expect(empty.premium == nil && empty.spotlights.isEmpty)
    }

    @Test func existingDetailsProvideAnAiredEpisodeAndTitleLogoWithoutGuessing() async throws {
        let raw: JSON = [
            "id": 42, "name": "Series", "original_language": "en", "first_air_date": "2024-01-01",
            "vote_average": 8.4, "vote_count": 200, "poster_path": "/poster.jpg",
            "backdrop_path": "/backdrop.jpg", "images": ["logos": [
                ["iso_639_1": "it", "file_path": "/it.png"], ["iso_639_1": "en", "file_path": "/en.png"]
            ]],
            "last_episode_to_air": ["season_number": 2, "episode_number": 1, "id": 2201,
                                    "still_path": "/still.jpg", "air_date": "2026-01-12"],
            "next_episode_to_air": ["season_number": 2, "episode_number": 2, "air_date": "2026-01-22"],
            "seasons": [["season_number": 1, "episode_count": 7]]
        ]
        let show = try #require(TMDB.detailBatch(raw, id: TitleID(.tv, 42))?.0)
        #expect(show.logo == "/en.png")
        #expect(show.lastAiredEpisode?.id == "2201")
        #expect(show.lastAiredEpisode?.still == "/still.jpg")
        #expect(TMDB.detailBatch(raw, id: TitleID(.tv, 43)) == nil)
        let watched = event(show, .finish, -5, season: 1, episode: 7)
        let store = try RecsStore()
        try await store.save(titles: [show, Title(id: show.id, name: "History")])
        try await store.record([watched])
        let engine = RecommendationEngine(store: store, profile: "p")
        let current = try #require(try await engine.run(now: now, requiresPoster: true))
        let episode = try #require(current.page.spotlights.first { $0.template == "new-episode" })
        #expect(episode.episode?.season == 2 && episode.episode?.episode == 1)
        #expect(episode.episode?.id == "2201")
        #expect(current.page.hero != show.id)
        try await store.record([event(show, .start, -1, season: 2, episode: 1)])
        let afterStart = try #require(try await engine.run(now: now))
        #expect(!afterStart.page.spotlights.contains { $0.template == "new-episode" })
    }

    @Test func episodeNeedsCompletedPredecessorNoGapAndFreshRelease() {
        let show = title(8, kind: .tv)
        let last = event(show, .finish, -10, season: 1, episode: 4)
        let partial = event(show, .progress, -10, value: 0.3, season: 1, episode: 4)
        let next = SpotlightEpisode(season: 1, episode: 5, released: day(-2), id: "s1e5")
        #expect(SpotlightEpisode.next(in: [next], after: [last], now: now) == next)
        let extra = SpotlightEpisode(season: 1, episode: 5, released: day(-2), id: "105", still: "/e5.jpg")
        let merged = SpotlightEpisode.next(in: [next, extra], after: [last], now: now)
        #expect(merged?.id == next.id && merged?.still == extra.still)
        #expect(SpotlightEpisode.next(in: [next], after: [partial], now: now) == nil)
        let bad = [
            SpotlightEpisode(season: 1, episode: 5, released: day(1)),
            SpotlightEpisode(season: 1, episode: 5, released: day(-15)),
            SpotlightEpisode(season: 1, episode: 6, released: day(-2)),
            SpotlightEpisode(season: 2, episode: 1, released: day(-2)),
            SpotlightEpisode(season: 2, episode: 1, released: day(-2), previousSeasonCount: 8)
        ]
        for row in bad { #expect(SpotlightEpisode.next(in: [row], after: [last], now: now) == nil) }
        #expect(SpotlightEpisode.next(in: [next, bad[0]], after: [last], now: now) == nil)
    }

    @Test func onlyMatchingLocalMetadataCanSupplyAProfileEpisodeOrFilmLogo() async throws {
        let show = title(42, kind: .tv)
        let film = title(42)
        let seed = title(41)
        let episode = SpotlightEpisode(season: 1, episode: 4, released: day(-2), id: "episode-4")
        let watched = event(show, .finish, -10, season: 1, episode: 3)
        let store = try RecsStore()
        try await store.save(titles: [show, film, seed])
        try await store.record([watched, event(seed, .finish, -10)])
        let engine = RecommendationEngine(store: store, profile: "p")
        let wrong = SpotlightMetadata(id: film.id, episodes: [episode])
        let baseline = try #require(try await engine.run(now: now, requiresPoster: true, spotlightMetadata: [wrong]))
        #expect(!baseline.page.spotlights.contains { $0.template == "new-episode" })
        let metadata = [SpotlightMetadata(id: show.id, episodes: [episode]),
                        SpotlightMetadata(id: film.id, logo: "/title.png")]
        let updated = try #require(try await engine.run(now: now, requiresPoster: true, spotlightMetadata: metadata))
        #expect(updated.page.spotlights.contains { $0.title == show.id && $0.episode == episode })
        #expect(updated.page.spotlights.contains { $0.title == film.id && $0.template == "film-title-art" })
        let persisted = try await store.titles(ids: [show.id, film.id])
        #expect(persisted[show.id]?.lastAiredEpisode == nil)
        #expect(persisted[film.id]?.logo == nil)
        let removed = try #require(try await engine.run(now: now, requiresPoster: true))
        #expect(removed.page.spotlights.isEmpty)
    }

    @Test func weeklyAnimeNeedsPersonalEvidenceAndFallsThroughUnusableArt() async {
        func anime(_ id: Int) -> Title {
            var show = title(id, kind: .tv, genre: "Comedy", tag: "school life")
            show.language = "ja"
            show.genres = ["Animation", "Comedy"]
            show.anime = true
            return show
        }
        let seed = anime(1)
        let first = anime(2)
        let second = anime(3)
        var data = snapshot([seed, first, second], [])
        data.trends = [
            Trend(title: first.id, source: "tmdb-week", date: day(-1), strength: 0.9),
            Trend(title: second.id, source: "tmdb-week", date: day(-1), strength: 0.4)
        ]
        let engine = Recommender()
        let cold = await engine.page(data, now: now, requiresPoster: true)
        #expect(cold.spotlights.isEmpty)
        data.events = [event(seed, .finish, -10), event(seed, .like, -10)]
        let art = AvailableArt(titles: [second.id])
        let page = await engine.page(data, now: now, requiresPoster: true, artwork: art)
        #expect(page.spotlights.first?.template == "anime-of-the-week")
        #expect(page.spotlights.first?.title == second.id)
        let stale = await engine.page(data, now: day(8), requiresPoster: true, artwork: art)
        #expect(stale.spotlights.isEmpty)
    }
}
