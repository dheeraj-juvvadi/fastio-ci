import Foundation
import Testing
@testable import FastioRecs

@Suite struct TasteEdgeCaseTests {
    private let now = Date(timeIntervalSince1970: 1_781_524_800) // 15 June 2026 UTC

    private func day(_ offset: Double) -> Date { now.addingTimeInterval(offset * 86_400) }

    private func title(_ id: Int, kind: TitleID.Kind = .movie, genre: String = "Drama") -> Title {
        var title = Title(id: TitleID(kind, id), name: "Story \(id)", language: "en")
        title.genres = [genre]
        title.release = day(-100)
        title.vote = 8
        title.votes = 500
        return title
    }

    private func event(_ title: Title, _ signal: Signal = .finish, day offset: Double = -1,
                       source: Event.Source = .app, profile: String = "viewer",
                       season: Int? = nil, episode: Int? = nil, value: Double = 1) -> Event {
        let key = "\(title.id):\(signal):\(source):\(offset):\(season ?? 0):\(episode ?? 0):\(value)"
        var result = Event(key: key, profile: profile, title: title.id, date: day(offset),
                           source: source, signal: signal, value: value)
        result.season = season
        result.episode = episode
        result.timezoneOffsetMinutes = 0
        return result
    }

    private func snapshot(_ titles: [Title], _ events: [Event], controls: TasteControls = .init()) -> Snapshot {
        Snapshot(titles: Dictionary(uniqueKeysWithValues: titles.map { ($0.id, $0) }), events: events,
                 controls: controls)
    }

    @Test func emptyAndSparseHistoryDoesNotManufactureAnEraOrBonusEpisodes() async {
        let series = title(1, kind: .tv)
        let film = title(2)
        let empty = await Recommender().tastePage(snapshot([], []), now: now)
        #expect(empty.eras.isEmpty && empty.groups.isEmpty && empty.people.isEmpty)
        #expect(empty.wrapped.recordedMinutes == 0 && empty.wrapped.finishedTitles == 0)
        let history = (1...3).map { event(series, season: 1, episode: $0) } + [
            event(series, source: .history, episode: 3), event(series, season: 0, episode: 7),
            event(series, season: 1, episode: 0), event(film, episode: 2), event(series, day: 1, episode: 4)
        ]
        let data = snapshot([series, film], history)
        let report = await Recommender().tastePage(data, now: now)
        #expect(report.eras.isEmpty && report.wrapped.eras.isEmpty)
        #expect(report.wrapped.completedEpisodes == 3)
        #expect(report.wrapped.finishedTitles == 2)
        #expect(FeatureIndex(data, now: now, tuning: Tuning()).periods.isEmpty)
    }

    @Test func recentExamplesSurviveTheCapAndTiesFavorTheCurrentEra() throws {
        let films = (1...10).map { title($0) }
        let history = films.enumerated().map { event($0.element, day: Double($0.offset - 10)) }
        let old = (20...23).map { title($0) }
        let past = old.map { event($0, day: -80) }
        let candidate = title(30)
        let all = films + old + [candidate]
        let data = snapshot(all, Array((history + past).reversed()))
        let index = FeatureIndex(data, now: now, tuning: Tuning())
        let recent = try #require(index.taste.behavior.era.first)
        #expect(recent.current && recent.watches == 10)
        #expect(recent.examples == Array(films.reversed().prefix(8)).map(\.id))
        #expect(index.periods[candidate.id] == .current)
        #expect(FeatureIndex(snapshot(all, past), now: now, tuning: Tuning()).periods[candidate.id] == .nostalgia)
    }

    @Test func mutedGroupsAndPeopleCannotResurfaceThroughSimilarTitlesOrAnnualHighlights() async {
        var past = title(1, kind: .tv)
        past.credits = [Credit(id: 5, name: "Director", role: .director)]
        let recent = title(2, kind: .tv, genre: "Comedy")
        var pick = title(3, kind: .tv)
        pick.credits = [Credit(id: 7, name: "Actor", role: .cast)]
        let history = (1...4).map { event(past, day: -80, season: 1, episode: $0) } +
            (1...4).map { event(recent, season: 1, episode: $0) }
        var data = snapshot([past, recent, pick], history)
        #expect(FeatureIndex(data, now: now, tuning: Tuning()).periods[pick.id] == .nostalgia)
        data.controls.set(person: 7, .mute)
        #expect(FeatureIndex(data, now: now, tuning: Tuning()).periods[pick.id] == nil)
        data.controls.set(person: 7, .clear)
        data.controls.set(group: past.tasteGroup, .mute)
        let index = FeatureIndex(data, now: now, tuning: Tuning())
        #expect(index.features(pick).cluster == recent.tasteGroup)
        #expect(!index.passed(pick, index.features(pick)))
        #expect(index.periods[pick.id] == nil)
        let report = await Recommender().tastePage(data, now: now)
        #expect(report.eras.map(\.label) == [recent.name])
        #expect(report.wrapped.eras.map(\.label) == [recent.name])
        #expect(report.wrapped.topPeople.isEmpty)
        #expect(report.wrapped.finishedTitles == 2 && report.wrapped.completedEpisodes == 8)
        data.controls.set(group: past.tasteGroup, .clear)
        data.controls.set(person: 5, .mute)
        let muted = await Recommender().tastePage(data, now: now)
        #expect(muted.groups.flatMap(\.examples) == [recent.id])
        #expect(muted.people.isEmpty && muted.wrapped.topPeople.isEmpty)
        #expect(muted.eras.map(\.label) == [recent.name])
        #expect(muted.controls.mutedPeople == [5])
    }

