import AVFoundation
import AppKit
import Combine
import CoreFoundation
import Observation
import QuartzCore
import SwiftUI

struct LiveTVScreen: View {
    var isSelected = true
    @ObservedObject private var settings = Settings.shared
    var body: some View {
        if let id = settings.activeProfileID {
            ProfileLiveTV(profile: id, active: isSelected).id(id)
        } else { Text("Choose a profile to open Live TV.") }
    }
}

/// AVPlayer owns the live HLS timeline. Live channels must never enter the
/// finite-file cache or write movie resume/scrobble history.
@MainActor final class LiveChannelPlayer: ObservableObject {
    private struct Playback {
        let player: AVPlayer
        let channel: IPTVChannel
        var ready = false
        var failed = false
    }

    @Published private var playback: Playback?
    var player: AVPlayer? { playback?.player }
    var channel: IPTVChannel? { playback?.channel }
    var failed: Bool { playback?.failed ?? false }
    var ready: Bool { playback?.ready ?? false }
    /// The channel watched before the current one, for "Previous".
    private(set) var previous: IPTVChannel?

    private var observation: NSKeyValueObservation?
    private var failureObserver: AnyCancellable?
    private var otherPlayback: AnyCancellable?
    private var registered = false

    func tune(_ channel: IPTVChannel) {
        let leaving = playback?.channel
        releasePlayer()
        if let leaving, leaving.id != channel.id { previous = leaving }
        let item = AVPlayerItem(url: channel.url)
        let player = AVPlayer(playerItem: item)
        playback = Playback(player: player, channel: channel)
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            if item.status != .unknown {
                // A late KVO delivery must not keep a retired HLS item
                // alive until the main actor drains its callbacks.
                Task { @MainActor [weak self, weak item] in
                    if let item { self?.itemStatusChanged(item) }
                }
            }
        }
        failureObserver = NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .sink { [weak self, weak item] _ in
                Task { @MainActor [weak self, weak item] in
                    if let item { self?.markFailed(item) }
                }
            }
        if !registered {
            registered = true
            ForYouHost.shared.livePlayback(self, active: true)
        }
        player.play()
    }

    /// Shows `channel` as playing with an empty player: no network, no
    /// playback registration. SnapshotHarness and tests only.
    func showPreview(_ channel: IPTVChannel, previous: IPTVChannel? = nil) {
        stop()
        self.previous = previous
        playback = Playback(player: AVPlayer(), channel: channel, ready: true)
    }

    func stop(retiringPlayer: Bool = false) {
        previous = nil
        guard playback != nil else { return }
        releasePlayer(retiringPlayer: retiringPlayer)
        playback = nil
        if registered {
            registered = false
            ForYouHost.shared.livePlayback(self, active: false)
        }
    }

    /// A refresh may remove a channel or rotate its stream URL while
    /// retaining the same favourite ID. Never retune a retired address.
    func reconcile(with index: IPTVChannelIndex) {
        guard let current = playback else { previous = nil; return }
        guard let channel = index.channel(id: current.channel.id), channel.url == current.channel.url else {
            stop(retiringPlayer: true)
            return
        }
        let prior = previous.flatMap { index.channel(id: $0.id) }
        guard channel != current.channel || prior != previous else { return }
        previous = prior
        playback = Playback(player: current.player, channel: channel, ready: current.ready, failed: current.failed)
    }

    func observeOtherPlayback(_ activity: Published<PlaybackState>.Publisher) {
        guard otherPlayback == nil else { return }
        // Keep removeDuplicates history across SwiftUI body evaluations.
        otherPlayback = activity.map(\.isActive).removeDuplicates().sink { [weak self] active in
            if active { self?.stop(retiringPlayer: true) }
        }
    }

    func stopObservingOtherPlayback() { otherPlayback = nil }

    private func markFailed(_ item: AVPlayerItem) {
        guard var current = playback, current.player.currentItem === item, !current.failed else { return }
        current.failed = true
        current.ready = false
        playback = current
    }

    private func itemStatusChanged(_ item: AVPlayerItem) {
        guard var current = playback, current.player.currentItem === item, !current.failed else { return }
        if item.status == .failed { markFailed(item); return }
        guard item.status == .readyToPlay, !current.ready else { return }
        current.ready = true
        playback = current
    }

    private func releasePlayer(retiringPlayer: Bool = false) {
        failureObserver = nil
        observation?.invalidate()
        observation = nil
        guard let player else { return }
        player.pause()
        if retiringPlayer {
            // A page exit or playback handoff retires this player for good.
            // Pause and unregister observers synchronously, then drain the
            // old item off the UI thread. Direct retunes still detach inline.
            DispatchQueue.global(qos: .userInitiated).async {
                player.replaceCurrentItem(with: nil)
            }
        } else {
            player.replaceCurrentItem(with: nil)
        }
    }
}

@MainActor @Observable final class LiveTVFilters {
    struct Request: Equatable {
        let lineup: UUID
        let group: String
        let query: String
        let favorites: Set<String>?

        var needsFiltering: Bool { !query.isEmpty || favorites != nil }
    }

    struct Result {
        let request: Request
        /// Row positions into the lineup; releasing them is O(1).
        let channels: IPTVChannelRows
    }

    var group = "" { didSet { if group != oldValue { invalidate() } } }
    var query = "" { didSet { if query != oldValue { invalidate() } } }
    var favorites = false { didSet { if favorites != oldValue { invalidate() } } }
    private(set) var result: Result?
    @ObservationIgnored private var pending: Request?

    /// A result owns the lineup through its row positions. Release it as
    /// soon as an edit invalidates it, even when the next view needs no scan.
    func invalidate() {
        pending = nil
        if result != nil { result = nil }
    }

