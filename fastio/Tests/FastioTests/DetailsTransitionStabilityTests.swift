import AppKit
import SwiftUI
import XCTest
@testable import Fastio

/// No real navigation, addon requests, playback, network images or timers.
@MainActor
final class DetailsTransitionStabilityTests: XCTestCase {
    private let title = MediaItem(id: "fixture-series", type: .series, name: "Fixture")
    private let episode = Video(id: "fixture-series:3:7", title: "Arrival", season: 3, episode: 7)
    private let profile = UUID()

    private func target(_ video: Video?) -> DetailSourceTarget {
        DetailSourceTarget(item: title, video: video, profile: profile)
    }

    private func row(_ number: Int, provider: String, quality: String = "1080p") -> ScoredStream {
        var hints = BehaviorHints()
        hints.filename = "Arrival.\(quality).HEVC.\(number).mkv"
        hints.videoSize = 4_000_000_000
        hints.cached = true
        let stream = Stream(url: "https://example.invalid/fixture/\(number)", name: quality,
                            title: "Arrival", description: "HEVC", behaviorHints: hints)
        return ScoredStream(stream: stream, addonName: provider, addonLogo: nil, sourceOrder: number)
    }

    func testReversingRepeatedlyRejectsEveryStaleCompletionAndPlayCommand() throws {
        let page = DetailSourcePresentation()
        let panel = DetailSourcePanel(video: episode, explicit: true, startOver: false)
        let origin = DetailFocus.episode(episode.id)
        var superseded = [DetailSourcePresentation.Move]()
        var visits = [DetailSourceVisit]()
        for _ in 0..<32 {
            let opening = try XCTUnwrap(page.open(panel, target: target(episode), focus: origin, animated: true))
            XCTAssertEqual(opening.destination, 1)
            XCTAssertTrue(page.isOpen)
            XCTAssertNil(page.open(panel, target: target(episode), focus: nil, animated: true))
            let visit = try XCTUnwrap(page.visit)
            XCTAssertFalse(visit.acceptsPlayback)
            let closing = try XCTUnwrap(page.close(animated: true))
            XCTAssertEqual(closing.destination, 0)
            XCTAssertNil(page.panel)
            XCTAssertEqual(page.retained, panel, "Only the exiting presentation remains mounted")
            XCTAssertNil(page.close(animated: true))
            XCTAssertFalse(visit.active)
            XCTAssertFalse(page.finish(opening))
            superseded += [opening, closing]
            visits.append(visit)
        }
        let last = try XCTUnwrap(page.open(panel, target: target(episode), focus: nil, animated: true))
        for move in superseded.reversed() { XCTAssertFalse(page.finish(move)) }
        XCTAssertEqual(page.moving, last)
        XCTAssertTrue(page.finish(last))
        XCTAssertFalse(page.finish(last))
        XCTAssertEqual(page.panel, panel)
        XCTAssertEqual(page.returnFocus, origin)
        XCTAssertTrue(page.visit?.acceptsPlayback == true)
        for visit in visits {
            visit.enablePlayback()
            XCTAssertFalse(visit.acceptsPlayback)
        }
        let finalVisit = try XCTUnwrap(page.visit)
        let exit = try XCTUnwrap(page.close(animated: true))
        XCTAssertFalse(finalVisit.acceptsPlayback, "Back must revoke playback before the closing frame")
        XCTAssertTrue(page.finish(exit))
        XCTAssertNil(page.retained)
        XCTAssertNil(page.visit)
        XCTAssertNil(page.moving)
        XCTAssertEqual(page.takeReturnFocus(), origin)
        XCTAssertNil(page.takeReturnFocus())
    }

