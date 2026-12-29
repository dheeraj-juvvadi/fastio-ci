import AppKit
import CoreGraphics
import Observation
import SwiftUI
import XCTest
@testable import Fastio

/// No provider, playback, live pointer or ordered window is needed. The
/// injected image reads deliberately finish in the opposite order to input.
@MainActor
final class HomeMotionStabilityTests: XCTestCase {
    @MainActor private final class ChangeCount {
        var value = 0
    }

    func testManualSelectionUsesOneShortEaseOutForBothPresentations() async {
        let manual = HomeHeroTransition(automatic: false, reduceMotion: false)
        let automatic = HomeHeroTransition(automatic: true, reduceMotion: false)
        XCTAssertEqual(manual, .manual)
        XCTAssertEqual(automatic, .automatic)
        for desktop in [false, true] {
            XCTAssertEqual(manual.duration(desktop: desktop), 0.18, accuracy: 0.001)
            XCTAssertEqual(manual.animation(desktop: desktop), Animation.easeOut(duration: 0.18))
            XCTAssertGreaterThan(automatic.duration(desktop: desktop), manual.duration(desktop: desktop))
            XCTAssertEqual(automatic.duration(desktop: desktop), desktop ? 0.4 : 0.5, accuracy: 0.001)
        }
    }

    func testReducedMotionKeepsNavigationAndDisablesAllCarouselMovement() async {
        for automatic in [false, true] {
            let transition = HomeHeroTransition(automatic: automatic, reduceMotion: true)
            XCTAssertEqual(transition, .immediate)
            for desktop in [false, true] {
                XCTAssertNil(transition.animation(desktop: desktop))
                XCTAssertEqual(transition.duration(desktop: desktop), 0)
            }
        }
        XCTAssertEqual(NuvioDesktopHero.nextIndex(index: 7, count: 8, width: 1200,
                                                 translation: -210, velocity: 0, rtl: false), 0)
        XCTAssertEqual(NuvioDesktopHero.nextIndex(index: 0, count: 8, width: 1200,
                                                 translation: -5, velocity: -350, rtl: true), 7)
        XCTAssertNil(NuvioDesktopHero.nextIndex(index: 0, count: 1, width: 1200,
                                               translation: -500, velocity: -350, rtl: false))
    }

    private let size = CGSize(width: 8, height: 6)

    private func image() throws -> CGImageBox {
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                              bitsPerComponent: 8, bytesPerRow: Int(size.width) * 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return CGImageBox(try XCTUnwrap(context.makeImage()))
    }

    private func job(_ name: String, diskOnly: Bool = false) throws -> HomeHeroArtwork.Job {
        let url = URL(fileURLWithPath: "/fixtures/\(name).png")
        let request = try XCTUnwrap(DirectArtworkRequest(url, revision: ArtworkVisibility.shared.profileRevision,
                                                         diskOnly: diskOnly))
        return .init(request: request, mode: .normal)
    }

    func testOnlyNewestDecodedFrameCanReplaceTheVisibleArtwork() async throws {
        let artwork = HomeHeroArtwork()
        let first = try job("first"), slow = try job("slow"), latest = try job("latest")
        let original = try image(), stale = try image(), winner = try image()
        await artwork.load(first, size: size, scale: 1, read: { _, _, _ in original })
        var callbacks = [URL]()
        await artwork.load(slow, size: size, scale: 1, didLoad: { url, _ in callbacks.append(url) }, read: { _, _, _ in
            XCTAssertTrue(artwork.visible(for: slow.request)?.image === original.image)
            await artwork.load(latest, size: self.size, scale: 1, didLoad: { url, _ in callbacks.append(url) },
                               read: { _, _, _ in winner })
            return stale
        })
        XCTAssertEqual(callbacks, [latest.request.url])
        XCTAssertTrue(artwork.visible(for: latest.request)?.image === winner.image)
        XCTAssertEqual(artwork.visible(for: latest.request)?.job, latest)
    }

