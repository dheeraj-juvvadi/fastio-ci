import Foundation
import Testing
@testable import FastioRecs

private let today = Date(timeIntervalSince1970: 1_790_000_000)

private func movie(_ id: Int, name: String? = nil, vote: Double = 7.8) -> Title {
    var title = Title(id: TitleID(.movie, id), name: name ?? "Film \(id)", language: "en")
    title.release = today.addingTimeInterval(-Double(95 + id) * 86_400)
    title.votes = 500
    title.vote = vote
    title.genres = [id.isMultiple(of: 2) ? "Drama" : "Comedy"]
    return title
}

private func activity(_ id: TitleID, _ signal: Signal, _ daysAgo: Int, value: Double = 1, profile: String = "p") -> Event {
    Event(key: "\(id):\(signal):\(daysAgo)", profile: profile, title: id,
          date: today.addingTimeInterval(-Double(daysAgo) * 86_400), source: .app, signal: signal, value: value)
}

@Test func sqliteUpsertsEventsAndKeepsProfilesAndTasteControlsPrivate() async throws {
    let store = try RecsStore()
    var title = movie(1)
    title.detailed = true
    title.credits = [Credit(id: 7, name: "Composer", role: .composer)]
    try await store.save(titles: [title])
    try await store.save(titles: [Title(id: title.id, name: "Unenriched title")])
    try await store.record([activity(title.id, .finish, 1), activity(title.id, .finish, 1)])
    try await store.record([activity(title.id, .rating, 1, value: 4, profile: "other")])
    try await store.updateTaste(profile: "p", person: 7, action: .pin)
    try await store.updateTaste(profile: "other", person: 7, action: .mute)
    let first = try await store.snapshot(profile: "p")
    let second = try await store.snapshot(profile: "other")
    #expect(first.events.count == 1 && first.events.first?.signal == .finish)
    #expect(second.events.count == 1 && second.events.first?.signal == .rating)
    #expect(first.controls.pinnedPeople == [7] && second.controls.mutedPeople == [7])
    #expect(first.titles[title.id]?.credits == title.credits)
}

@Test func qualityFloorSequelGateAndFatigueSurviveReranking() async {
    let liked = movie(1)
    let unwatched = movie(2)
    let poor = movie(3, vote: 3.9)
    var sequel = movie(4)
    sequel.predecessor = unwatched.id
    let shown = movie(5)
    var parts = [movie(6), movie(7)]
    parts[0].franchise = 9
    parts[1].franchise = 9
    let plain = movie(8)
    let titles = [liked, unwatched, poor, sequel, shown, plain] + parts
    let snapshot = Snapshot(titles: Dictionary(uniqueKeysWithValues: titles.map { ($0.id, $0) }),
        events: [activity(liked.id, .finish, 18), activity(liked.id, .rating, 17, value: 5)] +
            [9, 7, 5].map { activity(shown.id, .ignored, $0) })
    let result = await Recommender().recommend(snapshot, now: today)
    let ids = Set(result.map { $0.title.id })
    #expect(ids.contains(plain.id))
    #expect(!ids.contains(poor.id))
    #expect(!ids.contains(sequel.id))
    #expect(!ids.contains(shown.id))
    #expect(result.filter { $0.title.franchise == 9 }.count <= 1)
    #expect(result.allSatisfy { $0.propensity > 0 && $0.propensity <= 1 && $0.probabilities.count == 7 })
    let reset = await Recommender().recommend(snapshot, now: today.addingTimeInterval(40 * 86_400))
    #expect(reset.contains { $0.title.id == shown.id })
}

@Test func composerPinAndMuteAffectCandidateEligibility() async {
    var candidate = movie(5)
    candidate.credits = [Credit(id: 12, name: "A Composer", role: .composer)]
    var controls = TasteControls()
    controls.set(person: 12, .pin)
    let snapshot = Snapshot(titles: [candidate.id: candidate], events: [], controls: controls)
    let recommender = Recommender()
    let pinned = await recommender.recommend(snapshot, now: today)
    #expect(pinned.first?.thread?.contains("A Composer") == true)
    controls.set(person: 12, .mute)
    let muted = await recommender.recommend(Snapshot(titles: snapshot.titles, events: [], controls: controls), now: today)
    #expect(muted.isEmpty)
}

