import Foundation
import Testing
@testable import FastioRecs

@Suite struct RoundThreeTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func title(_ id: Int, kind: TitleID.Kind = .movie, language: String = "xx",
                       genres: [String] = ["Comedy"], tags: [String] = [], age: Double = 100) -> Title {
        var title = Title(id: TitleID(kind, id), name: "Fixture \(id)", language: language)
        title.genres = genres
        title.keywords = tags
        title.release = now.addingTimeInterval(-age * 86_400)
        title.vote = 8
        title.votes = 150
        title.popularity = Double(id)
        return title
    }

    private func event(_ title: Title, _ signal: Signal, _ value: Double = 1, day: Double = -10,
                       source: Event.Source = .app) -> Event {
        Event(key: "\(title.id):\(signal):\(day)", profile: "fixture", title: title.id,
              date: now.addingTimeInterval(day * 86_400), source: source, signal: signal, value: value)
    }

    private func snapshot(_ titles: [Title], _ events: [Event], trends: [Trend] = []) -> Snapshot {
        Snapshot(titles: Dictionary(uniqueKeysWithValues: titles.map { ($0.id, $0) }), events: events, trends: trends)
    }

    @Test func aversionSuppressesRowsAndPicksExceptForTheCappedEventLane() async {
        let composer = Credit(id: 123, name: "Fixture Composer", role: .composer)
        let negatives = (1...4).map { id in
            var item = title(id, genres: ["Action", "Thriller"], tags: ["brutal revenge"], age: 3)
            item.credits = [composer]
            return item
        }
        let positives = (10...19).map { title($0, genres: ["Family", "Comedy"], tags: ["small town"]) }
        let action = (20...26).map { id in
            var item = title(id, genres: ["Action", "Thriller"], tags: ["brutal revenge"], age: id == 20 ? 120 : 1)
            item.credits = [composer]
            return item
        }
        let comfort = (30...55).map { title($0, genres: ["Family", "Comedy"], tags: ["small town"]) }
        let abandoned = title(70, genres: ["Horror"], tags: ["home invasion"])
        let similarAbandon = title(71, genres: ["Horror"], tags: ["home invasion"])
        let events = negatives.flatMap { [event($0, .finish, day: -2), event($0, .rating, 1.5, day: -2)] }
            + positives.map { event($0, .rating, 5, source: .letterboxd) }
            + [event(abandoned, .abandon, 0.05)]
        let trends = action.map { Trend(title: $0.id, source: "tmdb", date: now, strength: 2) }
        let data = snapshot(negatives + positives + action + comfort + [abandoned, similarAbandon], events, trends: trends)
        let index = FeatureIndex(data, now: now, tuning: Tuning())
        #expect(index.aversion(action[0]) >= FeatureIndex.aversionLimit)
        #expect(index.aversion(similarAbandon) >= FeatureIndex.aversionLimit)
        #expect(index.editorial?.people[composer.affinityKey] ?? 0 < 0)
        let recs = await Recommender().recommend(data, now: now, limit: 60)
        let ids = Set(action.map(\.id))
        let actionPicks = recs.filter { ids.contains($0.title.id) }
        #expect(!actionPicks.isEmpty)
        #expect(actionPicks.count <= 2)
        #expect(actionPicks.allSatisfy { $0.lane == .event && $0.title.id != action[0].id })
        let page = await Recommender().page(data, now: now)
        #expect(!page.rows.contains { $0.label.contains(composer.name) || $0.label.contains("Brutal Revenge") })
        #expect(page.rows.filter { $0.template != "fortnight" }.flatMap(\.titles).allSatisfy { !ids.contains($0) })
    }

    @Test func companiesRequirePositiveLocalFilmEvidenceAndThreeStrongWorks() async {
        let banner = Credit(id: 42, name: "Fixture Banner", role: .banner)
        let imported = (1...4).map { id in
            var item = title(id, language: "xx", tags: ["small town"])
            item.origin = ["XY"]
            item.credits = [banner]
            return item
        }
        let strongest = (Array(5...34) + Array(122...141)).map { id in
            var item = title(id, language: "xx", tags: ["small town"])
            item.origin = ["XY"]
            item.credits = [banner]
            return item
        }
        let wide = (35...110).map { id in
            var item = title(id, language: "yy", tags: ["small town"])
            item.origin = ["ZZ"]
            item.credits = [banner]
            return item
        }
        let local = (111...121).map { title($0, language: "xx", tags: ["small town"]) }
        let titles = imported + strongest + wide + local
        let observations = imported.map { event($0, .rating, 5, source: .letterboxd) }
        let data = snapshot(titles, observations)
        let index = FeatureIndex(data, now: now, tuning: Tuning())
        #expect(index.editorial?.supportsBanner(banner, title: strongest[0]) == true)
        #expect(index.editorial?.supportsBanner(banner, title: wide[0]) == false)
        let noLocalEvidence = await Recommender().page(snapshot(titles, Array(observations.prefix(2))), now: now)
        #expect(!noLocalEvidence.rows.contains { $0.template == "banner" || $0.template == "person" })
        let tooFewWorks = await Recommender().page(snapshot(imported + Array(strongest.prefix(2)) + wide, observations), now: now)
        #expect(!tooFewWorks.rows.contains { $0.template == "banner" })
        let page = await Recommender().page(data, now: now)
        #expect(page.rows.contains { $0.template == "banner" })
        for row in page.rows where row.template == "banner" {
            #expect(row.titles.count >= 3)
            #expect((10...20).contains(row.titles.count))
            #expect(row.titles.allSatisfy { id in strongest.contains { $0.id == id } })
        }
    }

    @Test func personRowsUseTheEarningRoleAndNeedMatchingSeriesEvidence() async throws {
        let composer = Credit(id: 123, name: "Composer", role: .composer)
        let actor = Credit(id: composer.id, name: composer.name, role: .cast)
        func credited(_ item: Title, as credit: Credit) -> Title {
            var copy = item
            copy.credits = [credit]
            return copy
        }
        let seeds = (1...3).map { credited(title($0, tags: ["small town"]), as: composer) }
        let films = (Array(5...25) + Array(47...60)).map { credited(title($0, tags: ["small town"]), as: composer) }
        let wrong = (26...31).map { credited(title($0, tags: ["small town"]), as: actor) }
        let series = (32...45).map { credited(title($0, kind: .tv, tags: ["small town"]), as: composer) }
        let unrelated = credited(title(46, kind: .tv, genres: ["Horror"]), as: composer)
        let data = snapshot(seeds + films + wrong + series + [unrelated],
                            seeds.map { event($0, .rating, 5, source: .letterboxd) })
        let page = await Recommender().page(data, now: now)
        let row = try #require(page.rows.first { $0.template == "person" })
        #expect(row.titles.count >= 3)
        #expect((10...20).contains(row.titles.count))
        #expect(row.titles.allSatisfy { $0.kind == .movie && data.titles[$0]?.credits == [composer] })
        var withSeries = data
        withSeries.events += series.prefix(2).map { event($0, .finish) }
        let index = FeatureIndex(withSeries, now: now, tuning: Tuning())
        #expect(index.editorial?.matchesSeries(series[2], credit: composer) == true)
        #expect(index.editorial?.matchesSeries(unrelated, credit: composer) == false)
        var oldSeries = data
        oldSeries.events += series.prefix(2).map { event($0, .finish, day: -240) }
        let inactive = FeatureIndex(oldSeries, now: now, tuning: Tuning())
        #expect(inactive.editorial?.matchesSeries(series[2], credit: composer) == false)
    }

    @Test func hiddenGemUsesLanguagePercentileQualityAndLoveProbability() async throws {
        let local = (1...10).map { title($0) }
        let other = (11...20).map { title($0, language: "yy") }
        var poor = title(21)
        poor.vote = 2
        poor.popularity = 0.1
        let index = FeatureIndex(snapshot(local + other + [poor], []), now: now, tuning: Tuning())
        func pick(_ title: Title, love: Double = 0.7) -> Recommendation {
            Recommendation(title: title, lane: .love, score: 0, probabilities: [.highRating: love],
                           cluster: "", thread: nil, known: false, propensity: 1)
        }
        #expect(index.hiddenGem(pick(local[0]), loveCutoff: 0.55))
        #expect(index.hiddenGem(pick(other[0]), loveCutoff: 0.55))
        #expect(!index.hiddenGem(pick(local[9]), loveCutoff: 0.55))
        #expect(!index.hiddenGem(pick(poor), loveCutoff: 0.55))
        #expect(!index.hiddenGem(pick(local[0], love: 0.3), loveCutoff: 0.55))
        let store = try RecsStore()
        try await store.save(titles: local + other + [poor])
        let stored = try await store.recommendationSnapshot(profile: "fixture", now: now)
        #expect(stored.editorialMarket?.gemCutoff["xx"] == index.gemPopularity["xx"])
        #expect(stored.editorialMarket?.gemCutoff["yy"] == index.gemPopularity["yy"])
    }

    @Test func obviousPicksNeedTopDecileLoveAndFirstSlotsPreferVerifiedThreads() async throws {
        let maker = Credit(id: 9, name: "Director", role: .director)
        let seeds = (1...3).map { id in
            var item = title(id, genres: ["Comedy", "Romance"], tags: ["wedding", "small town"])
            item.credits = [maker]
            return item
        }
        var crafted = title(8, genres: ["Comedy", "Romance"], tags: ["wedding", "small town"])
        crafted.credits = [maker]
        var canonical = title(9, genres: ["Comedy", "Romance"])
        canonical.popularity = 100_000
        canonical.votes = 100_000
        let filler = (10...120).map { title($0, genres: ["Comedy", "Romance"], tags: ["wedding", "small town"]) }
        let dislike = title(4, genres: ["Horror"])
        let events = seeds.map { event($0, .rating, 5, source: .letterboxd) }
            + [event(dislike, .rating, 1, source: .moctale)]
        let data = snapshot(seeds + [crafted, canonical, dislike] + filler, events)
        let index = FeatureIndex(data, now: now, tuning: Tuning())
        #expect(index.canonical == [canonical.id])
        let ranked = await Recommender().recommend(data, now: now, limit: 30)
        #expect(ranked.first?.title.id == crafted.id)
        #expect(!ranked.prefix(20).contains { $0.title.id == canonical.id })
        var exact = canonical
        exact.credits = [maker]
        exact.keywords = crafted.keywords
        var tuning = Tuning()
        tuning.threadStrength = 1.25
        let stronger = await Recommender().recommend(snapshot(seeds + [crafted, exact] + filler, events),
                                                     now: now, tuning: tuning, limit: 30)
        #expect(stronger.prefix(20).contains { $0.title.id == exact.id })
    }

    @Test func heroRotatesWithSparseTimingAndKeepsTheCurrentDaysPick() async throws {
        let catalogue = (1...4).map { title($0, age: 720) }
        let data = snapshot(catalogue, [])
        let engine = Recommender()
        let page = await engine.page(data, now: now)
        let first = try #require(page.hero)
        #expect(!page.rows.flatMap(\.titles).contains(first))
        let same = await engine.page(data, now: now, currentHero: first)
        #expect(same.hero == first)
        let next = try #require(await engine.page(data, now: now.addingTimeInterval(86_400), priorHero: first).hero)
        #expect(next != first)
        #expect(await engine.page(snapshot([catalogue[0]], []), now: now, priorHero: catalogue[0].id).hero == catalogue[0].id)
    }

    @Test func animeSpotlightLearnsSpecificCombinationsBeyondBroadComedy() async {
        func anime(_ id: Int, _ tags: [String]) -> Title {
            var item = title(id, kind: .tv, language: "ja", genres: ["Animation", "Comedy"], tags: tags)
            item.anime = true
            return item
        }
        let seeds = (1...4).map { anime($0, ["slice of life", "school life", "parody"]) }
        let personal = anime(10, ["school club", "slice of life", "parody"])
        let other = anime(11, ["isekai", "parody"])
        let candidateTrends = [Trend(title: personal.id, source: "anilist", date: now, strength: 0.5),
                               Trend(title: other.id, source: "anilist", date: now, strength: 8)]
        let events = seeds.flatMap { [event($0, .finish), event($0, .rating, 5, source: .letterboxd)] }
        let page = await Recommender().page(snapshot(seeds + [personal, other], events, trends: candidateTrends), now: now)
        #expect(page.spotlights.first { $0.template == "anime-of-the-week" }?.title == personal.id)
    }

    @Test func clusterRowsRequireSpecificRepeatedTraitsAndPositiveRatings() async throws {
        let genres = ["Comedy", "Romance"]
        let tags = ["wedding", "small town", "odd couple"]
        let seeds = (1...4).map { title($0, genres: genres, tags: tags) }
        let fits = (Array(10...29) + Array(55...79)).map { title($0, genres: genres, tags: tags) }
        let broad = (30...49).map { title($0, genres: genres) }
        let negative = (50...53).map { title($0, genres: ["Adventure"], tags: ["deep sea"]) }
        let secondaryOnly = title(54, genres: genres, tags: ["odd couple"])
        let events = seeds.map { event($0, .rating, 5, source: .letterboxd) }
            + negative.map { event($0, .rating, 2, source: .moctale) }
        let data = snapshot(seeds + fits + broad + negative + [secondaryOnly], events)
        let index = FeatureIndex(data, now: now, tuning: Tuning())
        let slots = try #require(index.editorial).slots(taste: index.taste, now: now, shrinkage: 3)
        #expect(slots.contains {
            $0.affinity > 0 && $0.matches(fits[0]) && !$0.matches(broad[0]) && !$0.matches(secondaryOnly)
        })
        let page = await Recommender().page(data, now: now)
        let row = try #require(page.rows.first { $0.template == "cluster" })
        #expect((10...20).contains(row.titles.count))
        #expect(!row.label.contains("Adventure"))
        #expect(row.titles.allSatisfy { id in fits.contains { $0.id == id } })
    }

    @Test func franchiseConnectedComponentsNeverCrossFoldsAndAllTitleEventsAreWithheld() {
        var first = title(1)
        first.franchise = 9
        var sequel = title(2)
        sequel.franchise = 9
        var third = title(3)
        third.predecessor = sequel.id
        let other = (4...12).map { title($0) }
        let catalogue = [first, sequel, third] + other
        let ratings = catalogue.map { event($0, .rating, Double($0.id.tmdb % 5 + 1), source: .moctale) }
        let replay = MetricV2Replay(snapshot(catalogue, ratings + [event(sequel, .intent), event(sequel, .rewatch)]), now: now)
        #expect(replay.folds.count == 5)
        #expect(replay.rated.count == catalogue.count)
        #expect(replay.ratingFolds[first.id] == replay.ratingFolds[sequel.id])
        #expect(replay.ratingFolds[sequel.id] == replay.ratingFolds[third.id])
        #expect(replay.loved.contains(sequel.id))
        #expect(!replay.training(excluding: [sequel.id]).events.contains { $0.title == sequel.id })
    }

    @Test func metricV2UsesTheWholeEligiblePoolAndPairedItems() throws {
        let catalogue = (1...32).map { title($0) }
        let events = catalogue.prefix(10).map { event($0, .rating, Double($0.id.tmdb % 5 + 1), source: .letterboxd) }
        let data = snapshot(catalogue, events + [event(catalogue.last!, .like)])
        let replay = MetricV2Replay(data, now: now)
        let runs = replay.evaluate([Tuning()], roundTwo: true, baselines: true)
        #expect(runs[2].loved.count == replay.loved.count)
        #expect(runs[2].loved.max() ?? 0 > 20)
        let bootstrap = MetricV2Bootstrap(replay: replay, iterations: 200)
        let popularity = bootstrap.points(runs[2])
        let same = try #require(bootstrap.gains(popularity, versus: popularity, normalizedAgainst: bootstrap.points(runs[1])))
        #expect(same.mean == 0 && same.lower == 0 && same.upper == 0)
        let measures = bootstrap.scores(runs[2], points: popularity, against: bootstrap.points(runs[1]))
        #expect(measures.ratedTitles == 10)
        #expect(measures.lovedTitles == replay.loved.count)
        #expect(measures.auc != nil)
        #expect(measures.kendallTau != nil)
        let calibrated = replay.evaluate([Tuning()])[0].calibration
        let stars = replay.rated.map(\.stars)
        let target = MetricV2Replay.upperQuartile(stars.sorted())
        #expect(calibrated.filter { $0.1 == 1 }.count == stars.filter { $0 >= target }.count)
    }

    @Test func calibrationFloorRequiresThirtyLabelsAndBothClasses() {
        #expect(!Calibration(Array(repeating: (0.05, 1.0), count: 50)).failsFloor)
        let poorlyCalibrated = Array(repeating: (0.05, 1.0), count: 26) + Array(repeating: (0.05, 0.0), count: 4)
        #expect(!Calibration(Array(poorlyCalibrated.dropLast())).failsFloor)
        #expect(Calibration(poorlyCalibrated).failsFloor)
        #expect(Calibration(combining: [Calibration(Array(poorlyCalibrated.prefix(15))),
                                       Calibration(Array(poorlyCalibrated.suffix(15)))]).failsFloor)
    }
}
