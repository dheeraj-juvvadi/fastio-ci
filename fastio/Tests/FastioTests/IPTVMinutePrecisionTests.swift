import Foundation
import Testing
@testable import Fastio

struct IPTVMinutePrecisionTests {
    @Test func readsMinutePrecisionWithExplicitOffsetAndDefaultUTC() throws {
        let xml = """
        <tv>
          <programme channel="news" start="202612291030 +0530" stop="202612290530">
            <title>Morning news</title>
          </programme>
          <programme channel="news" start="20261229053000 +0000" stop="202612290600">
            <title>Weather</title>
          </programme>
        </tv>
        """
        let channel = IPTVChannel(id: "1", name: "News", group: "", guideID: "news",
                                  url: URL(string: "https://example.invalid/news")!)
        let formatter = ISO8601DateFormatter()
        let start = try #require(formatter.date(from: "2026-12-29T05:00:00Z"))
        let guide = try IPTVGuide.read(Data(xml.utf8), channels: [channel], now: start)
        let listings = guide.listings(for: channel, at: start)
        #expect(listings.now?.title == "Morning news")
        #expect(listings.now?.start == start)
        let boundary = start.addingTimeInterval(1800)
        #expect(listings.now?.stop == boundary)
        #expect(listings.next?.title == "Weather")
        #expect(guide.listings(for: channel, at: boundary).now?.title == "Weather")
    }
}
