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
    // A source button and its existing dwell compete for one warm per hover.
    var claimStream: (@MainActor () -> Bool)? = nil
}

enum PreheatDestination {
    case poster(MediaItem, diskOnly: Bool)
    case navigation(AppTab)
    case playback(PreheatPlayback)

    var streamIntent: PreheatPlayback? {
        guard case let .playback(intent) = self, case .stream = intent.action else { return nil }
        return intent
    }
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
    var isStreamButton: Bool { get }
    func appendPreheatTargets(to targets: inout [PreheatTarget])
    func preheatDestination(for id: String) -> PreheatDestination?
}

extension PreheatTargetSource {
    var isStreamButton: Bool { false }
}

@MainActor
final class PreheatCoordinator: ObservableObject {
    typealias Read = @MainActor (PreheatDestination, PreheatViewport) async -> Void
    typealias Playback = @MainActor (PreheatPlayback) async -> Void
    typealias Pointer = @MainActor (NSWindow) -> CGPoint?
    typealias SleepUntil = @MainActor (TimeInterval) async throws -> Void
    static let playbackThreshold: Float = 0.90
    static let dwellDelay: TimeInterval = 0.150
    static let timeoutDelay: TimeInterval = 0.750
    static let posterLimit: TimeInterval = 3

    private struct Registration {
        weak var source: (any PreheatTargetSource)?
        var range = 0..<0
    }

    private struct Dwell {
        weak var window: NSWindow?
        weak var source: (any PreheatTargetSource)?
        let id: String?
        let point: CGPoint
        let viewport: PreheatViewport
        let deadline: TimeInterval
    }

    private struct Warm {
        let id: String
        let destination: PreheatDestination
        let read: Task<Void, Never>
        let expiresAt: TimeInterval
        var startedAt: TimeInterval?
        var playback: Task<Void, Never>?

        func cancel() {
            read.cancel()
            playback?.cancel()
        }
    }

    private let read: Read?
    private let playback: Playback
    private let now: @MainActor () -> TimeInterval
    private let sleepUntil: SleepUntil
    private let pointer: Pointer
    private var sources: [Registration] = []
    private var targets: [PreheatTarget] = []
    private var predictor = PreheatPredictor()
    private var lastMove = -Double.infinity
    private var dwell: Dwell?
    private var dwellTask: Task<Void, Never>?
    private var active: Warm?
    private var accepted: Warm?
    private var timeout: Task<Void, Never>?
    private weak var owner: (any PreheatTargetSource)?
    weak var overlay: PreheatDebugOverlay?
    var streamsOnly = false {
        didSet { if streamsOnly != oldValue { reset() } }
    }
    var stats: PreheatStats { predictor.stats }
    var activeID: String? { active?.id }

    init(read: Read? = nil, playback: Playback? = nil,
         now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleepUntil: @escaping SleepUntil = { deadline in
             let delay = deadline - ProcessInfo.processInfo.systemUptime
             if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
         }, pointer: Pointer? = nil) {
        self.read = read
        self.playback = playback ?? Self.preparePlayback
        self.now = now
        self.sleepUntil = sleepUntil
        self.pointer = pointer ?? { window in
            guard window.isKeyWindow, window.attachedSheet == nil, !window.inLiveResize,
                  !ArtworkVisibility.shared.suspended, NSEvent.pressedMouseButtons == 0,
                  !NSEvent.modifierFlags.contains(.control) else { return nil }
            return window.mouseLocationOutsideOfEventStream
        }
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
        else if dwell?.source === source { cancelDwell() }
    }

    private func collect(in window: NSWindow) {
        targets.removeAll(keepingCapacity: true)
        for i in sources.indices {
            let start = targets.count
            if let source = sources[i].source, source.window === window, !streamsOnly || source.isStreamButton {
                source.appendPreheatTargets(to: &targets)
            }
            sources[i].range = start..<targets.count
        }
    }

    private typealias Hit = (target: PreheatTarget, source: any PreheatTargetSource)

    private func hit(at point: CGPoint) -> Hit? {
        guard let index = PreheatTarget.uniqueIndex(at: point, in: targets),
              let source = sources.first(where: { $0.range.contains(index) })?.source else { return nil }
        return (targets[index], source)
    }

