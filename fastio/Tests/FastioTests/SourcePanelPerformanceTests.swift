import AppKit
import SwiftUI
import XCTest
@testable import Fastio

/// Opens and closes the source panel in an off-display window and reports how
/// long the main thread was blocked. Run with FASTIO_PANEL_PERF=1.
@MainActor
final class SourcePanelPerformanceTests: XCTestCase {
    private final class HiddenWindow: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
    }

    private final class Model: ObservableObject { @Published var open = false }

    private struct Root: View {
        @ObservedObject var model: Model
        let item: MediaItem
        var body: some View {
            ZStack(alignment: .trailing) {
                LinearGradient(colors: [.orange, .black], startPoint: .top, endPoint: .bottom)
                if model.open {
                    StreamListView(item: item, onClose: { model.open = false }, explicitSelection: true,
                                   sheetHeight: 828, containerWidth: 1340)
                        .padding(16)
                        .transition(.opacity.combined(with: .offset(x: 24)))
                }
            }
            .frame(width: 1340, height: 900)
            .animation(.spring(response: 0.3, dampingFraction: 1), value: model.open)
        }
    }

    private struct Busy { var total = 0.0, longest = 0.0, over16 = 0 }

    private func measure(_ seconds: Double, _ change: () -> Void) -> Busy {
        var busy = Busy()
        var woke = CACurrentMediaTime()
        let observer = CFRunLoopObserverCreateWithHandler(nil,
            CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue, true, .max) { _, activity in
            let now = CACurrentMediaTime()
            if activity == .afterWaiting { woke = now; return }
            let spent = now - woke
            woke = now
            busy.longest = max(busy.longest, spent)
            if spent > 1.0 / 60 { busy.over16 += 1 }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        woke = CACurrentMediaTime()
        change()
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        busy.total = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1e9
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        return busy
    }

    private func rows(_ range: Range<Int>) throws -> [ScoredStream] {
        try range.map { i in
            let size = 95_500_000_000 - Int64(i) * 410_000_000
            let file = "The.Odyssey.2026.\(["BDRemux", "UHD.BluRay", "WEB-DL"][i % 3]).2160p.HDR.HDR10.HEVC.DTS.7.1-GRP\(i).mkv"
            let json = """
            {"name":"AIOStreams 2160p","title":"\(file)","url":"https://example.invalid/\(i)/\(file)",
             "behaviorHints":{"filename":"\(file)","videoSize":\(size)}}
            """
            let stream = try JSONDecoder().decode(Stream.self, from: Data(json.utf8))
            return ScoredStream(stream: stream, addonName: "AIOStreams | ElfHosted", addonLogo: nil,
                                addonBase: "https://example.invalid", addonID: UUID(uuidString: "FA571000-0000-4000-8000-000000000010")!,
                                sourceOrder: i)
        }
    }

    func testOpeningAndClosingThePanel() throws {
        guard ProcessInfo.processInfo.environment["FASTIO_PANEL_PERF"] == "1" else { throw XCTSkip("performance probe") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        StreamsLoader.fixtureBatches = [try rows(0..<40), try rows(40..<80), try rows(80..<120), try rows(120..<157)]
        defer { StreamsLoader.fixtureBatches = nil }
        let model = Model()
        let window = HiddenWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 1340, height: 900),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Root(model: model, item: MediaItem(id: "tt1", type: .movie, name: "The Odyssey", year: 2026)))
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(window.frame) })
        let idle = measure(1) {}
        print(String(format: "PANEL blank mainCPU=%.0fms", idle.total * 1000))
        for pass in 1...3 {
            let open = measure(1.5) { model.open = true }
            let settled = measure(1.5) {}
            print(String(format: "PANEL open settled #%d mainCPU=%.0fms", pass, settled.total * 1000))
            let close = measure(0.8) { model.open = false }
            for (name, b) in [("open", open), ("close", close)] {
                print(String(format: "PANEL %@ #%d mainCPU=%.0fms longest=%.0fms over16ms=%d", name, pass,
                             b.total * 1000, b.longest * 1000, b.over16))
            }
        }
        window.orderOut(nil)
        window.close()
    }

    /// The catalog behind Movies must wait for the reader. Every page used to
    /// load itself, one after another, whether or not anyone scrolled.
    func testBrowsingLoadsOnePageUntilScrolled() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var requests: [Int] = []
        let store = DiscoverStore(fetchPage: { _, _, skip in
            requests.append(skip)
            return (skip..<skip + 100).map { MediaItem(id: "tt\($0)", type: .movie, name: "Title \($0)", year: 2026) }
        })
        let catalog = AddonCatalog(type: "movie", id: "popular", name: "Popular",
                                   extra: [CatalogExtra(name: "search"), CatalogExtra(name: "skip")])
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://example.invalid/manifest.json",
            manifest: AddonManifest(id: "fixture", name: "Fixture", types: ["movie"],
                                    resources: [AddonResource(name: "catalog")], catalogs: [catalog]))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-browse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = directory
        defer { StoreLocation.overrideDirectory = nil; try? FileManager.default.removeItem(at: directory) }
        let saved = Settings.shared.addons
        AddonStore.shared.replace([addon])
        defer { AddonStore.shared.replace(saved) }
        let window = HiddenWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 1340, height: 900),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: DiscoverScreen(initialType: "movie", store: store).frame(width: 1340, height: 900))
        window.orderBack(nil)
        defer { window.orderOut(nil); window.close() }
        _ = measure(2) {}
        let idle = measure(1.5) {}
        XCTAssertGreaterThan(store.items.count, 0)
        XCTAssertEqual(requests.count, 1, "an untouched page asked for \(requests.count) pages")
        guard let scroll = scrollView(in: window.contentView!) else { return XCTFail("no scroll view") }
        let scrolled = measure(2) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.documentView!.frame.height - 900))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        XCTAssertGreaterThan(requests.count, 1, "reaching the end loads the next page")
        XCTAssertLessThan(requests.count, 5)
        print(String(format: "PANEL browse idle mainCPU=%.0fms longest=%.0fms · end mainCPU=%.0fms longest=%.0fms pages=%d",
                     idle.total * 1000, idle.longest * 1000, scrolled.total * 1000, scrolled.longest * 1000, requests.count))
    }

    func testTitlePageOpensItsSourcesBesideIt() throws {
        guard ProcessInfo.processInfo.environment["FASTIO_PANEL_PERF"] == "1" else { throw XCTSkip("performance probe") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        StreamsLoader.fixtureBatches = [try rows(0..<80), try rows(80..<157)]
        defer { StreamsLoader.fixtureBatches = nil }
        var item = MediaItem(id: "tt1", type: .movie, name: "The Odyssey", year: 2026)
        item.description = "Odysseus, the legendary King of Ithaca, embarks on a long and perilous journey home following the Trojan War. Throughout his voyage, he is forced to confront the whims of gods, mythological monsters, and trials that stretch over ten years."
        item.background = ProcessInfo.processInfo.environment["FASTIO_PANEL_ART"]
        for width in [1340.0, 1180.0, 924.0] {
            let window = HiddenWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: width, height: 860),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: NavigationStack { DetailScreen(item: item) }.frame(width: width, height: 860))
            window.orderBack(nil)
            let load = measure(3) {}
            let rest = measure(1.5) {}
            print(String(format: "PANEL page settled mainCPU=%.0fms", rest.total * 1000))
            print(String(format: "PANEL page %.0f mainCPU=%.0fms longest=%.0fms over16ms=%d", width, load.total * 1000, load.longest * 1000, load.over16))
            if let out = ProcessInfo.processInfo.environment["FASTIO_PANEL_OUT"], let view = window.contentView,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/page-\(Int(width)).png"))
            }
            window.orderOut(nil)
            window.close()
        }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        let all = descendants(view).compactMap { $0 as? NSScrollView }
        return all.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    private func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
}
