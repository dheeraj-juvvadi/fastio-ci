import AppKit
import Testing
@testable import Fastio

@MainActor struct LiveTVChannelListTests {
    @Test func onlyIntersectingRowsIncludingPartiallyClippedEdges() {
        func slots(_ y: CGFloat, _ height: CGFloat) -> Range<Int> {
            LiveTVChannelList.visibleSlots(in: CGRect(x: 0, y: y, width: 920, height: height), count: 30_000)
        }
        #expect(slots(0, 0).isEmpty)
        #expect(slots(0, 88) == 0..<2)
        #expect(slots(0.5, 88) == 0..<3)
        #expect(slots(44, 88) == 1..<3)
        #expect(slots(-50, 88) == 0..<1)
        #expect(slots(660_022, 88) == 15_000..<15_003)
        #expect(slots(1_319_990, 88) == 29_999..<30_000)
        #expect(slots(1_320_000, 88).isEmpty)
        #expect(slots(.infinity, 88).isEmpty)
        #expect(LiveTVChannelList.visibleSlots(in: .zero, count: 0).isEmpty)
    }

    @Test func firstMountBuildsNoRowsThenPreparesOneRowAlone() async throws {
        let fixture = Fixture()
        fixture.resize(height: 132)
        let view = fixture.view
        let document = try #require(view.documentView)
        // Record the actual batch at its first schedule lookup. A later
        // layout may already have run by the time the test resumes.
        let firstBatch = DeadlineBox<Range<Int>>()
        defer { firstBatch.finish(nil); view.clear() }
        let probe = LiveTVRenderProbe(evaluated: { _ in }, refreshed: { [weak view] in
            firstBatch.finish(view?.slots)
        })
        let key = LiveTVFilters.Request(lineup: fixture.index.id, group: "", query: "", favorites: nil)
        view.update(LiveTVChannelList(
            rows: fixture.index.channels(in: ""), guide: fixture.guide, favorites: [], playingID: nil,
            now: fixture.now, column: 248, timeline: 672, window: LiveTVGuideWindow(start: fixture.start),
            hasGuide: true, probe: probe, rowLimit: .max, resetKey: key, play: { _ in }, toggleFavorite: { _ in }
        ))
        #expect(document.frame.height == CGFloat(fixture.index.channels.count) * 44)
        #expect(view.slots.isEmpty)
        #expect(document.subviews.isEmpty)
        let slots = await bounded { await firstBatch.wait() ?? (0..<0) }
        #expect(slots == 0..<1)
        #expect(fixture.action("Play Channel 0") != nil)
    }

    @Test func moveBeforeFirstBatchBuildsAndSelectsTheTargetRow() throws {
        let fixture = Fixture()
        fixture.resize(height: 132)
        let view = fixture.view
        defer { view.clear() }
        fixture.update()
        #expect(view.slots.isEmpty)
        #expect(fixture.refreshes == 0)
        view.move(to: 5)
        #expect(view.selectedSlot == 5)
        #expect(view.slots.contains(5))
        #expect(fixture.action("Play Channel 5") != nil)
        try fixture.key(36, text: "\r")
        #expect(fixture.played == ["5"])
    }

    @Test func stageChangesAndScrollingDoNotRefreshUntouchedRows() throws {
        let fixture = Fixture(count: 30_000)
        let view = fixture.view
        fixture.update(limit: 0)
        #expect(view.slots.isEmpty)
        fixture.update(limit: 1)
        #expect(fixture.refreshes == 1)
        fixture.update()
        #expect(view.slots == 0..<2)
        #expect(view.documentView?.subviews.count == 2)
        #expect(fixture.refreshes == 2)
        fixture.update()
        #expect(fixture.refreshes == 2)
        fixture.scroll(y: 5)
        #expect(view.slots == 0..<3)
        #expect(fixture.refreshes == 3)
        fixture.scroll(y: 44)
        #expect(view.slots == 1..<3)
        #expect(fixture.refreshes == 3)
        fixture.scroll(y: 1_319_912)
        #expect(view.slots == 29_998..<30_000)
        #expect(view.documentView?.subviews.count == 2)
        let last = try #require(fixture.action("Play Channel 29999"))
        #expect(last.accessibilityPerformPress())
        #expect(fixture.played == ["29999"])
        fixture.scroll(y: 132)
        fixture.scroll(y: 88)
        let labels = view.documentView?.subviews.compactMap { $0.subviews.first?.accessibilityLabel() }
        #expect(labels == ["Play Channel 2", "Play Channel 3"])
        try fixture.key(125)
        #expect(view.selectedSlot == 2)
        fixture.update(group: "Even")
        #expect(view.slots == 0..<2)
        #expect(view.contentView.bounds.minY == 0)
        #expect(view.selectedSlot == nil)
        #expect(!last.accessibilityPerformPress())
        #expect(fixture.action("Play Channel 2") != nil)
    }