    func filter(_ request: Request, in index: IPTVChannelIndex) async {
        guard !Task.isCancelled, request.lineup == index.id, request.query == query,
              request.group == group, (request.favorites != nil) == favorites else { return }
        if result?.request == request { return }
        // A refresh can replace the index without changing source or query.
        invalidate()
        guard request.needsFiltering else { return }
        pending = request
        guard let matches = try? await index.matches(group: request.group, query: request.query, favorites: request.favorites),
              !Task.isCancelled, pending == request else { return }
        pending = nil
        result = Result(request: request, channels: matches)
    }
}

/// One minute-aligned clock per Live TV session. Only the guide grid, the
/// ruler, the now line and the fact panel read it; the page body does not.
@MainActor @Observable final class LiveTVGuideClock {
    private(set) var date: Date
    @ObservationIgnored let isFixed: Bool
    private let isSuspended: @MainActor () -> Bool

    init(fixed: Date? = nil, isSuspended: @escaping @MainActor () -> Bool = { ArtworkVisibility.shared.suspended }) {
        date = fixed ?? Date()
        isFixed = fixed != nil
        self.isSuspended = isSuspended
    }

    /// A visible, non-key window still needs a moving guide. Only suspend
    /// the clock, leaving playback and the mounted scroll position intact.
    func activeInterval(hasGuide: Bool, cadence: TimeInterval) -> TimeInterval? {
        guard hasGuide, cadence.isFinite, cadence > 0, !isFixed, !isSuspended() else { return nil }
        return cadence
    }

    func run(interval: TimeInterval) async {
        await run(interval: interval) { _ in }
    }

    func run(interval: TimeInterval, tick: @MainActor (Date) async -> Void) async {
        guard !Task.isCancelled, interval.isFinite, interval > 0, !isFixed, !isSuspended() else { return }
        let start = Date()
        if (start.timeIntervalSinceReferenceDate / interval).rounded(.down)
            != (date.timeIntervalSinceReferenceDate / interval).rounded(.down) { date = start }
        await tick(start)
        while !Task.isCancelled && !isSuspended() {
            let elapsed = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: interval)
            do { try await Task.sleep(for: .seconds(interval - elapsed)) }
            catch { return }
            guard !Task.isCancelled, !isSuspended() else { return }
            date = Date()
            await tick(date)
        }
    }
}

struct LiveTVRenderProbe {
    let evaluated: (Int) -> Void
    let refreshed: () -> Void
    var guideInterval: TimeInterval = 60
}

struct ProfileLiveTV: View {
    /// Keep the lineup and filter choices when switching tabs.
    /// Only the mounted content observes the store and player.
    @MainActor private final class Session: ObservableObject {
        private let makeContent: @MainActor () -> Content
        lazy var content = makeContent()

        struct Content {
            let store: IPTVStore
            let playback: LiveChannelPlayer
            let filters: LiveTVFilters
            let clock: LiveTVGuideClock
        }

        init(makeContent: @escaping @MainActor () -> Content) {
            self.makeContent = makeContent
        }
    }

    @StateObject private var session: Session
    let active: Bool
    var playbackActivity: Published<PlaybackState>.Publisher?
    var probe: LiveTVRenderProbe?

    init(profile: UUID, active: Bool, store: IPTVStore? = nil, playback: LiveChannelPlayer? = nil,
         filters: LiveTVFilters? = nil, clock: LiveTVGuideClock? = nil) {
        self.active = active
        _session = StateObject(wrappedValue: Session {
            Session.Content(store: store ?? IPTVStore(profile: profile),
                            playback: playback ?? LiveChannelPlayer(), filters: filters ?? LiveTVFilters(),
                            clock: clock ?? LiveTVGuideClock())
        })
    }

    var body: some View {
        if active {
            let content = session.content
            VisibleLiveTV(store: content.store, playback: content.playback, filters: content.filters,
                          clock: content.clock, playbackActivity: playbackActivity, probe: probe)
                .transition(.identity)
        }
    }
}

// MARK: - Page

private enum LiveTVStage: Int, CaseIterable, Comparable {
    // Each stage mounts one more small view type on its own run-loop turn,
    // so first-mount type and AppKit setup never lands in a single turn.
    // The render probe reports these raw values.
    case canvas = -1, title, metadata, header, archiveStatus, controls, search
    case editor, bezel, bezelLayout, field
    case strip, grid, rows

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

private struct VisibleLiveTV: View {
    @ObservedObject var store: IPTVStore
    let playback: LiveChannelPlayer
    let filters: LiveTVFilters
    let clock: LiveTVGuideClock
    let playbackActivity: Published<PlaybackState>.Publisher?
    let probe: LiveTVRenderProbe?
    @State private var problem: String?
    @State private var revision: UUID?
    @State private var loadedRevision: UUID?
    @State private var guideTask: Task<Void, Never>?
    @State private var stage = LiveTVStage.canvas
    @State private var title: LiveTVPageTitle?
    private struct Request: Equatable { let selected: UUID?; let revision: UUID? }