    func testReversalToPaintedTitleInvalidatesSlowReadWithoutReloading() async throws {
        let artwork = HomeHeroArtwork()
        let a = try job("a"), b = try job("b")
        let original = try image(), late = try image()
        await artwork.load(a, size: size, scale: 1, read: { _, _, _ in original })
        await artwork.load(b, size: size, scale: 1, read: { _, _, _ in
            await artwork.load(a, size: self.size, scale: 1, read: { _, _, _ in
                XCTFail("Already painted artwork was requested again")
                return nil
            })
            return late
        })
        XCTAssertTrue(artwork.visible(for: a.request)?.image === original.image)
        XCTAssertEqual(artwork.visible(for: a.request)?.job, a)
    }

    func testDecodeMissRetainsCurrentPictureButReleaseAndProfileBoundariesDoNot() async throws {
        let artwork = HomeHeroArtwork()
        let original = try image(), a = try job("a"), b = try job("b")
        await artwork.load(a, size: size, scale: 1, read: { _, _, _ in original })
        var unavailable: URL?
        await artwork.load(b, size: size, scale: 1, didLoad: { url, success in
            XCTAssertFalse(success)
            unavailable = url
        }, read: { _, _, _ in nil })
        XCTAssertEqual(unavailable, b.request.url)
        XCTAssertTrue(artwork.visible(for: b.request)?.image === original.image)
        XCTAssertNil(artwork.visible(for: nil))
        XCTAssertNil(artwork.visible(for: DirectArtworkRequest(a.request.url, revision: a.request.revision &+ 1)))
        XCTAssertNil(artwork.visible(for: try job("a", diskOnly: true).request))
        await artwork.load(b, size: size, scale: 1, read: { _, _, _ in
            artwork.release()
            return original
        })
        XCTAssertNil(artwork.visible(for: b.request))
    }

    func testEmptyBackdropFallsBackToTheSameTitlesPoster() async {
        let item = MediaItem(id: "offline", type: .series, name: "Fixture", poster: "file:///poster.png", background: "  ")
        let entry = HomeHeroEntry(item: item, catalogName: "", rank: nil)
        XCTAssertEqual(entry.artworkURL?.lastPathComponent, "poster.png")
    }

    func testCancellingDecodeDoesNotPublishEvenIfTheReadReturnsPixels() async throws {
        let artwork = HomeHeroArtwork()
        let a = try job("a"), b = try job("b")
        let original = try image(), cancelled = try image()
        await artwork.load(a, size: size, scale: 1, read: { _, _, _ in original })
        let load = Task { @MainActor in
            await artwork.load(b, size: self.size, scale: 1, didLoad: { _, _ in
                XCTFail("Cancelled work published a load callback")
            }, read: { _, _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return cancelled
            })
        }
        await load.value
        XCTAssertTrue(load.isCancelled)
        XCTAssertTrue(artwork.visible(for: b.request)?.image === original.image)
    }