    @Test func clockRefreshesScheduledRowsOnlyWhileVisible() throws {
        let fixture = Fixture()
        let view = fixture.view
        fixture.update()
        let action = try #require(fixture.action("Play Channel 0"))
        #expect(action.accessibilityValue() as? String == "On now, Opening")
        fixture.now.addTimeInterval(60)
        fixture.update()
        #expect(fixture.refreshes == 4)
        #expect(action.accessibilityValue() as? String == "On now, News")
        fixture.scroll(y: 88)
        let before = fixture.refreshes
        fixture.now.addTimeInterval(60)
        fixture.update()
        #expect(fixture.refreshes == before + 1)
        #expect(!action.accessibilityPerformPress())
        view.isHidden = true
        fixture.now.addTimeInterval(60)
        fixture.update()
        #expect(view.slots.isEmpty)
        #expect(fixture.refreshes == before + 1)
        fixture.resize(height: 0)
        view.isHidden = false
        fixture.update()
        #expect(view.slots.isEmpty)
        #expect(fixture.refreshes == before + 1)
        fixture.resize(height: 132)
        fixture.update()
        #expect(view.slots.count == 3)
        #expect(view.documentView?.subviews.count == 3)
    }

    @Test func keyboardAndVoiceOverActionsFollowSelectionAndNeverRetargetStaleControls() throws {
        let fixture = Fixture()
        let view = fixture.view
        fixture.update()
        let favorite = try #require(fixture.action("Toggle favorite for Channel 1"))
        #expect(favorite.accessibilityPerformPress())
        #expect(fixture.toggled == ["1"])
        #expect(fixture.played.isEmpty)
        #expect(view.selectedSlot == 1)
        fixture.update(favorites: ["1"])
        #expect(favorite.isAccessibilitySelected())
        #expect(fixture.refreshes == 3)
        try fixture.key(36, text: "\r")
        try fixture.key(3, text: "f")
        #expect(fixture.played == ["1"])
        #expect(fixture.toggled == ["1", "1"])
        try fixture.key(125)
        #expect(view.selectedSlot == 2)
        try fixture.key(119)
        #expect(view.selectedSlot == 7)
        try fixture.key(49, text: " ")
        #expect(fixture.played == ["1", "7"])
        try fixture.key(115)
        #expect(view.selectedSlot == 0)
        let previous = try #require(fixture.action("Play Channel 0"))
        fixture.index = IPTVChannelIndex(channels: fixture.index.channels)
        fixture.update()
        #expect(view.selectedSlot == nil)
        #expect(!previous.accessibilityPerformPress())
        let replacement = try #require(fixture.action("Play Channel 0"))
        view.clear()
        #expect(view.slots.isEmpty)
        #expect(!replacement.accessibilityPerformPress())
        #expect(fixture.played == ["1", "7"])
    }

    @MainActor private final class Fixture {
        let view: LiveTVChannelList.ListView
        var index: IPTVChannelIndex
        let guide: IPTVGuide
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var now = Date(timeIntervalSinceReferenceDate: 0)
        var refreshes = 0
        var played: [String] = []
        var toggled: [String] = []

        init(count: Int = 8) {
            NSApplication.shared.setActivationPolicy(.prohibited)
            let url = URL(fileURLWithPath: "/dev/null")
            index = IPTVChannelIndex(channels: (0..<count).map {
                IPTVChannel(id: String($0), name: "Channel \($0)", group: $0.isMultiple(of: 2) ? "Even" : "Odd",
                            guideID: "", url: url)
            })
            let schedule = IPTVGuide.Schedule([
                IPTVProgramme(title: "Opening", start: start, stop: start.addingTimeInterval(60)),
                IPTVProgramme(title: "News", start: start.addingTimeInterval(60), stop: start.addingTimeInterval(3_600))
            ])
            guide = IPTVGuide(schedules: ["0": schedule, "1": schedule, "2": schedule])
            view = LiveTVChannelList.ListView(frame: NSRect(x: 0, y: 0, width: 920, height: 88))
            view.tile()
        }

        func update(group: String = "", favorites: Set<String> = [], limit: Int = .max) {
            let probe = LiveTVRenderProbe(evaluated: { _ in }, refreshed: { [weak self] in self?.refreshes += 1 })
            let key = LiveTVFilters.Request(lineup: index.id, group: group, query: "", favorites: nil)
            view.update(LiveTVChannelList(
                rows: index.channels(in: group), guide: guide, favorites: favorites, playingID: nil,
                now: now, column: 248, timeline: 672, window: LiveTVGuideWindow(start: start),
                hasGuide: true, probe: probe, rowLimit: limit, resetKey: key,
                play: { [weak self] in self?.played.append($0.id) },
                toggleFavorite: { [weak self] in self?.toggled.append($0.id) }
            ))
        }

        func action(_ label: String) -> NSView? {
            view.documentView?.subviews.flatMap(\.subviews).first { $0.accessibilityLabel() == label }
        }

        func scroll(y: CGFloat) {
            view.contentView.scroll(to: CGPoint(x: 0, y: y))
            view.reflectScrolledClipView(view.contentView)
        }

        func resize(height: CGFloat) {
            view.setFrameSize(CGSize(width: 920, height: height))
            view.tile()
        }

        func key(_ code: UInt16, text: String = "") throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: 0, context: nil, characters: text,
                                                     charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            view.keyDown(with: event)
        }
    }
}
