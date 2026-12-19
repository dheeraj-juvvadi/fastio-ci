import Foundation
import Testing
@testable import FastioRecs

private let fixtureNow = Date(timeIntervalSince1970: 1_795_000_000)
private let fixtureID = TitleID(.movie, 1)

private func event(_ signal: Signal, _ elapsed: Double = 0, value: Double = 1, session: String? = nil,
                   title: TitleID = fixtureID, source: Event.Source = .app) -> Event {
    var event = Event(key: "\(title):\(signal):\(elapsed)", profile: "example", title: title,
                      date: fixtureNow.addingTimeInterval(elapsed), source: source, signal: signal, value: value)
    event.session = session
    event.timezoneOffsetMinutes = 0
    return event
}

@Test func interruptedPlaybackDoesNotTeachDislike() {
    let start = event(.start, 0, session: "s")
    var stall = event(.stall, 20, session: "s")
    stall.telemetry = PlayerTelemetry(stallSeconds: 24)
    let abandon = event(.abandon, 50, value: 0.08, session: "s")
    var end = event(.sessionEnd, 50, value: 0.08, session: "s")
    end.telemetry = PlayerTelemetry(endReason: .quit)
    let interrupted = [start, stall, abandon, end]
    #expect(PlaybackLearning.classify(interrupted) == .interrupted)
    #expect(!PlaybackLearning.effective(interrupted, usualBedtime: nil).contains { $0.signal == .abandon })
    #expect(PlaybackLearning.classify([start, end]) == .dislike)
    #expect(PlaybackLearning.effective([start, end], usualBedtime: nil).contains { $0.signal == .abandon })
}

@Test func wrongTrackBedtimeAndCompletionHaveSeparateClassifications() {
    let start = event(.start, 0, session: "s")
    var track = event(.trackSwitch, 20, session: "s")
    track.telemetry = PlayerTelemetry(track: .audio, trackUsable: false)
    var end = event(.sessionEnd, 50, value: 0.10, session: "s")
    end.telemetry = PlayerTelemetry(endReason: .quit)
    #expect(PlaybackLearning.classify([start, track, end]) == .interrupted)
    #expect(PlaybackLearning.classify([start, end], usualBedtime: PlaybackLearning.localMinute(end)) == .interrupted)
    end.value = 0.96
    #expect(PlaybackLearning.classify([start, track, end]) == .finished)
}

@Test func boredomLearnsForwardAndBackwardAndIgnoresShortSeeks() {
    var forward = event(.seek, 30, session: "s")
    forward.telemetry = PlayerTelemetry(fromSeconds: 200, toSeconds: 240, segment: .song, segmentConfidence: 0.98)
    var reverse = event(.seek, 60, session: "s")
    reverse.telemetry = PlayerTelemetry(fromSeconds: 400, toSeconds: 370, segment: .dialogue, segmentConfidence: 0.92)
    var small = event(.seek, 75, session: "s")
    small.telemetry = PlayerTelemetry(fromSeconds: 400, toSeconds: 398, segment: .action, segmentConfidence: 0.99)
    let map = PlaybackLearning.boredomMap([forward, reverse, small])
    #expect(map[.song, default: 0] < 0)
    #expect(map[.dialogue, default: 0] > 0)
    #expect(map[.action] == nil)
}

@Test func rewatchCyclesAndTasteErasComeFromHistory() async throws {
    let series = TitleID(.tv, 2)
    let film = Title(id: fixtureID, name: "Comfort film", language: "en")
    let show = Title(id: series, name: "Procedural", language: "en")
    let events = [event(.finish, -730 * 86_400, source: .letterboxd), event(.rewatch, -365 * 86_400, source: .letterboxd)]
        + (1...5).map { episode in
            var finished = event(.finish, Double(-1_800 - 60 * episode), title: series)
            finished.season = 1
            finished.episode = episode
            return finished
        }
    let page = await Recommender().tastePage(Snapshot(titles: [fixtureID: film, series: show], events: events), now: fixtureNow)
    let cycle = try #require(page.repeatWatches.first)
    #expect(cycle.intervalDays == 365)
    #expect(cycle.next == fixtureNow)
    #expect(page.eras.contains { $0.current && $0.label == "Procedural" && $0.watches == 5 })
}

@Test func theatreWatchOnlyReturnsForANewPremiumHomeCopy() {
    var film = Title(id: fixtureID, name: "Cinema film", language: "en")
    film.release = fixtureNow.addingTimeInterval(-60 * 86_400)
    let diary = event(.finish, -58 * 86_400, source: .letterboxd)
    var snapshot = Snapshot(titles: [fixtureID: film], events: [diary])
    let recommender = Recommender()
    #expect(!recommender.eligible(film, in: FeatureIndex(snapshot, now: fixtureNow, tuning: Tuning()), allowUpcoming: false))
    var copy = event(.availability, -86_400)
    copy.premium = true
    copy.cached = true
    snapshot.events.append(copy)
    #expect(recommender.eligible(film, in: FeatureIndex(snapshot, now: fixtureNow, tuning: Tuning()), allowUpcoming: false))
}