    func testKeyboardBackAndReducedMotionBypassAnInFlightOpen() throws {
        XCTAssertTrue(DetailSourcePresentation.shouldAnimate(reduced: false, keyboard: false, snapshot: false))
        for (reduced, keyboard, snapshot) in [(false, true, false), (true, false, false), (false, false, true)] {
            let animated = DetailSourcePresentation.shouldAnimate(reduced: reduced, keyboard: keyboard, snapshot: snapshot)
            XCTAssertFalse(animated)
            let page = DetailSourcePresentation()
            let panel = DetailSourcePanel(video: episode, explicit: true)
            let open = try XCTUnwrap(page.open(panel, target: target(episode), focus: .sources, animated: true))
            let exit = try XCTUnwrap(page.close(animated: animated))
            XCTAssertFalse(exit.animated)
            XCTAssertTrue(page.finish(exit))
            XCTAssertFalse(page.finish(open))
            XCTAssertFalse(page.isOpen)
            XCTAssertNil(page.retained)
            XCTAssertEqual(page.takeReturnFocus(), .sources)
        }
    }

    func testExplicitChoiceAndStaleCallbacksCannotLaunchOrReopenSources() throws {
        let page = DetailSourcePresentation()
        let manual = DetailSourcePanel(video: episode, explicit: true)
        let pending = page.beginResume()
        let open = try XCTUnwrap(page.open(manual, target: target(episode), focus: .sources, animated: false))
        let visit = try XCTUnwrap(page.visit)
        XCTAssertFalse(page.consumeResumeFallback(pending))
        XCTAssertFalse(visit.permitsPlayback(for: target(episode), automatic: false))
        XCTAssertTrue(page.finish(open))
        XCTAssertTrue(visit.permitsPlayback(for: target(episode), automatic: false))
        XCTAssertFalse(visit.permitsPlayback(for: target(episode), automatic: true))
        let different = Video(id: episode.id, season: 3, episode: 8)
        XCTAssertFalse(visit.permitsPlayback(for: target(different), automatic: false))
        XCTAssertFalse(visit.permitsPlayback(for: DetailSourceTarget(item: title, video: episode, profile: UUID()),
                                             automatic: false))
        let closing = try XCTUnwrap(page.close(animated: true))
        XCTAssertFalse(visit.permitsPlayback(for: target(episode), automatic: false))
        let auto = DetailSourcePanel(video: episode, explicit: false)
        let reopened = try XCTUnwrap(page.open(auto, target: target(episode), focus: .play, animated: true))
        XCTAssertFalse(page.finish(closing))
        XCTAssertTrue(page.finish(reopened))
        XCTAssertTrue(try XCTUnwrap(page.visit).permitsPlayback(for: target(episode), automatic: true))
        XCTAssertFalse(visit.permitsPlayback(for: target(episode), automatic: false))

        let first = page.beginResume()
        let second = page.beginResume()
        XCTAssertFalse(page.consumeResumeFallback(first))
        XCTAssertTrue(page.consumeResumeFallback(second))
        XCTAssertFalse(page.consumeResumeFallback(second))
        let obsolete = page.beginResume()
        _ = page.close(animated: false)
        XCTAssertFalse(page.consumeResumeFallback(obsolete))
    }

    func testEscapeDuringPointerCloseSnapsToDetailsAndRetiresOnlyOnce() throws {
        let page = DetailSourcePresentation()
        let panel = DetailSourcePanel(video: episode, explicit: true)
        let opening = try XCTUnwrap(page.open(panel, target: target(episode), focus: .barSources, animated: true))
        page.finish(opening)
        let pointerClose = try XCTUnwrap(page.close(animated: true))
        let escape = try XCTUnwrap(page.close(animated: false))
        XCTAssertFalse(escape.animated)
        XCTAssertTrue(page.finish(escape))
        XCTAssertFalse(page.finish(pointerClose))
        XCTAssertNil(page.retained)
        XCTAssertNil(page.close(animated: false))
        XCTAssertEqual(page.takeReturnFocus(), .barSources)
    }

    func testMetadataResolvingAPromptDoesNotRestartMotionOrReopenAfterBack() throws {
        let page = DetailSourcePresentation()
        let prompt = DetailSourcePanel(video: nil, explicit: true, followsTitle: true)
        let start = try XCTUnwrap(page.open(prompt, target: target(nil), focus: .sources, animated: true))
        let old = try XCTUnwrap(page.visit)
        let resolved = DetailSourcePanel(video: episode, explicit: true, followsTitle: true)
        XCTAssertNil(page.open(resolved, target: target(episode), focus: .play, animated: true))
        XCTAssertEqual(page.moving, start)
        XCTAssertFalse(old.active)
        XCTAssertEqual(page.returnFocus, .sources)
        XCTAssertEqual(page.panel?.video, episode)
        XCTAssertFalse(try XCTUnwrap(page.visit).acceptsPlayback)
        XCTAssertTrue(page.finish(start))
        let close = try XCTUnwrap(page.close(animated: false))
        XCTAssertNil(page.panel)
        XCTAssertTrue(page.finish(close))
        XCTAssertFalse(page.finish(start))
        XCTAssertNil(page.retained)
    }

