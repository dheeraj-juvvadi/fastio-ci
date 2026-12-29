import AppKit
import SwiftUI
import XCTest
@testable import Fastio

@MainActor
final class HomeSmoothScrollTests: XCTestCase {
    func testPreloadBandIsInclusiveAndMovesWithItsOwnViewport() async throws {
        let frame = CGRect(x: 24, y: 2300, width: 900, height: 340)
        let preload = try XCTUnwrap(HomeViewportBand(rect: frame, viewport: 900, threshold: 0, lead: 860))
        XCTAssertEqual(preload.lower, 540)
        XCTAssertEqual(preload.upper, 3500)
        XCTAssertFalse(preload.contains(540.nextDown))
        XCTAssertTrue(preload.contains(540))
        XCTAssertTrue(preload.contains(3500))
        XCTAssertFalse(preload.contains(3500.nextUp))
        let half = try XCTUnwrap(HomeViewportBand(rect: frame, viewport: 900, threshold: 0.5, lead: 0))
        XCTAssertEqual(half.lower, 1570)
        XCTAssertEqual(half.upper, 2470)
        XCTAssertNil(HomeViewportBand(rect: frame, viewport: 160, threshold: 0.5, lead: 0))
        XCTAssertNil(HomeViewportBand(rect: .zero, viewport: 900, threshold: 0, lead: 800))
    }

    func testCachedRegionNeverSkipsACrossingOrReversal() async throws {
        let viewport = HomeViewport()
        let rect = CGRect(x: 0, y: 1400, width: 980, height: 300)
        let marker = HomeViewport.Marker()
        var states = [Bool]()
        viewport.place(marker, id: "row", rect: rect, threshold: 0.5, lead: 0) { states.append($0) }
        func show(_ y: CGFloat, height: CGFloat = 800) {
            viewport.move(to: CGRect(x: 0, y: y, width: 980, height: height))
        }
        for y in 0...1800 { show(CGFloat(y)) }
        XCTAssertEqual(states, [false, true, false])
        show(1550)
        show(750)
        show(750, height: 799)
        XCTAssertEqual(states.suffix(2), [true, false])
        show(751, height: 799)
        XCTAssertTrue(marker.isVisible == true)
        viewport.place(marker, id: "row", rect: rect.offsetBy(dx: 0, dy: 700), threshold: 0.5, lead: 0) {
            states.append($0)
        }
        XCTAssertFalse(marker.isVisible == true)
        XCTAssertEqual(viewport.rectangle(of: "row")?.minY, 2100)
        viewport.remove(marker)
        XCTAssertNil(viewport.rectangle(of: "row"))
        show(2000)
        XCTAssertEqual(states, [false, true, false, true, false, true, false])
    }

    func testTwoMarkersCrossingAtOneOffsetAreIndependent() async {
        let viewport = HomeViewport()
        let first = HomeViewport.Marker()
        let second = HomeViewport.Marker()
        viewport.move(to: CGRect(x: 0, y: 0, width: 800, height: 300))
        var events = [String]()
        viewport.place(first, id: "A", rect: CGRect(x: 0, y: 0, width: 800, height: 300), threshold: 0.5, lead: 0) {
            events.append($0 ? "+A" : "-A")
        }
        viewport.place(second, id: "B", rect: CGRect(x: 0, y: 300, width: 800, height: 300), threshold: 0.5, lead: 0) {
            events.append($0 ? "+B" : "-B")
        }
        viewport.move(to: CGRect(x: 0, y: 150, width: 800, height: 300))
        viewport.move(to: CGRect(x: 0, y: 151, width: 800, height: 300))
        XCTAssertEqual(events, ["+A", "-B", "+B", "-A"])
        viewport.remove(second)
        XCTAssertEqual(events.last, "-B")
    }