    var body: some View {
        let _ = probe?.evaluated(stage.rawValue)
        // load() checks guide freshness on entry. The clock has no visible
        // work until the first listings mount.
        let interval = stage >= .grid
            ? clock.activeInterval(hasGuide: store.usesGuideClock, cadence: probe?.guideInterval ?? 60) : nil
        // Let the menus and loading indicator finish their first layouts
        // before a large archive starts decoding. Fresh loads and quick
        // returns still start immediately, including cancellation of packing.
        let request = stage < .controls && store.hasArchivedLineup
            ? nil : Request(selected: store.document.selected, revision: revision)
        // Keep the lifecycle modifiers on one concrete view, independent of
        // the layout types for the source controls, status and listings.
        page
        .task {
            // Let SwiftUI finish mounting the page and its lifecycle tasks
            // before attaching the first AppKit view, even on a warm return.
            async let heading = LiveTVPageTitle.prepare()
            for next in LiveTVStage.allCases.dropFirst() {
                if next == .archiveStatus, !store.hasArchivedLineup { continue }
                await BrowseMount.afterLayout()
                guard !Task.isCancelled else { return }
                if next == .title {
                    let prepared = await heading
                    guard !Task.isCancelled else { return }
                    title = prepared
                } else if next == .metadata {
                    playback.observeOtherPlayback(playbackActivity ?? PlayerBridge.shared.$state)
                }
                stage = next
            }
        }
        .task(id: interval) {
            if let interval {
                await clock.run(interval: interval) { now in
                    if !SnapshotHarness.isActive { await store.maintainGuide(at: now) }
                }
            }
        }
        .task(id: request) {
            guard let request, !SnapshotHarness.isActive else { return }
            let force = loadedRevision != request.revision
            if force { loadedRevision = request.revision }
            await store.load(force: force)
        }
        .onChange(of: store.document.selected) { _, _ in
            filters.query = ""
            filters.group = ""
            filters.favorites = false
            filters.invalidate()
            // A different provider cannot reuse the outgoing HLS item.
            playback.stop(retiringPlayer: true)
            guideTask?.cancel()
        }
        .onChange(of: store.channelIndex.id) { _, _ in
            let index = store.channelIndex
            playback.reconcile(with: index)
            if !filters.group.isEmpty, index.groupPosition(filters.group) == nil, !store.awaitingLineup {
                filters.group = ""
            }
            if let result = filters.result, result.request.lineup != index.id { filters.invalidate() }
        }
        .onDisappear {
            playback.stopObservingOtherPlayback()
            playback.stop(retiringPlayer: true)
            guideTask?.cancel()
            store.cancelLoads()
            let rows = filters
            store.retireLargeLineup { [weak rows] in rows?.invalidate() }
        }
    }

    private var page: LiveTVPage {
        guard stage >= .metadata else { return LiveTVPage(title: title) }
        let source = store.selected
        let loading = store.loading || store.hasArchivedLineup
        let awaitingLineup = store.awaitingLineup
        let label = source.map { source in
            guard !awaitingLineup, let summary = store.summary else { return source.kind.rawValue }
            return source.kind.rawValue + " · " + summary.label
        }
        // Give the first monospaced label its own layout before mounting
        // the two native menus and their focus and accessibility state.
        guard stage >= .header else {
            return LiveTVPage(title: title, header: LiveTVSourceHeader(label: label, controls: nil, status: nil))
        }
        let controls = LiveTVSourceControls(store: store, sources: store.document.sources, selected: source,
                                            loading: loading, showEditorButton: stage >= .controls, problem: $problem,
                                            refresh: { revision = UUID() },
                                            saved: { playback.stop(); revision = UUID() })
        let status: LiveTVSourceStatus?
        if source != nil, stage >= .archiveStatus || !store.hasArchivedLineup,
           loading || awaitingLineup || store.error != nil || store.guideLoading || store.guideError != nil {
            status = LiveTVSourceStatus(loading: loading || awaitingLineup, error: store.error,
                                        guideLoading: store.guideLoading, guideError: store.guideError,
                                        retry: { revision = UUID() },
                                        retryGuide: {
                                            guard !store.guideLoading else { return }
                                            guideTask?.cancel()
                                            guideTask = Task { await store.loadGuide() }
                                        })
        } else { status = nil }
        let header = LiveTVSourceHeader(label: label, controls: controls, status: status)
        // Mount the picture before the search slot, native editor and its
        // first display. Each has a separate layout boundary on cold entry.
        guard stage >= .controls, source != nil else { return LiveTVPage(title: title, header: header) }
        return LiveTVPage(title: title, header: header, listings: LiveTVListings(
            store: store, playback: playback, filters: filters, clock: clock,
            stage: stage, probe: probe, problem: $problem
        ))
    }
}

private struct LiveTVPage: View {
    let title: LiveTVPageTitle?
    var header: LiveTVSourceHeader?
    var listings: LiveTVListings?

    // Both are fixed semantic colours, independent of the user's accent.
    private static let ink = Theme.ink
    private static let canvas = Theme.canvas

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let title { LiveTVHeading(title: title, source: header) }
            if let listings {
                listings.transition(.identity)
            } else if let controls = header?.controls, controls.selected == nil {
                LiveTVEmptySource()
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(EdgeInsets(top: 54, leading: 36, bottom: 20, trailing: 36))
        .foregroundStyle(Self.ink).background(Self.canvas)
    }
}

/// Keep the title in place as the header appears. The initial single title
/// needs no spacer because the page already anchors its content top-leading.
private struct LiveTVHeading: View {
    let title: LiveTVPageTitle
    let source: LiveTVSourceHeader?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 14) {
                LiveTVHeaderText(title: title.text, style: .title, measuredSize: title.size).fixedSize()
                if let source { source }
            }.frame(minHeight: 32)
            if let status = source?.status { status.transition(.identity) }
        }
    }
}

private struct LiveTVSourceHeader: View {
    let label: String?
    let controls: LiveTVSourceControls?
    let status: LiveTVSourceStatus?

    var body: some View {
        if let label { LiveTVSourceMetadata(label: label) }
        else { Spacer(minLength: 12) }
        if let controls { controls }
    }
}

