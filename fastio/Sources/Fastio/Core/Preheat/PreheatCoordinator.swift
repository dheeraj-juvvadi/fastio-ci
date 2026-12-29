import AppKit
import Combine
import SwiftUI

/// A poster is always read-only, even when it also has a Play context menu.
/// Only an explicit playback control can supply this separate, scoped intent.
struct PreheatPlayback {
    enum Action {
        case play
        case resume
        case stream(Stream, source: PlayerBridge.PlaybackSource, startFromBeginning: Bool)
    }
    let item: MediaItem
    let action: Action
    let scope: PlaybackSourceAttempt.Scope
}

enum PreheatDestination {
    case poster(MediaItem, diskOnly: Bool)
    case navigation(AppTab)
    case playback(PreheatPlayback)
}

struct PreheatViewport {
    var size: CGSize
    var scale: CGFloat
    var desktopScale: CGFloat?
}

/// A shelf is a single weak registration. It can project its live clipped
/// cells without an extra view, observer or gesture recognizer on each poster.
@MainActor
protocol PreheatTargetSource: AnyObject {
    var window: NSWindow? { get }
    func appendPreheatTargets(to targets: inout [PreheatTarget])
    func preheatDestination(for id: String) -> PreheatDestination?
}

@MainActor
final class PreheatCoordinator: ObservableObject {
    typealias Read = @MainActor (PreheatDestination, PreheatViewport) async -> Void
    typealias Playback = @MainActor (PreheatPlayback) async -> Void
    static let playbackThreshold: Float = 0.90

    private struct Registration {
        weak var source: (any PreheatTargetSource)?
        var range = 0..<0
    }

    private struct Warm {
        let id: String
        let destination: PreheatDestination
        let read: Task<Void, Never>
        var playback: Task<Void, Never>?

        func cancel() {
            read.cancel()
            playback?.cancel()
        }
    }

    private let read: Read
    private let playback: Playback
    private var sources: [Registration] = []
    private var targets: [PreheatTarget] = []
    private var predictor = PreheatPredictor()
    private var active: Warm?
    private var accepted: Warm?
    private var timeout: Task<Void, Never>?
    private weak var owner: (any PreheatTargetSource)?
    weak var overlay: PreheatDebugOverlay?
    var stats: PreheatStats { predictor.stats }
    var activeID: String? { active?.id }

    init(read: Read? = nil, playback: Playback? = nil) {
        self.read = read ?? PreheatReader.prepare
        self.playback = playback ?? Self.preparePlayback
    }

    func preheatTarget(_ source: any PreheatTargetSource) {
        sources.removeAll { $0.source == nil }
        guard !sources.contains(where: { $0.source === source }) else { return }
        sources.append(Registration(source: source))
    }

    func remove(_ source: any PreheatTargetSource) {
        sources.removeAll { $0.source == nil || $0.source === source }
        invalidate(source)
    }

    func invalidate(_ source: any PreheatTargetSource) {
        if owner === source { reset() }
    }

    private func collect(in window: NSWindow) {
        targets.removeAll(keepingCapacity: true)
        for i in sources.indices {
            let start = targets.count
            if let source = sources[i].source, source.window === window {
                source.appendPreheatTargets(to: &targets)
            }
            sources[i].range = start..<targets.count
        }
    }

    func move(to point: CGPoint, at time: TimeInterval, in window: NSWindow, viewport: PreheatViewport) {
        guard !predictor.isSuppressed(at: time) else { return }
        collect(in: window)
        let prediction = predictor.move(to: point, at: time, targets: targets)
        guard let prediction, let index = targets.firstIndex(where: { $0.id == prediction.id }),
              let source = sources.first(where: { $0.range.contains(index) })?.source else {
            cancelActive()
            return
        }
        let target = targets[index]
        if owner !== source || active?.id != target.id {
            guard let destination = source.preheatDestination(for: target.id) else { reset(); return }
            consider(id: target.id, confidence: prediction.confidence, destination: destination, viewport: viewport)
            owner = source
        } else if let active, active.playback == nil, case .playback = active.destination {
            consider(id: target.id, confidence: prediction.confidence, destination: active.destination, viewport: viewport)
        }
        overlay?.show(target.rect, stats: stats)
    }

