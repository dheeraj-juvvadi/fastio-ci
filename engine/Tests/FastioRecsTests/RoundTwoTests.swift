import Foundation
import Testing
@testable import FastioRecs

private let origin = Date(timeIntervalSince1970: 1_790_000_000)

private func title(_ number: Int, language: String = "xx", genres: [String] = ["Comedy"],
                   kind: TitleID.Kind = .movie, released: Int = -180) -> Title {
    var result = Title(id: TitleID(kind, number), name: "Fixture \(number)", language: language)
    result.release = origin.addingTimeInterval(Double(released) * 86_400)
    result.vote = 8
    result.votes = 100
    result.genres = genres
    return result
}

private func event(_ title: Title, _ signal: Signal, day: Int = -10, value: Double = 1,
                   source: Event.Source = .app) -> Event {
    Event(key: "\(title.id):\(signal):\(day)", profile: "fixture", title: title.id,
          date: origin.addingTimeInterval(Double(day) * 86_400), source: source, signal: signal, value: value)
}

private func snapshot(_ titles: [Title], _ events: [Event] = [], trends: [Trend] = []) -> Snapshot {
    Snapshot(titles: Dictionary(uniqueKeysWithValues: titles.map { ($0.id, $0) }), events: events, trends: trends)
}

@Test func collectionRequiresAWatchedAndLikedPredecessorAndSharedUniverseSharesTheCap() async {
    let first = title(1)
    var sequel = title(2)
    sequel.franchise = 101
    sequel.collectionPosition = 1
    sequel.predecessor = first.id
    var unresolved = title(3)
    unresolved.keywords = ["sequel"]
    var universe = (4...8).map { title($0) }
    for offset in universe.indices {
        universe[offset].franchise = 200 + offset
        universe[offset].collectionPosition = 0
        universe[offset].keywords = ["fixture shared universe"]
    }
    let editor = Credit(id: 30, name: "Recurring Editor", role: .editor)
    let separatelyEdited = (9...13).map { number in
        var movie = title(number)
        movie.credits = [editor]
        return movie
    }
    let catalogue = [first, sequel, unresolved] + universe + separatelyEdited + (14...30).map { title($0) }
    let reader = Recommender()
    let unliked = await reader.recommend(snapshot(catalogue, [event(first, .finish)]), now: origin)
    #expect(!unliked.contains { $0.title.id == sequel.id || $0.title.id == unresolved.id })
    let liked = snapshot(catalogue, [event(first, .finish), event(first, .like)])
    let index = FeatureIndex(liked, now: origin, tuning: Tuning())
    #expect(index.passed(sequel, index.features(sequel)))
    let list = await reader.recommend(liked, now: origin)
    #expect(list.prefix(20).count { $0.title.sharedUniverse == "fixture shared universe" } <= 2)
    #expect(list.prefix(20).count { $0.title.credits.contains(editor) } <= 2)
    #expect(Recommender.rowTitles(universe + [sequel, first], limit: 10).map(\.id) == [universe[0].id, first.id])
}

@Test func popularityIsAClampedLanguageLocalTiebreaker() {
    var a = title(1, language: "aa")
    var b = title(2, language: "aa")
    var c = title(3, language: "bb")
    var d = title(4, language: "bb")
    a.popularity = 2
    b.popularity = 6
    c.popularity = 10_000
    d.popularity = 50_000
    var tuning = Tuning()
    tuning.popularityWeight = 0.025
    let index = FeatureIndex(snapshot([a, b, c, d]), now: origin, tuning: tuning)
    #expect(index.popularityTieBreak(c, weight: 9) < index.popularityTieBreak(d, weight: 9))
    #expect(index.popularityTieBreak(b, weight: 9) > 0)
    #expect(abs(index.popularityTieBreak(d, weight: 9)) <= 0.025)
    #expect(index.popularityTieBreak(d, weight: 0) == 0)
}

@Test func languageAndIndustryUseSatisfactionAndRequireAThreadToTransfer() async {
    var loved = title(1, language: "aa", genres: ["Comedy", "Romance"])
    loved.origin = ["AA"]
    loved.overview = "They fall in love at a wedding in a small town."
    var same = title(2, language: "aa", genres: ["Comedy", "Romance"])
    same.origin = ["AA"]
    var otherIndustry = same
    otherIndustry.origin = ["BB"]
    let watched = (10...17).map { title($0, language: "aa", genres: ["Comedy", "Romance"]) }
    let noisy = (20...30).map { title($0, language: "bb", genres: ["War"]) }
    let data = snapshot([loved, same] + watched + noisy, [
        event(loved, .finish), event(loved, .rating, value: 5), event(loved, .like)
    ] + watched.flatMap { [event($0, .finish), event($0, .rating, value: 4.5)] } + noisy.map { event($0, .intent) })
    let index = FeatureIndex(data, now: origin, tuning: Tuning())
    #expect(index.languageFit(same) > index.languageFit(otherIndustry))
    #expect(index.languageFit(noisy[0]) == 0)
    let picks = await Recommender().recommend(data, now: origin)
    #expect(picks.contains { $0.title.id == same.id })
    #expect(picks.allSatisfy { $0.title.language == "aa" || $0.thread != nil })
}