/// Playback and pane size only affect the area below the source controls.
/// Read the width directly from its proposal, without a second layout pass.
private struct LiveTVListings: View {
    @ObservedObject var store: IPTVStore
    @ObservedObject var playback: LiveChannelPlayer
    let filters: LiveTVFilters
    let clock: LiveTVGuideClock
    let stage: LiveTVStage
    let probe: LiveTVRenderProbe?
    @Binding var problem: String?
    @State private var showingPlayer = false

    var body: some View {
        GeometryReader { pane in
            VStack(alignment: .leading, spacing: 16) {
                page(width: pane.size.width.rounded())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .task(id: playback.player != nil) {
            guard playback.player != nil else {
                if showingPlayer { showingPlayer = false }
                return
            }
            // A navigation transaction can flush a pending tune synchronously.
            // Playback already started. Only build the player controls if
            // this pane is still mounted after the current layout.
            await BrowseMount.afterLayout()
            guard !Task.isCancelled, playback.player != nil else { return }
            showingPlayer = true
        }
    }

    @ViewBuilder private func page(width: CGFloat) -> some View {
        let index = store.channelIndex
        let marks = store.favoriteIDs
        let playing = showingPlayer ? playback.channel : nil
        let picture = LiveTVPictureLayout(width: width)
        if let playing {
            LiveTVHero(playback: playback, schedule: store.guide.schedule(for: playing),
                       number: index.position(of: playing.id).map { $0 + 1 },
                       isFavorite: marks.contains(playing.id),
                       guideLoading: store.guideLoading, clock: clock, pictureLayout: picture,
                       toggleFavorite: { channel in apply { try store.toggleFavorite(channel) } },
                       tune: { tune($0) })
        } else {
            LiveTVIdlePicture(layout: picture)
        }
        if stage >= .search {
            LiveTVChannelSearch(index: index, favoriteCount: stage >= .strip ? index.favoriteCount(marks) : 0,
                                stage: stage, filters: filters)
        }
        if stage >= .grid {
            LiveTVFilteredGuide(index: index, guide: store.guide, favorites: marks, playingID: playing?.id,
                                clock: clock, probe: probe, rowLimit: stage == .rows ? .max : 0,
                                filters: filters, loading: store.awaitingLineup, hasError: store.error != nil,
                                play: { tune($0) },
                                toggleFavorite: { channel in apply { try store.toggleFavorite(channel) } })
        } else {
            Spacer(minLength: 0)
        }
    }

    private func tune(_ channel: IPTVChannel) {
        guard store.isCurrent(channel) else { return }
        PlayerBridge.shared.stop()
        playback.tune(channel)
    }

    private func apply(_ operation: () throws -> Void) { do { try operation() } catch { problem = error.localizedDescription } }
}

// Keep the uncommon branches out of the title's nested layout type.
// Their controls and actions mount with the state that actually uses them.
private struct LiveTVEmptySource: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add your channel lineup").font(FFont.section.weight(.semibold))
            Text("Connect an M3U playlist or Xtream account. An XMLTV guide adds now and next listings.")
                .font(FFont.body).foregroundStyle(Theme.ink2)
        }.padding(.vertical, 36)
    }
}

