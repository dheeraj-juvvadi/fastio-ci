import AppKit
import CryptoKit
import SwiftUI
import XCTest
@testable import Fastio

/// Use a real results pane, the offline decoder and a nonactivating window.
/// Remove every encoded file before the first focus change so a second read
/// cannot hide a dropped image, even on a computer with a very fast disk.
@MainActor final class ArtworkContinuityTests: XCTestCase {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
    }

    private final class Focus: ObservableObject {
        @Published var key = true
        @Published var selected = true
    }

    private struct Fixture: View {
        @ObservedObject var focus: Focus
        let projection: SearchProjection
        let facts: SearchTitleFacts
        @State private var memory = SearchPaneMemory()

        var body: some View {
            SearchResultPane(projection: projection, query: "North", order: [.all], scope: .constant(.all),
                memory: memory, fieldCommand: nil, focusGeneration: 0, highlightedID: nil,
                onFocusField: nil, onClear: nil, onRetry: nil, onOpen: { _ in }, onPlay: { _ in },
                onPerson: { _ in }, state: { item in SearchTitleState(item: item, facts: facts,
                    progress: PlayProgress(), watched: false, saved: false) }, trailing: { EmptyView() })
                .padding(24)
                .background(Theme.canvas)
                .environment(\.screenIsActive, focus.key && focus.selected)
                .environment(\.artworkIsVisible, focus.selected)
                .environment(\.colorScheme, .dark)
                .modifier(BrowseContentLifetime(selected: focus.selected))
        }
    }

    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    private func file(_ url: URL) -> URL {
        let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return ImagePipeline.diskDirectory.appendingPathComponent(key)
    }

    private func paint(_ color: CGColor, at url: URL) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let pixels = try XCTUnwrap(context.makeImage())
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:]))
        try data.write(to: file(url), options: .withoutOverwriting)
    }

    func testSearchRetainsPaintedArtWithNoSecondRead() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["FASTIO_ARTWORK_CAPTURES"] else {
            throw XCTSkip("Requires isolated artwork capture directory and WindowServer")
        }
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let directory = ImagePipeline.diskDirectory
        try XCTSkipUnless(directory.standardizedFileURL.path.hasPrefix(fm.temporaryDirectory.standardizedFileURL.path))
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = try XCTUnwrap(URL(string: "https://art.invalid/\(UUID())/"))
        let poster = base.appendingPathComponent("poster.png")
        let photo = base.appendingPathComponent("face.png")
        let backdrop = base.appendingPathComponent("wide.png")
        let urls = [poster, photo, backdrop]
        defer { for url in urls { try? fm.removeItem(at: file(url)) } }
        try paint(CGColor(red: 0.98, green: 0.26, blue: 0.04, alpha: 1), at: poster)
        try paint(CGColor(red: 0.04, green: 0.92, blue: 0.20, alpha: 1), at: photo)
        try paint(CGColor(red: 0.08, green: 0.29, blue: 0.96, alpha: 1), at: backdrop)
        let items = ["North Coast", "North by Night", "Northern Lights"].enumerated().map {
            MediaItem(id: "fixture-\($0.offset)", type: .movie, name: $0.element, year: 2026 - $0.offset,
                      poster: poster.absoluteString, background: backdrop.absoluteString)
        }
        let credits = [SearchPerson(name: "Mira Bell", role: "Cast", photo: photo)]
        let facts = SearchTitleFacts(runtimeMinutes: 106, languageCode: "en", people: credits)
        let projection = SearchProjection(items: items, query: "North", scope: .all,
                                          facts: [SearchFactsLogic.key(items[0]): facts])
        let focus = Focus()
        let frame = NSRect(x: -30_000, y: -30_000, width: 920, height: 620)
        let panel = Panel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        defer { panel.orderOut(nil); panel.contentView = nil; panel.close() }
        let host = NSHostingView(rootView: Fixture(focus: focus, projection: projection, facts: facts))
        panel.contentView = host
        panel.setFrame(frame, display: false)
        try XCTSkipIf(NSScreen.screens.contains { $0.frame.intersects(panel.frame) })
        panel.orderBack(nil)
        let visibility = ArtworkVisibility.shared
        defer { visibility.memoryPressureChanged(false); visibility.setExposure(.active) }
        func capture(_ name: String) throws -> [Int] {
            let frame = try bitmap(host)
            let data = try XCTUnwrap(frame.representation(using: .png, properties: [:]))
            try data.write(to: folder.appendingPathComponent(name + ".png"))
            // Compare the actual three uniquely coloured fixtures. The
            // keyboard focus ring is expected to change on a blur.
            var counts = [0, 0, 0]
            for y in stride(from: 0, to: frame.pixelsHigh, by: 8) {
                for x in stride(from: 0, to: frame.pixelsWide, by: 8) {
                    guard let pixel = frame.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if pixel.redComponent > 0.85 && pixel.greenComponent < 0.5 { counts[0] += 1 }
                    // Match saturated green after the display colour transform.
                    if pixel.greenComponent > 0.6 &&
                        pixel.greenComponent - max(pixel.redComponent, pixel.blueComponent) > 0.4 { counts[1] += 1 }
                    if pixel.blueComponent > 0.75 && pixel.redComponent < 0.3 { counts[2] += 1 }
                }
            }
            return counts
        }
        try await Task.sleep(for: .milliseconds(530))
        let populated = try capture("populated")
        XCTAssertTrue(populated.allSatisfy { $0 > 4 }, "Missing local fixture \(populated)")
        for url in urls { try fm.removeItem(at: file(url)) }
        focus.key = false
        try await Task.sleep(for: .milliseconds(250))
        let unfocused = try capture("unfocused")
        visibility.setExposure(.covered)
        try await Task.sleep(for: .milliseconds(540))
        XCTAssertTrue(visibility.suspended)
        XCTAssertEqual(try capture("covered"), populated)
        visibility.setExposure(.active)
        focus.key = true
        try await Task.sleep(for: .milliseconds(22))
        let returned = try capture("returned")
        try await Task.sleep(for: .milliseconds(210))
        let settled = try capture("settled")
        XCTAssertEqual(populated, unfocused, "Losing focus changed the results")
        XCTAssertEqual(populated, returned, "First return frame changed")
        XCTAssertEqual(populated, settled, "A second read replaced the original images")
        visibility.setExposure(.covered)
        visibility.memoryPressureChanged(true)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(try capture("retired"), [0, 0, 0])
        visibility.memoryPressureChanged(false)
        XCTAssertEqual(visibility.phase, .released)
    }

    func testOnlyTheCurrentWindowMayKeepExistingImages() {
        for phase in [ArtworkPhase.active, .covered, .released] {
            XCTAssertEqual(phase.forPane(selected: true, active: false), phase)
            XCTAssertEqual(phase.forPane(selected: false, active: true), .released)
            XCTAssertEqual(phase.forPane(selected: nil, active: false), .released)
        }
        let visibility = ArtworkVisibility.shared
        defer { visibility.memoryPressureChanged(false); visibility.setExposure(.active) }
        visibility.setExposure(.released)
        visibility.setExposure(.covered)
        XCTAssertEqual(visibility.phase, .released)
        visibility.setExposure(.active)
        visibility.memoryPressureChanged(true)
        XCTAssertEqual(visibility.phase, .active)
        visibility.setExposure(.covered)
        XCTAssertEqual(visibility.phase, .released)
    }

    func testPartialResponseResumesOnlyUnfinishedSourcesAndKeepsSession() async throws {
        actor Requests {
            private(set) var counts = [String: Int]()
            func page(_ name: String) async -> SearchPageResult {
                counts[name, default: 0] += 1
                if name == "late", counts[name] == 1 {
                    try? await Task.sleep(for: .seconds(5))
                }
                return SearchPageResult(items: [MediaItem(id: name, type: .movie, name: "North \(name)")], error: nil)
            }
        }
        let requests = Requests()
        let store = DiscoverSearchStore(index: TitleIndex(file: nil)) { source, _, _ in
            await requests.page(source.addon.name)
        }
        store.own = { [] }
        let catalog = AddonCatalog(type: "movie", id: "find", extra: [CatalogExtra(name: "search")])
        let addons = ["first", "late"].map { name in
            InstalledAddon(name: name, manifestURL: "https://\(name).invalid/manifest.json",
                           manifest: AddonManifest(id: name, name: name, types: ["movie"],
                                                   resources: [], catalogs: [catalog]), enabled: true)
        }
        store.search(query: "North", addons: addons)
        let id = store.sessionID
        for _ in 0..<200 {
            if !store.sections.isEmpty, await requests.counts.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        store.pauseRequests()
        XCTAssertEqual(store.displayItems.map(\.id), ["first"])
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.displayItems.map(\.id), ["first"])
        store.resumeRequests()
        store.resumeRequests()
        for _ in 0..<200 where store.isLoading { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(store.sessionID, id)
        XCTAssertEqual(store.displayItems.map(\.id), ["first", "late"])
        let counts = await requests.counts
        XCTAssertEqual(counts, ["first": 1, "late": 2])
        store.clear()
        store.resumeRequests()
        XCTAssertTrue(store.displayItems.isEmpty)
        XCTAssertNotEqual(store.sessionID, id)
    }
}
