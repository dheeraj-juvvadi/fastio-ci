import AppKit
import Testing
@testable import Fastio

@MainActor struct LiveTVSearchReuseTests {
    @Test func repeatedEditsKeepOnlyEmptyContainersUntilCurrentResultsArrive() throws {
        let fixture = Fixture()
        let list = fixture.list
        fixture.show()
        let document = try #require(list.documentView)
        let first = try #require(document.subviews.first)
        let oldPlay = try #require(first.subviews.first)
        let oldFavorite = try #require(first.subviews.last)
        let height = document.frame.height
        let initial = fixture.refreshes
        list.move(to: 1)

        fixture.show(query: "N", positions: [], filtering: true)
        fixture.now.addTimeInterval(60)
        fixture.show(query: "News", positions: [], filtering: true)
        #expect(document.isHidden)
        #expect(document.frame.height == height)
        #expect(document.subviews.first === first)
        #expect(document.subviews.allSatisfy { $0.subviews.isEmpty })
        #expect(list.slots.isEmpty)
        #expect(list.selectedSlot == nil)
        #expect(!list.accessibilityPerformIncrement())
        #expect(!list.accessibilityPerformDecrement())
        #expect(!oldPlay.accessibilityPerformPress())
        #expect(!oldFavorite.accessibilityPerformPress())
        #expect(fixture.refreshes == initial)

        // Even if the same channel still occupies the first slot, an action
        // retained before the search cannot fire against the new result.
        fixture.show(query: "News", positions: [0, 7])
        #expect(!document.isHidden)
        #expect(document.subviews.first === first)
        #expect(list.slots == 0..<2)
        #expect(fixture.refreshes == initial + 2)
        #expect(!oldPlay.accessibilityPerformPress())
        #expect(!oldFavorite.accessibilityPerformPress())
        let play = try #require(fixture.action("Play News 7"))
        let favorite = try #require(fixture.action("Toggle favorite for News 0"))
        #expect(play.accessibilityPerformPress())
        #expect(favorite.accessibilityPerformPress())
        #expect(fixture.played == ["7"])
        #expect(fixture.toggled == ["0"])
    }

    @Test func deepScrollRestoresTheFirstResultAndReusesItsViewportInOrder() throws {
        let fixture = Fixture()
        let list = fixture.list
        fixture.show()
        list.contentView.scroll(to: CGPoint(x: 0, y: 8 * 44))
        list.reflectScrolledClipView(list.contentView)
        let document = try #require(list.documentView)
        let first = try #require(document.subviews.first)
        let stale = try #require(fixture.action("Play News 8"))
        #expect(list.slots == 8..<10)
        fixture.show(query: "News", positions: [], filtering: true)
        fixture.show(query: "News", positions: [1, 3, 7, 9])
        #expect(list.contentView.bounds.origin == .zero)
        #expect(list.slots == 0..<2)
        #expect(document.subviews.first === first)
        #expect(!stale.accessibilityPerformPress())
        let labels = document.subviews.compactMap { $0.subviews.first?.accessibilityLabel() }
        #expect(labels == ["Play News 1", "Play News 3"])
        let current = try #require(fixture.action("Play News 3"))
        #expect(current.accessibilityPerformPress())
        #expect(list.selectedSlot == 1)
        #expect(fixture.played == ["3"])
    }

    @Test func changingIndexOrHidingTheListDropsSuspendedViews() throws {
        let fixture = Fixture()
        fixture.show()
        let document = try #require(fixture.list.documentView)
        let old = try #require(document.subviews.first)
        fixture.show(query: "N", positions: [], filtering: true)
        fixture.index = IPTVChannelIndex(channels: fixture.index.channels)
        fixture.show(query: "N", positions: [], filtering: true)
        #expect(document.subviews.isEmpty)
        fixture.show(query: "N", positions: [0, 1])
        #expect(document.subviews.first !== old)
        let replacement = try #require(document.subviews.first)
        fixture.show(query: "Ne", positions: [], filtering: true)
        fixture.list.isHidden = true
        let prior = fixture.refreshes
        fixture.show(query: "Ne", positions: [], filtering: true)
        #expect(document.subviews.isEmpty)
        fixture.show(query: "Ne", positions: [0, 1])
        #expect(fixture.refreshes == prior)
        fixture.list.isHidden = false
        fixture.show(query: "Ne", positions: [0, 1])
        #expect(document.subviews.first !== replacement)
        #expect(fixture.refreshes == prior + 2)
    }

    @Test func unavailableOrClearedResultsCannotLeaveOldActionsOnTheDocument() throws {
        let fixture = Fixture()
        fixture.show()
        let document = try #require(fixture.list.documentView)
        let stale = try #require(fixture.action("Play News 0"))
        fixture.show(query: "Lost", positions: [], filtering: true)
        fixture.show(query: "Lost", positions: [])
        #expect(document.subviews.isEmpty)
        #expect(document.frame.height == 0)
        #expect(!stale.accessibilityPerformPress())
        fixture.show()
        let current = try #require(fixture.action("Play News 0"))
        #expect(!stale.accessibilityPerformPress())
        fixture.show(query: "News", positions: [], filtering: true)
        fixture.list.clear()
        #expect(document.subviews.isEmpty)
        #expect(!current.accessibilityPerformPress())
        #expect(fixture.played.isEmpty)
    }

    @MainActor private final class Fixture {
        let list: LiveTVChannelList.ListView
        var index: IPTVChannelIndex
        let guide: IPTVGuide
        var now = Date(timeIntervalSinceReferenceDate: 0)
        var refreshes = 0
        var played: [String] = []
        var toggled: [String] = []

        init() {
            NSApplication.shared.setActivationPolicy(.prohibited)
            let url = URL(fileURLWithPath: "/dev/null")
            let channels = (0..<16).map {
                IPTVChannel(id: "\($0)", name: "News \($0)", group: "News", guideID: "\($0)", url: url)
            }
            index = IPTVChannelIndex(channels: channels)
            let schedule = IPTVGuide.Schedule([IPTVProgramme(title: "Live", start: now, stop: now.addingTimeInterval(1800))])
            guide = IPTVGuide(schedules: Dictionary(uniqueKeysWithValues: channels.map { ($0.id, schedule) }))
            list = LiveTVChannelList.ListView(frame: CGRect(x: 0, y: 0, width: 920, height: 88))
            list.tile()
        }

        func show(query: String = "", positions: [Int32]? = nil, filtering: Bool = false) {
            let key = LiveTVFilters.Request(lineup: index.id, group: "", query: query, favorites: nil)
            let probe = LiveTVRenderProbe(evaluated: { _ in }, refreshed: { [weak self] in self?.refreshes += 1 })
            list.update(LiveTVChannelList(
                rows: IPTVChannelRows(index: index, positions: positions), guide: guide, favorites: [],
                playingID: nil, now: now, column: 248, timeline: 672, window: LiveTVGuideWindow(start: now),
                hasGuide: true, probe: probe, rowLimit: .max, resetKey: key, isFiltering: filtering,
                play: { [weak self] in self?.played.append($0.id) },
                toggleFavorite: { [weak self] in self?.toggled.append($0.id) }
            ))
        }

        func action(_ name: String) -> NSView? {
            list.documentView?.subviews.flatMap(\.subviews).first { $0.accessibilityLabel() == name }
        }
    }
}
