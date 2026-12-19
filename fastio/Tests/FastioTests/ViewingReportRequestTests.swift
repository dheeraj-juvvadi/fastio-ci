import Foundation
import Testing
@testable import Fastio

struct ViewingReportRequestTests {
    @Test func monthAndYearProjectionsMatchTheSameLedger() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let slice = ViewingSlice(day: "2023-11-14", hour: 17, itemID: "film", mediaType: "movie", title: "Film",
                                 poster: nil, season: nil, episode: nil, seconds: 92)
        let input = ViewingDocument(since: now - 3_600, slices: [slice])
        for period in [StatsPeriod.month(year: 2023, month: 11), .year(2023)] {
            let request = ViewingReportRequest(profile: UUID(), revision: 9, period: period, day: calendar.startOfDay(for: now))
            let actual = await request.project(input, calendar: calendar)
            #expect(actual == ViewingStats.make(period: period, document: input, now: now, calendar: calendar))
        }
    }

    @Test func differentProfilesOrRevisionsCannotReuseAReport() {
        let id = UUID(), day = Date()
        let original = ViewingReportRequest(profile: id, revision: 1, period: .year(2025), day: day)
        #expect(original != ViewingReportRequest(profile: UUID(), revision: 1, period: .year(2025), day: day))
        #expect(original != ViewingReportRequest(profile: id, revision: 2, period: .year(2025), day: day))
        #expect(original != ViewingReportRequest(profile: id, revision: 1, period: .year(2026), day: day))
    }
}
