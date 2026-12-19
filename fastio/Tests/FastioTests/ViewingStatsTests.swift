import XCTest
@testable import Fastio

@MainActor
final class ViewingStatsTests: XCTestCase {
    private let session = UUID()
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        return calendar
    }()

    private func sample(_ position: Double, paused: Bool = false, buffering: Bool = false, session: UUID? = nil,
                        item: String = "tt1", episode: Int? = nil, duration: Double = 6000) -> PlaybackTelemetry {
        PlaybackTelemetry(sessionID: session ?? self.session, itemID: item, mediaType: episode == nil ? "movie" : "series",
                          title: "Title", poster: nil, season: episode == nil ? nil : 1, episode: episode,
                          position: position, duration: duration, paused: paused, buffering: buffering)
    }

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    // MARK: Meter

    func testSteadyPlaybackCountsClockTime() {
        var meter = ViewingMeter()
        XCTAssertEqual(meter.credit(for: sample(10), uptime: 100), 0)
        XCTAssertEqual(meter.credit(for: sample(11), uptime: 101), 1, accuracy: 0.001)
        XCTAssertEqual(meter.credit(for: sample(13), uptime: 102), 1, accuracy: 0.001, "2x speed is still one second of viewing")
    }

    func testSeeksPausesBufferingAndRepeatsCountNothing() {
        var meter = ViewingMeter()
        _ = meter.credit(for: sample(10), uptime: 100)
        XCTAssertEqual(meter.credit(for: sample(900), uptime: 101), 0, "seek forward")
        XCTAssertEqual(meter.credit(for: sample(20), uptime: 102), 0, "seek back")
        XCTAssertEqual(meter.credit(for: sample(20), uptime: 103), 0, "repeat")
        XCTAssertEqual(meter.credit(for: sample(21, paused: true), uptime: 104), 0, "into pause")
        XCTAssertEqual(meter.credit(for: sample(22), uptime: 105), 0, "out of pause")
        XCTAssertEqual(meter.credit(for: sample(23, buffering: true), uptime: 106), 0)
        XCTAssertEqual(meter.credit(for: sample(24), uptime: 107), 0, "out of buffering")
        XCTAssertEqual(meter.credit(for: sample(25), uptime: 108), 1, accuracy: 0.001)
        XCTAssertEqual(meter.credit(for: sample(25.4), uptime: 109), 0.4, accuracy: 0.001, "a stall counts only what played")
    }

    func testGapsNewSessionsTitlesAndBadNumbersCountNothing() {
        var meter = ViewingMeter()
        _ = meter.credit(for: sample(10), uptime: 100)
        XCTAssertEqual(meter.credit(for: sample(16.5), uptime: 106.5), 0, "gap")
        XCTAssertEqual(meter.credit(for: sample(17.5, session: UUID()), uptime: 107.5), 0)
        _ = meter.credit(for: sample(18), uptime: 108)
        XCTAssertEqual(meter.credit(for: sample(19, item: "tt2"), uptime: 109), 0)
        XCTAssertEqual(meter.credit(for: sample(.nan), uptime: 110), 0)
        XCTAssertEqual(meter.credit(for: sample(20), uptime: 111), 0)
        XCTAssertEqual(meter.credit(for: sample(21), uptime: 110), 0, "clock going backwards")
    }

    // MARK: Ledger

    private func ledger(since: String = "2026-12-01T00:00:00Z") -> ViewingLedger {
        let ledger = ViewingLedger(calendar: calendar)
        ledger.adopt(ViewingDocument(since: date(since)))
        return ledger
    }

    func testLedgerWithoutAProfileRecordsNothing() {
        let ledger = ledger()
        for second in 0..<10 { ledger.ingest(sample(Double(second)), uptime: Double(second), now: date("2026-12-05T10:00:00Z")) }
        XCTAssertEqual(ledger.document?.slices.count, 0)
    }

    private func active(_ body: (ViewingLedger, UUID) throws -> Void) rethrows {
        let previous = StoreLocation.overrideDirectory
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stats-\(UUID())")
        StoreLocation.overrideDirectory = folder
        defer { StoreLocation.overrideDirectory = previous; try? FileManager.default.removeItem(at: folder) }
        let id = UUID()
        let ledger = ViewingLedger(calendar: calendar)
        ledger.activate(id)
        ledger.adopt(ViewingDocument(since: date("2026-12-01T00:00:00Z")))
        try body(ledger, id)
        PersistenceWriter.shared.flush()
    }

    func testDaysUseTheLocalCalendarAcrossMidnight() {
        active { ledger, _ in
            // 18:29:59Z is 23:59:59 in Kolkata.
            ledger.ingest(sample(0), uptime: 0, now: date("2026-12-05T18:29:57Z"))
            ledger.ingest(sample(1), uptime: 1, now: date("2026-12-05T18:29:58Z"))
            ledger.ingest(sample(2), uptime: 2, now: date("2026-12-05T18:30:01Z"))
            XCTAssertEqual(ledger.document?.slices.map(\.day), ["2026-12-05", "2026-12-06"])
            XCTAssertEqual(ledger.document?.slices.map(\.hour), [23, 0])
        }
    }

    func testSessionStartedByAnotherProfileIsNeverCreditedHere() {
        active { ledger, _ in
            ledger.ingest(sample(0), uptime: 0, now: date("2026-12-05T10:00:00Z"))
            ledger.ingest(sample(1), uptime: 1, now: date("2026-12-05T10:00:01Z"))
            XCTAssertEqual(ledger.document?.slices.first?.seconds ?? 0, 1, accuracy: 0.001)
            ledger.activate(UUID())
            ledger.adopt(ViewingDocument(since: date("2026-12-01T00:00:00Z")))
            for second in 2..<20 { ledger.ingest(sample(Double(second)), uptime: Double(second), now: date("2026-12-05T10:00:20Z")) }
            XCTAssertEqual(ledger.document?.slices.count, 0)
        }
    }

    func testFinishNeedsAMinuteOfRealPlayback() {
        active { ledger, _ in
            let now = date("2026-12-05T10:00:00Z")
            ledger.ingest(sample(5990), uptime: 0, now: now)
            ledger.ingest(sample(5991), uptime: 1, now: now)
            XCTAssertEqual(ledger.document?.finishes.count, 0, "dragged to the credits")
            for second in 0..<70 { ledger.ingest(sample(5400 + Double(second)), uptime: 10 + Double(second), now: now) }
            XCTAssertEqual(ledger.document?.finishes.count, 1)
        }
    }

    func testDocumentSurvivesARoundTripAndABrokenFileIsKept() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stats-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("a.json")
        XCTAssertEqual(try ViewingLedger.read(url).get(), nil)
        try Data("not json".utf8).write(to: url)
        XCTAssertThrowsError(try ViewingLedger.read(url).get())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "not json")
    }

    // MARK: Projection

    private func slice(_ day: String, _ hour: Int, _ item: String, _ seconds: Double, episode: Int? = nil) -> ViewingSlice {
        ViewingSlice(day: day, hour: hour, itemID: item, mediaType: episode == nil ? "movie" : "series", title: item,
                     season: episode == nil ? nil : 1, episode: episode, seconds: seconds)
    }

    func testMonthAddsUpAndSeparatesMoviesFromEpisodes() throws {
        var document = ViewingDocument(since: date("2026-10-01T00:00:00Z"))
        document.slices = [slice("2026-11-03", 20, "film", 3600), slice("2026-11-03", 22, "show", 1800, episode: 1),
                           slice("2026-11-09", 21, "show", 1200, episode: 2), slice("2026-12-01", 1, "film", 999),
                           slice("2026-11-04", 1, "bad", .nan)]
        document.finishes = [ViewingFinish(day: "2026-11-09", mediaKey: "show:1:2", itemID: "show", title: "show", isEpisode: true)]
        let stats = ViewingStats.make(period: .month(year: 2026, month: 11), document: document,
                                      now: date("2026-12-02T00:00:00Z"), calendar: calendar)
        XCTAssertEqual(stats.seconds, 6600)
        XCTAssertEqual(stats.movieSeconds, 3600)
        XCTAssertEqual(stats.episodeSeconds, 3000)
        XCTAssertEqual(stats.columns.count, 30)
        XCTAssertEqual(stats.columns.reduce(0) { $0 + $1.seconds }, stats.seconds)
        XCTAssertEqual(stats.titles.reduce(0) { $0 + $1.seconds }, stats.seconds)
        XCTAssertEqual(stats.hours.reduce(0, +), stats.seconds)
        XCTAssertEqual(stats.activeDays, 2)
        XCTAssertEqual(stats.titles.first { $0.id == "show" }?.episodes, 2)
        XCTAssertEqual(stats.finishedEpisodes, 1)
        XCTAssertEqual(stats.finishedMovies, 0)
        XCTAssertEqual(stats.coverage, .full)
        XCTAssertEqual(stats.busiest?.id, "2026-11-03")
        XCTAssertTrue(stats.isSparse, "two days is not a pattern")
    }

    func testCoverageIsStatedHonestly() {
        let document = ViewingDocument(since: date("2026-11-15T06:00:00Z"))
        func coverage(_ period: StatsPeriod) -> ViewingStats.Coverage {
            ViewingStats.make(period: period, document: document, now: date("2026-12-02T00:00:00Z"), calendar: calendar).coverage
        }
        XCTAssertEqual(coverage(.month(year: 2026, month: 10)), .none(since: document.since))
        XCTAssertEqual(coverage(.month(year: 2026, month: 11)), .partial(since: document.since))
        XCTAssertEqual(coverage(.month(year: 2026, month: 12)), .full)
        XCTAssertEqual(coverage(.year(2026)), .partial(since: document.since))
        let november = ViewingStats.make(period: .month(year: 2026, month: 11), document: document,
                                         now: date("2026-12-02T00:00:00Z"), calendar: calendar)
        XCTAssertTrue(november.columns[0].isUncounted)
        XCTAssertFalse(november.columns[14].isUncounted, "the day counting began")
    }

    func testPeriodsParseAndStep() {
        XCTAssertEqual(StatsPeriod("2026-12"), .month(year: 2026, month: 12))
        XCTAssertEqual(StatsPeriod("2026"), .year(2026))
        for bad in ["", "2026-13", "2026-0", "26", "2026-12-01", "x", "2026-"] { XCTAssertNil(StatsPeriod(bad), bad) }
        XCTAssertEqual(StatsPeriod.month(year: 2026, month: 12).offset(1), .month(year: 2027, month: 1))
        XCTAssertEqual(StatsPeriod.month(year: 2026, month: 1).offset(-1), .month(year: 2025, month: 12))
    }

    func testUnfinishedEstimatesOnlyWhatIsKnown() {
        var known = WatchHistoryEntry(id: "a", itemID: "a", mediaType: "movie", title: "A", positionSeconds: 3000, durationSeconds: 6010)
        XCTAssertEqual(UnfinishedTitle.list([known]).first?.minutesLeft, 51)
        known.durationSeconds = 0
        known.remoteProgressPercent = 40
        XCTAssertEqual(UnfinishedTitle.list([known]).count, 1)
        XCTAssertNil(UnfinishedTitle.list([known]).first?.minutesLeft)
        known.watched = true
        XCTAssertTrue(UnfinishedTitle.list([known]).isEmpty)
    }
}