    @Test func pinsPrecedeTiesAndAliasesShareOnePersonSlot() async {
        var first = title(1)
        first.credits = [Credit(id: 2, name: "Zulu", role: .director),
                         Credit(id: 2, name: "Alpha", role: .director),
                         Credit(id: 2, name: "Alpha", role: .writer),
                         Credit(id: 3, name: "Studio", role: .banner)]
        var second = title(2, genre: "Adventure")
        second.credits = [Credit(id: 9, name: "Pinned", role: .cast, billing: 4)]
        var controls = TasteControls()
        controls.set(person: 9, .pin)
        controls.set(group: second.tasteGroup, .pin)
        let events = [event(first), event(second)]
        let a = await Recommender().tastePage(snapshot([first, second], events, controls: controls), now: now)
        first.credits.reverse()
        let b = await Recommender().tastePage(snapshot([second, first], Array(events.reversed()), controls: controls), now: now)
        for report in [a, b] {
            #expect(report.groups.map(\.name) == [second.tasteGroup, first.tasteGroup])
            #expect(report.people.map(\.credit.id) == [9, 2])
            #expect(report.wrapped.topPeople.map(\.credit.name) == ["Pinned", "Alpha"])
            #expect(report.wrapped.topPeople.last?.credit.role == .director)
        }
    }

    @Test func nostalgiaShelfAndFallbackHeroExcludeMutedCandidates() async throws {
        let show = title(1, kind: .tv)
        let history = (1...5).map { event(show, day: -80, season: 1, episode: $0) }
        let candidates = (10...21).map { title($0, kind: .tv) }
        var hidden = title(30, kind: .tv)
        hidden.credits = [Credit(id: 99, name: "Excluded", role: .director)]
        var controls = TasteControls()
        controls.set(person: 99, .mute)
        let data = snapshot([show, hidden] + candidates, history, controls: controls)
        let page = await Recommender().page(data, now: now)
        let row = try #require(page.rows.first { $0.template == "nostalgia" })
        #expect(Set(row.titles) == Set(candidates.map(\.id)))
        #expect(!page.rows.flatMap(\.titles).contains(hidden.id))
        #expect(page.hero != hidden.id && page.periods?[hidden.id] == nil)
    }

    @Test func annualTotalsRespectRecordedTimeZoneAndIgnoreInvalidDurations() async throws {
        let film = title(1)
        let date = try #require(parseDate("2025-12-31T23:30:00Z"))
        var end = Event(key: "end", profile: "viewer", title: film.id, date: date, source: .app, signal: .sessionEnd)
        end.playbackSession = "playback"
        end.timezoneOffsetMinutes = 60
        let history = [end, event(film, .watchTime, value: 121), event(film, .watchTime, value: -90),
                       event(film, .watchTime, value: .infinity), event(film, .watchTime, value: .greatestFiniteMagnitude)]
        let data = snapshot([film], history)
        let current = await Recommender().tastePage(data, now: now, year: 2026)
        let previous = await Recommender().tastePage(data, now: now, year: 2025)
        #expect(current.wrapped.finishedTitles == 1 && current.wrapped.recordedMinutes == 2)
        #expect(previous.wrapped.finishedTitles == 0)
        #expect(Event.recordedZone(.max) == nil)
        #expect(Event.recordedZone(.min) == nil)
    }

    @Test func negativePinsCannotCrowdOutPositiveAnnualEvidence() async {
        var skipped = title(1)
        skipped.credits = (1...40).map { Credit(id: $0, name: "Person \($0)", role: .cast) }
        var favorite = title(2)
        favorite.credits = [Credit(id: 50, name: "Director", role: .director)]
        var controls = TasteControls()
        controls.pinnedPeople = Set(1...40)
        let history = [event(skipped, .notInterested), event(favorite), event(favorite, .rating, value: 5)]
        let report = await Recommender().tastePage(snapshot([skipped, favorite], history, controls: controls), now: now)
        #expect(report.people.first?.credit.id == 50)
        #expect(report.wrapped.topPeople.map(\.credit.id) == [50])
    }

