import AppKit
import SwiftUI
import XCTest
@testable import Fastio

@MainActor
final class HomeScrollTests: XCTestCase {
    func testMotionPausesOnlyThePointerTargetUntilMomentumEnds() async {
        let home = HomeScrollActivity()
        let otherWindow = HomeScrollActivity()
        XCTAssertTrue(home.acceptsHover(inside: true))
        home.update(.tracking)
        XCTAssertTrue(home.acceptsHover(inside: true))
        for phase: ScrollPhase in [.interacting, .decelerating, .animating] {
            home.update(phase)
            XCTAssertFalse(home.acceptsHover(inside: true))
            XCTAssertFalse(home.acceptsHover(inside: false))
            XCTAssertTrue(otherWindow.acceptsHover(inside: true))
        }
        home.update(.idle)
        XCTAssertTrue(home.acceptsHover(inside: true))
        XCTAssertFalse(home.acceptsHover(inside: false))
    }

    func testMovingDoesNotInvalidatePostersAwayFromPointer() async {
        let home = HomeScrollActivity()
        withObservationTracking {
            XCTAssertFalse(home.acceptsHover(inside: false))
        } onChange: {
            XCTFail("A stationary off-pointer card observed a scroll phase")
        }
        home.update(.interacting)
        withObservationTracking {
            XCTAssertFalse(home.acceptsHover(inside: true))
        } onChange: {
            XCTFail("Momentum republished an unchanged moving state")
        }
        home.update(.decelerating)
    }

    func testPosterSkeletonFollowsActualShelfSizes() async {
        var style = PosterCustomization()
        XCTAssertEqual(HomeShelfGeometry(style: style).height, 341)
        XCTAssertEqual(HomeShelfGeometry(style: style, ranked: true).height, 293)
        style.labels = .hover
        XCTAssertEqual(HomeShelfGeometry(style: style).height, 341)
        style.labels = .never
        XCTAssertEqual(HomeShelfGeometry(style: style).height, 317)
        style.labels = .always
        style.posterArt = .pictorium
        XCTAssertEqual(HomeShelfGeometry(style: style).height, 317)
        style.posterArt = .tmdb
        style.shape = .circle
        XCTAssertEqual(HomeShelfGeometry(style: style).corner, 84)
        XCTAssertEqual(HomeShelfGeometry(style: style).height, 260)
        style.shape = .landscape
        XCTAssertEqual(HomeShelfGeometry(style: style).height, 187)
    }

