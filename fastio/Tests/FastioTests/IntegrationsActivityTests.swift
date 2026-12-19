import Foundation
import Testing
@testable import Fastio

struct IntegrationsActivityTests {
    private let profile = UUID()
    private let evening = Date(timeIntervalSince1970: 19 * 3600 + 120)
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .gmt
        return value
    }

    private func event(_ action: TrackingScrobbleAction, _ seconds: TimeInterval, id: UUID = UUID(),
                       owner: UUID? = nil, provider: TrackingProviderId = .trakt,
                       episode: Int? = nil, percent: Double = 10,
                       outcome: IntegrationsEvent.Outcome = .sent) -> IntegrationsEvent {
        let entry = WatchHistoryEntry(id: "fixture", itemID: "tmdb:95396", mediaType: "series",
                                      title: "Severance", updatedAt: evening.addingTimeInterval(seconds),
                                      season: 2, episode: episode ?? 7)
        return IntegrationsEvent(id: id, profile: owner ?? profile, provider: provider,
                                 action: action, entry: entry, percent: percent, outcome: outcome)
    }

    private func timeline(_ rows: [IntegrationsEvent], at offset: TimeInterval = 7200) -> IntegrationsTimeline {
        .init(events: rows, profile: profile, now: evening.addingTimeInterval(offset), calendar: calendar)
    }

    @Test func pauseAndResumeUseSeparateIntervalsAndOneAxis() throws {
        let result = timeline([event(.stop, 1800, percent: 91.7), event(.pause, 600),
                               event(.start, 0), event(.start, 900)])
        let lane = try #require(result.lanes.first)
        #expect(result.heading == "Tonight")
        #expect(result.sent == 4)
        #expect(result.failed == 0)
        #expect(result.recent.map(\.action) == [.stop, .start, .pause, .start])
        #expect(lane.intervals.map(\.duration) == [600, 900])
        #expect(lane.title == "Severance S2 E7")
        #expect(lane.percent == 92)
        #expect(result.fraction(result.start.addingTimeInterval(-1)) == 0)
        #expect(result.fraction(result.end.addingTimeInterval(1)) == 1)
        #expect(result.ticks.first == result.start)
        #expect(result.ticks.last == result.end)
        #expect(result.latest[.trakt]?.action == .stop)
    }

    @Test func unmatchedEventsStayTicksAndNeverPairAcrossTrackerEpisodeOrProfile() {
        let result = timeline([
            event(.start, 10), event(.stop, 30, provider: .simkl),
            event(.stop, 40, owner: UUID()), event(.stop, 60, episode: 8),
            event(.stop, 9000), event(.start, -4000)
        ])
        #expect(result.sent == 3)
        #expect(result.lanes.count == 2)
        #expect(result.lanes.allSatisfy { $0.intervals.isEmpty })
        #expect(result.latest[.trakt]?.title == "Severance S2 E8")
        let empty = IntegrationsTimeline(events: result.recent, profile: nil, now: evening, calendar: calendar)
        #expect(empty.lanes.isEmpty)
        #expect(empty.latest.isEmpty)
    }

    @Test func failuresAndPendingStopsNeverCountAsDelivered() {
        let result = timeline([event(.start, 0), event(.pause, 20, outcome: .failed),
                               event(.stop, 42, outcome: .pending)])
        #expect(result.sent == 1)
        #expect(result.pending == 1)
        #expect(result.failed == 1)
        #expect(result.latest[.trakt]?.action == .start)
        #expect(event(.stop, 0, percent: .nan).percent == nil)
        #expect(event(.stop, 0, percent: .infinity).percent == nil)
        #expect(event(.stop, 0, percent: 101).percent == nil)
    }

    @Test func eveningCrossesMidnightAndDaytimeUsesToday() {
        let row = event(.start, 0)
        let late = timeline([row], at: 7 * 3600)
        #expect(late.heading == "Tonight")
        #expect(late.sent == 1)
        let morning = timeline([row], at: 13 * 3600)
        #expect(morning.heading == "Today")
        #expect(morning.sent == 0)
        #expect(morning.latest[.trakt]?.at == row.at)
    }

    @Test func narrowInspectorProtectsTheFirstAndLastTimeLabels() {
        let first = event(.start, -18 * 3600)
        let result = timeline([first], at: -6 * 3600)
        let labels = result.visibleTicks(width: 304)
        #expect(labels.first == result.start)
        #expect(labels.last == result.end)
        let positions = labels.map { min(285.0, max(19.0, result.fraction($0) * 304.0)) }
        for (before, after) in zip(positions, positions.dropFirst()) {
            #expect(after - before >= 52)
        }
        #expect(result.visibleTicks(width: 70) == [result.start])
    }

    @MainActor @Test func progressReportsPreserveDurationsAndActualDeliveryCount() throws {
        let log = IntegrationsActivity()
        let first = event(.start, 0)
        let pulse = event(.start, 10)
        log.append(first)
        log.append(event(.start, 5, provider: .simkl))
        log.append(pulse)
        log.append(pulse)
        log.append(event(.start, 20))
        log.append(event(.pause, 35))
        log.append(event(.start, 50))
        log.append(event(.start, 60))
        let result = timeline(log.events)
        let lane = try #require(result.lanes.first)
        #expect(log.events.count == 4)
        #expect(result.sent == 7)
        #expect(lane.intervals.map(\.duration).sorted() == [10, 35])
        #expect(result.latest[.trakt]?.lastAt == evening.addingTimeInterval(60))
    }

    @MainActor @Test func retryReplacesPendingOnceAndIgnoresOtherOwners() {
        let log = IntegrationsActivity()
        let id = UUID()
        log.append(event(.stop, 0, id: id, outcome: .pending))
        let revision = log.revision
        log.append(event(.stop, 0, id: id, outcome: .pending))
        #expect(log.revision == revision)
        log.append(event(.stop, 0, id: id, owner: UUID()))
        log.append(event(.stop, 0, id: id, provider: .simkl))
        #expect(timeline(log.events).pending == 1)
        log.append(event(.stop, 0, id: id))
        log.append(event(.stop, 0, id: id, outcome: .failed))
        #expect(log.events.count == 1)
        #expect(timeline(log.events).sent == 1)
        #expect(timeline(log.events).pending == 0)
    }

    @MainActor @Test func removalIsScopedToOwnerProviderAndHistoryKey() {
        let log = IntegrationsActivity()
        let other = UUID()
        let episode = event(.start, 0)
        log.append(episode)
        log.append(event(.stop, 60, provider: .simkl))
        log.append(event(.stop, 80, episode: 8))
        log.append(event(.stop, 90, owner: other))
        log.clear(profile: profile, provider: .simkl)
        #expect(log.events.count == 3)
        log.clear(profile: profile, entryKey: episode.key)
        #expect(log.events.count == 2)
        log.clear(profile: profile)
        #expect(log.events.map(\.profile) == [other])
    }

    @MainActor @Test func historyIsBoundedAndDropsOldestEntries() {
        let log = IntegrationsActivity()
        for index in 0...IntegrationsActivity.capacity { log.append(event(.stop, TimeInterval(index))) }
        #expect(log.events.count == IntegrationsActivity.capacity)
        #expect(log.events.first?.at == evening.addingTimeInterval(1))
    }
}