    func move(to point: CGPoint, at time: TimeInterval, in window: NSWindow, viewport: PreheatViewport) {
        guard time.isFinite, point.x.isFinite, point.y.isFinite else { reset(); return }
        guard time > lastMove else { return }
        lastMove = time
        if predictor.isSuppressed(at: time) {
            // A moving Home shelf publishes no cells. Remember only the most
            // recent real move, then resolve live geometry after quiet + dwell.
            if !streamsOnly {
                scheduleDwell(at: point, after: predictor.quietUntil, in: window, viewport: viewport, hit: nil)
            }
            return
        }
        collect(in: window)
        let underPointer = hit(at: point)
        var holdingPoster: String?
        if let underPointer, owner === underPointer.source, active?.id == underPointer.target.id,
           case .poster? = active?.destination {
            holdingPoster = underPointer.target.id
        }
        let hadPrediction = predictor.prediction != nil
        let prediction = predictor.move(to: point, at: time, targets: targets, holdingPoster: holdingPoster)
        if !hadPrediction, holdingPoster == nil, let active, active.startedAt != nil,
           targets.contains(where: { $0.id == active.id }) {
            predictor.recordAbandonedRead()
        }
        guard let prediction, let index = targets.firstIndex(where: { $0.id == prediction.id }),
              let source = sources.first(where: { $0.range.contains(index) })?.source else {
            if holdingPoster != nil {
                overlay?.show(underPointer?.target.rect, stats: stats)
                return
            }
            cancelActive()
            if let underPointer, !underPointer.source.isStreamButton {
                scheduleDwell(at: point, after: time, in: window, viewport: viewport, hit: underPointer)
            } else { cancelDwell() }
            return
        }
        cancelDwell()
        let target = targets[index]
        // A trajectory aimed through a menu or an adjacent source must not
        // start a stream until the pointer reaches the actual play button.
        if source.isStreamButton, underPointer?.source !== source || underPointer?.target.id != target.id {
            if active?.id == target.id, active?.startedAt != nil { predictor.recordMiss(predictedID: target.id) }
            else { predictor.declinePrediction() }
            cancelActive()
            return
        }
        if owner !== source || active?.id != target.id {
            if owner !== source { cancelActive() }
            guard let destination = source.preheatDestination(for: target.id) else { reset(); return }
            consider(id: target.id, confidence: prediction.confidence, destination: destination, viewport: viewport)
            guard active?.id == target.id else { predictor.declinePrediction(); return }
            owner = source
        } else if let active, active.playback == nil, case .playback = active.destination {
            consider(id: target.id, confidence: prediction.confidence, destination: active.destination, viewport: viewport)
        }
        overlay?.show(target.rect, stats: stats)
    }

    /// AppKit stops delivering mouseMoved at rest. Coalesce a burst into one
    /// sleeper, then check the live pointer once. No fabricated model samples.
    private func scheduleDwell(at point: CGPoint, after time: TimeInterval, in window: NSWindow,
                               viewport: PreheatViewport, hit: Hit?) {
        dwell = Dwell(window: window, source: hit?.source, id: hit?.target.id, point: point,
                      viewport: viewport, deadline: time + Self.dwellDelay)
        guard dwellTask == nil else { return }
        dwellTask = Task { [weak self, sleepUntil] in
            while let deadline = self?.dwell?.deadline {
                do { try await sleepUntil(deadline) } catch { return }
                guard !Task.isCancelled, let self, let pending = self.dwell else { return }
                if pending.deadline > deadline { continue }
                self.dwell = nil
                self.dwellTask = nil
                self.settle(pending)
                return
            }
        }
    }

    private func cancelDwell() {
        dwellTask?.cancel()
        dwellTask = nil
        dwell = nil
    }

    private func settle(_ pending: Dwell) {
        let time = now()
        guard active == nil, time >= pending.deadline, !predictor.isSuppressed(at: time),
              let window = pending.window, let point = pointer(window),
              abs(point.x - pending.point.x) <= 2, abs(point.y - pending.point.y) <= 2 else { return }
        collect(in: window)
        guard let hit = hit(at: point), hit.target.rect.contains(pending.point),
              pending.id == nil || (pending.id == hit.target.id && pending.source === hit.source),
              case let .poster(item, _)? = hit.source.preheatDestination(for: hit.target.id) else { return }
        // Dwell confirms a poster, never Play or navigation. The ordinary
        // metadata reader can contact providers, so only use local artwork.
        owner = hit.source
        startRead(id: hit.target.id, destination: .poster(item, diskOnly: true), viewport: pending.viewport)
        overlay?.show(hit.target.rect, stats: stats)
    }

