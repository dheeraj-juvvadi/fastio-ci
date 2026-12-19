import AppKit
import AVFoundation
import Testing
import XCTest
@testable import Fastio

struct LiveTVGroupWindowTests {
    @Test func measuresOnlyTheVisibleRunEvenAfterJumpingToTheEnd() {
        var viewport = LiveTVGroupWindow()
        var measured = Set<Int>()
        let initial = viewport.layout(count: 30_000, viewport: 316) { measured.insert($0); return 100 }
        #expect(initial.map(\.index) == [0, 1, 2])
        #expect(measured == [0, 1, 2])
        #expect(initial.last?.frame.maxX == 316)
        measured.removeAll()
        viewport.jump(to: 29_999)
        let tail = viewport.layout(count: 30_000, viewport: 316) { measured.insert($0); return 100 }
        #expect(tail.map(\.index) == [29_997, 29_998, 29_999])
        #expect(measured == [29_997, 29_998, 29_999])
        #expect(tail.last?.frame.maxX == 316)
        #expect(tail.first?.frame.minX == 0)
    }

    @Test func smoothScrollingBackfillAndSmallerLineupsPreserveBounds() {
        var viewport = LiveTVGroupWindow()
        let widths: [CGFloat] = [100, 60, 81, 92, 74]
        let scrolled = viewport.layout(count: widths.count, viewport: 170, delta: 126) { widths[$0] }
        #expect(scrolled.map(\.index) == [1, 2, 3])
        #expect(scrolled.first?.frame.minX == -18)
        let beginning = viewport.layout(count: widths.count, viewport: 170, delta: -350) { widths[$0] }
        #expect(beginning.first?.index == 0)
        #expect(beginning.first?.frame.minX == 0)
        let end = viewport.layout(count: widths.count, viewport: 170, delta: 700) { widths[$0] }
        #expect(end.last?.index == 4)
        #expect(end.last?.frame.maxX == 170)
        let resized = viewport.layout(count: 2, viewport: 380) { widths[$0] }
        #expect(resized.map(\.index) == [0, 1])
        #expect(resized.first?.frame.minX == 0)
        let empty = viewport.layout(count: 0, viewport: 380) { _ in Issue.record("Unexpected measurement"); return 0 }
        #expect(empty.isEmpty)
    }
}

@MainActor struct LiveTVGroupStripTests {
    @Test func accessibleButtonsSelectAndToggleWithoutBuildingEveryGroup() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let url = URL(fileURLWithPath: "/dev/null")
        let index = IPTVChannelIndex(channels: (0..<300).map {
            IPTVChannel(id: "c\($0)", name: "Station", group: "Group \($0)", guideID: "", url: url)
        })
        let filters = LiveTVFilters()
        let strip = LiveTVGroupStrip.Strip(frame: NSRect(x: 0, y: 0, width: 520, height: 36))
        func update() {
            strip.update(LiveTVGroupStrip(index: index, favoriteCount: 1, group: filters.group,
                                          favorites: filters.favorites, filters: filters))
        }
        update()
        #expect(strip.subviews.count < 12)
        let first = try #require(strip.subviews.first { $0.accessibilityLabel() == "Group 0" })
        #expect(first.acceptsFirstResponder)
        #expect(first.accessibilityPerformPress())
        update()
        #expect(filters.group == "Group 0")
        #expect(first.isAccessibilitySelected())
        let favorites = try #require(strip.subviews.first { $0.accessibilityLabel() == "Favourites" })
        #expect(favorites.accessibilityPerformPress())
        #expect(filters.favorites)
        let all = try #require(strip.subviews.first { $0.accessibilityLabel() == "All" })
        #expect(all.accessibilityPerformPress())
        #expect(filters.group.isEmpty && filters.favorites)
        strip.focus(301)
        let last = try #require(strip.subviews.first { $0.accessibilityLabel() == "Group 299" })
        #expect(last.accessibilityPerformPress())
        #expect(filters.group == "Group 299")
        #expect(strip.subviews.count < 12)
        let restored = LiveTVGroupStrip.Strip(frame: strip.frame)
        restored.update(LiveTVGroupStrip(index: index, favoriteCount: 1, group: filters.group,
                                         favorites: filters.favorites, filters: filters))
        let selected = try #require(restored.subviews.first { $0.accessibilityLabel() == "Group 299" })
        #expect(selected.isAccessibilitySelected())
        #expect(restored.subviews.count < 12)
    }
}

struct LiveTVGuideViewportTests {
    @Test func channelCountDoesNotChangeTheViewport() {
        let pane = CGSize(width: 1_268.75, height: 421.5)
        let layout = LiveTVGuideViewport(pane: pane, hasGuide: true)
        #expect(layout.width == 1_268)
        #expect(layout.rowsHeight == 388)
        #expect(LiveTVGuideViewport(pane: pane, hasGuide: false).rowsHeight == 421)
        let first = LiveTVRowWindow(offset: 0, viewport: layout.rowsHeight, rowHeight: 44, total: 30_000)
        #expect(first.range == 0..<13)
        let middle = LiveTVRowWindow(offset: 660_000, viewport: layout.rowsHeight, rowHeight: 44, total: 30_000)
        #expect(middle.range == 14_996..<15_013)
    }

