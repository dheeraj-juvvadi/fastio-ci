import AppKit
import SwiftUI
import XCTest
@testable import Fastio

#if DEBUG
/// The source panel stayed on grey placeholders when a menu, a sheet or a
/// closing player window took keyboard focus while it opened. These tests mount
/// the real screens in a window that is never on a display or key.
@MainActor
final class SourcePanelFocusRegressionTests: XCTestCase {
    private final class Window: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
    }

    @MainActor private final class Shell: ObservableObject {
        @Published var focused = true
        @Published var selected = true
        @Published var item = MediaItem(id: "panel-focus-a", type: .movie, name: "First")
        let loader = StreamsLoader()
    }

    private struct Panel: View {
        @ObservedObject var shell: Shell
        var body: some View {
            StreamListView(item: shell.item, explicitSelection: true, sheetHeight: 650,
                           containerWidth: 1250, loader: shell.loader)
                .background {
                    DetailSourceMonitor(item: shell.item, video: nil,
                        target: DetailSourceTarget(item: shell.item, video: nil, profile: Settings.shared.activeProfileID),
                        retry: 0, loader: shell.loader) { _ in }
                }
                .environment(\.screenIsActive, shell.focused && shell.selected)
                .environment(\.artworkIsVisible, shell.selected)
        }
    }

    private struct Page: View {
        @ObservedObject var shell: Shell
        let autoPlay: Bool
        let request: DetailSourceRequest?
        var body: some View {
            NavigationStack { DetailScreen(item: shell.item, autoPlay: autoPlay, sources: request) }
                .environment(\.screenIsActive, shell.focused && shell.selected)
                .environment(\.artworkIsVisible, shell.selected)
        }
    }

    private var directory: URL!
    private var savedStore: URL?
    private var window: Window?

    override func setUp() async throws {
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.prohibited)
        savedStore = StoreLocation.overrideDirectory
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("panel-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = directory
    }

    override func tearDown() async throws {
        close()
        StreamsLoader.fixtureBatches = nil
        StreamsLoader.fixtureFailure = nil
        StoreLocation.overrideDirectory = savedStore
        try? FileManager.default.removeItem(at: directory)
    }

    private func close() {
        window?.orderOut(nil)
        window?.contentView = nil
        window?.close()
        window = nil
    }

    private func mount(_ root: some View, width: CGFloat = 500, height: CGFloat = 700) -> NSView {
        close()
        let view = NSHostingView(rootView: root.frame(width: width, height: height))
        let next = Window(contentRect: .init(x: -30_000, y: -30_000, width: width, height: height),
                          styleMask: .borderless, backing: .buffered, defer: false)
        next.isReleasedWhenClosed = false
        next.contentView = view
        next.orderBack(nil)
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(next.frame) })
        window = next
        return view
    }

    private func rows(_ prefix: String, _ count: Int) -> [ScoredStream] {
        (0..<count).map { index in
            var hints = BehaviorHints()
            hints.filename = "\(prefix).2160p.Remux.\(index).mkv"
            hints.cached = true
            hints.videoSize = Int64(90_000_000_000 - index)
            return ScoredStream(stream: Stream(url: "https://example.invalid/\(prefix)/\(index)",
                title: hints.filename, behaviorHints: hints), addonName: "Fixture", addonLogo: nil, sourceOrder: index)
        }
    }

    private func scrollViews(_ view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }

    /// The skeleton has no scroll view, the source list and the empty state do.
    private func loaded(_ view: NSView) -> Bool { !scrollViews(view).isEmpty }

    /// On the details page only a vertical list inside the docked panel counts.
    private func panelLoaded(_ view: NSView) -> Bool {
        let width = view.bounds.width
        return scrollViews(view).contains { scroll in
            let frame = scroll.convert(scroll.bounds, to: view)
            return frame.minX > width * 0.5 && frame.width < width * 0.5 && frame.height > 200
        }
    }

    private func wait(_ seconds: Double = 3, for condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testLosingFocusAtAnyMomentStillEndsInRows() async throws {
        StreamsLoader.fixtureBatches = [rows("A", 20), rows("B", 20)]
        for delay in [0, 15, 45, 75, 130, 200] {
            let shell = Shell()
            let view = mount(Panel(shell: shell))
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            shell.focused = false
            let ready = try await wait { shell.loader.streams.count == 40 && loaded(view) }
            XCTAssertTrue(ready, "focus lost \(delay) ms after opening left the placeholders up")
        }
    }

    func testRowsStayWhileFocusComesAndGoes() async throws {
        StreamsLoader.fixtureBatches = [rows("A", 12)]
        let shell = Shell()
        let view = mount(Panel(shell: shell))
        let ready = try await wait { loaded(view) }
        XCTAssertTrue(ready)
        for _ in 0..<8 {
            shell.focused.toggle()
            for _ in 0..<4 {
                try await Task.sleep(for: .milliseconds(15))
                XCTAssertTrue(loaded(view), "a focus change brought the placeholders back")
            }
        }
        XCTAssertEqual(shell.loader.streams.count, 12)
    }

    func testEmptyAndFailedLookupsBothEndLoadingWithoutFocus() async throws {
        for failure in [nil, "Some addons could not be reached."] {
            StreamsLoader.fixtureBatches = [[]]
            StreamsLoader.fixtureFailure = failure
            let shell = Shell()
            shell.focused = false
            let view = mount(Panel(shell: shell))
            let ready = try await wait { !shell.loader.isLoading && loaded(view) }
            XCTAssertTrue(ready, "failure=\(failure ?? "none")")
            XCTAssertTrue(shell.loader.streams.isEmpty)
            XCTAssertNotNil(shell.loader.emptyMessage)
            XCTAssertEqual(shell.loader.errorMessage, failure)
        }
    }

    func testALateAnswerNeverShowsAnotherTitlesRows() async throws {
        StreamsLoader.fixtureBatches = [rows("OLD", 5), rows("OLD2", 5), rows("OLD3", 5)]
        let shell = Shell()
        let view = mount(Panel(shell: shell))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(shell.loader.isLoading, "the first title must still be loading")
        StreamsLoader.fixtureBatches = [rows("NEW", 3)]
        shell.item = MediaItem(id: "panel-focus-b", type: .movie, name: "Second")
        let ready = try await wait { shell.loader.streams.count == 3 && loaded(view) }
        XCTAssertTrue(ready)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(shell.loader.streams.count, 3)
        XCTAssertTrue(shell.loader.streams.allSatisfy { $0.stream.url?.contains("/NEW/") == true })
    }

    func testLeavingTheTabCancelsAndReturningFinishes() async throws {
        StreamsLoader.fixtureBatches = [rows("A", 4), rows("B", 4), rows("C", 4)]
        let shell = Shell()
        let view = mount(Panel(shell: shell))
        try await Task.sleep(for: .milliseconds(80))
        shell.selected = false
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertLessThan(shell.loader.streams.count, 12, "a hidden tab kept loading")
        XCTAssertFalse(shell.loader.isLoading)
        shell.selected = true
        let ready = try await wait { shell.loader.streams.count == 12 && loaded(view) }
        XCTAssertTrue(ready)
    }

    private func openPage(autoPlay: Bool, request: DetailSourceRequest?, name: String) async throws {
        StreamsLoader.fixtureBatches = [rows("A", 20), rows("B", 20)]
        for delay in [40, 120, 300] {
            let shell = Shell()
            let view = mount(Page(shell: shell, autoPlay: autoPlay, request: request), width: 1340, height: 860)
            // The command runs while focused; its menu or button then lets go.
            try await Task.sleep(for: .milliseconds(delay))
            shell.focused = false
            let ready = try await wait(1.5) { panelLoaded(view) }
            if !ready && autoPlay {
                // Play waits for focus on purpose. It returns once, as it does
                // when a menu closes, and leaves again at once.
                shell.focused = true
                try await Task.sleep(for: .milliseconds(delay + 260))
                shell.focused = false
            }
            let settled = try await wait { panelLoaded(view) }
            XCTAssertTrue(settled, "\(name): placeholders after focus left at \(delay) ms")
        }
    }

    /// Leaving and returning before the cancelled lookup has unwound.
    func testReturningAtOnceAsksAgain() async throws {
        StreamsLoader.fixtureBatches = [rows("A", 6), rows("B", 6)]
        let loader = StreamsLoader()
        let item = MediaItem(id: "panel-return", type: .movie, name: "Return")
        let first = Task { await loader.load(item: item, video: nil, settings: .shared) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(loader.settledTarget)
        first.cancel()
        // No suspension in between, so the first request still owns the key.
        await loader.load(item: item, video: nil, settings: .shared)
        await first.value
        XCTAssertEqual(loader.streams.count, 12)
        XCTAssertNotNil(loader.settledTarget)
        XCTAssertFalse(loader.isLoading)
    }

    func testChooseSourceOnTheDetailsPage() async throws {
        try await openPage(autoPlay: false, request: DetailSourceRequest(video: nil, startOver: false), name: "choose source")
    }

    func testFirstPrimaryPlayOnTheDetailsPage() async throws {
        // Manual mode opens the panel, so this never starts playback.
        let saved = Settings.shared.streamSelection
        defer { Settings.shared.streamSelection = saved }
        Settings.shared.streamSelection.autoplayMode = .manual
        try await openPage(autoPlay: true, request: nil, name: "primary play")
    }
}
#endif
