import AppKit
import SwiftUI
import XCTest
@testable import Fastio

#if DEBUG
@MainActor
final class DetailsFocusTests: XCTestCase {
    private final class Window: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
    }

    @MainActor private final class Page: ObservableObject {
        @Published var selected = false
        @Published var mounted = true
        @Published var retry = 0
        let loader = StreamsLoader()
        let item = MediaItem(id: "fixture-focus", type: .movie, name: "Test")
    }

    private struct Picker: View {
        @ObservedObject var page: Page
        var body: some View {
            StreamListView(item: page.item, explicitSelection: true, sheetHeight: 650,
                           containerWidth: 1250, loader: page.loader)
                .background {
                    DetailSourceMonitor(item: page.item, video: nil,
                        target: DetailSourceTarget(item: page.item, video: nil, profile: Settings.shared.activeProfileID),
                        retry: page.retry, loader: page.loader) { _ in }
                }
                .environment(\.screenIsActive, false)
                .environment(\.artworkIsVisible, page.selected)
                .environment(\.mountsBrowseContent, page.mounted)
        }
    }

    private func row(_ index: Int) -> ScoredStream {
        var hints = BehaviorHints()
        hints.filename = "Test.2160p.Remux.\(index).mkv"
        hints.cached = true
        hints.videoSize = Int64(100_000_000_000 + index)
        return ScoredStream(stream: Stream(url: "https://example.invalid/\(index)",
            title: hints.filename, behaviorHints: hints), addonName: "Fixture", addonLogo: nil, sourceOrder: index)
    }

    private func hasScroll(_ view: NSView) -> Bool {
        view is NSScrollView || view.subviews.contains(where: hasScroll)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<60 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(35))
        }
    }

    func testOpenPickerAndRefreshWithoutKeyboardFocus() async throws {
        _ = NSApplication.shared
        let previous = StreamsLoader.fixtureBatches
        let oldStore = StoreLocation.overrideDirectory
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("focus-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = dir
        StreamsLoader.fixtureBatches = [[row(0)], [row(1)]]
        let page = Page()
        let view = NSHostingView(rootView: Picker(page: page).frame(width: 500, height: 700))
        let window = Window(contentRect: .init(x: -30000, y: -30000, width: 500, height: 700),
                            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            StreamsLoader.fixtureBatches = previous
            StoreLocation.overrideDirectory = oldStore
            try? FileManager.default.removeItem(at: dir)
        }
        window.contentView = view
        window.orderBack(nil)
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(window.frame) })
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(page.loader.streams.isEmpty)
        page.selected = true
        try await waitFor { page.loader.streams.count == 2 && self.hasScroll(view) }
        XCTAssertEqual(page.loader.streams.count, 2)
        XCTAssertTrue(hasScroll(view), "The real source rows must replace the skeleton while a menu has focus")
        guard page.loader.streams.count == 2 else { return }
        StreamsLoader.fixtureBatches = [[row(3)]]
        page.mounted = false
        page.retry = 1
        try await Task.sleep(for: .milliseconds(210))
        XCTAssertEqual(page.loader.streams.count, 2, "A covered page stays idle")
        page.mounted = true
        try await waitFor { page.loader.streams.count == 1 && self.hasScroll(view) }
        XCTAssertEqual(page.loader.streams.first?.sourceOrder, 3)
        XCTAssertTrue(hasScroll(view))
    }
}
#endif
