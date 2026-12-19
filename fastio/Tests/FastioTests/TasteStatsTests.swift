import FastioRecs
import Foundation
import Testing
@testable import Fastio

@MainActor
struct TasteStatsTests {
    private actor Reads {
        var count = 0
        var years = [Int]()
        func didLoad() { count += 1 }
        func didLoad(year: Int) { years.append(year) }
    }

    @Test func privateProfileRequiresAnActiveSessionAndUnlock() {
        typealias Owner = TasteDestination.Owner
        let account = AuthState.authenticated(userId: "viewer", email: nil, isAnonymous: false)
        let guest = AuthState.authenticated(userId: "local", email: nil, isAnonymous: true)
        let local = Profile(name: "Local")
        var locked = Profile(name: "Locked", profileIndex: 2, pinEnabled: true)
        #expect(Owner(state: .unauthenticated, profile: local, confirmed: local.id) == nil)
        #expect(Owner(state: .loading, profile: local, confirmed: local.id) == nil)
        #expect(Owner(state: account, profile: nil, confirmed: nil) == nil)
        #expect(Owner(state: guest, profile: local, confirmed: nil)?.profile == local.id)
        #expect(Owner(state: account, profile: locked, confirmed: local.id) == nil)
        #expect(Owner(state: account, profile: locked, confirmed: locked.id)?.profile == locked.id)
        locked.remoteOwnerID = "viewer"
        locked.remoteOwnerBackend = "fixture"
        #expect(Owner(state: guest, profile: locked, confirmed: locked.id) == nil)
        locked.remoteOwnerID = "another"
        #expect(Owner(state: account, profile: locked, confirmed: locked.id) == nil)
    }

