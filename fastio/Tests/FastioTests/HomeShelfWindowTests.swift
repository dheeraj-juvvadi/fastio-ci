import AppKit
import SwiftUI
import XCTest
@testable import Fastio

/// Verify the IDs delivered by the native scroll view. A model-only test
/// cannot distinguish the enclosing ForEach key from each card's focus ID.
@MainActor
final class HomeShelfWindowTests: XCTestCase {
    private let size = NSSize(width: 594, height: 260)

    func testPosterShelfReportsVisibleFocusIDsAfterManualPan() async throws {
        let items = (0..<18).map { MediaItem(id: "tmdb:\($0)", type: .movie, name: "Title \($0)") }
        let ids = items.map { "catalog/\($0.homeShelfID)" }
        let cursor = HomeRowCursor()
        let shelf = HomeHorizontalRow(id: "catalog", itemIDs: ids,
                                      releasesPosters: true, cursor: cursor) { _ in
            ForEach(items.enumerated(), id: \.element.homeShelfID) { _, item in
                Color.orange.frame(width: 168, height: 200).id("catalog/\(item.homeShelfID)")
            }
        }
        try await check(shelf, ids: ids, cursor: cursor)
    }

    func testSpotlightShelfReportsVisibleFocusIDsAfterManualPan() async throws {
        let items = Array(0..<12)
        let ids = items.map { "for-you/spotlight/movie/\($0)" }
        let cursor = HomeRowCursor()
        let shelf = HomeHorizontalRow(id: "for-you/spotlight", itemIDs: ids, cursor: cursor) { _ in
            ForEach(items.enumerated(), id: \.element) { _, number in
                Color.blue.frame(width: 168, height: 94).id(ids[number])
            }
        }
        try await check(shelf, ids: ids, cursor: cursor)
    }

    private func check<V: View>(_ shelf: V, ids: [String], cursor: HomeRowCursor) async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else { return XCTFail("Must stay offscreen") }
        let rect = NSRect(origin: .init(x: -30_000, y: -30_000), size: size)
        let window = SnapshotWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
        let root = NSHostingView(rootView: shelf.environment(\.screenIsActive, true)
            .environment(\.artworkIsVisible, true).frame(width: size.width, height: size.height))
        root.sizingOptions = []
        root.frame = NSRect(origin: .zero, size: size)
        window.contentView = root
        window.setFrameOrigin(rect.origin)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            return XCTFail("No isolated test window")
        }
        window.orderBack(nil)
        func settle(on expected: Set<String>) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while cursor.visible != expected, ContinuousClock.now < deadline {
                root.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(cursor.visible, expected)
        }
        try await settle(on: Set(ids.prefix(3)))
        guard cursor.visible == Set(ids.prefix(3)) else { return }
        var queue: [NSView] = [root]
        var found: NSScrollView?
        while let view = queue.popLast() {
            if let scroll = view as? NSScrollView,
               let document = scroll.documentView, document.frame.width > scroll.contentSize.width {
                found = scroll
                break
            }
            queue += view.subviews
        }
        let scroll = try XCTUnwrap(found)
        // Drag six cards into the shelf without changing keyboard focus.
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 6 * (168 + 18), y: clip.bounds.minY))
        scroll.reflectScrolledClipView(clip)
        try await settle(on: Set(ids[6...8]))
        XCTAssertEqual(cursor.page(in: ids, from: 0, direction: 1), 8)
        XCTAssertEqual(cursor.page(in: ids, from: 0, direction: -1), 4)
        XCTAssertEqual(cursor.neighbor(in: ids, from: 0, direction: 1), 6)
        XCTAssertEqual(cursor.neighbor(in: ids, from: 0, direction: -1), 8)
    }
}