private struct LiveTVSourceMetadata: View {
    let label: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            LiveTVHeaderText(title: label, style: .metadata).fixedSize()
            Color.clear.frame(width: 0, height: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LiveTVSourceStatus: View {
    let loading: Bool
    let error: String?
    let guideLoading: Bool
    let guideError: String?
    let retry: () -> Void
    let retryGuide: () -> Void

    var body: some View {
        if loading {
            let label = NSLocalizedString("Loading channels…", comment: "Live TV lineup status")
            HStack(spacing: 6) {
                LiveTVLoadingSpinner(active: !ArtworkVisibility.shared.suspended)
                    .frame(width: 16, height: 16).accessibilityLabel(label)
                Text(verbatim: label).font(FFont.caption).accessibilityHidden(true)
            }
            .transition(.identity)
        }
        if let error { retryRow(error, action: retry) }
        if let guideError {
            retryRow(guideError, action: retryGuide)
        } else if guideLoading {
            Text(verbatim: NSLocalizedString("Loading programme guide…", comment: "Live TV schedule status"))
                .font(FFont.caption).foregroundStyle(Theme.ink2)
                .frame(minHeight: 16)
                .transition(.identity)
        }
    }

    private func retryRow(_ error: String, action: @escaping () -> Void) -> some View {
        HStack { Text(error).font(FFont.caption).foregroundStyle(Theme.warn); Button("Retry", action: action) }
    }
}

// MARK: - Source controls

private struct LiveTVSourceControls: View {
    let store: IPTVStore
    let sources: [IPTVSource]
    let selected: IPTVSource?
    let loading: Bool
    let showEditorButton: Bool
    @Binding var problem: String?
    let refresh: () -> Void
    let saved: () -> Void
    @State private var editor: Editor?
    @State private var removal: IPTVSource?
    private struct Editor: Identifiable { let id = UUID(); let source: IPTVSource? }

    var body: some View {
        HStack(spacing: 14) {
            if let selected {
                LiveTVSourceMenu(title: selected.name) {
                    sources.map { source in
                        .init(title: source.name, selected: selected.id == source.id) {
                            apply { try store.select(source.id) }
                        }
                    }
                }.fixedSize()
                LiveTVSourceMenu(title: "Source options") {
                    [
                        .init(title: "Refresh channels", perform: refresh),
                        .init(title: "Edit source") { editor = Editor(source: selected) },
                        .init(title: "Remove source", destructive: true) { removal = selected }
                    ]
                }.fixedSize().disabled(loading)
            }
            if showEditorButton { addSource }
        }
    }

    // Keep the action and its keyboard identity stable. Dialog state belongs
    // to this menu, but a presentation is only needed after an explicit action.
    private var addSource: some View {
        LiveTVAddSourceButton { editor = Editor(source: nil) }
            .fixedSize()
            .background {
                if editor != nil || removal != nil || problem != nil {
                    Presentation(store: store, editor: $editor, removal: $removal, problem: $problem, saved: saved)
                }
            }
    }

    private struct Presentation: View {
        let store: IPTVStore
        @Binding var editor: Editor?
        @Binding var removal: IPTVSource?
        @Binding var problem: String?
        let saved: () -> Void

        var body: some View {
            if editor != nil {
                Color.clear.sheet(item: $editor) { edit in
                    IPTVSourceEditor(source: edit.source, connection: edit.source.flatMap { store.connection($0.id) } ?? .init()) { name, kind, connection in
                        try store.save(id: edit.source?.id, name: name, kind: kind, connection: connection)
                        saved()
                    }
                }
            } else if removal != nil {
                Color.clear.confirmationDialog("Remove this Live TV source from this profile?",
                                               isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                                               presenting: removal) { source in
                    Button("Remove source", role: .destructive) {
                        do { try store.remove(source.id) } catch { problem = error.localizedDescription }
                    }
                }
            } else if problem != nil {
                Color.clear.alert("Live TV", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                    Button("OK") { problem = nil }
                } message: { Text(problem ?? "") }
            }
        }
    }

    private func apply(_ operation: () throws -> Void) { do { try operation() } catch { problem = error.localizedDescription } }
}

// MARK: - Picture and fact panel

private struct LiveTVPictureLayout {
    let wide: Bool
    let width: CGFloat
    let height: CGFloat

    init(width pane: CGFloat) {
        wide = pane == 0 || pane >= 860
        width = wide ? min(600, max(320, (pane - 28) * 0.42)) : min(max(pane, 1), 560)
        height = (width * 9 / 16).rounded()
    }
}

/// The listings already observe channel changes. An untuned picture needs
/// neither another player subscription nor the playing channel's controls.
private struct LiveTVIdlePicture: View {
    let layout: LiveTVPictureLayout

    var body: some View {
        RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            .fill(Theme.surface)
            .overlay {
                let text = NSLocalizedString("Select a channel to watch.", comment: "Live TV idle player")
                ViewThatFits(in: .horizontal) {
                    LiveTVHeaderText(title: text, style: .instruction).fixedSize()
                    Text(verbatim: text).font(FFont.body).foregroundStyle(Theme.ink2)
                }
            }
            .frame(width: layout.width, height: layout.height)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Stack spacing and the empty fact panel's one-point anchor.
            .padding(.bottom, layout.wide ? 0 : 17)
    }
}

private struct LiveTVHero: View {
    @ObservedObject var playback: LiveChannelPlayer
    let schedule: IPTVGuide.Schedule?
    let number: Int?
    let isFavorite: Bool
    let guideLoading: Bool
    let clock: LiveTVGuideClock
    let pictureLayout: LiveTVPictureLayout
    let toggleFavorite: (IPTVChannel) -> Void
    let tune: (IPTVChannel) -> Void

    var body: some View {
        let wide = pictureLayout.wide
        let pictureWidth = pictureLayout.width
        let pictureHeight = pictureLayout.height
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 28))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        layout {
            picture.frame(width: pictureWidth, height: pictureHeight)
            facts(wide: wide).padding(.top, wide ? 8 : 0)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                // In a short window the programme and its actions can
                // be taller than the video. Reserve their actual height
                // so Next never paints into the channel filters.
                .frame(minHeight: wide ? pictureHeight : nil, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var picture: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        if let channel = playback.channel, let player = playback.player {
            if playback.failed {
                ZStack {
                    shape.fill(Color.black)
                    VStack(spacing: 6) {
                        Text("Channel unavailable").font(FFont.body.weight(.semibold))
                        Text("This channel could not be played. Check the provider or try another channel.")
                            .font(FFont.caption).foregroundStyle(Theme.ink2).multilineTextAlignment(.center)
                    }.padding(24)
                }
            } else if playback.ready {
                NativeAVPlayerSurface(player: player, label: channel.name)
                    .background(Color.black).clipShape(shape)
            } else {
                // Playback starts immediately. While the item is resolving,
                // there's no frame or playable timeline for AVKit to host.
                shape.fill(Color.black).overlay {
                    Text(verbatim: String(localized: "Connecting…")).font(FFont.body)
                        .foregroundStyle(Theme.ink2)
                }
            }
        }
    }

    @ViewBuilder private func facts(wide: Bool) -> some View {
        if let channel = playback.channel {
            let now = clock.date
            let shows = schedule?.listings(at: now)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Circle().fill(Theme.lamp).frame(width: 6, height: 6)
                    Text("LIVE").font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.lamp)
                    Text(number.map { "\($0) · " + channel.name } ?? channel.name)
                        .font(FFont.body).foregroundStyle(Theme.ink2).lineLimit(1)
                }
                .padding(.bottom, 14)
                .accessibilityElement(children: .combine)
                Text(shows?.now?.title ?? channel.name)
                    .font(.system(size: 30, weight: .bold)).lineLimit(2)
                    .padding(.bottom, 6)
                if let meta = meta(channel, shows?.now) {
                    Text(meta).font(FFont.body).foregroundStyle(Theme.ink2).lineLimit(1)
                }
                if let current = shows?.now { progress(current, now: now).padding(.top, 18) }
                actions(channel).environment(\.flatControls, true).padding(.top, 20)
                if wide { Spacer(minLength: 12) } else { Color.clear.frame(height: 16) }
                if let next = shows?.next {
                    VStack(spacing: 0) {
                        hairline
                        HStack(spacing: 16) {
                            Text(liveTVTime(next.start)).font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Theme.ink2)
                            Text(next.title).font(FFont.body).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10)
                        .accessibilityElement(children: .combine).accessibilityLabel("Next at \(liveTVTime(next.start)), \(next.title)")
                        hairline
                    }
                } else if shows?.now == nil && !guideLoading {
                    Text("No programme information available.").font(FFont.caption).foregroundStyle(Theme.ink2)
                }
            }
        } else {
            Color.clear.frame(height: 1)
        }
    }

    private var hairline: some View { Rectangle().fill(Theme.ink.opacity(0.08)).frame(height: 1) }

    private func meta(_ channel: IPTVChannel, _ current: IPTVProgramme?) -> String? {
        var parts: [String] = []
        if !channel.group.isEmpty { parts.append(channel.group) }
        if let current { parts.append(liveTVDuration(current.stop.timeIntervalSince(current.start))) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func progress(_ current: IPTVProgramme, now: Date) -> some View {
        let fraction = liveTVProgress(current, at: now)
        return HStack(spacing: 14) {
            Text(liveTVTime(current.start))
            Capsule().fill(Theme.ink.opacity(0.12)).frame(height: 2)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule().fill(Theme.lamp).frame(width: proxy.size.width * fraction, height: 2)
                    }
                }
            Text(liveTVTime(current.stop))
        }
        .font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.ink2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(liveTVTime(current.start)) to \(liveTVTime(current.stop))")
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }

    private func actions(_ channel: IPTVChannel) -> some View {
        HStack(spacing: 10) {
            if playback.failed {
                PillButton(title: "Retry", icon: "arrow.clockwise", height: 36, isOn: true) { tune(channel) }
            }
            PillButton(title: "Favourite", icon: isFavorite ? "star.fill" : "star", height: 36,
                       accessibilityTitle: "Toggle favorite for " + channel.name) { toggleFavorite(channel) }
            if let previous = playback.previous {
                PillButton(title: "Previous", icon: "chevron.left", height: 36,
                           accessibilityTitle: "Previous channel, " + previous.name) { tune(previous) }
            }
            PillButton(title: "Stop", icon: "stop.fill", height: 36) { playback.stop() }
        }
    }
}