    /// Keep the gate here as well as in the trajectory model. A different
    /// target cannot inherit the prior target's hysteresis or playback intent.
    func consider(id: String, confidence: Float, destination: PreheatDestination, viewport: PreheatViewport) {
        guard confidence.isFinite, confidence >= PreheatPredictor.leave else { cancelActive(); return }
        if active?.id != id {
            cancelActive()
            guard confidence >= PreheatPredictor.enter else { return }
            let work = Task(priority: .utility) { [read] in
                guard !Task.isCancelled else { return }
                await read(destination, viewport)
            }
            active = Warm(id: id, destination: destination, read: work)
            // AppKit doesn't send mouse moves while stationary. Never leave a
            // prediction, or its feedback, parked over a target indefinitely.
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                guard let self, self.active?.id == id else { return }
                self.predictor.recordMiss(predictedID: id)
                self.reset()
            }
        }
        guard confidence >= Self.playbackThreshold, active?.playback == nil,
              case let .playback(intent)? = active?.destination else { return }
        active?.playback = Task(priority: .utility) { [playback] in
            guard !Task.isCancelled else { return }
            await playback(intent)
        }
    }

    func click(at point: CGPoint, time: TimeInterval, in window: NSWindow) {
        collect(in: window)
        let hit = active.map { warm in
            targets.contains { $0.id == warm.id && $0.rect.contains(point) }
        } ?? false
        predictor.recordClick(at: point, targets: targets, time: time)
        if hit {
            // Let the real view join the in-flight cache read on mouse-up.
            accepted?.cancel()
            accepted = active
            active = nil
        }
        cancelActive()
    }

    func scroll(at time: TimeInterval) {
        predictor.scroll(at: time)
        cancelActive()
    }

    func reset(endingSession: Bool = false) {
        predictor.reset()
        if endingSession {
            accepted?.cancel()
            accepted = nil
            predictor = PreheatPredictor()
        }
        cancelActive()
    }

    private func cancelActive() {
        timeout?.cancel()
        timeout = nil
        active?.cancel()
        active = nil
        owner = nil
        overlay?.show(nil, stats: stats)
    }

    /// PlaybackWarmer owns daemon admission, source exclusions, link identity
    /// and the shared SpeculativeResolver mint budget. Never mint here or
    /// cancel a global resolver flight another consumer may already own.
    private static func preparePlayback(_ intent: PreheatPlayback) async {
        guard !Task.isCancelled, !SnapshotHarness.isActive, !ArtworkVisibility.shared.suspended,
              intent.scope.profile != nil, intent.scope == .current,
              !PlayerBridge.shared.isRunning, !Settings.shared.playback.externalPlayerEnabled else { return }
        let item = intent.item
        let stream: Stream
        let source: PlayerBridge.PlaybackSource
        let startOver: Bool
        switch intent.action {
        case .play, .resume:
            guard let cached = await ResumePlaybackCoordinator.cachedSource(for: item) else { return }
            (stream, source) = cached
            startOver = false
        case let .stream(row, context, fromBeginning):
            stream = row
            source = context
            startOver = fromBeginning
        }
        guard !Task.isCancelled, intent.scope == .current, !PlayerBridge.shared.isRunning,
              !Settings.shared.playback.externalPlayerEnabled, source.id == item.id,
              stream.availability.canStartAutomatically else { return }
        PlaybackWarmer.shared.warm(stream: stream, source: source, itemID: item.id, mediaType: item.type,
                                   season: source.season, episode: source.episode, startFromBeginning: startOver)
    }
}

/// This layer has no player, resolver or debrid client. In particular, never
/// run StreamsLoader.load here. Its completion can publish episode automation,
/// run arbitrary plugin code and update user-visible availability diagnostics.
@MainActor
private enum PreheatReader {
    static func prepare(_ destination: PreheatDestination, viewport: PreheatViewport) async {
        guard !Task.isCancelled, !SnapshotHarness.isActive, !ArtworkVisibility.shared.suspended,
              let profile = Settings.shared.activeProfileID else { return }
        switch destination {
        case let .navigation(tab):
            await navigation(tab, viewport: viewport)
        case let .poster(item, diskOnly):
            await details(item, diskOnly: diskOnly, viewport: viewport, profile: profile)
        case let .playback(intent):
            guard intent.scope == .current else { return }
            await details(intent.item, diskOnly: false, viewport: viewport, profile: profile)
        }
    }

