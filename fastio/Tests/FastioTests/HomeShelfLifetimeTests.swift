import AppKit
import QuartzCore
import SwiftUI
import Testing
@testable import Fastio

@MainActor
struct HomeShelfLifetimeTests {
    @Test func unchangedFrameRestoresBothMarkersOnlyInsideTheirBands() {
        let viewport = HomeViewport()
        let row = HomeViewport.Marker(), art = HomeViewport.Marker()
        let frame = CGRect(x: 0, y: 920, width: 900, height: 310)
        let clip = CGRect(x: 0, y: 700, width: 900, height: 560)
        let controller = HomePosterLane.Controller()
        var changes = [Bool]()
        let lane = HomeShelfMarker(id: "movies", window: .row) {
            changes.append($0)
            controller.setVisible($0)
        }
        let images = HomeShelfMarker(id: "movies", window: .artwork) { controller.prepareArtwork($0) }
        // Geometry can arrive on either side of appearance and before the first valid clip.
        row.update(lane, in: viewport, frame: frame)
        row.appear(lane, in: viewport)
        art.appear(images, in: viewport)
        art.update(images, in: viewport, frame: frame)
        viewport.move(to: .zero)
        viewport.move(to: CGRect(x: 0, y: 700, width: 0, height: 560))
        #expect(changes.isEmpty)
        viewport.move(to: clip)
        #expect(controller.nearby && controller.preparesArtwork)
        row.disappear()
        art.disappear()
        row.update(lane, in: viewport, frame: frame)
        #expect(viewport.rectangle(of: "movies") == nil)
        #expect(!controller.nearby && !controller.preparesArtwork)

        // No subsequent geometry or scroll notification on return.
        art.appear(images, in: viewport)
        row.appear(lane, in: viewport)
        row.appear(lane, in: viewport)
        #expect(controller.nearby && controller.preparesArtwork)
        #expect(viewport.rectangle(of: "movies") == frame)
        #expect(changes == [true, false, true])
        row.disappear()
        art.disappear()
        viewport.move(to: clip.offsetBy(dx: 0, dy: 4000))
        row.appear(lane, in: viewport)
        art.appear(images, in: viewport)
        #expect(!controller.nearby && !controller.preparesArtwork)
        viewport.move(to: clip)
        #expect(controller.nearby && controller.preparesArtwork)
    }

    @Test func zeroLayoutCannotResurrectAnOldFrameOrRegisterOnTwoPages() {
        let first = HomeViewport(), second = HomeViewport()
        let marker = HomeViewport.Marker()
        let frame = CGRect(x: 0, y: 200, width: 900, height: 300)
        let shelf = HomeShelfMarker(id: "series", window: .row) { _ in }
        first.move(to: frame)
        second.move(to: frame)
        marker.update(shelf, in: nil, frame: frame)
        marker.appear(shelf, in: first)
        #expect(marker.isVisible == true)
        marker.update(shelf, in: first, frame: CGRect(x: 0, y: 200, width: 0, height: 300))
        marker.disappear()
        marker.appear(shelf, in: first)
        #expect(first.rectangle(of: "series") == nil)
        marker.update(shelf, in: first, frame: frame)
        marker.update(shelf, in: second)
        #expect(first.rectangle(of: "series") == nil)
        #expect(second.rectangle(of: "series") == frame)
        marker.disappear()
        #expect(second.rectangle(of: "series") == nil)
    }

    @Test func nativeLaneRestoresCaptionsAndScrollPositionAfterRelease() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try #require(app.activationPolicy() == .prohibited)
        let metrics = NuvioPosterMetrics(style: .init(), scale: 1)
        let frame = CGRect(x: -30_000, y: -30_000, width: 680, height: ceil(metrics.laneHeight))
        let window = SnapshotWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        let items = (0..<32).map { MediaItem(id: "offline-\($0)", type: .movie, name: "Film \($0)") }
        let controller = HomePosterLane.Controller()
        let activity = HomeScrollActivity()
        let memory = BrowseHorizontalScrollMemory()
        let art = HomeShelfArtwork(items: items, revision: 0, scale: 1, reduceMotion: true,
                                   diskOnly: true, effects: .init(), onAnimated: {}, metrics: metrics)
        func content(_ mounted: Bool) -> some View {
            HomePosterLane(artwork: art, id: "movies", padding: 18, recommendations: [],
                           open: { _ in }, play: nil, controller: controller)
                .background(HomeShelfMarker(id: "movies", window: .row) { controller.setVisible($0) })
                .background(HomeShelfMarker(id: "movies", window: .artwork) { controller.prepareArtwork($0) })
                .coordinateSpace(name: "home-document")
                .environment(\.homeScrollActivity, activity)
                .environment(\.horizontalBrowseMemory, memory)
                .environment(\.screenIsActive, mounted)
                .environment(\.mountsBrowseContent, mounted)
                .frame(width: frame.width, height: frame.height)
        }
        activity.viewport.move(to: CGRect(origin: .zero, size: frame.size))
        let host = NSHostingView(rootView: content(true))
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: frame.size)
        window.contentView = host
        try #require(!NSScreen.screens.contains { $0.frame.intersects(window.frame) })
        window.orderBack(nil)
        func lane() -> HomePosterLane.Scroller? {
            controller.view?.subviews.compactMap { $0 as? HomePosterLane.Scroller }.first
        }
        func captions() -> [NSView] {
            lane()?.documentView?.subviews.filter { cell in
                cell.layer?.sublayers?.contains { $0 is CATextLayer } == true
            } ?? []
        }
        func settle(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(16))
            } while ContinuousClock.now < deadline
            let satisfied = ready()
            try #require(satisfied)
        }
        try await settle { !captions().isEmpty }
        let initial = try #require(lane())
        let strip = try #require(initial.documentView?.subviews.compactMap { $0 as? HomeShelfArtwork.Strip }.first)
        let original = strip.frame
        // A release and reload can both arrive during a zero-size layout.
        // Unhiding at the same offset must restore the cells without a pan.
        strip.isHidden = true
        strip.setFrameSize(.zero)
        strip.update(HomeShelfArtwork(items: items, revision: nil, scale: 1, reduceMotion: true,
                                      diskOnly: true, effects: art.effects, onAnimated: {}, metrics: metrics))
        strip.update(art)
        #expect(captions().isEmpty)
        strip.frame = original
        strip.isHidden = false
        try await settle { !captions().isEmpty }
        let offset = metrics.step * 5
        initial.contentView.scroll(to: .init(x: offset, y: 0))
        initial.reflectScrolledClipView(initial.contentView)
        try await settle { strip.range.contains(5) && !strip.range.contains(0) }
        host.rootView = content(false)
        try await settle { lane() == nil }
        host.rootView = content(true)
        try await settle { !captions().isEmpty }
        let restored = try #require(lane())
        #expect(restored !== initial)
        #expect(abs(restored.contentView.bounds.minX - offset) < 1)
        #expect(captions().count < items.count)
        var targets = [PreheatTarget]()
        restored.appendPreheatTargets(to: &targets)
        #expect(!targets.isEmpty)
        activity.viewport.move(to: CGRect(x: 0, y: 4000, width: frame.width, height: frame.height))
        #expect(lane() == nil)
    }
}