@Test func feedbackDefersWithoutDislikeAndBlocksExplicitRejection() {
    let film = Title(id: fixtureID, name: "Example", language: "en")
    let deferred = event(Feedback.notNow.signal, -7 * 86_400)
    let items = [fixtureID: film]
    let snooze = Taste(Snapshot(titles: items, events: [deferred]), now: fixtureNow, tuning: Tuning()).items[fixtureID]
    #expect(snooze?.snoozed == true)
    #expect(snooze?.score == 0)
    #expect(snooze?.rejected == false)
    let late = fixtureNow.addingTimeInterval(32 * 86_400)
    #expect(Taste(Snapshot(titles: items, events: [deferred]), now: late, tuning: Tuning()).items[fixtureID]?.snoozed == false)
    let rejected = event(Feedback.notForMe.signal, -300)
    #expect(Taste(Snapshot(titles: items, events: [rejected]), now: fixtureNow, tuning: Tuning()).items[fixtureID]?.rejected == true)
    let seen = event(Feedback.alreadySeen.signal, -300)
    #expect(Taste(Snapshot(titles: items, events: [seen]), now: fixtureNow, tuning: Tuning()).items[fixtureID]?.finished == true)
}

@Test func ratingsAreCenteredAndRepeatedTorboxCopiesDoNotTeachTaste() throws {
    var a = Title(id: fixtureID, name: "Drama", language: "te")
    a.genres = ["Drama"]
    let b = Title(id: TitleID(.movie, 2), name: "Big event", language: "te")
    let c = Title(id: TitleID(.movie, 3), name: "Middle", language: "te")
    let scores = [event(.rating, -600, value: 5, title: a.id), event(.rating, -600, value: 2, title: b.id),
                  event(.rating, -600, value: 3, title: c.id)]
    let intent = (1...9).map { event(.intent, Double(-200 - $0), title: b.id, source: .torbox) }
    let taste = Taste(Snapshot(titles: [a.id: a, b.id: b, c.id: c], events: scores + intent), now: fixtureNow, tuning: Tuning())
    #expect(taste.ratingMean == 10.0 / 3)
    let low = try #require(taste.items[b.id])
    let higher = try #require(taste.items[a.id])
    #expect(low.eventOnly && low.score < 0 && low.comfort == 0)
    #expect(higher.score > 1)
}

@Test func lowPropensityGetsClippedAndInterruptionsCensorFinishLabels() {
    #expect(MultiTask.weight(0.5) == 2)
    #expect(MultiTask.weight(0.01) == 8)
    #expect(MultiTask.weight(nil) == 1)
    var impression = event(.impression, -400)
    impression.impression = "imp"
    let start = event(.start, -300)
    var ending = event(.sessionEnd, -100, value: 0.07)
    ending.telemetry = PlayerTelemetry(endReason: .badCopy)
    let labels = MultiTask.outcomes([impression, start, ending], highRating: 4)
    #expect(labels[.abandon] == nil)
    #expect(labels[.finish] == nil)
    #expect(labels[.start] == 1)
}

@Test func timeAwareFitPrefersRuntimeInsideLearnedBedtimeWindow() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let evening = calendar.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: 23, minute: 45)) ?? fixtureNow
    let offset = TimeZone.current.secondsFromGMT(for: evening) / 60
    let midnight = calendar.startOfDay(for: evening).addingTimeInterval(86_400)
    let events = (1...4).map { day in
        var finish = Event(key: "bedtime-\(day)", profile: "p", title: fixtureID,
            date: midnight.addingTimeInterval(Double(-day) * 86_400), source: .app, signal: .sessionEnd, value: 0.4)
        finish.timezoneOffsetMinutes = offset
        finish.telemetry = PlayerTelemetry(endReason: .bedtime)
        return finish
    }
    let snapshot = Snapshot(titles: [:], events: events)
    let behavior = Behavior(snapshot: snapshot, events: events, now: evening)
    var short = Title(id: fixtureID, name: "Short", language: "en")
    short.runtime = 20
    var long = Title(id: TitleID(.movie, 2), name: "Long", language: "en")
    long.runtime = 150
    #expect(behavior.viewingWindow != nil)
    #expect(behavior.fit(short) > behavior.fit(long))
}

@Test func satisfactionValueIgnoresOpenDetailsAndDominatesOnRegret() {
    let model = MultiTask.fit(Snapshot(titles: [:], events: []), now: fixtureNow, tuning: Tuning())
    #expect(model.value([.details: 1]) == 0)
    #expect(model.value([.finish: 1, .highRating: 1]) > 0)
    #expect(model.value([.finish: 1, .highRating: 1, .abandon: 1]) < 0)
    #expect(model.value([.finish: 1, .highRating: 1, .notInterested: 1]) < 0)
}

@Test func hiddenGemLearnsPositiveSurpriseFromRatedTitlesInsteadOfViewCount() {
    var film = Title(id: fixtureID, name: "Surprise", language: "en")
    film.genres = ["Romance"]
    film.keywords = ["gentle"]
    let candidate = Title(id: TitleID(.movie, 3), name: "Candidate", language: "en")
    var expected = event(.rating, -1_300, value: 4.5)
    expected.expectedRating = 2
    let snapshot = Snapshot(titles: [film.id: film], events: [expected])
    let behavior = Behavior(snapshot: snapshot, events: [expected], now: fixtureNow)
    var match = candidate
    match.genres = film.genres
    match.keywords = film.keywords
    var hype = match
    hype.popularity = 300
    #expect(behavior.surprise(for: match) > behavior.surprise(for: candidate))
    #expect(behavior.surprise(for: match) > behavior.surprise(for: hype))
}