    private func scroller() -> NSScrollView {
        _ = NSApplication.shared
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        scroll.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 1800, height: 200))
        return scroll
    }

    func testWheelImmediatelyCancelsEveryRevealOnOnlyItsOwnPage() async throws {
        let activity = HomeScrollActivity(), other = HomeScrollActivity()
        let page = scroller(), shelf = scroller(), separate = scroller()
        let vertical = HomeScrollReveal(), horizontal = HomeScrollReveal(), independent = HomeScrollReveal()
        defer { activity.reset(); other.reset() }
        vertical.move(page, to: CGPoint(x: 500, y: 0), activity: activity, duration: 0.22)
        horizontal.move(shelf, to: CGPoint(x: 700, y: 0), activity: activity, duration: 0.24)
        independent.move(separate, to: CGPoint(x: 900, y: 0), activity: other, duration: 0.22)
        XCTAssertTrue(vertical.isRunning && horizontal.isRunning && independent.isRunning)
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: -3, wheel2: 0, wheel3: 0))
        activity.scrollWheel(try XCTUnwrap(NSEvent(cgEvent: wheel)))
        XCTAssertFalse(vertical.isRunning)
        XCTAssertFalse(horizontal.isRunning)
        XCTAssertTrue(independent.isRunning)
        XCTAssertTrue(activity.moving)
        XCTAssertFalse(activity.acceptsHover(inside: true))
        activity.reset()
        XCTAssertFalse(activity.moving)
        XCTAssertTrue(other.moving)
    }

    func testWheelBurstSettlesWithoutAnAppKitEndNotification() async throws {
        let activity = HomeScrollActivity()
        defer { activity.reset() }
        for _ in 0..<120 { activity.directInput() }
        XCTAssertTrue(activity.moving)
        let stop = ContinuousClock.now + .seconds(2)
        while activity.moving, ContinuousClock.now < stop {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(activity.moving)
        XCTAssertTrue(activity.acceptsHover(inside: true))
    }

    func testTrackpadAndDragCancelRevealsWithoutAnIntermediateIdlePhase() async {
        for phase: ScrollPhase in [.interacting, .decelerating] {
            let activity = HomeScrollActivity(), scroll = scroller()
            let reveal = HomeScrollReveal()
            reveal.move(scroll, to: CGPoint(x: 400, y: 0), activity: activity, duration: 0.22)
            XCTAssertTrue(activity.moving)
            let changes = ChangeCount()
            withObservationTracking {
                _ = activity.moving
            } onChange: {
                MainActor.assumeIsolated { changes.value += 1 }
            }
            reveal.move(scroll, to: CGPoint(x: 800, y: 0), activity: activity, duration: 0.22)
            activity.update(phase, source: scroll)
            XCTAssertFalse(reveal.isRunning)
            XCTAssertTrue(activity.moving)
            XCTAssertEqual(changes.value, 0)
            activity.update(.idle, source: scroll)
            XCTAssertFalse(activity.moving)
            XCTAssertEqual(changes.value, 1)
        }
    }

    func testPageLiveScrollCancelsItsOwnAnimatedReveal() async {
        _ = NSApplication.shared
        let activity = HomeScrollActivity()
        let page = HomePageScroll(frame: CGRect(x: 0, y: 0, width: 650, height: 400))
        page.install(activity)
        defer { page.detach() }
        page.layoutSubtreeIfNeeded()
        page.documentChanged(CGSize(width: page.contentSize.width, height: 2200))
        let marker = HomeViewport.Marker()
        activity.viewport.place(marker, id: "last", rect: CGRect(x: 0, y: 1900, width: 650, height: 250),
                                threshold: 0, lead: 0, changed: nil)
        page.reveal("last", animated: true)
        XCTAssertTrue(activity.moving)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: page)
        XCTAssertTrue(activity.moving)
        page.contentView.scroll(to: CGPoint(x: 0, y: 120))
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: page)
        XCTAssertFalse(activity.moving)
        XCTAssertEqual(page.contentView.bounds.minY, 120, accuracy: 1)
        page.reveal("home-top", animated: false)
        XCTAssertEqual(page.contentView.bounds.minY, 0, accuracy: 1)
        XCTAssertFalse(activity.moving)
    }

    func testOverlappingScrollOwnersSuppressHoverAndBothKindsOfBannerRequests() async {
        let activity = HomeScrollActivity()
        let page = NSObject(), shelf = NSObject()
        func permitsTrailer(explicit: Bool, reduced: Bool = false) -> Bool {
            HomeBannerTrailer.shouldRequest(active: true, visible: true, movieActive: false,
                explicit: explicit, automatic: !explicit, reduceMotion: reduced, scrolling: activity.moving)
        }
        activity.update(.tracking, source: page)
        XCTAssertTrue(activity.acceptsHover(inside: true))
        XCTAssertTrue(permitsTrailer(explicit: false))
        activity.update(.interacting, source: page)
        activity.update(.animating, source: shelf)
        for phase: ScrollPhase in [.interacting, .decelerating, .idle] {
            activity.update(phase, source: page)
            XCTAssertFalse(activity.acceptsHover(inside: true))
            XCTAssertFalse(permitsTrailer(explicit: true))
            XCTAssertFalse(permitsTrailer(explicit: false))
        }
        activity.update(.idle, source: shelf)
        XCTAssertTrue(activity.acceptsHover(inside: true))
        XCTAssertFalse(permitsTrailer(explicit: false, reduced: true))
        XCTAssertTrue(permitsTrailer(explicit: true, reduced: true))
    }

    func testSettleResamplesOnlyTheRegionCurrentlyUnderThePointer() async {
        let activity = HomeScrollActivity()
        let first = HomeHoverRegion(), second = HomeHoverRegion()
        first.frame = CGRect(x: 20, y: 30, width: 140, height: 215)
        second.frame = first.frame.offsetBy(dx: 0, dy: 270)
        activity.register(first)
        activity.register(second)
        activity.refreshHover(at: CGPoint(x: 55, y: 100))
        XCTAssertTrue(first.inside)
        XCTAssertFalse(second.inside)
        activity.update(.interacting)
        activity.refreshHover(at: CGPoint(x: 55, y: 370))
        XCTAssertFalse(first.inside || second.inside)
        activity.update(.idle)
        activity.refreshHover(at: CGPoint(x: 55, y: 370))
        XCTAssertFalse(first.inside)
        XCTAssertTrue(second.inside)
        activity.refreshHover(at: CGPoint(x: 55, y: 260))
        XCTAssertFalse(first.inside || second.inside)
        activity.refreshHover(at: nil)
        XCTAssertFalse(first.inside || second.inside)
    }

    func testSettledHitTestingUsesTheLiveHorizontalOffsetAndExcludesGaps() async {
        for metrics in [NuvioPosterMetrics.legacy, NuvioPosterMetrics(style: .init(), scale: 1.125)] {
            let padding: CGFloat = 24
            let viewport = CGRect(x: metrics.step * 4, y: 0, width: 780, height: metrics.laneHeight)
            func hit(_ x: CGFloat, _ y: CGFloat) -> Int? {
                metrics.hitIndex(at: CGPoint(x: x, y: y), viewport: viewport, padding: padding, count: 6)
            }
            XCTAssertEqual(hit(padding + 10, metrics.top + 10), 4)
            XCTAssertEqual(hit(padding + metrics.step + 10, metrics.top + metrics.size.height), 5)
            XCTAssertNil(hit(padding + metrics.size.width + metrics.spacing / 2, metrics.top + 10))
            XCTAssertNil(hit(padding + 10, metrics.top - 1))
            XCTAssertNil(hit(padding + 10, metrics.top + metrics.cellHeight))
            XCTAssertNil(hit(padding + 2 * metrics.step + 1, metrics.top + 10))
            XCTAssertNil(hit(-1, metrics.top + 10))
            XCTAssertNil(hit(.nan, metrics.top + 10))
        }
    }

    func testUpwardReversalsPreserveWarmShelvesAndRetireOutsideTheOuterBand() async {
        let viewport = HomeViewport()
        let row = HomeViewport.Marker(), art = HomeViewport.Marker()
        let frame = CGRect(x: 0, y: 2200, width: 1080, height: 280)
        var rowEvents = [Bool](), artEvents = [Bool]()
        let lane = HomeShelfWindow.row, image = HomeShelfWindow.artwork
        XCTAssertLessThan(image.outer, lane.lead)
        viewport.place(row, id: "row", rect: frame, threshold: 0, lead: lane.lead, retention: lane.retention) {
            rowEvents.append($0)
        }
        viewport.place(art, id: "row", rect: frame, threshold: 0, lead: image.lead, retention: image.retention) {
            artEvents.append($0)
        }
        func move(_ y: CGFloat) { viewport.move(to: CGRect(x: 0, y: y, width: 1080, height: 800)) }
        move(4000)
        move(frame.maxY + 860)
        move(frame.maxY + 460)
        for _ in 0..<120 {
            move(frame.maxY + 550)
            move(frame.maxY + 459)
        }
        XCTAssertEqual(rowEvents, [false, true])
        XCTAssertEqual(artEvents, [false, true])
        move(frame.maxY + 760)
        XCTAssertEqual(artEvents, [false, true])
        move(frame.maxY + 761)
        XCTAssertEqual(artEvents, [false, true, false])
        move(frame.maxY + 1150)
        XCTAssertEqual(rowEvents, [false, true])
        move(frame.maxY + 1151)
        XCTAssertEqual(rowEvents, [false, true, false])
        move(0)
        move(940)
        move(640)
        XCTAssertEqual(artEvents, [false, true, false, true])
        move(639)
        XCTAssertEqual(artEvents, [false, true, false, true, false])
    }

    func testLongCatalogBoundsImageWorkEvenOnLargeJumpsAndRapidReversals() async {
        let viewport = HomeViewport()
        let pitch: CGFloat = 328, height: CGFloat = 300, visibleHeight: CGFloat = 840
        var rows = Set<Int>(), images = Set<Int>()
        let lane = HomeShelfWindow.row, art = HomeShelfWindow.artwork
        for index in 0..<160 {
            let frame = CGRect(x: 0, y: CGFloat(index) * pitch, width: 1200, height: height)
            viewport.place(.init(), id: String(index), rect: frame, threshold: 0, lead: lane.lead,
                           retention: lane.retention) { near in
                if near { rows.insert(index) } else { rows.remove(index) }
            }
            viewport.place(.init(), id: String(index), rect: frame, threshold: 0, lead: art.lead,
                           retention: art.retention) { near in
                if near { images.insert(index) } else { images.remove(index) }
            }
        }
        func maximum(_ window: HomeShelfWindow) -> Int {
            1 + Int((visibleHeight + height + 2 * window.outer) / pitch)
        }
        for index in stride(from: 150, through: 3, by: -3) {
            for delta: CGFloat in [0, -425, 126, -990, -110, -822] {
                let top = max(0, CGFloat(index) * pitch + delta)
                viewport.move(to: CGRect(x: 0, y: top, width: 1200, height: visibleHeight))
                XCTAssertLessThanOrEqual(rows.count, maximum(lane))
                XCTAssertLessThanOrEqual(images.count, maximum(art))
                XCTAssertTrue(images.isSubset(of: rows))
                let middle = Int((top + visibleHeight / 2) / pitch)
                XCTAssertTrue(images.contains(middle))
            }
        }
        viewport.move(to: CGRect(x: 0, y: 0, width: 1200, height: visibleHeight))
        XCTAssertTrue(images.contains(0))
        XCTAssertFalse(rows.contains(150))
    }

    func testNativeStripWaitsForProximityAndReusesTheSameTileLayersOnReturn() async throws {
        _ = NSApplication.shared
        let rect = CGRect(x: -30_000, y: -30_000, width: 610, height: 320)
        let window = SnapshotWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.ignoresMouseEvents = true
        let scroll = NSScrollView(frame: CGRect(origin: .zero, size: rect.size))
        scroll.wantsLayer = true
        scroll.contentView.wantsLayer = true
        let metrics = NuvioPosterMetrics.legacy
        let items = (0..<40).map { MediaItem(id: "offline-\($0)", type: .movie, name: "Poster \($0)") }
        let strip = HomeShelfArtwork.Strip(frame: CGRect(x: 0, y: 0, width: metrics.step * CGFloat(items.count),
                                                       height: metrics.cellHeight))
        strip.setPageProximity(false)
        scroll.documentView = strip
        window.contentView = scroll
        defer { strip.disconnect(); window.contentView = nil; window.close() }
        scroll.layoutSubtreeIfNeeded()
        var ranges = [Range<Int>]()
        strip.changedRange = { ranges.append($0) }
        let effects = HomeShelfArtwork.Effects()
        func model(revision: UInt64?) -> HomeShelfArtwork {
            HomeShelfArtwork(items: items, revision: revision, scale: 1, reduceMotion: true,
                             diskOnly: true, effects: effects, onAnimated: {})
        }
        strip.update(model(revision: 0))
        XCTAssertTrue(strip.range.isEmpty)
        strip.setPageProximity(true)
        let first = try XCTUnwrap(strip.layer?.sublayers?.first)
        XCTAssertTrue(strip.range.contains(0))
        XCTAssertLessThan(strip.range.count, items.count)
        for _ in 0..<20 {
            strip.setPageProximity(false)
            strip.setPageProximity(true)
        }
        XCTAssertTrue(strip.layer?.sublayers?.first === first)
        XCTAssertEqual(ranges, [strip.range])
        strip.setPageProximity(false)
        strip.update(model(revision: nil))
        XCTAssertTrue(strip.range.isEmpty)
        XCTAssertNil(first.superlayer)
    }
}
