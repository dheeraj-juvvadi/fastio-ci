import CryptoKit
import Foundation
import Testing
@testable import Fastio

struct LiveTVCatalogStorageTests {
    private func channel(_ id: String, name: String? = nil, guide: String? = nil) -> IPTVChannel {
        IPTVChannel(id: id, name: name ?? id, group: "Fixture", guideID: guide ?? id,
                    url: URL(fileURLWithPath: "/dev/null"))
    }

    @Test func onlyIdenticalListingsShareStorageWithinOneGuide() throws {
        let now = try Date("2026-12-01T08:15:00Z", strategy: .iso8601)
        let rows = [channel("first"), channel("second"), channel("different"), channel("shorter"),
                    channel("offset"), channel("alias", name: "Morning Feed", guide: "missing")]
        let xml = """
        <tv>
        <channel id="alias-feed"><display-name> morning FEED </display-name></channel>
        <programme channel="first" start="20261201080000 +0000" stop="20261201090000 +0000"><title>News</title></programme>
        <programme channel="second" start="20261201080000 +0000" stop="20261201090000 +0000"><title>News</title></programme>
        <programme channel="different" start="20261201080000 +0000" stop="20261201090000 +0000"><title>Sport</title></programme>
        <programme channel="shorter" start="20261201080000 +0000" stop="20261201085900 +0000"><title>News</title></programme>
        <programme channel="offset" start="20261201080000 +0100" stop="20261201090000 +0100"><title>News</title></programme>
        <programme channel="alias-feed" start="20261201080000 +0000" stop="20261201090000 +0000"><title>News</title></programme>
        </tv>
        """
        let bytes = Data(xml.utf8)
        let guide = try IPTVGuide.read(bytes, channels: rows, now: now)
        let first = try #require(guide.schedules["first"])
        #expect(guide.schedules.count == rows.count)
        #expect(guide.schedules["second"] === first)
        #expect(guide.schedules["alias"] === first)
        #expect(guide.schedules["different"] !== first)
        #expect(guide.schedules["shorter"] !== first)
        #expect(guide.schedules["offset"] !== first)
        #expect(guide.schedules["offset"]?.current(at: now) == nil)
        #expect(first.current(at: now)?.title == "News")
        let separate = try IPTVGuide.read(bytes, channels: rows, now: now)
        #expect(separate.matches(guide))
        #expect(separate.schedules["first"] !== first)
    }

    @Test func exceedingTheSharingCachePreservesEveryDistinctChannel() throws {
        let now = try Date("2026-12-01T08:15:00Z", strategy: .iso8601)
        let channels = (0..<530).map { channel("channel-\($0)") }
        let values = channels.map {
            "<programme channel=\"\($0.id)\" start=\"20261201080000\" stop=\"20261201090000\"><title>\($0.id)</title></programme>"
        }
        let bytes = Data(("<tv>" + values.joined() + "</tv>").utf8)
        let guide = try IPTVGuide.read(bytes, channels: channels, now: now)
        #expect(guide.schedules.count == channels.count)
        #expect(channels.allSatisfy { guide.listings(for: $0, at: now).now?.title == $0.id })
    }

    @Test func monotonicAndNestedStopTimesMatchDirectLookup() {
        func instant(_ value: Int) -> Date { Date(timeIntervalSinceReferenceDate: Double(value)) }
        func item(_ start: Int, _ stop: Int) -> IPTVProgramme {
            IPTVProgramme(title: "Listing \(start)", start: instant(start), stop: instant(stop))
        }
        let cases: [[IPTVProgramme]] = [[], [item(0, 10), item(5, 10), item(8, 15)],
                                        [item(18, 30), item(0, 20), item(7, 10), item(12, 17)]]
        for values in cases {
            let schedule = IPTVGuide.Schedule(values)
            let ordered = values.sorted { $0.start < $1.start }
            #expect(schedule.programmes == ordered)
            for n in -2...32 {
                let now = instant(n)
                let end = instant(n + 5)
                let current = ordered.first { $0.start <= now && $0.stop > now }
                let overlapping = ordered.filter { $0.start < end && $0.stop > now }
                #expect(schedule.current(at: now) == current)
                #expect(schedule.programmes(from: now, to: end) == overlapping)
            }
        }
    }

    @Test func streamedLinesAndOpaqueIDsPreserveExistingFavourites() throws {
        let base = try #require(URL(string: "https://fixture.invalid/live/list.m3u"))
        let playlist = "\u{feff}#EXTM3U\r\n\n#EXTINF:-1 tvg-id=\"news\",First\nfirst.m3u8\r" +
            "#EXTINF:-1 tvg-id=\"news\" group-title=\"Sport\",Second\r\nsecond.m3u8\n" +
            "#EXTINF:-1,Third\n#EXTGRP:Films\nthird.m3u8"
        let result = try IPTVProvider.parseM3U(Data(playlist.utf8), base: base, guideOverride: nil)
        func originalID(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        }
        let expected = [originalID("news"), originalID(originalID("Sport\nSecond\n/live/second.m3u8")),
                        originalID(originalID("Films\nThird\n/live/third.m3u8"))]
        #expect(result.channels.map(\.id) == expected)
        #expect(result.channels.map(\.group) == ["Other", "Sport", "Films"])
        #expect(result.channels.map(\.name) == ["First", "Second", "Third"])
        #expect(result.skipped == 0)
    }

    @MainActor @Test func leavingAndReopeningKeepsTheSameIndexAndGuide() async {
        let profile = UUID()
        let source = IPTVSource(id: UUID(), name: "Local", kind: .playlist)
        let channels = [channel("one"), channel("two")]
        let index = IPTVChannelIndex(channels: channels)
        let schedule = IPTVGuide.Schedule([IPTVProgramme(title: "News", start: .distantPast, stop: .distantFuture)])
        let guide = IPTVGuide(schedules: ["one": schedule, "two": schedule])
        let store = IPTVStore(profile: profile,
                              file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                              currentProfile: { profile }, read: { _ in Issue.record("Unexpected provider access"); return nil })
        store.installPreview(sources: .init(sources: [source], selected: source.id), index: index, guide: guide, fetchedAt: .now)
        store.cancelLoads()
        await store.load()
        #expect(store.channelIndex === index)
        #expect(store.guide.schedule(for: channels[1]) === schedule)
        #expect(store.channels == channels)
        #expect(!store.loading && !store.guideLoading)
    }
}