    @Test func projectedDataAndCorrectionsStayWithOneProfile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("recs.sqlite")
        let profile = UUID()
        let key = profile.uuidString.lowercased()
        let other = UUID().uuidString.lowercased()
        let store = try RecsStore(at: file)
        let calendar = Calendar(identifier: .gregorian)
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12)))
        let previous = try #require(calendar.date(byAdding: .year, value: -1, to: now))
        let series = TitleID(.tv, 10)
        var item = FastioRecs.Title(id: series, name: "Fictional series", language: "en")
        item.genres = ["Drama"]
        item.credits = [
            Credit(id: 31, name: "Lead", role: .director), Credit(id: 31, name: "Lead", role: .writer),
            Credit(id: 12, name: "Studio", role: .banner)
        ]
        try await store.save(titles: [item])
        var events = (1...5).map { episode in
            var event = FastioRecs.Event(key: "ep-\(episode)", profile: key, title: series,
                                         date: now.addingTimeInterval(-Double(episode) * 86_400),
                                         source: .app, signal: .finish)
            event.episode = episode
            event.season = 1
            return event
        }
        events.append(FastioRecs.Event(key: "old", profile: key, title: series, date: previous, source: .app, signal: .finish))
        events.append(FastioRecs.Event(key: "time", profile: key, title: series, date: now,
                                      source: .app, signal: .watchTime, value: 4320))
        events.append(FastioRecs.Event(key: "different", profile: other, title: series, date: now,
                                      source: .app, signal: .watchTime, value: 9000))
        try await store.record(events)
        try await store.updateTaste(profile: other, person: 31, action: .mute)
        let report = try await TasteReport.load(url: file, profile: profile, now: now)
        #expect(report.latest.minutes == 72)
        #expect(report.latest.titles == 1)
        #expect(report.latest.episodes == 5)
        #expect(report.eras.first?.watches == 5)
        #expect(report.eras.first?.current == true)
        #expect(report.people.map(\.id) == [.person(31)])
        #expect(report.choices.isEmpty)
        #expect(report.years == [2025, 2026])
        let previousYear = try await report.yearData(2025)
        #expect(previousYear.titles == 1)
        #expect(previousYear.minutes == 0)
        // Timing already recorded by the engine must never be counted twice.
        var ledger = ViewingDocument(since: previous)
        ledger.slices = ["2025-12-18", "2026-12-17", "2028-01-01"].map { day in
            ViewingSlice(day: day, hour: 10, itemID: "fixture", mediaType: "series",
                         title: "Fictional series", season: 1, episode: 1, seconds: 3660)
        }
        let measured = try await TasteReport.load(url: file, profile: profile, now: now, ledger: ledger)
        #expect(measured.latest.minutes == 72)
        #expect(measured.years == [2025, 2026])
        let priorMeasured = try await measured.yearData(2025)
        #expect(priorMeasured.minutes == 61)
        let group = try #require(report.groups.first)
        try await report.save(group.id, .mute)
        try await report.save(.person(31), .pin)
        let reopened = try await TasteReport.load(url: file, profile: profile, now: now)
        #expect(reopened.choices[group.id] == .mute)
        #expect(reopened.groups.contains { $0.id == group.id })
        #expect(reopened.choices[.person(31)] == .pin)
        let second = try await store.tasteSnapshot(profile: other)
        #expect(second.controls.mutedPeople == [31])
        #expect(second.controls.mutedGroups.isEmpty)
        try await reopened.save(group.id, .clear)
        let first = try await store.tasteSnapshot(profile: key)
        #expect(first.controls.mutedGroups.isEmpty)
    }

    @Test func modeAndYearChangesReuseOneReadAndPreserveSelections() async throws {
        let calls = Reads()
        let model = TasteModel(initial: .overview, loader: {
            await calls.didLoad()
            let fixture = TasteFixture.report()
            return TasteReport(groups: fixture.groups, people: fixture.people, eras: fixture.eras,
                               years: fixture.years, latest: fixture.latest, choices: fixture.choices,
                               yearData: { year in
                                   await calls.didLoad(year: year)
                                   return try await fixture.yearData(year)
                               }, save: fixture.save)
        }, permitted: { true }, didChange: {})
        let load = model.load()
        let duplicate = model.load()
        #expect(load == duplicate)
        await load?.value
        #expect(model.eras[model.selected].label == "The Bear")
        model.select(2)
        model.switchMode(.wrapped)
        #expect(model.eras[model.selected].label == "Brooklyn Nine-Nine")
        await model.moveYear(-1)?.value
        #expect(model.annual?.year == 2025)
        #expect(model.adjacentYear(-1) == nil)
        await model.moveYear(1)?.value
        await model.moveYear(-1)?.value
        model.switchMode(.overview)
        #expect(model.selected == 2)
        #expect(await calls.count == 1)
        #expect(await calls.years == [2025])
    }

    @Test func pinMuteClearAndUndoAreExclusiveAndSharedAcrossModes() async throws {
        var refreshes = 0
        let model = TasteModel(initial: .overview, loader: { TasteFixture.report() },
                               permitted: { true }, didChange: { refreshes += 1 })
        await model.load()?.value
        let person = try #require(model.people.first)
        #expect(model.choices[person.id] == .pin)
        let first = model.toggle(person, .mute)
        let duplicate = model.toggle(person, .pin)
        #expect(duplicate == nil)
        await first?.value
        model.switchMode(.wrapped)
        #expect(model.choices[person.id] == .mute)
        await model.toggle(person, .mute)?.value
        #expect(model.choices[person.id] == nil)
        await model.undo()?.value
        #expect(model.choices[person.id] == .mute)
        await model.undo()?.value
        #expect(model.choices[person.id] == .pin)
        #expect(!model.canUndo)
        #expect(refreshes == 4)
        await model.moveYear(-1)?.value
        let earlier = try #require(model.people.first)
        await model.toggle(earlier, .pin)?.value
        model.switchMode(.overview)
        #expect(model.people.contains { $0.id == earlier.id })
        model.stop()
        #expect(model.report == nil && model.annual == nil)
        #expect(model.choices.isEmpty && !model.canUndo)
    }

    @Test func failedWriteKeepsPriorSettingAndUndoHistory() async throws {
        let model = TasteModel(initial: .overview, loader: {
            let fixture = TasteFixture.report()
            return TasteReport(groups: fixture.groups, people: fixture.people, eras: fixture.eras,
                               years: fixture.years, latest: fixture.latest, choices: fixture.choices,
                               yearData: fixture.yearData, save: { _, action in
                                   if action == .pin { throw CocoaError(.fileWriteUnknown) }
                               })
        }, permitted: { true }, didChange: {})
        await model.load()?.value
        let person = try #require(model.people.first)
        await model.toggle(person, .mute)?.value
        await model.undo()?.value
        #expect(model.issue == .saveFailed)
        #expect(model.choices[person.id] == .mute)
        #expect(model.canUndo)
        #expect(!model.saving)
    }

    @Test func hiddenAndSwitchedProfilesDropPendingWork() async {
        var allowed = true
        let model = TasteModel(initial: .overview, loader: { TasteFixture.report() },
                               permitted: { allowed }, didChange: { Issue.record("Unexpected refresh") })
        let pending = model.load()
        model.stop()
        await pending?.value
        #expect(model.report == nil)
        let second = model.load()
        allowed = false
        await second?.value
        #expect(model.report == nil)
        model.stop()
        let blocked = model.load()
        #expect(blocked == nil)
    }

    @Test func emptyAndMissingStoresRemainDistinctAndDoNotCreateAStore() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("absent.sqlite")
        let missing = TasteModel(initial: .overview, loader: {
            try await TasteReport.load(url: file, profile: UUID())
        }, permitted: { true }, didChange: {})
        await missing.load()?.value
        #expect(missing.issue == .notReady)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(TasteFixture.report(empty: true).isEmpty)
    }

    @Test func chartKeepsAnExactCountAndBoundedGeometry() {
        let small = TasteChartScale(peak: 31)
        #expect(small.columns == 3)
        #expect(small.marks(31) == 31)
        let large = TasteChartScale(peak: 2050)
        #expect(large.marks(2050) <= 99)
        #expect(large.unit * large.marks(2050) >= 2050)
        #expect(TasteChartScale.window(count: 14, selected: 13, capacity: 7) == 7..<14)
        #expect(TasteChartScale.window(count: 14, selected: 0, capacity: 7) == 0..<7)
        #expect(TasteChartScale.window(count: 2, selected: 1, capacity: 7) == 0..<2)
    }
}