    @Test func transientLayoutCannotProduceInvalidRowCounts() {
        for size in [CGSize.zero, CGSize(width: -CGFloat.infinity, height: CGFloat.infinity), CGSize(width: -2, height: 18)] {
            let layout = LiveTVGuideViewport(pane: size, hasGuide: true)
            #expect(layout.width == 0)
            #expect(layout.rowsHeight == 0)
        }
    }
}

struct LiveTVRulerLayoutTests {
    @Test(arguments: [CGFloat(436), 1_044])
    func `the PM clock keeps clear of adjacent half hour labels`(width: CGFloat) {
        let nowX = (width * 42 / 180).rounded()
        var layout = LiveTVRulerLayout(width: width, nowX: nowX, nowWidth: 48)
        let expected = (nowX - 24)...(nowX + 24)
        #expect(layout.now == expected)
        let visible = (0..<6).filter { slot in
            layout.placeTick(at: CGFloat(slot) * width / 6, labelWidth: slot < 3 ? 48 : 55)
        }
        #expect(visible == [0, 2, 3, 4, 5])
    }

    @Test func `the ruler respects shorter clocks and clips neither edge`() {
        var compact = LiveTVRulerLayout(width: 1_044, nowX: 244, nowWidth: 34)
        let fits = compact.placeTick(at: 174, labelWidth: 34)
        #expect(fits)
        #expect(LiveTVRulerLayout(width: 360, nowX: 5, nowWidth: 50).now == (0...50))
        #expect(LiveTVRulerLayout(width: 360, nowX: 358, nowWidth: 50).now == (310...360))
        var shifted = LiveTVRulerLayout(width: 300, nowX: nil, nowWidth: 0)
        let visible = (0..<6).filter { slot in
            shifted.placeTick(at: CGFloat(slot) * 50, labelWidth: 54)
        }
        #expect(visible == [0, 2, 4])
    }
}

struct LiveTVProgrammeStripTests {
    @Test func `the current underline ends at the ruler and stays inside a clipped programme`() throws {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let window = LiveTVGuideWindow(start: start)
        let programme = IPTVProgramme(title: "Dune", start: start.addingTimeInterval(-1800), stop: start.addingTimeInterval(7800))
        let cell = try #require(window.cells([programme], width: 900).first)
        #expect(cell.frame == CGRect(x: 2, y: 4, width: 646, height: 36))
        let nowX = window.x(start.addingTimeInterval(2523), width: 900)
        #expect(cell.frame.minX + cell.progressWidth(nowX: nowX) == nowX.rounded())
        #expect(cell.progressWidth(nowX: -30) == 0)
        #expect(cell.progressWidth(nowX: 900) == cell.frame.width)
    }

    @Test func `programme labels reserve the time and keep short titles next to it`() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let programme = IPTVProgramme(title: "Cricket Live", start: start, stop: start.addingTimeInterval(1800))
        let cell = LiveTVGuideCell(programme: programme, x: 60, width: 164)
        let long = cell.titleFrame(size: CGSize(width: 240, height: 16), timeWidth: 42)
        #expect(long == CGRect(x: 72, y: 14, width: 90, height: 16))
        #expect(long.maxX + 8 + 42 == cell.frame.maxX - 10)
        let short = cell.titleFrame(size: CGSize(width: 38.5, height: 16), timeWidth: 42)
        #expect(short.width == 39)
        #expect(cell.titleFrame(size: CGSize(width: 240, height: 16), timeWidth: nil).width == 140)
    }
}

@MainActor struct LiveTVSourceMenuTests {
    @Test func boundedLabelPreservesTheFullAccessibleSourceName() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let button = LiveTVSourceMenu.MenuButton(frame: .zero)
        let name = String(repeating: "Provider name ", count: 50)
        button.title = name
        let maximum = button.intrinsicContentSize
        #expect(maximum.width <= 198)
        #expect(button.accessibilityLabel() == name)
        #expect(button.toolTip == name)
        #expect(button.acceptsFirstResponder)
        button.title = "Home"
        #expect(button.intrinsicContentSize.width < maximum.width)
        #expect(button.toolTip == nil)
        #expect(button.accessibilityLabel() == "Home")
        button.isEnabled = false
        #expect(!button.acceptsFirstResponder)
        #expect(!button.accessibilityPerformPress())
    }

    @Test func `a closed source menu builds no items and each opening uses the latest lineup`() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let button = LiveTVSourceMenu.MenuButton(frame: .zero)
        var openings = 0
        var selected = "Home"
        button.entries = {
            openings += 1
            return ["Home", "Sports"].map { name in
                .init(title: name, selected: selected == name) { selected = name }
            }
        }

        _ = button.intrinsicContentSize
        #expect(openings == 0)
        let first = button.makeMenu()
        #expect(openings == 1)
        #expect(first.items.map(\.title) == ["Home", "Sports"])
        #expect(first.items.map(\.state) == [.on, .off])
        first.performActionForItem(at: 1)
        #expect(selected == "Sports")
        let second = button.makeMenu()
        #expect(openings == 2)
        #expect(second.items.map(\.state) == [.off, .on])
    }

    @Test func `disabling the options button blocks existing menu actions and accessibility activation`() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let button = LiveTVSourceMenu.MenuButton(frame: .zero)
        var removals = 0
        button.entries = { [.init(title: "Remove source", destructive: true) { removals += 1 }] }
        let menu = button.makeMenu()
        button.isEnabled = false
        #expect(!button.accessibilityPerformShowMenu())
        menu.performActionForItem(at: 0)
        #expect(removals == 0)
    }
}