    func testEveryPoseIsReversibleAndKeepsOnlyOneTitleMark() {
        let steps = (0...40).map { CGFloat($0) / 40 }
        let forwards = steps.map { DetailSourcePose(progress: $0, desktop: true, docked: false) }
        let backwards = steps.reversed().map { DetailSourcePose(progress: $0, desktop: true, docked: false) }
        XCTAssertEqual(forwards, Array(backwards.reversed()))
        for pose in forwards {
            XCTAssertEqual(pose.copyOpacity * pose.markOpacity, 0)
            XCTAssertEqual(pose.panelOpacity, Double(pose.progress))
            XCTAssertEqual(pose.shade, Double(pose.progress) * 0.6, accuracy: 0.0001)
            XCTAssertEqual(pose.translation(width: 800), 48 * (1 - pose.progress), accuracy: 0.0001)
        }
        let docked = DetailSourcePose(progress: 0.25, desktop: false, docked: true)
        XCTAssertEqual(docked.copyOpacity, 1)
        XCTAssertEqual(docked.translation(width: 496), 372)
        XCTAssertEqual(docked.shade, 0)
        XCTAssertEqual(DetailSourcePose(progress: -0.5, desktop: true, docked: false).progress, 0)
        XCTAssertEqual(DetailSourcePose(progress: 1.5, desktop: true, docked: false).progress, 1)
    }

    func testExactOffsetSurvivesRelayoutAndLateFocusScroll() {
        let scroll = DetailScrollMemory()
        let original: CGFloat = 1234.375
        XCTAssertNil(scroll.record(original, maximum: 2400, userInitiated: true))
        scroll.hold()
        XCTAssertEqual(scroll.record(12, maximum: 2400, userInitiated: false), original)
        scroll.hold()
        XCTAssertNil(scroll.record(0, maximum: 0, userInitiated: false))
        XCTAssertEqual(scroll.restore(), original)
        XCTAssertEqual(scroll.record(0, maximum: 500, userInitiated: false), 500)
        XCTAssertNil(scroll.record(500, maximum: 500, userInitiated: false))
        XCTAssertEqual(scroll.record(500, maximum: 2400, userInitiated: false), original)
        XCTAssertNil(scroll.record(original, maximum: 2400, userInitiated: false))
        XCTAssertEqual(scroll.offset, original)
        XCTAssertNil(scroll.record(.nan, maximum: 2400, userInitiated: true))
        XCTAssertEqual(scroll.offset, original)
        scroll.hold()
        XCTAssertEqual(scroll.restore(), original)
        XCTAssertNil(scroll.record(96.5, maximum: 2400, userInitiated: true))
        XCTAssertEqual(scroll.offset, 96.5)
    }