    private static func details(_ item: MediaItem, diskOnly: Bool, viewport: PreheatViewport, profile: UUID) async {
        // Recommendations must never turn a local artwork read into a request.
        if diskOnly {
            await artwork(item, viewport: viewport, diskOnly: true)
            return
        }
        async let images: Void = artwork(item, viewport: viewport, diskOnly: false)
        async let listings: Void = cachedStreams(item)
        let metadata = MetaDetailLoader(item: item)
        await metadata.load(settings: Settings.shared)
        guard !Task.isCancelled, Settings.shared.activeProfileID == profile else { return }
        if item.background == nil || item.logo == nil {
            var extra = metadata.item
            if item.background != nil { extra.background = nil }
            if item.logo != nil { extra.logo = nil }
            await artwork(extra, viewport: viewport, diskOnly: false)
        }
        _ = await (images, listings)
    }

    private static func artwork(_ item: MediaItem, viewport: PreheatViewport, diskOnly: Bool) async {
        guard !Task.isCancelled else { return }
        let series = item.type == .series || item.type == .tv
        let layout = DetailLayout(viewport: viewport.size, series: series, reservePanel: false,
                                  desktopScale: viewport.desktopScale)
        let height = viewport.desktopScale == nil ? layout.heroHeight + 60 : max(viewport.size.height, layout.heroHeight)
        let backdrop = CGSize(width: min(1920, max(1280, viewport.size.width)), height: height)
        let logoSize = viewport.desktopScale.map { CGSize(width: 560 * $0, height: 120 * $0) }
            ?? CGSize(width: min(440, layout.copyWidth) * 1.4, height: series ? 78 : 118)
        let logo = AppearanceStore.shared.settings.titleDisplay.artwork(item.logo)
        let demand = ArtworkDemand()
        await withTaskGroup(of: Void.self) { group in
            for (raw, size) in [(item.background, backdrop), (logo, logoSize)] {
                guard let url = DetailArtworkChoice.url(raw) else { continue }
                group.addTask(priority: .utility) {
                    guard !Task.isCancelled else { return }
                    if diskOnly {
                        _ = await ImagePipeline.shared.diskArtwork(for: url, targetSize: size, scale: viewport.scale)
                    } else {
                        _ = await ImagePipeline.shared.imageBox(for: url, targetSize: size, scale: viewport.scale,
                                                               demand: demand)
                    }
                }
            }
        }
    }

    /// Use the same enabled-addon selection and bounded fan-out as Details.
    /// Only read fresh cached movie listings. A series poster doesn't identify
    /// an episode. Don't guess one or ask an addon to generate a signed link.
    private static func cachedStreams(_ item: MediaItem) async {
        guard item.type == .movie, !Task.isCancelled else { return }
        let settings = Settings.shared
        let excluded = settings.streamSelection.excludedAddonIDs
        let addons = DetailAddonCapability.candidates(settings: settings, resource: "stream", type: "movie", id: item.id)
            .filter { !excluded.contains($0.id) }
        await StreamsLoader.discover(addons: addons, servers: nil, fetchAddon: { addon in
            let client = addon.makeClient()
            let listing = await client?.cachedMovieStreams(id: item.id)
            return StreamsLoader.FetchResult(addonID: addon.id, name: addon.name, logo: addon.manifest?.logo,
                addonBase: client?.baseURL.absoluteString, streams: listing?.streams ?? [], failed: false)
        }, receive: { _ in !Task.isCancelled })
    }

    private static func navigation(_ tab: AppTab, viewport: PreheatViewport) async {
        let settings = Settings.shared
        switch tab {
        case .search:
            await loadTitleIndex()
        case .library:
            let urls = LibraryStore.shared.items.prefix(4).compactMap { DetailArtworkChoice.url($0.poster) }
            await ImagePipeline.shared.prefetch(urls: urls, targetSize: HomeShelfArtwork.size, scale: viewport.scale)
        case .home:
            let available = HomeCatalogSection.sections(from: settings)
            guard let first = settings.home.ordered(available, heroOnly: false).first,
                  let client = first.addon.makeClient(), !Task.isCancelled else { return }
            _ = try? await client.catalog(type: first.catalog.type, id: first.requestCatalogID)
        case .movies, .series:
            let options = DiscoverStore.buildSources(settings.addons.filter(\.enabled))
            guard let initial = DiscoverStore.initialSource(options, initialType: tab == .movies ? "movie" : "series",
                    preferred: DiscoverStore.loadPreferredCatalogKey(), current: nil),
                  !initial.genreRequired, let client = AddonClient(urlString: initial.manifestURL),
                  !Task.isCancelled else { return }
            _ = try? await client.catalog(type: initial.type, id: initial.catalogID)
        default:
            // No safe or useful read-ahead for utility screens.
            break
        }
    }

    nonisolated private static func loadTitleIndex() async {
        if !Task.isCancelled { TitleIndex.shared.load() }
    }
}