@Test func pageKeepsContinueFirstAndDeduplicatesTitles() async throws {
    let movies = (1...14).map { movie($0) }
    let first = try #require(movies.first)
    let snapshot = Snapshot(titles: Dictionary(uniqueKeysWithValues: movies.map { ($0.id, $0) }),
        events: [activity(first.id, .progress, 1, value: 0.53)])
    let page = await Recommender().page(snapshot, now: today)
    #expect(page.rows.first?.template == "continue")
    #expect(page.rows.first?.titles == [first.id])
    let displayed = page.rows.flatMap(\.titles)
    #expect(Set(displayed).count == displayed.count)
}

@Test func backtestUsesChronologicalHoldoutAndReportsEveryBaseline() async {
    let movies = (1...36).map { movie($0) }
    let watched = (1...20).map { activity(TitleID(.movie, $0), .finish, 80 - $0) }
    let snapshot = Snapshot(titles: Dictionary(uniqueKeysWithValues: movies.map { ($0.id, $0) }), events: watched,
        communities: [Community(id: "following-edge", source: .tmdbSimilar, anchor: TitleID(.movie, 18),
                                titles: [TitleID(.movie, 19), TitleID(.movie, 20)])])
    let results = await Recommender().backtest(snapshot, now: today)
    #expect(results.holdout == [TitleID(.movie, 19), TitleID(.movie, 20)])
    #expect(results.trainingEvents == 18)
    #expect(results.availableHoldout == 2)
    #expect(results.baselines.count == 3)
    #expect(results.ablations.count == 7)
    #expect(results.baselines["tmdbSimilar"]?.recallAt20 == 1)
    #expect(results.model.finishCalibration.samples == 2)
    #expect(results.model.highRatingCalibration.ece == nil)
}

@Test func recommendationEngineOnlyRefreshesWhenIdle() async throws {
    let store = try RecsStore()
    let title = movie(1)
    try await store.save(titles: [title])
    let engine = RecommendationEngine(store: store, profile: "p")
    await engine.setPlaybackActive(true)
    #expect(try await engine.run(now: today) == nil)
    await engine.setPlaybackActive(false)
    let output = try #require(try await engine.run(now: today))
    #expect(output.ranked.map(\.title.id) == [title.id])
}

@Test func retentionMeasuresAttributedFinishesAndTimeToSatisfyingStart() {
    let title = TitleID(.tv, 10)
    var open = activity(title, .sessionOpened, 1)
    open.session = "session"
    let first = open.date
    func linked(_ signal: Signal, delta: Double) -> Event {
        var event = Event(key: signal.rawValue, profile: "p", title: title, date: first.addingTimeInterval(delta),
                          source: .app, signal: signal)
        event.impression = "exposure"
        event.session = "session"
        event.row = "new"
        return event
    }
    let metrics = RetentionMetrics(events: [open, linked(.impression, delta: 1), linked(.start, delta: 15),
                                            linked(.finish, delta: 1_200)], until: today)
    #expect(metrics.suggestionStartAndFinishRate == 1)
    #expect(metrics.firstGoodPickSeconds == 15)
    #expect(metrics.rowPlayThrough["new"] == 1)
}

@Test func browseSessionCanStartWithoutTitleAndKeepPlaybackStreamsSeparate() async throws {
    let store = try RecsStore()
    try await store.recordSessionOpened(profile: "p", session: "browse", at: today)
    let snapshot = try await store.snapshot(profile: "p")
    #expect(snapshot.events.first?.signal == .sessionOpened)
    #expect(snapshot.events.first?.title.tmdb == 0)
    let title = TitleID(.movie, 1)
    var first = activity(title, .start, 1)
    first.session = "browse"
    first.playbackSession = "first"
    var second = activity(title, .sessionEnd, 1)
    second.session = "browse"
    second.playbackSession = "second"
    #expect(PlaybackLearning.sessions([first, second]).count == 2)
}