    func testReturningToEpisodeRestoresSourceFiltersScrollAndFocusButNeverPlayback() throws {
        let page = DetailSourcePresentation()
        let a = target(episode)
        let panel = DetailSourcePanel(video: episode, explicit: true)
        let source = row(1, provider: "Second")
        let enter = try XCTUnwrap(page.open(panel, target: a, focus: .episodePlay(episode.id), animated: false))
        XCTAssertTrue(page.finish(enter))
        let visit = try XCTUnwrap(page.visit)
        let bookmark = visit.bookmark
        bookmark.provider = source.providerID
        bookmark.resolution = "1080p"
        bookmark.showsSearch = true
        bookmark.search = "  arrival  "
        bookmark.showAll = true
        bookmark.focus = .stream(source.id)
        XCTAssertNil(bookmark.scroll.record(417.25, maximum: 900, userInitiated: true))
        let exit = try XCTUnwrap(page.close(animated: false))
        XCTAssertTrue(page.finish(exit))
        XCTAssertEqual(page.selectedVideo, episode)
        XCTAssertEqual(page.takeReturnFocus(), .episodePlay(episode.id))
        page.selectSeason(3)
        XCTAssertEqual(page.selectedVideo?.episode, 7)

        let reopen = try XCTUnwrap(page.open(panel, target: a, focus: .timeline(episode.id), animated: true))
        let current = try XCTUnwrap(page.visit)
        XCTAssertFalse(visit.active)
        XCTAssertFalse(current.acceptsPlayback)
        XCTAssertTrue(current.bookmark === bookmark)
        XCTAssertEqual(current.bookmark.scroll.restore(), 417.25)
        let query = current.bookmark.applyFilters(to: DetailSourceQuery(target: a, version: 1,
            selection: .init(), displaySelection: .init(), groupByProvider: true))
        XCTAssertTrue(query.showAll)
        XCTAssertEqual(query.search, "  arrival  ")
        XCTAssertEqual(query.provider, source.providerID)
        XCTAssertEqual(query.resolution, "1080p")
        let partial = DetailSourceProjection([row(0, provider: "First")], query: query)
        XCTAssertNil(bookmark.restoredFocus(in: partial, settled: false, desktop: true))
        let rows = DetailSourceProjection([row(0, provider: "First"), source,
                                           row(2, provider: "Second", quality: "720p")], query: query)
        XCTAssertEqual(rows.visibleIDs, [source.id])
        XCTAssertEqual(bookmark.restoredFocus(in: rows, settled: true, desktop: true), .stream(source.id))
        XCTAssertTrue(page.finish(reopen))
        XCTAssertEqual(page.returnFocus, .timeline(episode.id))
        XCTAssertFalse(visit.acceptsPlayback)
        page.selectSeason(4)
        XCTAssertNil(page.selectedVideo)
    }

    func testEpisodeFilterAndHorizontalOffsetBelongToTheSelectedSeason() throws {
        let page = DetailSourcePresentation()
        page.selectSeason(3)
        page.episodeFilter = DetailEpisodeFilter(query: "Arrival", showsSearch: true, showsWatched: true)
        let rail = page.episodeScroll
        XCTAssertNil(rail.record(740.5, maximum: 2000, userInitiated: true))
        rail.hold()
        let panel = DetailSourcePanel(video: episode, explicit: true)
        let move = try XCTUnwrap(page.open(panel, target: target(episode), focus: .episode(episode.id), animated: true))
        page.selectSeason(3)
        let close = try XCTUnwrap(page.close(animated: false))
        XCTAssertTrue(page.finish(close))
        XCTAssertFalse(page.finish(move))
        XCTAssertEqual(page.selectedSeason, 3)
        XCTAssertEqual(page.selectedVideo?.id, episode.id)
        XCTAssertEqual(page.episodeFilter.query, "Arrival")
        XCTAssertTrue(page.episodeFilter.showsSearch)
        XCTAssertTrue(page.episodeFilter.showsWatched)
        XCTAssertTrue(page.episodeScroll === rail)
        XCTAssertEqual(rail.restore(remounted: true), 740.5)
        XCTAssertEqual(rail.record(0, maximum: 2200, userInitiated: false), 740.5)
        page.selectSeason(4)
        XCTAssertTrue(page.episodeFilter.query.isEmpty)
        XCTAssertFalse(page.episodeFilter.showsWatched)
        XCTAssertNil(page.selectedVideo)
        XCTAssertEqual(page.episodeScroll.offset, 0)
    }