@Test func heavyFilmsDoNotInheritTheComfortLaneFromRewatches() async {
    let warm = title(1, genres: ["Comedy", "Family"], kind: .tv)
    let matching = title(2, genres: ["Comedy", "Family"], kind: .tv)
    var heavy = title(3, genres: ["Drama", "History", "War"], kind: .tv)
    heavy.keywords = ["tragedy"]
    let data = snapshot([warm, matching, heavy], [event(warm, .rewatch), event(warm, .like), event(heavy, .rating, value: 5)])
    let index = FeatureIndex(data, now: origin, tuning: Tuning())
    #expect(index.features(heavy).comfort == 0)
    #expect(index.features(matching).comfort > 0.24)
    let picks = await Recommender().recommend(data, now: origin)
    #expect(picks.contains { $0.title.id == matching.id && $0.lane == .comfort })
    #expect(!picks.contains { $0.title.id == heavy.id && $0.lane == .comfort })
}

@Test func categoryAndPersonRowsValidateEachTitleAndKeepThreeEligibleWorks() async {
    let craft = Credit(id: 50, name: "Fixture Artist", role: .composer)
    var seeds = (1...2).map { title($0, language: "hi") }
    for index in seeds.indices { seeds[index].credits = [craft] }
    var work = (Array(3...30) + Array(32...59)).map { title($0, language: "hi") }
    for i in 0..<38 { work[i].credits = [craft] }
    var decoy = title(31, language: "ta", genres: ["Drama"])
    decoy.credits = [Credit(id: craft.id, name: craft.name, role: .cast)]
    let all = seeds + work + [decoy]
    let evidence = seeds.flatMap { [event($0, .finish), event($0, .rating, value: 5)] }
    let strong = snapshot(all, evidence)
    let index = FeatureIndex(strong, now: origin, tuning: Tuning())
    #expect(index.taste.positiveCredits[craft.affinityKey] == 2)
    #expect(index.taste.clusters.contains { $0.matchesSlot(work[0]) && !$0.matchesSlot(decoy) })
    let weak = await Recommender().page(snapshot(all, Array(evidence.prefix(2))), now: origin)
    #expect(!weak.rows.contains { $0.template == "person" })
    let page = await Recommender().page(strong, now: origin)
    #expect(page.rows.contains { $0.template == "person" && $0.label == "From Fixture Artist" })
    for row in page.rows where row.template == "person" {
        #expect(row.titles.count >= 3)
        #expect((10...20).contains(row.titles.count))
        #expect(row.titles.allSatisfy { strong.titles[$0]?.credits.contains(craft) == true })
    }
    for row in page.rows where row.label == "More Hindi Comedy" {
        #expect(row.titles.allSatisfy { strong.titles[$0]?.language == "hi" && strong.titles[$0]?.genres.contains("Comedy") == true })
    }
}

@Test func combinedCreditsRetrievesOnlyTheLearnedRoleAndAffectsTheFunnel() async {
    let craft = Credit(id: 3, name: "Fixture Composer", role: .composer)
    let raw: JSON = ["crew": [
        ["id": 7, "media_type": "movie", "title": "Scored movie", "original_language": "xx", "job": "Original Music Composer"],
        ["id": 8, "media_type": "tv", "name": "Scored series", "original_language": "xx", "job": "Music"],
        ["id": 9, "media_type": "movie", "title": "Unrelated job", "original_language": "xx", "job": "Editor"]
    ]]
    let works = TMDB.filmography(raw, for: craft)
    #expect(works.map(\.id) == [TitleID(.movie, 7), TitleID(.tv, 8)])
    #expect(works.allSatisfy { $0.credits == [craft] && $0.craftRetrieved == true })
    var seed = title(1)
    seed.credits = [craft]
    var candidate = title(7)
    candidate.credits = works.first?.credits ?? []
    candidate.craftRetrieved = true
    let data = snapshot([seed, candidate], [event(seed, .finish), event(seed, .rating, value: 5), event(seed, .like)])
    #expect(Recommender().rank(data, now: origin, tuning: Tuning(), limit: 20).contains { $0.title.id == candidate.id })
    #expect(Recommender().rank(data, now: origin, tuning: Tuning(), limit: 20, ablation: .withoutCraftRetrieval).isEmpty)
}

