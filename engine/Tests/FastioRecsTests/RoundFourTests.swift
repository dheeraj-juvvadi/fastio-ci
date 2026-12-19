import Foundation
import Testing
@testable import FastioRecs

@Suite struct RoundFourTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func movie(_ id: Int, genres: [String] = ["Drama"], keywords: [String] = [],
                       runtime: Int? = 100, vote: Double = 8, age: Double = 100) -> Title {
        var title = Title(id: TitleID(.movie, id), name: "Fixture \(id)", language: "en")
        title.genres = genres
        title.keywords = keywords
        title.runtime = runtime
        title.release = now.addingTimeInterval(-age * 86_400)
        title.vote = vote
        title.votes = 800
        title.popularity = Double(id)
        return title
    }

    private func event(_ title: Title, _ signal: Signal, _ value: Double = 1, day: Double = -10,
                       source: Event.Source = .letterboxd) -> Event {
        Event(key: "\(title.id):\(signal):\(day)", profile: "fixture", title: title.id,
              date: now.addingTimeInterval(day * 86_400), source: source, signal: signal, value: value)
    }

    private func snapshot(_ titles: [Title], _ events: [Event] = []) -> Snapshot {
        Snapshot(titles: Dictionary(uniqueKeysWithValues: titles.map { ($0.id, $0) }), events: events)
    }

    @Test func freshTuningUsesTheRoundFourSelection() async throws {
        let tuning = Tuning()
        #expect(tuning.negativeAffinity == 1.5)
        #expect(tuning.threadStrength == 1.0)
        #expect(tuning.languageStrength == 1.35)
        #expect(tuning.halfLifeDays == 365)
        #expect(Recommender().metricV2Tuning(snapshot([]), now: now).chosen == tuning)
        let store = try RecsStore()
        let engine = RecommendationEngine(store: store, profile: "fixture")
        _ = try await engine.run(now: now, weeklyTune: true)
        #expect(try await store.configuration(profile: "fixture") == tuning)
    }

    @Test func recoveryScoresAnUnseenSequelBeforeQualityAndFranchiseRules() throws {
        let predecessor = movie(1)
        var sequel = movie(2, genres: ["Documentary"], runtime: 18, vote: 3)
        sequel.predecessor = predecessor.id
        let feature = movie(3)
        let data = snapshot([predecessor, sequel, feature],
                            [event(sequel, .like), event(sequel, .rating, 5), event(feature, .rating, 2)])
        let replay = MetricV2Replay(data, now: now)
        let love = try #require(replay.loved.firstIndex(of: sequel.id))
        var highNovelty = Tuning()
        highNovelty.noveltyPenalty = 0.99
        let runs = replay.evaluate([Tuning(), highNovelty])
        #expect(runs[0].loved[love] > 0)
        #expect(runs[0].loved == runs[1].loved)
        #expect(runs[0].rated == runs[1].rated)
        #expect(replay.evaluate([Tuning()], roundThree: true)[0].loved[love] == 0)
        #expect(!Recommender().rank(data, now: now, tuning: Tuning(), limit: 30).contains { $0.title.id == sequel.id })
    }

    @Test func negativeAffinityIsContinuousAndOldTuningStillDecodes() throws {
        let decoded = try JSONDecoder().decode(Tuning.self, from: Data("{}".utf8))
        #expect(decoded.negativeAffinity == 1)
        let lowRated = (1...3).map { movie($0, genres: ["Horror"], keywords: ["gore"]) }
        let liked = movie(4)
        let candidate = movie(5, genres: ["Horror"], keywords: ["gore"])
        let data = snapshot(lowRated + [liked, candidate], lowRated.map { event($0, .rating, 1) } + [event(liked, .rating, 5)])
        let index = FeatureIndex(data, now: now, tuning: decoded)
        let model = MultiTask.fit(data, now: now, tuning: decoded)
        let features = index.features(candidate)
        let score = Recommender().personalScore(candidate, features: features, index: index, model: model,
            probabilities: model.predict(features.personalValues), tuning: decoded)
        #expect(score.aversion > 0)
        var light = decoded
        light.negativeAffinity = 0.5
        var strong = decoded
        strong.negativeAffinity = 1.5
        #expect(abs(score.value(tuning: light) - score.value(tuning: strong) - score.aversion) < 0.000001)
        let encoded = try JSONEncoder().encode(strong)
        #expect(try JSONDecoder().decode(Tuning.self, from: encoded) == strong)
    }

    @Test func gridHasOneProposalPerCombination() {
        let grid = Recommender.metricGrid(Tuning())
        #expect(grid.count == 36)
        for negative in [0.5, 1, 1.5] {
            for thread in [1.0, 1.25, 1.6] {
                for language in [0.95, 1.35] {
                    for halfLife in [365.0, 540] {
                        #expect(grid.count {
                            $0.negativeAffinity == negative && $0.threadStrength == thread &&
                                $0.languageStrength == language && $0.halfLifeDays == halfLife
                        } == 1)
                    }
                }
            }
        }
    }

    @Test func nonFeaturesRequirePositiveEvidenceForTheirOwnFormat() async throws {
        var stage = movie(31, runtime: nil)
        stage.overview = "The sell-out 2024 Oxford Ancient Languages Society performance of Euripides' Orestes in full!"
        let concert = movie(32, keywords: ["concert film"], runtime: 94)
        let documentary = movie(33, genres: ["Documentary"], runtime: 92)
        let short = movie(34, runtime: 34)
        let formats = [stage, concert, documentary, short]
        let features = (1...24).map { movie($0) }
        let documentarySeed = movie(35, genres: ["Documentary"], runtime: 93)
        let all = features + formats + [documentarySeed]
        let engine = Recommender()
        let noEvidence = snapshot(all, [event(documentarySeed, .rating, 1)])
        let ranked = await engine.recommend(noEvidence, now: now)
        #expect(!ranked.contains { pick in formats.contains { $0.id == pick.title.id } })
        let page = await engine.page(noEvidence, now: now)
        let top = try #require(page.rows.first { $0.template == "top" })
        #expect(Set(top.titles).isDisjoint(with: formats.map(\.id)))

        let positive = snapshot(all, [event(documentarySeed, .rating, 5), event(documentarySeed, .like)])
        let index = FeatureIndex(positive, now: now, tuning: Tuning())
        #expect(index.supportsFormat(documentary))
        #expect(!index.supportsFormat(stage))
        #expect(!index.supportsFormat(concert))
        #expect(!index.supportsFormat(short))
        let documentaryOnly = snapshot([documentarySeed, documentary], [event(documentarySeed, .rating, 5)])
        #expect(await engine.recommend(documentaryOnly, now: now).contains { $0.title.id == documentary.id })
    }

    @Test func canonicalNeedsBothTopDecileLoveAndAThreadStrongerThanPopularity() async throws {
        let maker = Credit(id: 1, name: "Director", role: .director)
        let genres = ["Comedy", "Romance"]
        let keywords = ["wedding", "small town"]
        var weak = movie(300, genres: genres)
        weak.popularity = 90_000
        weak.votes = 90_000
        var strong = movie(301, genres: genres, keywords: keywords)
        strong.credits = [maker]
        strong.popularity = 89_000
        strong.votes = 89_000
        let seeds = (1...4).map {
            var title = movie($0, genres: genres, keywords: keywords)
            title.credits = [maker]
            return title
        }
        let catalogue = (10...42).map { movie($0, genres: genres, keywords: keywords) }
        let background = (50...260).map { movie($0, genres: ["Horror"], vote: 3) }
        let dislike = movie(9, genres: ["Horror"])
        let events = seeds.map { event($0, .rating, 5) } + [event(dislike, .rating, 1)]
        let data = snapshot(seeds + catalogue + background + [dislike, weak, strong], events)
        var tuning = Tuning()
        // The candidate's thread clears reach at 1.25 and falls short at 1.0.
        tuning.threadStrength = 1.25
        let index = FeatureIndex(data, now: now, tuning: tuning)
        #expect(index.canonical == Set([weak.id, strong.id]))
        let weakFeatures = index.features(weak)
        let strongFeatures = index.features(strong)
        #expect(!index.passesObviousness(weak, features: weakFeatures, love: 1, cutoff: 0.8, tuning: tuning))
        #expect(!index.passesObviousness(strong, features: strongFeatures, love: 0.79, cutoff: 0.8, tuning: tuning))
        #expect(index.passesObviousness(strong, features: strongFeatures, love: 0.8, cutoff: 0.8, tuning: tuning))
        #expect(!index.passesObviousness(strong, features: strongFeatures, love: 0.8, cutoff: 0.8, tuning: Tuning()))
        let engine = Recommender()
        let ranked = await engine.recommend(data, now: now, tuning: tuning, limit: 30)
        #expect(ranked.count == 30)
        #expect(!ranked.contains { $0.title.id == weak.id })
        let extended = await engine.recommend(data, now: now, tuning: tuning, limit: 36)
        #expect(extended.dropFirst(30).contains { $0.title.id == weak.id })
        #expect(ranked.contains { $0.title.id == strong.id })
        let page = await engine.page(data, now: now, tuning: tuning)
        let top = try #require(page.rows.first { $0.template == "top" })
        #expect(top.titles.count == 20)
        #expect(!top.titles.contains(weak.id))
        #expect(top.titles.contains(strong.id))
    }

    @Test func highCatalogueVoteCountsIdentifyCanonicalTitlesAfterPopularityFades() {
        let entries = (1...400).map { position in
            EditorialMarket.Entry(id: TitleID(.movie, position), language: "en", popularity: 1,
                                  votes: Double(1_000 - position))
        }
        let market = EditorialMarket(entries)
        #expect(market.canonicalReach[TitleID(.movie, 10)] == 0.5)
        #expect(market.canonicalReach[TitleID(.movie, 11)] == nil)
    }

    @Test func bigScreenMatchesPersonalScaleAndRejectsLowQualityIncludingSavedSpotlight() async throws {
        let genres = ["Adventure", "Science Fiction"]
        let keywords = ["space travel", "space mission"]
        let seeds = (1...3).map { movie($0, genres: genres, keywords: keywords, runtime: 160) }
        let appropriate = (Array(50...56) + Array(62...82)).map { movie($0, genres: genres, keywords: keywords, runtime: 145) }
        let unrelated = movie(60, genres: genres, keywords: ["giant robot"], runtime: 150, vote: 8.7)
        let lowQuality = movie(61, genres: genres, keywords: ["space travel"], runtime: 145, vote: 6.85)
        let strongPicks = (10...39).map { movie($0, genres: genres, keywords: keywords, runtime: 108) }
        let events = seeds.flatMap { [event($0, .rating, 5), event($0, .like)] }
        let data = snapshot(seeds + [unrelated, lowQuality] + appropriate + strongPicks, events)
        let index = FeatureIndex(data, now: now, tuning: Tuning())
        #expect(index.bigScreen(appropriate[0]))
        #expect(!index.bigScreen(unrelated))
        #expect(!index.bigScreen(lowQuality))
        let cold = FeatureIndex(snapshot(appropriate), now: now, tuning: Tuning())
        #expect(!cold.bigScreen(appropriate[0]))
        let invalid = Page.Spotlight(template: "big-screen-night", title: lowQuality.id,
                                     subject: lowQuality.name, personID: nil)
        let page = await Recommender().page(data, now: now, savedSpotlights: [invalid])
        let row = try #require(page.rows.first { $0.template == "big-screen" })
        #expect(!row.titles.isEmpty)
        #expect((10...20).contains(row.titles.count))
        #expect(Set(row.titles).isSubset(of: appropriate.map(\.id)))
        let spotlight = try #require(page.spotlights.first { $0.template == "big-screen-night" })
        #expect(appropriate.contains { $0.id == spotlight.title })
    }

    @Test func heroKeepsItsOwnSlotAcrossTopPicksProgressAndSpotlights() async throws {
        let titles = (1...24).map { movie($0, age: $0 == 2 ? 12 : 100) }
        let inProgress = titles[0]
        let spotlightTitle = titles[1]
        let currentHero = titles[2]
        let saved = Page.Spotlight(template: "from-person", title: spotlightTitle.id,
                                   subject: spotlightTitle.name, personID: nil)
        let engine = Recommender()
        let data = snapshot(titles, [event(inProgress, .progress, 0.55, source: .app)])
        let initial = await engine.page(data, now: now, savedSpotlights: [saved])
        let top = try #require(initial.rows.first { $0.template == "top" })
        let existing = try #require(top.titles.first)
        let page = await engine.page(data, now: now, currentHero: existing,
                                     savedSpotlights: [saved])
        let hero = try #require(page.hero)
        #expect(page.rows.first { $0.template == "top" }?.titles == top.titles)
        #expect(page.rows.flatMap(\.titles).contains(inProgress.id))
        #expect(page.spotlights.contains { $0.title == spotlightTitle.id })
        #expect(!page.rows.flatMap(\.titles).contains(hero))
        #expect(!page.spotlights.contains { $0.title == hero })

        let spotlightConflict = await engine.page(data, now: now, currentHero: spotlightTitle.id, savedSpotlights: [saved])
        #expect(spotlightConflict.hero != spotlightTitle.id)
        #expect(spotlightConflict.spotlights.contains { $0.title == spotlightTitle.id })
        let single = await engine.page(snapshot([currentHero]), now: now)
        #expect(single.hero == currentHero.id)
        #expect(!single.rows.flatMap(\.titles).contains(currentHero.id))
    }
}