    func testFilterAndFocusIsolationIncludesSeasonEpisodeTitleAndProfile() throws {
        let page = DetailSourcePresentation()
        let panel = DetailSourcePanel(video: episode, explicit: true)
        let enter = try XCTUnwrap(page.open(panel, target: target(episode), focus: .sources, animated: false))
        page.finish(enter)
        let original = try XCTUnwrap(page.visit?.bookmark)
        original.provider = "Only this episode"
        original.search = "Local query"
        original.focus = .search
        original.showsSearch = true
        XCTAssertEqual(original.restoredFocus(in: .init(), settled: false, desktop: true), .search)
        for changed in [
            target(Video(id: episode.id, season: 3, episode: 8)),
            target(Video(id: episode.id, season: 2, episode: 7)),
            DetailSourceTarget(item: title, video: episode, profile: UUID()),
            DetailSourceTarget(item: MediaItem(id: "other", type: .series, name: "Other"), video: episode, profile: profile)
        ] {
            XCTAssertNil(page.open(panel, target: changed, focus: nil, animated: true))
            let isolated = try XCTUnwrap(page.visit?.bookmark)
            XCTAssertFalse(isolated === original)
            XCTAssertNil(isolated.provider)
            XCTAssertTrue(isolated.search.isEmpty)
            XCTAssertNil(isolated.focus)
        }
        original.focus = .stream("no-longer-available")
        XCTAssertEqual(original.restoredFocus(in: .init(), settled: true, desktop: true), .provider(nil))
        XCTAssertNil(original.restoredFocus(in: .init(), settled: true, desktop: false))
        original.focus = .resolution("1080p")
        XCTAssertEqual(original.restoredFocus(in: .init(), settled: true, desktop: false), .resolution("1080p"))
    }

    func testLateImageStaysStagedAndOldTitleVanishesBeforeTheNewTaskStarts() throws {
        let url = URL(fileURLWithPath: "/fixture/shared-backdrop.jpg")
        let request = try XCTUnwrap(DirectArtworkRequest(url, revision: 1))
        let first = DetailArtworkBuffer.Job(key: DetailArtworkKey(title, profile: profile), request: request, mode: .normal)
        let other = MediaItem(id: "second-title", type: .series, name: "Second")
        let second = DetailArtworkBuffer.Job(key: DetailArtworkKey(other, profile: profile), request: request, mode: .normal)
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let old = DetailArtworkBuffer.Frame(job: first, image: image, sample: .init(tint: nil, blurred: nil), wide: true)
        var buffer = DetailArtworkBuffer()
        buffer.begin(first)
        buffer.stage(old)
        XCTAssertNil(buffer.publish(first, moving: true))
        XCTAssertNil(buffer.visible(for: first))
        XCTAssertNotNil(buffer.publish(first, moving: false))
        XCTAssertTrue(buffer.visible(for: first)?.image === image)
        XCTAssertNil(buffer.visible(for: second))
        XCTAssertNil(buffer.visible(for: nil))
        let revised = DetailArtworkBuffer.Job(key: first.key,
            request: try XCTUnwrap(DirectArtworkRequest(url, revision: 2)), mode: .normal)
        XCTAssertNil(buffer.visible(for: revised))
        buffer.begin(second)
        buffer.stage(old)
        XCTAssertNil(buffer.staged)
        XCTAssertNil(buffer.publish(first, moving: false))
        XCTAssertNil(buffer.visible(for: second))
        buffer.stage(.init(job: second, image: image, sample: .init(tint: nil, blurred: nil), wide: true))
        buffer.begin(nil)
        XCTAssertNil(buffer.publish(second, moving: false))
        XCTAssertNil(buffer.visible(for: second))
    }

    func testNeverUpscalesAnOfflineThumbnailOrPortraitToFillTheBackdrop() {
        let viewport = CGSize(width: 1440, height: 900)
        for size in [CGSize(width: 320, height: 180), CGSize(width: 640, height: 360),
                     CGSize(width: 500, height: 750), CGSize(width: 1000, height: 200)] {
            XCTAssertFalse(DetailArtworkSizing.canFill(size, viewport: viewport))
            let fit = DetailArtworkSizing.fitted(size, viewport: viewport, scale: 2)
            XCTAssertLessThanOrEqual(fit.width, size.width / 2)
            XCTAssertLessThanOrEqual(fit.height, size.height / 2)
            XCTAssertEqual(fit.width / fit.height, size.width / size.height, accuracy: 0.0001)
        }
        XCTAssertTrue(DetailArtworkSizing.canFill(CGSize(width: 1920, height: 1080), viewport: viewport))
        XCTAssertEqual(DetailArtworkSizing.fitted(.zero, viewport: viewport, scale: 1), .zero)
    }