    func testLoadingAndLoadedShelfHeightsMatchInNativeLayout() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else { return XCTFail("Must stay offscreen") }
        let items = (1...18).map { MediaItem(id: "tmdb:\($0)", type: .movie, name: "Offline \($0)") }
        for shape in PosterShape.allCases {
            for labels: PosterLabelMode in [.always, .hover, .never] {
                let style = PosterCustomization(shape: shape, labels: labels)
                let shelf = HomeCatalogRowSection(title: "Test", items: items, onSeeAll: {}, onShuffle: {})
                    .environment(\.catalogCardStyle, style)
                    .environment(\.flatControls, true)
                    .environment(\.screenIsActive, false)
                    .frame(width: 998)
                let host = NSHostingView(rootView: shelf)
                let size = host.fittingSize
                XCTAssertEqual(size.height, HomeShelfGeometry(style: style).height, accuracy: 1,
                               "Loaded \(shape) with \(labels) labels")
            }
        }
    }

    func testHorizontalWindowDrawsOnlyVisibleAndAdjacentPosters() async {
        func range(_ x: CGFloat, _ width: CGFloat = 558, _ count: Int = 18) -> Range<Int> {
            HomeShelfArtwork.range(CGRect(x: x, y: 0, width: width, height: 273), count: count)
        }
        XCTAssertEqual(range(0), 0..<4)
        XCTAssertEqual(range(186 * 5), 4..<9)
        XCTAssertEqual(range(186 * 15), 14..<18)
        XCTAssertEqual(range(-30), 0..<4)
        XCTAssertEqual(range(0, 0), 0..<0)
        XCTAssertEqual(range(0, 558, 0), 0..<0)
        XCTAssertEqual(range(0, 558, 2), 0..<2)
        XCTAssertEqual(range(186 * 85, 558, 5000), 84..<89)
    }

    func testPosterPagingCountsSixtyPercentAndKeepsPrefetchSeparate() async {
        let visible = HomeRowMeasurement.visiblePosters
        XCTAssertEqual(visible(-18, 576, 18), 0..<3)
        XCTAssertEqual(visible(6 * 186 - 18, 6 * 186 + 576, 18), 6..<9)
        XCTAssertEqual(visible(67, 595, 18), 0..<3)
        XCTAssertEqual(visible(68, 595, 18), 1..<3)
        XCTAssertEqual(visible(0, 100, 18), 0..<0)
        XCTAssertEqual(visible(0, 101, 18), 0..<1)
        XCTAssertEqual(visible(0, 2048, 2), 0..<2)
        XCTAssertEqual(visible(.nan, 594, 18), 0..<0)
        let cursor = HomeRowCursor()
        cursor.received(1..<4, in: ["old", "second", "third", "fourth"])
        cursor.refresh(["fresh", "new"])
        XCTAssertEqual(cursor.visible, ["new"])
        cursor.received(["wide"])
        cursor.refresh(["unrelated"])
        XCTAssertEqual(cursor.visible, ["wide"])
    }

    func testVerticalWindowRetainsTheClosestPostersAcrossDirectionChanges() async {
        let height: CGFloat = 273
        let viewport = CGRect(x: 0, y: 900, width: 1364, height: 900)
        XCTAssertFalse(HomeShelfArtwork.isNear(viewport: viewport, height: height, lead: 460))
        XCTAssertTrue(HomeShelfArtwork.isNear(viewport: viewport, height: height, lead: 760))
        XCTAssertFalse(HomeShelfArtwork.isNear(viewport: viewport.offsetBy(dx: 0, dy: 400),
                                               height: height, lead: 760))
        XCTAssertTrue(HomeShelfArtwork.isNear(viewport: viewport.offsetBy(dx: 0, dy: -2100),
                                              height: height, lead: 460))
    }

    func testCustomArtworkKeepsItsOwnProviderAndDrawingPath() async {
        var style = PosterCustomization()
        XCTAssertTrue(HomeShelfArtwork.supports(style))
        style.templateRevision = UUID()
        XCTAssertFalse(HomeShelfArtwork.supports(style))
        style.templateRevision = nil
        style.posterArt = .pictorium
        XCTAssertFalse(HomeShelfArtwork.supports(style))
        style.posterArt = .tmdb
        style.badgeSource = .year
        XCTAssertFalse(HomeShelfArtwork.supports(style))
        style.badgeSource = .none
        style.labels = .hover
        XCTAssertFalse(HomeShelfArtwork.supports(style))
        style.labels = .always
        style.cardDepth = CardDepthStyle(enabled: true)
        XCTAssertFalse(HomeShelfArtwork.supports(style))
        style.cardDepth = nil
        style.shape = .square
        XCTAssertFalse(HomeShelfArtwork.supports(style))
    }

    func testBackingFollowsNativePanAndRetiresOnProfileChange() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else { return XCTFail("Must stay offscreen") }
        let rect = NSRect(x: -30000, y: -30000, width: 594, height: 420)
        let window = SnapshotWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
        let items = (0..<18).map { MediaItem(id: "tmdb:\($0)", type: .movie, name: "Offline \($0)") }
        let row = HomeCatalogRowSection(title: "Local", items: items, sectionPadding: 18)
        let host = NSHostingView(rootView: row.environment(\.artworkIsVisible, true)
            .environment(\.screenIsActive, true).frame(width: rect.width, height: rect.height))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: rect.size)
        window.contentView = host
        window.setFrameOrigin(rect.origin)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            return XCTFail("No isolated test window")
        }
        window.orderBack(nil)
        func strip() -> HomeShelfArtwork.Strip? {
            var queue = [host as NSView]
            while let candidate = queue.popLast() {
                if let strip = candidate as? HomeShelfArtwork.Strip { return strip }
                queue += candidate.subviews
            }
            return nil
        }
        func settle(until condition: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(2)
            repeat {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < end
            XCTAssertTrue(condition())
        }
        try await settle { strip()?.range.contains(0) == true }
        let backing = try XCTUnwrap(strip())
        XCTAssertLessThanOrEqual(backing.range.count, 6)
        XCTAssertNil(backing.hitTest(.zero))
        let pan = try XCTUnwrap(backing.enclosingScrollView)
        pan.contentView.scroll(to: .init(x: 6 * 186, y: 0))
        pan.reflectScrolledClipView(pan.contentView)
        try await settle { backing.range.contains(8) && !backing.range.contains(0) }
        XCTAssertLessThanOrEqual(backing.range.count, 7)
        let effects = HomeShelfArtwork.Effects()
        backing.update(HomeShelfArtwork(items: items, revision: nil, scale: 2, reduceMotion: true,
                                        diskOnly: true, effects: effects, onAnimated: {}))
        XCTAssertTrue(backing.range.isEmpty)
        XCTAssertTrue(backing.layer?.sublayers?.isEmpty != false)
        XCTAssertEqual(effects.scale, 1)
    }

    func testBackedShelfUsesTheScrolledWindowForPaging() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else { return XCTFail("Must stay offscreen") }
        let rect = NSRect(x: -30000, y: -30000, width: 594, height: 380)
        let window = SnapshotWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
        let items = (0..<18).map { MediaItem(id: "tmdb:\($0)", type: .movie, name: "Offline \($0)") }
        let ids = items.map { "catalog/\($0.homeShelfID)" }
        let cursor = HomeRowCursor()
        let backing = HomeShelfArtwork(items: items, revision: 0, scale: 1, reduceMotion: false, diskOnly: true,
                                       effects: .init(), onAnimated: {})
        let row = HomeHorizontalRow(id: "catalog", itemIDs: ids, sectionPadding: 18,
                                    releasesPosters: true, cursor: cursor, backing: backing) { _ in
            ForEach(ids, id: \.self) { id in
                Color.clear.frame(width: HomeShelfGeometry.posterWidth, height: 273).id(id)
            }
        }
        let host = NSHostingView(rootView: row.environment(\.artworkIsVisible, true)
            .environment(\.screenIsActive, true).frame(width: rect.width, height: rect.height))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: rect.size)
        window.contentView = host
        window.setFrameOrigin(rect.origin)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            return XCTFail("No isolated test window")
        }
        window.orderBack(nil)
        func settle(_ expected: Set<String>) async throws {
            let end = ContinuousClock.now + .seconds(2)
            while cursor.visible != expected && ContinuousClock.now < end {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(cursor.visible, expected)
        }
        try await settle(Set(ids.prefix(3)))
        var queue = [host as NSView]
        var found: NSScrollView?
        while let view = queue.popLast() {
            if let scroll = view as? NSScrollView { found = scroll; break }
            queue.append(contentsOf: view.subviews)
        }
        let scroll = try XCTUnwrap(found)
        scroll.contentView.scroll(to: .init(x: 6 * 186, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(Set(ids[6...8]))
        XCTAssertEqual(cursor.page(in: ids, from: 0, direction: 1), 8)
        XCTAssertEqual(cursor.page(in: ids, from: 0, direction: -1), 4)
        XCTAssertEqual(cursor.neighbor(in: ids, from: 0, direction: 1), 6)
    }
}