private struct LiveTVChannelSearch: View {
    let index: IPTVChannelIndex
    let favoriteCount: Int
    let stage: LiveTVStage
    @Bindable var filters: LiveTVFilters

    var body: some View {
        // Preserve the field's editing identity when groups load or change.
        HStack(spacing: 16) {
            if stage >= .strip {
                LiveTVGroupStrip(index: index, favoriteCount: favoriteCount,
                                 group: filters.group, favorites: filters.favorites, filters: filters)
                    .frame(maxWidth: .infinity)
            } else {
                Spacer(minLength: 0)
            }
            LiveTVFindSlot(query: $filters.query, stage: stage)
        }
        .frame(height: 36)
    }
}

/// Reserve the search field's frame, then bring up its editor one AppKit step
/// per stage. Measuring a bezelled field for the first time builds its hosted
/// bezel, the first layout builds its label, and attaching it draws both.
/// Together they were the longest turn of a cold entry. Hiding the field does
/// not defer them, but only the last step needs the window.
private struct LiveTVFindSlot: NSViewRepresentable {
    @Binding var query: String
    let stage: LiveTVStage

    func makeNSView(context: Context) -> Slot { Slot(frame: .zero) }
    func updateNSView(_ slot: Slot, context: Context) { slot.update($query, stage: stage) }
    static func dismantleNSView(_ slot: Slot, coordinator: ()) { slot.disconnect() }

    // Keep the search slot independent of the placeholder, the current
    // query and the field editor's changing intrinsic width.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Slot, context: Context) -> CGSize? {
        CGSize(width: 220, height: 26)
    }

    final class Slot: NSView {
        private var field: LiveTVFindField.Field?

        /// A slot first mounted at a later stage runs the skipped steps at once.
        func update(_ query: Binding<String>, stage: LiveTVStage) {
            guard stage >= .editor else { return }
            let field = self.field ?? LiveTVFindField.Field(frame: bounds)
            self.field = field
            guard stage > .editor else { return }
            // A restored query is part of what gets measured and laid out.
            field.connect(query)
            switch stage {
            case .bezel: _ = field.intrinsicContentSize
            case .bezelLayout: field.layoutSubtreeIfNeeded()
            default:
                guard field.superview == nil else { return }
                field.frame = bounds
                field.autoresizingMask = [.width, .height]
                addSubview(field)
            }
        }

        func disconnect() {
            field?.disconnect()
            field?.removeFromSuperview()
            field = nil
        }
    }
}

// MARK: - Guide grid

private enum LiveTVGridState: Equatable {
    case rows, loading, filtering, unavailable, empty(String)
}

/// Query edits and asynchronous filter completions invalidate this subtree.
/// The header, source menus and video surface need none of these changes.
private struct LiveTVFilteredGuide: View {
    let index: IPTVChannelIndex
    let guide: IPTVGuide
    let favorites: Set<String>
    let playingID: String?
    let clock: LiveTVGuideClock
    let probe: LiveTVRenderProbe?
    let rowLimit: Int
    let filters: LiveTVFilters
    let loading: Bool
    let hasError: Bool
    let play: (IPTVChannel) -> Void
    let toggleFavorite: (IPTVChannel) -> Void

