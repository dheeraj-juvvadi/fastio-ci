import XCTest
@testable import Fastio

@MainActor
final class LibraryReleaseCalendarTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        value.firstWeekday = 2
        return value
    }

    func testDateOnlyKeepsOriginalDayWhileTimestampRespectsTimeZone() throws {
        let day = try XCTUnwrap(LibraryReleaseDates.parse("2024-02-29", calendar: calendar))
        XCTAssertEqual(calendar.component(.day, from: day), 29)
        let instant = try XCTUnwrap(LibraryReleaseDates.parse("2024-02-29T02:00:00.125Z", calendar: calendar))
        XCTAssertEqual(calendar.component(.day, from: instant), 28)
        XCTAssertNil(LibraryReleaseDates.parse("2024-02-30", calendar: calendar))
        XCTAssertNil(LibraryReleaseDates.parse("2024", calendar: calendar))
        XCTAssertNil(LibraryReleaseDates.parse("coming soon", calendar: calendar))
    }

    func testGridHonorsCalendarFirstWeekdayAndLeapMonth() throws {
        let day = try XCTUnwrap(LibraryReleaseDates.parse("2024-02-17", calendar: calendar))
        let cells = LibraryReleaseDates.monthCells(containing: day, calendar: calendar)
        XCTAssertEqual(cells.prefix(while: { $0 == nil }).count, 3)
        XCTAssertEqual(cells.compactMap { $0 }.count, 29)
    }

    func testAgendaPreservesDistinctSeriesWithSameEpisodeIDAndDeduplicates() {
        let episode = Video(id: "1", title: "Pilot", season: 1, episode: 1, released: "2026-12-04")
        let series = MediaItem(id: "seriesA", type: .series, name: "A", videos: [episode, episode])
        var other = series
        other.id = "seriesB"; other.name = "B"
        var movie = series
        movie.type = .movie; movie.id = "movie"
        let result = LibraryReleaseDates.schedule([other, series, movie], calendar: calendar)
        XCTAssertEqual(result.values.first?.map { $0.item.id }, ["seriesA", "seriesB"])
        XCTAssertNil(result.values.first?.first?.item.videos)
    }

    func testLoadingPartialMetadataKeepsSuccessfulTitlesAndCanRetry() async {
        let loader = LibraryReleaseCalendarLoader()
        let episode = Video(id: "pilot", season: 1, episode: 1, released: "2026-12-04")
        let first = MediaItem(id: "one", type: .series, name: "First", videos: [episode])
        var second = first
        second.id = "two"
        await loader.load(seeds: [first, second], calendar: calendar) { $0.id == first.id ? $0 : nil }
        XCTAssertEqual(loader.missing, 1)
        XCTAssertEqual(loader.days.values.first?.count, 1)
        await loader.load(seeds: [first, second], calendar: calendar) { $0 }
        XCTAssertEqual(loader.missing, 0)
        XCTAssertEqual(loader.days.values.first?.count, 2)
    }
}
