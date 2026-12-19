import AppKit
import AVFoundation
import Combine
import Testing
import XCTest
@testable import Fastio

struct LiveTVResidentStorageTests {
    private func channel(_ url: URL, compact: Bool) -> IPTVChannel {
        IPTVChannel(id: "1", name: "News", group: "Local", guideID: "news", url: url, compactAddress: compact)
    }

    @Test func storedStreamRetainsURLSemanticsAndDoesNotPrintItsAddress() throws {
        let base = try #require(URL(string: "https://fixture.invalid/folder/"))
        let absolute = [
            "https://fixture.invalid/live/a%2Fb/%2B%20p/17.m3u8?a=one+two&a=%26%2B&flag#clip",
            "https://fictional-user:fixture%3Apass@fixture.invalid:8443/stream/%7e?ticket=private-fixture",
            "https://fixture.invalid/東京/New Delhi/é.m3u8?name=हिन्दी",
            "http://[2001:db8::1]:8080/live/17.m3u8?ticket=private-fixture"
        ]
        var urls = try absolute.map { try #require(URL(string: $0)) }
        urls.append(try #require(URL(string: "../stream.m3u8?order=1&order=2", relativeTo: base)))
        urls.append(URL(fileURLWithPath: "/dev/null"))
        for url in urls {
            let stored = channel(url, compact: true)
            let restored = stored.url
            #expect(stored == channel(url, compact: false))
            #expect(stored == channel(url, compact: true))
            #expect(restored.absoluteString.utf8.elementsEqual(url.absoluteString.utf8))
            #expect(restored.relativeString == url.relativeString)
            #expect(restored.baseURL == url.baseURL)
            #expect(restored.user == url.user)
            #expect(restored.password == url.password)
            #expect(restored.query == url.query)
            #expect(restored.fragment == url.fragment)
            #expect(!String(reflecting: stored).contains("fixture.invalid"))
            #expect(!String(describing: stored).contains("private-fixture"))
        }
        #expect(channel(urls[0], compact: true) != channel(urls[1], compact: true))
    }

    @Test func parsedChannelsKeepProviderValidationAndIDOnlyScheduleMatching() throws {
        let base = try #require(URL(string: "https://fixture.invalid/folder/list.m3u"))
        let playlist = """
        #EXTM3U
        #EXTINF:-1 tvg-id="station",Morning
        ../live/one%2Ftwo.m3u8?x=1&x=%2B
        #EXTINF:-1 tvg-id="other",Not supported
        https://fictional-user:password@fixture.invalid/channel.m3u8
        """
        let result = try IPTVProvider.parseM3U(Data(playlist.utf8), base: base, guideOverride: nil)
        #expect(result.channels.count == 1)
        #expect(result.skipped == 1)
        let first = try #require(result.channels.first)
        #expect(first.url.absoluteString == "https://fixture.invalid/live/one%2Ftwo.m3u8?x=1&x=%2B")
        let time = try Date("2026-12-01T08:15:00Z", strategy: .iso8601)
        let xml = """
        <tv><channel id="station"><display-name>Other name</display-name></channel>
        <programme channel="station" start="20261201080000 +0000" stop="20261201090000 +0000"><title>Now</title></programme>
        <programme channel="station" start="20261201090000 +0000" stop="20261201100000 +0000"><title>Next</title></programme>
        </tv>
        """
        let guide = try IPTVGuide.read(Data(xml.utf8), channels: result.channels, now: time)
        let pair = guide.listings(for: first, at: time)
        #expect(pair.now?.title == "Now")
        #expect(pair.next?.title == "Next")
    }

    @MainActor @Test func changingGroupsKeepsTheRowButRetiresOldActions() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let url = URL(fileURLWithPath: "/dev/null")
        let index = IPTVChannelIndex(channels: [
            IPTVChannel(id: "1", name: "News", group: "Local", guideID: "1", url: url),
            IPTVChannel(id: "2", name: "Sport", group: "Sports", guideID: "2", url: url)
        ])
        let date = Date(timeIntervalSinceReferenceDate: 0)
        let window = LiveTVGuideWindow(start: date)
        let schedule = IPTVGuide.Schedule([IPTVProgramme(title: "Morning", start: date, stop: window.end)])
        let guide = IPTVGuide(schedules: ["1": schedule, "2": schedule])
        var played: [String] = []
        var toggled: [String] = []
        var refreshed = 0
        let list = LiveTVChannelList.ListView(frame: NSRect(x: 0, y: 0, width: 920, height: 44))
        list.tile()
        func show(_ group: String) {
            let request = LiveTVFilters.Request(lineup: index.id, group: group, query: "", favorites: nil)
            let probe = LiveTVRenderProbe(evaluated: { _ in }, refreshed: { refreshed += 1 })
            list.update(LiveTVChannelList(rows: index.channels(in: group), guide: guide, favorites: [],
                                          playingID: nil, now: date, column: 248, timeline: 672, window: window,
                                          hasGuide: true, probe: probe, rowLimit: .max, resetKey: request,
                                          play: { played.append($0.id) }, toggleFavorite: { toggled.append($0.id) }))
        }
        show("Local")
        let row = try #require(list.documentView?.subviews.first)
        let oldPlay = try #require(row.subviews.first)
        let oldFavorite = try #require(row.subviews.last)
        show("Sports")
        #expect(list.documentView?.subviews.first === row)
        #expect(!oldPlay.accessibilityPerformPress())
        #expect(!oldFavorite.accessibilityPerformPress())
        let play = try #require(row.subviews.first { $0.accessibilityLabel() == "Play Sport" })
        let favorite = try #require(row.subviews.first { $0.accessibilityLabel() == "Toggle favorite for Sport" })
        #expect(play.accessibilityPerformPress())
        #expect(favorite.accessibilityPerformPress())
        #expect(played == ["2"])
        #expect(toggled == ["2"])
        #expect(refreshed == 2)
        list.clear()
        #expect(!play.accessibilityPerformPress())
    }
}

@MainActor final class LiveTVBridgeRetirementTests: XCTestCase {
    private final class Activity { @Published var state: PlaybackState = .idle }

    func testBridgeImmediatelyStopsAndOnlyDetachesTheOutgoingItem() async throws {
        let activity = Activity()
        let player = LiveChannelPlayer()
        defer { player.stopObservingOtherPlayback(); player.stop() }
        player.observeOtherPlayback(activity.$state)
        let url = URL(fileURLWithPath: "/dev/null")
        player.tune(IPTVChannel(id: "1", name: "First", group: "", guideID: "", url: url))
        let outgoing = try XCTUnwrap(player.player)
        let detached = expectation(description: "Outgoing channel detached")
        let observer = outgoing.observe(\.currentItem, options: [.new]) { old, _ in
            if old.currentItem == nil { detached.fulfill() }
        }
        defer { observer.invalidate() }
        activity.state = .playing
        XCTAssertNil(player.player)
        XCTAssertEqual(outgoing.rate, 0)
        activity.state = .idle
        let replacement = IPTVChannel(id: "2", name: "Next", group: "", guideID: "", url: url)
        player.showPreview(replacement)
        await fulfillment(of: [detached], timeout: 5)
        XCTAssertNil(outgoing.currentItem)
        XCTAssertEqual(player.channel, replacement)
        XCTAssertTrue(player.ready)
    }
}