    /// Keep the gate here as well as in the trajectory model. A different
    /// target cannot inherit the prior target's hysteresis or playback intent.
    func consider(id: String, confidence: Float, destination: PreheatDestination, viewport: PreheatViewport) {
        guard confidence.isFinite, confidence >= PreheatPredictor.leave else { cancelActive(); return }
        if active?.id != id {
            cancelActive()
            if let intent = destination.streamIntent, case let .stream(row, source, _) = intent.action {
                guard confidence >= Self.playbackThreshold, intent.claimStream != nil, intent.scope.profile != nil,
                      source.id == intent.item.id, StreamButtonPreheat.allowsLink(row) else { return }
            } else if confidence < PreheatPredictor.enter { return }
            startRead(id: id, destination: destination, viewport: viewport)
        }
        guard confidence >= Self.playbackThreshold, active?.playback == nil, active?.destination.streamIntent == nil,
              case let .playback(intent)? = active?.destination else { return }
        active?.playback = Task(priority: .utility) { [playback] in
            guard !Task.isCancelled else { return }
            await playback(intent)
        }
    }

    private func startRead(id: String, destination: PreheatDestination, viewport: PreheatViewport) {
        let admitted = now()
        let deadline = admitted + Self.timeoutDelay
        let limit: TimeInterval
        if case .poster = destination { limit = admitted + Self.posterLimit }
        else { limit = deadline }
        let work = Task(priority: .utility) { [weak self, read, playback, now] in
            guard !Task.isCancelled, self?.active?.id == id else { return }
            let start = now()
            guard start < deadline else { return }
            if let intent = destination.streamIntent {
                // The picker already owns Details and its listing. Never
                // repeat either read or initiate a hash lookup for this tier.
                guard intent.claimStream?() == true else { self?.reset(); return }
                self?.active?.startedAt = now()
                await playback(intent)
                return
            }
            if let read {
                self?.active?.startedAt = start
                await read(destination, viewport)
            } else {
                await PreheatReader.prepare(destination, viewport: viewport) {
                    guard !Task.isCancelled, self?.active?.id == id else { return }
                    self?.active?.startedAt = now()
                }
            }
        }
        active = Warm(id: id, destination: destination, read: work, expiresAt: limit)
        timeout = Task { [weak self, sleepUntil] in
            do { try await sleepUntil(deadline) } catch { return }
            guard !Task.isCancelled, self?.active?.id == id else { return }
            // One bounded extension for a still-visible poster under the
            // pointer. No restart, polling, or longer playback speculation.
            if limit > deadline, self?.active?.startedAt != nil, self?.stillOnPoster(id: id) == true {
                do { try await sleepUntil(limit) } catch { return }
                guard !Task.isCancelled else { return }
            }
            guard let self, self.active?.id == id else { return }
            if self.active?.startedAt != nil {
                if self.predictor.prediction?.id == id { self.predictor.recordMiss(predictedID: id) }
                else { self.predictor.recordAbandonedRead() }
            }
            self.reset()
        }
    }

    private func stillOnPoster(id: String) -> Bool {
        guard let window = owner?.window, let point = pointer(window) else { return false }
        collect(in: window)
        guard let hit = hit(at: point), hit.source === owner, hit.target.id == id,
              case .poster? = hit.source.preheatDestination(for: id) else { return false }
        return true
    }

    func click(at point: CGPoint, time: TimeInterval, in window: NSWindow) {
        let awaitingDwell = dwell != nil && !predictor.isSuppressed(at: time)
        cancelDwell()
        collect(in: window)
        let clicked = hit(at: point)
        var matchedReadAt: TimeInterval?
        if let clicked, let active, owner === clicked.source, active.id == clicked.target.id,
           let start = active.startedAt, start < time, time < active.expiresAt {
            matchedReadAt = start
        }
        predictor.recordClick(on: clicked?.target, time: time, matchedReadAt: matchedReadAt,
                              attempted: active != nil, awaitingDwell: awaitingDwell)
        if matchedReadAt != nil, active?.destination.streamIntent == nil {
            // Let the real view join the in-flight cache read on mouse-up.
            accepted?.cancel()
            accepted = active
            active = nil
        }
        cancelActive()
    }