@Test func releasesUseOriginalLanguageAndProviderRegionAndNewReleaseSliceUsesWatchDate() throws {
    let requests = DiscoverRequest.current(language: "xx", now: origin)
    #expect(requests.count == 4)
    #expect(requests.allSatisfy { $0.filters["with_original_language"] == "xx" })
    #expect(requests.count { $0.filters["watch_region"] == "IN" && $0.filters["with_watch_monetization_types"] != nil } == 2)
    let old = title(1)
    let current = title(2, released: -43)
    let futureAtCutoff = title(3, released: -15)
    let data = snapshot([old, current, futureAtCutoff],
        [event(old, .finish, day: -50), event(current, .finish, day: -5), event(futureAtCutoff, .finish, day: -2)])
    let engine = Recommender()
    let latest = try #require(engine.satisfactionWindows(data, now: origin).last)
    #expect(latest.labels[current.id]?.isNew == true)
    #expect(latest.labels[futureAtCutoff.id]?.isNew == true)
    let result = try #require(engine.satisfactionHeldOut(data, tuning: Tuning(), now: origin))
    #expect(result.newReleaseOutcomes == 2)
    #expect(result.releasedNewReleases == 1)
    #expect(!result.model.recommendationIDs.contains(futureAtCutoff.id))
}

@Test func spotlightChoosesTheProfilesAnimeRegisterOverGlobalTrend() async {
    var seed = title(1, language: "ja", genres: ["Animation", "Comedy"], kind: .tv)
    seed.anime = true
    var comedy = title(2, language: "ja", genres: ["Animation", "Comedy"], kind: .tv)
    comedy.anime = true
    var battle = title(3, language: "ja", genres: ["Animation", "Action"], kind: .tv)
    battle.anime = true
    let data = snapshot([seed, comedy, battle],
        [event(seed, .finish), event(seed, .rewatch), event(seed, .like), event(seed, .rating, value: 5)],
        trends: [Trend(title: comedy.id, source: "anilist", date: origin, strength: 0.3),
            Trend(title: comedy.id, source: "twin", date: origin, strength: 0.9),
            Trend(title: battle.id, source: "anilist", date: origin, strength: 5)])
    let page = await Recommender().page(data, now: origin)
    #expect(page.spotlights.first { $0.template == "anime-of-the-week" }?.title == comedy.id)
}

@Test func coldEmbeddingBatchesWriteThroughAndResumeWithoutNativeModel() async throws {
    let store = try RecsStore()
    let seed = try #require(URL(string: "file:///nonexistent"))
    let engine = DataPipeline(store: store, cache: seed, tmdbKey: seed)
    let titles = (1...29).map { id in
        var item = title(id)
        item.overview = "A composer writes music for a whimsical summer romance."
        return item
    }
    try await store.save(titles: titles)
    #expect(try await engine.enrichEmbeddings(limit: 19) == 19)
    #expect(try await engine.enrichEmbeddings(limit: 20) == 10)
    #expect(try await engine.enrichEmbeddings(limit: 20) == 0)
    let saved = try await store.titles()
    #expect(saved.allSatisfy { $0.embedding.count == CompactEmbedding.dimensions })
    #expect(saved.first?.embedding == CompactEmbedding.vector(titles[0]))
}

@Test func rollingSatisfactionUsesPreOriginQuartilesAndDiscountsRegret() throws {
    let titles = (1...12).map { title($0, released: -500) }
    let events = (0..<4).map { event(titles[$0], .rating, day: -165 + $0, value: Double($0 + 2), source: .letterboxd) } +
        [event(titles[4], .finish, day: -110), event(titles[5], .finish, day: -80),
         event(titles[6], .finish, day: -50), event(titles[7], .rating, day: -15, value: 4),
         event(titles[8], .finish, day: -14), event(titles[9], .abandon, day: -13, value: 0.12)]
    let undated = Event(key: "letterboxd:\(titles[10].id):current:rating", profile: "fixture",
                       title: titles[10].id, date: origin.addingTimeInterval(-8 * 86_400),
                       source: .letterboxd, signal: .rating, value: 5)
    let data = snapshot(titles, events + [undated, event(titles[10], .like, day: -8, source: .letterboxd)])
    let windows = Recommender().satisfactionWindows(data, now: origin)
    #expect(windows.count >= 4)
    let held = try #require(windows.last)
    #expect(held.events.allSatisfy { $0.date < held.cutoff })
    #expect(held.labels[titles[7].id]?.gain == 3)
    #expect(held.labels[titles[8].id]?.gain == 1)
    #expect(held.labels[titles[9].id]?.gain == -2)
    #expect(held.labels[titles[10].id] == nil)
    #expect(Recommender.satisfaction([3, 1], ideal: [1, 3, -2]) == 1)
    #expect(Recommender.satisfaction([-2, 3, 1], ideal: [1, 3, -2]) ?? 1 < 0.25)
}