    var body: some View {
        let request = LiveTVFilters.Request(lineup: index.id, group: filters.group, query: filters.query,
                                            favorites: filters.favorites ? favorites : nil)
        // Group membership is already indexed. Moving between plain groups
        // should neither start a scan nor restart the task that owns it.
        let scan = request.needsFiltering ? request : nil
        let filtered = scan.flatMap { key in
            filters.result.flatMap { $0.request == key ? $0.channels : nil }
        }
        let rows = request.needsFiltering
            ? filtered ?? IPTVChannelRows(index: index, positions: []) : index.channels(in: request.group)
        let state: LiveTVGridState = if loading && index.channels.isEmpty { .loading }
            else if !rows.isEmpty { .rows }
            else if hasError { .unavailable }
            else if request.needsFiltering && filtered == nil { .filtering }
            else if !request.needsFiltering && request.group.isEmpty { .empty("No supported live channels in this source.") }
            else { .empty("No matching channels.") }
        // The containing pane owns both dimensions. Measuring the scroll
        // document from its own rows lets the scrollbar change the proposal
        // on every layout pass, especially with always-visible scrollbars.
        GeometryReader { pane in
            let size = LiveTVGuideViewport(pane: pane.size, hasGuide: !guide.schedules.isEmpty)
            LiveTVGuideGrid(rows: rows, guide: guide, favorites: favorites, playingID: playingID, clock: clock,
                            probe: probe, rowLimit: rowLimit, state: state, resetKey: request,
                            play: play, toggleFavorite: toggleFavorite, size: size)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .clipped()
        }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            .task(id: scan, priority: .userInitiated) {
                if let scan { await filters.filter(scan, in: index) }
            }
    }
}

/// Only rows intersecting the guide viewport have native views.
private struct LiveTVGuideGrid: View {
    let rows: IPTVChannelRows
    let guide: IPTVGuide
    let favorites: Set<String>
    let playingID: String?
    let clock: LiveTVGuideClock
    let probe: LiveTVRenderProbe?
    let rowLimit: Int
    let state: LiveTVGridState
    let resetKey: LiveTVFilters.Request
    let play: (IPTVChannel) -> Void
    let toggleFavorite: (IPTVChannel) -> Void

    let size: LiveTVGuideViewport
    static let rowHeight: CGFloat = 44
    static let rulerHeight = LiveTVGuideViewport.rulerHeight
    private var width: CGFloat { size.width }
    private var viewport: CGFloat { size.rowsHeight }
    @State private var shift = 0

    var body: some View {
        let now = clock.date
        let window = LiveTVGuideWindow(now: now, shift: shift)
        let column = min(width, width < 760 ? 176 : 248)
        let timeline = max(0, width - column)
        let hasGuide = !guide.schedules.isEmpty
        let nowX = hasGuide && timeline > 0 && window.contains(now) ? window.x(now, width: timeline).rounded() : nil
        let lineHeight = 3 + min(viewport, CGFloat(min(rows.count, max(0, rowLimit))) * Self.rowHeight)
        VStack(spacing: 0) {
            if hasGuide {
                LiveTVGuideRuler(interval: window, now: now, column: column, nowX: nowX,
                                 accent: NSColor(Theme.lamp), shift: $shift)
                    .frame(width: width, height: Self.rulerHeight + 1)
            }
            document(now: now, window: window, column: column, timeline: timeline, hasGuide: hasGuide)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .topLeading) {
            if state == .rows, let nowX {
                // The single now line: same mapping as the ruler and every cell.
                Rectangle().fill(Theme.lamp).frame(width: 1, height: lineHeight)
                    .padding(.top, Self.rulerHeight - 2)
                    .offset(x: column + nowX)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: NSLocalizedString("Programme guide", comment: "Live TV guide")))
        .onChange(of: resetKey.lineup) { _, _ in shift = 0 }
    }

    /// The first layout measures the ruler and reserves the final viewport.
    /// Create the native scroll view only once it has a document to draw.
    /// Loading, filtering and tuning keep that same scroll view and its focus.
    private func document(now: Date, window: LiveTVGuideWindow, column: CGFloat,
                          timeline: CGFloat, hasGuide: Bool) -> AnyView {
        if case .empty(let message) = state {
            return AnyView(Text(message).font(FFont.body).foregroundStyle(Theme.ink2)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 16))
        }
        guard rowLimit > 0 else {
            return AnyView(Color.clear.frame(width: width, height: viewport)
                .allowsHitTesting(false).accessibilityHidden(true))
        }
        return AnyView(LiveTVChannelList(rows: rows, guide: guide, favorites: favorites, playingID: playingID,
                          now: now, column: column, timeline: timeline, window: window,
                          hasGuide: hasGuide, probe: probe, rowLimit: rowLimit, resetKey: resetKey,
                          isFiltering: state == .filtering, play: play, toggleFavorite: toggleFavorite)
            .frame(width: width, height: viewport)
            .accessibilityHidden(state != .rows)
            .allowsHitTesting(state == .rows)
            .overlay(alignment: .topLeading) {
                if state == .loading {
                    LiveTVLoadingRows(column: column)
                        .frame(width: width, height: min(viewport, 6 * Self.rowHeight))
                        .allowsHitTesting(false)
                        .transition(.identity)
                }
            })
    }
}

/// The compositor rotates a single eight-spoke wheel. Loading a source
/// requires no timer or repeated AppKit draws on the UI thread.
struct LiveTVLoadingSpinner: NSViewRepresentable {
    let active: Bool

    func makeNSView(context: Context) -> Ring { Ring(frame: .zero) }

    func updateNSView(_ ring: Ring, context: Context) {
        ring.updateAnimation(active && !context.environment.accessibilityReduceMotion)
    }

    static func dismantleNSView(_ ring: Ring, coordinator: ()) { ring.updateAnimation(false) }

    final class Ring: NSView {
        private let wheel = CAReplicatorLayer()
        private var requested = false