    func testVerticalTravelKeepsTheDocumentStillAndRestoresHorizontalProgress() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected an isolated test process") }
        let rect = NSRect(x: -30000, y: -30000, width: 720, height: 540)
        let window = SnapshotWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
        let activity = HomeScrollActivity()
        let actions = ActionLog()
        let posterItems = (0..<18).map { MediaItem(id: "tmdb:\(9000 + $0)", type: .movie, name: "Poster \($0)") }
        let rowCount = 20
        let height = HomeShelfGeometry(style: PosterCustomization()).height
        let expected = CGFloat(rowCount) * height + CGFloat(rowCount - 1) * 26
        let content = HomeScrollSurface(activity: activity) {
            VStack(alignment: .leading, spacing: 26) {
                ForEach(0..<rowCount, id: \.self) { number in
                    HomeCatalogRowSection(title: "Shelf \(number)", items: posterItems, sectionPadding: 24,
                                          onOpenDetails: { actions.opened.append($0.name) },
                                          onPlay: { actions.played.append($0.name) },
                                          rowID: "shelf-\(number)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .environment(\.screenIsActive, true)
        .environment(\.artworkIsVisible, true)
        .onReceive(activity.moveRequests) { key, direction in actions.moves.append((key, direction)) }
        .frame(width: rect.width, height: rect.height)
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: rect.size)
        window.contentView = host
        window.setFrameOrigin(rect.origin)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            return XCTFail("Expected an offscreen window")
        }
        window.orderBack(nil)
        func settle(_ condition: () -> Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            repeat {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(16))
            } while ContinuousClock.now < deadline
            XCTAssertTrue(condition(), line: line)
        }
        func horizontalRows() -> [NSScrollView] {
            guard let document = activity.page?.documentView else { return [] }
            var queue = [document]
            var rows: [NSScrollView] = []
            while let current = queue.popLast() {
                queue += current.subviews
                if let row = current as? NSScrollView, let pane = row.documentView,
                   pane.bounds.width > row.contentSize.width + 100 { rows.append(row) }
            }
            return rows.sorted { document.convert($0.bounds, from: $0).minY < document.convert($1.bounds, from: $1).minY }
        }
        try await settle { activity.viewport.rectangle(of: "shelf-19") != nil && !horizontalRows().isEmpty }
        let page = try XCTUnwrap(activity.page)
        let doc = try XCTUnwrap(page.documentView)
        try await settle { abs(doc.frame.height - expected) < 1 }
        XCTAssertLessThan(horizontalRows().count, 12)
        let top = try XCTUnwrap(horizontalRows().first)
        XCTAssertTrue(activity.focus(row: "shelf-0", index: 1))
        func press(_ code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            try XCTUnwrap(window.firstResponder).keyDown(with: event)
        }
        try press(36)
        try press(124)
        try press(49)
        try press(125)
        XCTAssertEqual(actions.opened, ["Poster 1"])
        XCTAssertEqual(actions.played, ["Poster 2"])
        XCTAssertEqual(actions.moves.first?.0, "shelf-0/movie:tmdb:9002")
        XCTAssertEqual(actions.moves.first?.1, 1)
        let cell = try XCTUnwrap(window.firstResponder as? NSView)
        XCTAssertTrue(cell.accessibilityPerformPress())
        XCTAssertEqual(actions.opened, ["Poster 1", "Poster 2"])
        let center = cell.convert(.init(x: cell.bounds.midX, y: 40), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: center, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let menu = try XCTUnwrap(cell.menu(for: mouse(.rightMouseDown)))
        XCTAssertEqual(Array(menu.items.prefix(3).map(\.title)), ["Play", "Details", "Mark watched"])
        cell.mouseUp(with: try mouse(.leftMouseUp))
        XCTAssertEqual(actions.opened.count, 2)
        cell.mouseDown(with: try mouse(.leftMouseDown))
        cell.mouseUp(with: try mouse(.leftMouseUp))
        XCTAssertEqual(actions.opened.count, 3)
        window.makeFirstResponder(nil)
        let distance: CGFloat = 5 * 186
        top.contentView.scroll(to: .init(x: distance, y: 0))
        top.reflectScrolledClipView(top.contentView)
        try await settle { abs(top.contentView.bounds.minX - distance) < 1 }
        try await Task.sleep(for: .milliseconds(90))
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: page)
        XCTAssertTrue(activity.moving)
        page.reveal("shelf-19", animated: false)
        try await settle {
            abs(page.contentView.bounds.maxY - doc.bounds.maxY) < 1 &&
                !horizontalRows().isEmpty && !horizontalRows().contains(where: { $0 === top })
        }
        XCTAssertEqual(doc.frame.height, expected, accuracy: 1)
        XCTAssertLessThan(horizontalRows().count, 12)
        let bottom = page.contentView.bounds.minY
        page.reveal("shelf-19", animated: false)
        XCTAssertEqual(page.contentView.bounds.minY, bottom, accuracy: 1)
        page.reveal("home-top", animated: false)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: page)
        try await settle {
            guard let first = horizontalRows().first else { return false }
            return !activity.moving && abs(first.contentView.bounds.minX - distance) < 1
        }
        XCTAssertEqual(page.contentView.bounds.minY, 0, accuracy: 1)
        XCTAssertEqual(doc.frame.height, expected, accuracy: 1)
    }

    private final class ActionLog {
        var opened = [String]()
        var played = [String]()
        var moves = [(String, Int)]()
    }
}
