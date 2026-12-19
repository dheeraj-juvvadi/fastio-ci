import Foundation
import Testing
@testable import Fastio

struct ConnectionLedgerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func play(_ date: Date, mbps: Double?, stalls: Int = 0, start: Double = 2,
                      host: String = "nexus-15.eu.tb-cdn.pw", samples: Int = 1) -> PlaybackSpeedPlay {
        var row = PlaybackSpeedPlay(id: UUID(), startedAt: date, startupSeconds: start)
        row.stalls = stalls
        if let mbps {
            let server = PlaybackSpeedServer(host: host)
            row.medianMbps = mbps
            row.samples = samples
            row.lastServer = server
            row.servers = [PlaybackSpeedRate(server: server, mbps: mbps)]
        }
        return row
    }

    @Test func rangeUsesOneMedianPerMeasuredPlayAndCountsUnmeasuredStalls() {
        let rows = [
            play(now.addingTimeInterval(-3600), mbps: 10, stalls: 2, start: 2, samples: 1_000),
            play(now.addingTimeInterval(-90), mbps: 90, start: 1),
            play(now.addingTimeInterval(-120), mbps: nil, stalls: 1, start: 7),
            play(now.addingTimeInterval(-86_401), mbps: 210, start: 5),
            play(now.addingTimeInterval(1), mbps: 12)
        ]
        let snapshot = PlaybackSpeedSnapshot(plays: rows, savedCount: rows.count)
        let day = ConnectionLedgerReport(snapshot, range: .day, now: now)
        #expect(day.plays.count == 3)
        #expect(day.measured == 2)
        #expect(day.median == 50)
        #expect(day.stalls == 3)
        #expect(day.stalledPlays == 2)
        #expect(day.medianStart == 2)
        #expect(day.slowest?.id == rows[0].id)
        #expect(day.groups.count == 6)
        #expect(day.groups.flatMap(\.plays).map(\.id) == [rows[0].id, rows[1].id])
        #expect(day.servers.first?.mbps == 50)
        #expect(day.servers.first?.count == 2)
        let week = ConnectionLedgerReport(snapshot, range: .week, now: now)
        #expect(week.median == 90)
        #expect(week.groups.count == 7)
        #expect(week.maximum == 210)
        #expect(week.inspected(UUID()) == rows[1])
        #expect(week.inspected(rows[2].id) == rows[2])
    }

    @Test func localDayBoundariesSurviveDaylightSavingAndTheMonthRange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let end = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 17)))
        let first = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 4)))
        let oldest = try #require(calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: end)))
        let rows = [play(first, mbps: 80), play(first.addingTimeInterval(-1), mbps: 60),
                    play(oldest, mbps: 40), play(oldest.addingTimeInterval(-1), mbps: 10),
                    play(end, mbps: 30)]
        let snapshot = PlaybackSpeedSnapshot(plays: rows)
        let week = ConnectionLedgerReport(snapshot, range: .week, now: end, calendar: calendar)
        let month = ConnectionLedgerReport(snapshot, range: .month, now: end, calendar: calendar)
        #expect(week.groups.first?.id == first)
        #expect(week.groups.first?.plays.first?.medianMbps == 80)
        #expect(week.groups.last?.plays.first?.medianMbps == 30)
        #expect(week.measured == 2)
        #expect(month.groups.count == 30)
        #expect(month.groups.first?.id == oldest)
        #expect(month.measured == 4)
        #expect(month.median == 50)
    }

    @Test func emptyAndMeasuringHaveNoInventedZeroOrServer() {
        let empty = ConnectionLedgerReport(PlaybackSpeedSnapshot(), range: .week, now: now)
        #expect(empty.median == nil)
        #expect(empty.slowest == nil)
        #expect(empty.medianStart == nil)
        #expect(empty.servers.isEmpty)
        #expect(!empty.canClear)
        let active = play(now, mbps: nil)
        let current = PlaybackSpeedSnapshot(plays: [active], liveID: active.id, isPlaying: true)
        let waiting = ConnectionLedgerReport(current, range: .week, now: now)
        #expect(waiting.isPlaying)
        #expect(waiting.median == nil)
        #expect(waiting.groups.flatMap(\.plays).isEmpty)
        #expect(waiting.inspected(nil) == active)
        #expect(ConnectionLedgerCheck.checks(for: active).allSatisfy { $0.state == .unknown })
    }

    @Test func aMeasuredZeroIsDifferentFromNoReadingAndFastestIsNotNecessarilyCurrent() {
        let current = play(now, mbps: 0, stalls: 1)
        let fast = play(now.addingTimeInterval(-10), mbps: 32, host: "nexus-9.apac.tb-cdn.pw")
        let snapshot = PlaybackSpeedSnapshot(plays: [current, fast], liveID: current.id, isPlaying: true)
        let report = ConnectionLedgerReport(snapshot, range: .week, now: now)
        #expect(report.measured == 2)
        #expect(report.median == 16)
        #expect(report.slowest == current)
        #expect(report.servers.first?.current == false)
        #expect(report.servers.last?.current == true)
        #expect(report.servers.last?.mbps == 0)
        #expect(report.inspected(nil) == current)
    }

    @Test func helperSeedsAndEmptyStatsDoNotTurnIntoMeasuredRequirements() {
        let server = PlaybackSpeedServer(host: nil)
        for bps in [0, 1_000_000, 26_000_000] {
            let health = NvpOriginHealth(["bitrate_bps": bps])
            let reading = PlaybackSpeedObservation(health, mbps: nil, server: server)
            #expect(reading.bitrateMbps == nil)
        }
        let empty = NvpOriginHealth(["bytes_fetched": 0, "ahead_s": 0])
        #expect(PlaybackSpeedObservation(empty, mbps: nil, server: server).ahead == nil)
        let actual = NvpOriginHealth(["origin_conns": 1, "ahead_s": 0, "bitrate_bps": 12_500_000])
        let sample = PlaybackSpeedObservation(actual, mbps: 32, server: server)
        #expect(sample.ahead == 0)
        #expect(sample.bitrateMbps == 12.5)
    }

    @Test func suggestionsDependOnStallsAndActualEvidence() {
        var row = play(now, mbps: 8)
        row.bitrateMbps = 14
        #expect(ConnectionLedgerCheck.suggestion(for: row) == nil)
        row.stalls = 1
        #expect(ConnectionLedgerCheck.suggestion(for: row)?.contains("lower-bitrate") == true)
        row.bitrateMbps = nil
        #expect(ConnectionLedgerCheck.suggestion(for: row)?.contains("clear cause") == true)
        row.throttleRemaining = 3
        #expect(ConnectionLedgerCheck.suggestion(for: row)?.contains("provider") == true)
        row.originDown = true
        #expect(ConnectionLedgerCheck.suggestion(for: row)?.contains("stopped responding") == true)
    }

    @Test func doctorReportsObservedExtremaInsteadOfSummingCountdowns() {
        var accumulator = PlaybackSpeedAccumulator(id: UUID(), startedAt: now, startupSeconds: 2)
        let server = PlaybackSpeedServer(host: "nexus-19.apac.tb-cdn.pw")
        for step in 0..<3 {
            let health = NvpOriginHealth([
                "origin_waits_observed": true, "origin_conns": step + 1, "ahead_s": 2 - step,
                "target_ahead_s": 90 + step, "origin_throttle_remaining_s": 5 - step,
                "origin_down": step == 1, "bitrate_bps": 20_000_000
            ])
            let sample = PlaybackSpeedObservation(health, mbps: Double(10 + step), server: server)
            accumulator.append(PlaybackSpeedUpdate(startupSeconds: 2, stalls: 1, playing: true, observation: sample))
        }
        let row = accumulator.summary()
        #expect(row.throttleRemaining == 5)
        #expect(row.budgetRemaining == 0)
        #expect(row.minimumAhead == 0)
        #expect(row.targetAhead == 92)
        #expect(row.peakConnections == 3)
        #expect(row.medianMbps == 11)
        #expect(row.originDown)
        let checks = ConnectionLedgerCheck.checks(for: row)
        #expect(checks.filter { $0.state == .attention }.map(\.title) ==
            ["Server", "Provider throttle", "Read-ahead", "Stream bitrate"])
        #expect(checks.first { $0.title == "Request budget" }?.state == .clear)
    }

    @Test func invalidRatesNeverBecomePlaysAndTheLongPlayRingStaysBounded() {
        let health = NvpOriginHealth(["origin_conns": 3])
        let server = PlaybackSpeedServer(host: nil)
        var accumulator = PlaybackSpeedAccumulator(id: UUID(), startedAt: now, startupSeconds: 1)
        for value in [Double.nan, .infinity, -1] {
            let sample = PlaybackSpeedObservation(health, mbps: value, server: server)
            accumulator.append(PlaybackSpeedUpdate(startupSeconds: 1, stalls: 0, playing: true, observation: sample))
        }
        #expect(accumulator.summary().medianMbps == nil)
        for step in 0..<(PlaybackSpeedAccumulator.limit + 10) {
            let sample = PlaybackSpeedObservation(health, mbps: Double(step), server: server)
            accumulator.append(PlaybackSpeedUpdate(startupSeconds: 1, stalls: 0, playing: true, observation: sample))
        }
        let row = accumulator.summary()
        #expect(row.samples == PlaybackSpeedAccumulator.limit)
        #expect(row.medianMbps == 10 + Double(PlaybackSpeedAccumulator.limit - 1) / 2)
        #expect(row.servers.first?.mbps == row.medianMbps)
    }

    @Test @MainActor func chapterIsDiscoverableUnderSourcesAndPreservesTheExistingLandingPage() {
        #expect(SettingsArea.sources.chapters.contains(.connection))
        #expect(SettingsChapter.connection.area == .sources)
        let entry = SettingsSearchIndex.entries.first { $0.id == "connection" }
        #expect(entry?.route == .sources)
        #expect(entry?.subtitle.localizedCaseInsensitiveContains("buffering doctor") == true)
        #expect(entry?.targetTitle == SettingsChapter.connection.title)
        let destination = SettingsArea.destination(for: .sources)
        #expect(destination.0 == .sources)
        #expect(destination.1 == .route(.debrid))
    }
}