    private func seek(_ seconds: Double, kind: SegmentKind, reverse: Bool = false,
                      titleID: Int = 1, profile: String = "viewer", session: String? = nil) -> Event {
        var sample = event(title(titleID), .seek, day: seconds / 86_400, profile: profile)
        sample.playbackSession = session
        sample.durationSeconds = 600
        sample.telemetry = PlayerTelemetry(fromSeconds: reverse ? 200 : 100, toSeconds: reverse ? 100 : 200,
                                           segment: kind, segmentConfidence: 0.9)
        return sample
    }

    @Test func scrubbingIsSymmetricAndScopedEvenWithInterleavedAnonymousSeeks() {
        let events = [seek(0, kind: .song), seek(1, kind: .action, profile: "other"),
                      seek(2, kind: .dialogue, reverse: true, titleID: 2), seek(3, kind: .song),
                      seek(4, kind: .dialogue, reverse: true, session: "second")]
        let map = PlaybackLearning.boredomMap(events)
        #expect(map == PlaybackLearning.boredomMap(Array(events.reversed())))
        #expect(map[.song] == nil)
        #expect(map[.action, default: 0] < 0 && map[.dialogue, default: 0] > 0)
        #expect(PlaybackLearning.boredomMap([seek(0, kind: .song), seek(4, kind: .song)])[.song] != nil)
    }

    @Test func invalidAudioEvidenceAndTiedClassificationsAreIgnored() {
        let song = SegmentClassification(kind: .song, confidence: 0.8)
        let dialogue = SegmentClassification(kind: .dialogue, confidence: 0.8)
        #expect(SegmentClassification.strongest([song, dialogue]) == nil)
        #expect(SegmentClassification.strongest([dialogue, song]) == nil)
        #expect(SegmentClassification.strongest([song])?.kind == .song)
        var sample = seek(0, kind: .song)
        for confidence in [Double.nan, .infinity, 1.01, 0.59] {
            sample.telemetry?.segmentConfidence = confidence
            #expect(PlaybackLearning.boredomMap([sample]).isEmpty)
        }
        sample.telemetry?.segmentConfidence = 0.6
        for duration in [Double.infinity, 604_801, 320] {
            sample.durationSeconds = duration
            #expect(PlaybackLearning.boredomMap([sample]).isEmpty)
        }
        sample.durationSeconds = 321
        #expect(PlaybackLearning.boredomMap([sample])[.song, default: 0] < 0)
    }

    @Test func storedSkipAndReplaySignalsAffectOnlyTheMatchingProfileAndSegment() async throws {
        let db = try RecsStore()
        let film = title(1)
        try await db.save(titles: [film])
        try await db.record([seek(-30, kind: .song), seek(-20, kind: .dialogue, reverse: true),
                             seek(-10, kind: .action, profile: "other"), seek(10, kind: .action)])
        let stored = try await db.snapshot(profile: "viewer")
        let behavior = Taste(stored, now: now, tuning: Tuning()).behavior
        func score(_ kind: SegmentKind) -> Double {
            var sample = film
            sample.segmentMix = [kind: 1]
            return behavior.fit(sample)
        }
        #expect(score(.song) < 0)
        #expect(score(.dialogue) > 0)
        #expect(score(.action) == 0)
    }

    @Test func theatreProofMustBeForThisFilmProfileAndReleasedCopy() {
        var film = title(1)
        film.digitalRelease = day(-0.5)
        let diary = event(film, day: -98, source: .letterboxd)
        func proof(_ title: Title, _ when: Double, profile: String = "viewer") -> Event {
            var sample = event(title, .availability, day: when, profile: profile)
            sample.cached = true
            sample.premium = true
            return sample
        }
        let early = proof(film, -1)
        let fresh = proof(film, -0.5)
        for invalid in [early, proof(title(2), -0.1), proof(film, -0.1, profile: "other"), proof(film, 1)] {
            #expect(TheatreVisit(title: film, events: [diary, invalid], now: now)?.premiumUntil == nil)
        }
        #expect(TheatreVisit(title: film, events: [diary, early, fresh], now: now)?.premiumUntil == day(1.5))
        for source: Event.Source in [.trakt, .simkl] {
            let played = event(film, .progress, day: -0.25, source: source)
            #expect(TheatreVisit(title: film, events: [diary, fresh, played], now: now) == nil)
        }
    }
}