    func testSourceGeometryIsIndependentOfLoadedMetadataAndCollapseIsBounded() {
        let size = CGSize(width: 1440, height: 900)
        let layout = NuvioSourceLayout(viewport: size, scale: 1)
        XCTAssertFalse(layout.compact)
        XCTAssertEqual(layout.results.minX, size.width * 0.4, accuracy: 0.001)
        XCTAssertEqual(layout.results.maxX, size.width - 12)
        XCTAssertEqual(layout.results.maxY, size.height - 12)
        let narrow = NuvioSourceLayout(viewport: CGSize(width: 390, height: 680), scale: 1)
        XCTAssertTrue(narrow.compact)
        XCTAssertEqual(narrow.results.width, 366)
        XCTAssertEqual(narrow.results.minX, 12)
        XCTAssertGreaterThanOrEqual(narrow.results.minY, 80)
    }

    func testLateTitleMetadataDoesNotMoveTheHeroActions() {
        _ = NSApplication.shared
        let stub = MediaItem(id: "offline-title", type: .series, name: "Fixture")
        var complete = stub
        complete.name = "A much longer title which wraps at this width"
        complete.genres = ["Documentary", "Drama"]
        complete.description = String(repeating: "A lengthy description with several wrapped lines. ", count: 10)
        complete.runtime = "48 min"
        complete.year = 2026
        let loading = NuvioDetailHero(item: stub, scale: 1, availableWidth: 480,
            seasons: 0, certification: nil, settings: .nuvioDefaults, loading: true) {
                Color.clear.frame(height: 56)
            }
        let loaded = NuvioDetailHero(item: complete, scale: 1, availableWidth: 480,
            seasons: 3, certification: "PG", settings: .nuvioDefaults, loading: false) {
                Color.clear.frame(height: 56)
            }
        let initial = measured(loading.frame(width: 480)).height
        XCTAssertGreaterThan(initial, 120)
        XCTAssertEqual(measured(loaded.frame(width: 480)).height, initial, accuracy: 0.01)
    }

    func testRealNuvioCardHooksFollowProfileBadgePlacementAndLogoPreference() {
        _ = NSApplication.shared
        let source = row(0, provider: "Offline fixture")
        let content = NuvioSourceCardContent(scored: source, scale: 1)
        XCTAssertEqual(content.attribution.scored, source)
        XCTAssertEqual(content.topBadges.scored, source)
        XCTAssertEqual(content.bottomBadges.scored, source)
        XCTAssertEqual(content.topBadges.placement, .top)
        XCTAssertEqual(content.bottomBadges.placement, .bottom)
        XCTAssertEqual(content.descriptionText, "Arrival\nHEVC")

        let store = PlaybackStore.shared
        let saved = store.settings
        defer { store.replace(saved) }
        var settings = saved
        var display = NuvioStreamDisplay()
        display.groups = []
        display.showSizeBadges = true
        display.showAddonLogo = false
        display.placement = .top
        settings.desktopOptions.streamDisplay = display
        store.replace(settings)
        let top = measured(content.topBadges)
        let hidden = measured(content.bottomBadges)
        let nameOnly = measured(content.attribution)
        XCTAssertGreaterThan(top.height, hidden.height)

        display.placement = .bottom
        display.showAddonLogo = true
        settings.desktopOptions.streamDisplay = display
        store.replace(settings)
        XCTAssertEqual(measured(content.topBadges).height, hidden.height)
        XCTAssertEqual(measured(content.bottomBadges).height, top.height)
        XCTAssertGreaterThan(measured(content.attribution).width, nameOnly.width)

        display.showSizeBadges = false
        settings.desktopOptions.streamDisplay = display
        store.replace(settings)
        XCTAssertEqual(measured(content.topBadges).height, hidden.height)
        XCTAssertEqual(measured(content.bottomBadges).height, hidden.height)
        display.groups = [.codec]
        settings.desktopOptions.streamDisplay = display
        store.replace(settings)
        XCTAssertGreaterThan(measured(content.bottomBadges).height, hidden.height)
    }

    private func measured(_ view: some View) -> CGSize {
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            view
            Color.clear.frame(width: 1, height: 1)
        }.fixedSize())
        return host.fittingSize
    }
}
