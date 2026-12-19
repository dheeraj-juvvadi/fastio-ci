import AppKit
import SwiftUI
import Testing
@testable import Fastio

@MainActor struct LiveTVLifecycleTests {
    @Test func clearingSearchImmediatelyReleasesTheResultAndItsLineup() async {
        let filters = LiveTVFilters()
        filters.query = "news"
        weak var retained: IPTVChannelIndex?
        do {
            let index = lineup("News")
            retained = index
            let request = LiveTVFilters.Request(lineup: index.id, group: "", query: filters.query, favorites: nil)
            await filters.filter(request, in: index)
        }
        #expect(filters.result?.channels.count == 1)
        #expect(retained != nil)
        filters.query = ""
        #expect(filters.result == nil)
        #expect(retained == nil)
    }

    @Test func refreshedLineupReplacesTheSearchResultEvenWithTheSameQuery() async {
        let filters = LiveTVFilters()
        filters.query = "news"
        weak var retained: IPTVChannelIndex?
        do {
            let index = lineup("News")
            retained = index
            await filters.filter(.init(lineup: index.id, group: "", query: filters.query, favorites: nil), in: index)
        }
        let next = lineup("Sports")
        let request = LiveTVFilters.Request(lineup: next.id, group: "", query: filters.query, favorites: nil)
        await filters.filter(request, in: next)
        #expect(retained == nil)
        #expect(filters.result?.request == request)
        #expect(filters.result?.channels.isEmpty == true)
        #expect(filters.result?.channels.index === next)
        #expect(filters.query == "news")
    }

    @Test func removedFavouriteAndStaleSearchCannotRepopulateClearedRows() async {
        let filters = LiveTVFilters()
        let index = lineup("News")
        filters.favorites = true
        let favorites = LiveTVFilters.Request(lineup: index.id, group: "", query: "", favorites: ["1"])
        await filters.filter(favorites, in: index)
        #expect(filters.result?.channels.count == 1)
        filters.favorites = false
        #expect(filters.result == nil)
        await filters.filter(favorites, in: index)
        #expect(filters.result == nil)
        let stale = LiveTVFilters.Request(lineup: index.id, group: "", query: "news", favorites: nil)
        await filters.filter(stale, in: index)
        #expect(filters.result == nil)
        filters.group = "TV"
        await filters.filter(.init(lineup: index.id, group: filters.group, query: "", favorites: nil), in: index)
        #expect(filters.result == nil)
    }

    @Test func suspensionStopsOnlyTheClockAndRestoresItsRequestedCadence() async {
        var suspended = false
        let clock = LiveTVGuideClock(isSuspended: { suspended })
        #expect(clock.activeInterval(hasGuide: false, cadence: 60) == nil)
        #expect(clock.activeInterval(hasGuide: true, cadence: 60) == 60)
        let previous = clock.date
        suspended = true
        #expect(clock.activeInterval(hasGuide: true, cadence: 60) == nil)
        let run = Task { await clock.run(interval: 0.2) }
        await Task.yield()
        run.cancel()
        await run.value
        #expect(clock.date == previous)
        suspended = false
        #expect(clock.activeInterval(hasGuide: true, cadence: 0.2) == 0.2)
        let fixed = LiveTVGuideClock(fixed: previous)
        #expect(fixed.activeInterval(hasGuide: true, cadence: 60) == nil)
    }

    @Test func nativeFindFieldPreservesCompositionAndIgnoresUnchangedModelUpdates() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let filters = LiveTVFilters()
        filters.query = "News"
        let binding = Binding(get: { filters.query }, set: { filters.query = $0 })
        let field = LiveTVFindField.Field(frame: NSRect(x: 0, y: 0, width: 220, height: 26))
        field.connect(binding)
        #expect(field.isEditable && field.isSelectable)
        #expect(field.accessibilityLabel() == String(localized: "Find a channel"))
        #expect(field.stringValue == "News")
        field.stringValue = "News 東"
        field.edited(field.stringValue, marked: true)
        #expect(filters.query == "News")
        field.connect(binding)
        #expect(field.stringValue == "News 東")
        field.stringValue = "News 東京"
        field.edited(field.stringValue, marked: false)
        #expect(filters.query == "News 東京")
        filters.query = ""
        field.connect(binding)
        #expect(field.stringValue.isEmpty)
        field.disconnect()
        field.edited("Old source", marked: false)
        #expect(filters.query.isEmpty)
    }

    @Test func newSourceAwaitsLoadingButACompletedEmptyLineupDoesNot() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let profile = UUID()
        let store = IPTVStore(profile: profile, file: file, currentProfile: { profile }, read: { _ in nil })
        #expect(!store.awaitingLineup)
        let first = IPTVSource(id: UUID(), name: "One", kind: .playlist)
        let second = IPTVSource(id: UUID(), name: "Two", kind: .playlist)
        let sources = IPTVSourceList(sources: [first, second], selected: first.id)
        let date = Date(timeIntervalSinceReferenceDate: 1_000)
        store.installPreview(sources: sources, index: lineup("News"), guide: .init(), fetchedAt: date)
        #expect(!store.awaitingLineup)
        #expect(store.summary?.label == "\(1.formatted()) channel · guide \(liveTVTime(date))")
        try store.select(second.id)
        #expect(store.awaitingLineup)
        #expect(store.channels.isEmpty)
        #expect(store.summary == nil)
        #expect(store.guideFetchedAt == nil)
        store.installPreview(sources: store.document, index: .empty, guide: .init(), fetchedAt: nil)
        #expect(!store.awaitingLineup)
        #expect(store.summary?.label == "\(0.formatted()) channels")
    }

    @Test func lineupSummaryKeepsLocalizedCountsAndTheActualGuideTime() {
        let date = Date(timeIntervalSinceReferenceDate: 12_345)
        let summary = IPTVLineupSummary(count: 30_000, skipped: 1_023, fetchedAt: date)
        let counts = "\(30_000.formatted()) channels · \(1_023.formatted()) unsupported skipped"
        #expect(summary.label == counts + " · guide " + liveTVTime(date))
        #expect(summary.fetchedAt == date)
        let noGuide = IPTVLineupSummary(count: 30_000, skipped: 1_023)
        #expect(noGuide.label == counts)
        #expect(noGuide.fetchedAt == nil)
    }

    private func lineup(_ name: String) -> IPTVChannelIndex {
        let channel = IPTVChannel(id: "1", name: name, group: "TV", guideID: "1", url: URL(fileURLWithPath: "/dev/null"))
        return IPTVChannelIndex(channels: [channel])
    }
}