        override init(frame: NSRect) {
            super.init(frame: frame)
            let host = CALayer()
            layer = host
            wantsLayer = true
            wheel.bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
            wheel.position = CGPoint(x: 8, y: 8)
            wheel.instanceCount = 8
            wheel.instanceTransform = CATransform3DMakeRotation(.pi / 4, 0, 0, 1)
            wheel.instanceAlphaOffset = -0.055
            let spoke = CALayer()
            spoke.frame = CGRect(x: 7, y: 12, width: 2, height: 4)
            spoke.cornerRadius = 1
            spoke.backgroundColor = NSColor(Theme.ink2).cgColor
            spoke.opacity = 0.5
            wheel.addSublayer(spoke)
            host.addSublayer(wheel)
            setAccessibilityElement(true)
            setAccessibilityRole(.progressIndicator)
        }

        required init?(coder: NSCoder) { return nil }
        override var intrinsicContentSize: NSSize { NSSize(width: 16, height: 16) }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); synchronize() }
        override func viewDidHide() { super.viewDidHide(); wheel.removeAnimation(forKey: "spin") }
        override func viewDidUnhide() { super.viewDidUnhide(); synchronize() }

        func updateAnimation(_ next: Bool) {
            guard requested != next else { return }
            requested = next
            synchronize()
        }

        private func synchronize() {
            guard requested, window != nil, !isHiddenOrHasHiddenAncestor else {
                wheel.removeAnimation(forKey: "spin")
                return
            }
            guard wheel.animation(forKey: "spin") == nil else { return }
            let spin = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            spin.values = (0..<8).map { -Double($0) * Double.pi / 4 }
            spin.calculationMode = .discrete
            spin.duration = 0.8
            spin.repeatCount = .infinity
            wheel.add(spin, forKey: "spin")
        }
    }
}

/// Solid rounded fills need no bitmap backing the full width of the guide.
/// The scroll host beneath them retains its focus throughout a source switch.
struct LiveTVLoadingRows: NSViewRepresentable {
    let column: CGFloat

    func makeNSView(context: Context) -> Strip { Strip(frame: .zero) }

    func updateNSView(_ view: Strip, context: Context) {
        if view.column != column { view.column = column }
    }

    final class Strip: NSView {
        private static let widths: [CGFloat] = [112, 84, 128, 96, 104, 72]
        var column: CGFloat = 0 { didSet { needsLayout = true } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            clipsToBounds = true
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityLabel(NSLocalizedString("Loading channels", comment: "Live TV placeholders"))
            let host = CALayer()
            host.masksToBounds = true
            let surface = NSColor(Theme.surface).cgColor
            for _ in Self.widths {
                for radius in [CGFloat(3), CGFloat(6)] {
                    let bar = CALayer()
                    bar.cornerRadius = radius
                    bar.backgroundColor = surface
                    host.addSublayer(bar)
                }
            }
            layer = host
            wantsLayer = true
        }

        required init?(coder: NSCoder) { return nil }

        override func layout() {
            super.layout()
            guard let bars = layer?.sublayers, bars.count == Self.widths.count * 2 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            // A layer-hosting NSView's origin is at the bottom leading corner.
            for (slot, width) in Self.widths.enumerated() {
                let top = bounds.height - CGFloat(slot) * LiveTVGuideGrid.rowHeight
                bars[slot * 2].frame = CGRect(x: 36, y: top - 27, width: width, height: 10)
                bars[slot * 2 + 1].frame = CGRect(x: column + 2, y: top - 40,
                                                  width: max(0, bounds.width - column - 4), height: 36)
            }
        }
    }
}

// MARK: - Formatting

private let liveTVTimeStyle = Date.FormatStyle(date: .omitted, time: .shortened)

func liveTVTime(_ date: Date) -> String { date.formatted(liveTVTimeStyle) }

func liveTVDuration(_ seconds: TimeInterval) -> String {
    let minutes = max(0, Int((seconds / 60).rounded()))
    if minutes < 60 { return "\(minutes)m" }
    return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
}

private struct IPTVSourceEditor: View {
    let source: IPTVSource?
    let save: (String, IPTVKind, IPTVConnection) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var kind: IPTVKind
    @State private var connection: IPTVConnection
    @State private var error: String?

    init(source: IPTVSource?, connection: IPTVConnection, save: @escaping (String, IPTVKind, IPTVConnection) throws -> Void) {
        self.source = source; self.save = save
        _name = State(initialValue: source?.name ?? "")
        _kind = State(initialValue: source?.kind ?? .playlist)
        _connection = State(initialValue: connection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(source == nil ? "Add Live TV source" : "Edit Live TV source").font(FFont.section.weight(.bold))
            TextField("Source name", text: $name)
            Picker("Provider", selection: $kind) { ForEach(IPTVKind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented)
            SecureField(kind == .xtream ? "Server base URL" : "M3U playlist URL", text: $connection.address)
            if kind == .xtream {
                TextField("Username", text: $connection.username)
                SecureField("Password", text: $connection.password)
            }
            SecureField("XMLTV URL (optional)", text: $connection.guide)
            Text("Provider addresses and sign-in details are kept in this profile’s Keychain entries.").font(FFont.caption).foregroundStyle(Theme.ink2)
            if let error { Text(error).foregroundStyle(Theme.warn).font(FFont.caption) }
            HStack {
                Spacer(); Button("Cancel") { dismiss() }
                Button("Save") {
                    do { try save(name, kind, connection); dismiss() }
                    catch { self.error = (error as? IPTVError)?.errorDescription ?? "Could not save source credentials on this Mac." }
                }.keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || connection.address.isEmpty)
            }
        }.textFieldStyle(.roundedBorder).padding(24).frame(width: 470)
    }
}