    func scroll(at time: TimeInterval, resting: (point: CGPoint, window: NSWindow, viewport: PreheatViewport)? = nil) {
        guard time.isFinite else { reset(); return }
        cancelDwell()
        predictor.scroll(at: time)
        lastMove = max(time, lastMove)
        cancelActive()
        // A wheel can finish without a single subsequent mouseMoved. Only a
        // verified terminal wheel event supplies a fresh position, never a
        // gesture or a pointer remembered from before the scroll.
        if let resting, !streamsOnly, time == lastMove {
            scheduleDwell(at: resting.point, after: predictor.quietUntil, in: resting.window,
                          viewport: resting.viewport, hit: nil)
        }
    }

    func reset(endingSession: Bool = false) {
        cancelDwell()
        lastMove = -.infinity
        predictor.reset()
        if endingSession {
            accepted?.cancel()
            accepted = nil
            predictor = PreheatPredictor()
            overlay?.acceptedWarmups = 0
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
            guard QuickStart.isLinkStream(row), TorrentSource.identity(row) == nil,
                  !RejectedPlaybackSources.shared.excludes(row, scope: intent.scope) else { return }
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
    static func prepare(_ destination: PreheatDestination, viewport: PreheatViewport, started: () -> Void) async {
        guard !Task.isCancelled, !SnapshotHarness.isActive, !ArtworkVisibility.shared.suspended,
              let profile = Settings.shared.activeProfileID else { return }
        switch destination {
        case let .navigation(tab):
            await navigation(tab, viewport: viewport, started: started)
        case let .poster(item, true):
            // A missing local asset can be a cache miss, but an empty list of
            // URLs is not even a read attempt and cannot earn a pointer hit.
            await artwork(item, viewport: viewport, diskOnly: true, started: started)
        case let .poster(item, false):
            started()
            await details(item, viewport: viewport, profile: profile)
        case let .playback(intent):
            guard intent.scope == .current else { return }
            started()
            await details(intent.item, viewport: viewport, profile: profile)
        }
    }

    private static func details(_ item: MediaItem, viewport: PreheatViewport, profile: UUID) async {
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

    private static func artwork(_ item: MediaItem, viewport: PreheatViewport, diskOnly: Bool,
                                started: () -> Void = {}) async {
        guard !Task.isCancelled else { return }
        let series = item.type == .series || item.type == .tv
        let layout = DetailLayout(viewport: viewport.size, series: series, reservePanel: false,
                                  desktopScale: viewport.desktopScale)
        let height = viewport.desktopScale == nil ? layout.heroHeight + 60 : max(viewport.size.height, layout.heroHeight)
        let backdrop = CGSize(width: min(1920, max(1280, viewport.size.width)), height: height)
        let logoSize = viewport.desktopScale.map { CGSize(width: 560 * $0, height: 120 * $0) }
            ?? CGSize(width: min(440, layout.copyWidth) * 1.4, height: series ? 78 : 118)
        let logo = DetailArtworkChoice.url(AppearanceStore.shared.settings.titleDisplay.artwork(item.logo))
        let background = DetailArtworkChoice.url(item.background)
        let image = background ?? (diskOnly ? DetailArtworkChoice.url(item.poster) : nil)
        guard image != nil || logo != nil else { return }
        started()
        let demand = ArtworkDemand()
        await withTaskGroup(of: Void.self) { group in
            for (url, size) in [(image, background == nil ? HomeShelfArtwork.size : backdrop), (logo, logoSize)] {
                guard let url else { continue }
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

    private static func navigation(_ tab: AppTab, viewport: PreheatViewport, started: () -> Void) async {
        let settings = Settings.shared
        switch tab {
        case .search:
            started()
            await loadTitleIndex()
        case .library:
            let urls = LibraryStore.shared.items.prefix(4).compactMap { DetailArtworkChoice.url($0.poster) }
            guard !urls.isEmpty else { return }
            started()
            await ImagePipeline.shared.prefetch(urls: urls, targetSize: HomeShelfArtwork.size, scale: viewport.scale)
        case .home:
            let available = HomeCatalogSection.sections(from: settings)
            guard let first = settings.home.ordered(available, heroOnly: false).first,
                  let client = first.addon.makeClient(), !Task.isCancelled else { return }
            started()
            _ = try? await client.catalog(type: first.catalog.type, id: first.requestCatalogID)
        case .movies, .series:
            let options = DiscoverStore.buildSources(settings.addons.filter(\.enabled))
            guard let initial = DiscoverStore.initialSource(options, initialType: tab == .movies ? "movie" : "series",
                    preferred: DiscoverStore.loadPreferredCatalogKey(), current: nil),
                  !initial.genreRequired, let client = AddonClient(urlString: initial.manifestURL),
                  !Task.isCancelled else { return }
            started()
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