@MainActor final class LiveTVLineupRefreshTests: XCTestCase {
    func testRefreshKeepsTheSameIndexUnlessTheLineupChanges() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { StubURLProtocol.uninstall(); session.invalidateAndCancel() }
        StubURLProtocol.install { request in
            let name = request.url?.lastPathComponent == "updated.m3u" ? "Sports" : "News"
            return .init(body: Data("#EXTM3U\n#EXTINF:-1 tvg-id=\"live\",\(name)\nlive.m3u8\n".utf8))
        }
        let profile = UUID()
        let source = IPTVSource(id: UUID(), name: "Home", kind: .playlist)
        func connection(_ file: String) throws -> String {
            let data = try JSONEncoder().encode(IPTVConnection(address: "https://fixture.invalid/" + file))
            return String(decoding: data, as: UTF8.self)
        }
        var saved = try connection("initial.m3u")
        let store = IPTVStore(profile: profile, file: FileManager.default.temporaryDirectory.appendingPathComponent(profile.uuidString),
                              client: IPTVProvider(session: session), currentProfile: { profile }, read: { _ in saved })
        store.installPreview(sources: .init(sources: [source], selected: source.id), index: .empty, guide: .init(), fetchedAt: nil)
        await store.load(force: true)
        let first = store.channelIndex
        XCTAssertEqual(first.channels.map(\.name), ["News"])
        await store.load(force: true)
        XCTAssertNil(store.error)
        XCTAssertTrue(store.channelIndex === first)
        saved = try connection("updated.m3u")
        await store.load(force: true)
        XCTAssertFalse(store.channelIndex === first)
        XCTAssertEqual(store.channels.map(\.name), ["Sports"])
        XCTAssertEqual(first.channels.map(\.name), ["News"])
    }
}

@MainActor final class LiveTVPlayerRetirementTests: XCTestCase {
    func testAnUnresolvedTuneCannotReplaceTheNextPreview() async {
        let model = LiveChannelPlayer()
        let local = URL(fileURLWithPath: "/dev/null")
        let first = IPTVChannel(id: "first", name: "First", group: "", guideID: "", url: local)
        let second = IPTVChannel(id: "second", name: "Second", group: "", guideID: "", url: local)
        model.tune(first)
        XCTAssertFalse(model.ready)
        model.showPreview(second)
        await Task.yield()
        XCTAssertEqual(model.channel, second)
        XCTAssertTrue(model.ready)
        XCTAssertFalse(model.failed)
        model.stop()
        XCTAssertFalse(model.ready)
    }

    func testLeavingDetachesOnlyTheOutgoingPlayerEvenAfterAnImmediateRetune() async throws {
        let model = LiveChannelPlayer()
        defer { model.stop() }
        let url = URL(fileURLWithPath: "/dev/null")
        model.tune(IPTVChannel(id: "first", name: "First", group: "", guideID: "", url: url))
        let outgoing = try XCTUnwrap(model.player)
        XCTAssertNotNil(outgoing.currentItem)
        let detached = expectation(description: "The outgoing player's item was detached")
        let observation = outgoing.observe(\.currentItem, options: [.new]) { player, _ in
            if player.currentItem == nil { detached.fulfill() }
        }
        defer { observation.invalidate() }

        model.stop(retiringPlayer: true)
        XCTAssertNil(model.player)
        XCTAssertNil(model.channel)
        XCTAssertEqual(outgoing.rate, 0)
        model.tune(IPTVChannel(id: "second", name: "Second", group: "", guideID: "", url: url))
        let replacement = try XCTUnwrap(model.player)
        await fulfillment(of: [detached], timeout: 5)
        XCTAssertNil(outgoing.currentItem)
        XCTAssertNotNil(replacement.currentItem)
        XCTAssertTrue(model.player === replacement)
        model.stop()
        XCTAssertNil(replacement.currentItem)
    }
}
