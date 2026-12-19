import AVFoundation
import AppKit
import Combine
import CoreFoundation
import Observation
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
    private var failureObserver: NSObjectProtocol?
    private var otherPlayback: AnyCancellable?

    func tune(_ channel: IPTVChannel) {
        let leaving = playback?.channel
        releasePlayer()
        if let leaving, leaving.id != channel.id { previous = leaving }
        let item = AVPlayerItem(url: channel.url)
        let player = AVPlayer(playerItem: item)
        playback = Playback(player: player, channel: channel)
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            if item.status != .unknown {
                Task { @MainActor [weak self] in self?.itemStatusChanged(item) }
            }
        }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.markFailed(item) }
            }
        ForYouHost.shared.livePlayback(self, active: true)
        player.play()
    }

    /// Shows `channel` as playing with an empty player: no network, no
    /// playback registration. SnapshotHarness and tests only.
    func showPreview(_ channel: IPTVChannel, previous: IPTVChannel? = nil) {
        releasePlayer()
        self.previous = previous
        playback = Playback(player: AVPlayer(), channel: channel, ready: true)
    }

    func stop(retiringPlayer: Bool = false) {
        guard playback != nil else { return }
        releasePlayer(retiringPlayer: retiringPlayer)
        playback = nil
        ForYouHost.shared.livePlayback(self, active: false)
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
        if item.status == .failed { markFailed(item); return }
        guard item.status == .readyToPlay, var current = playback, current.player.currentItem === item,
              !current.ready, !current.failed else { return }
        current.ready = true
        playback = current
    }

    private func releasePlayer(retiringPlayer: Bool = false) {
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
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
        guard hasGuide, !isFixed, !isSuspended() else { return nil }
        return cadence
    }

    func run(interval: TimeInterval) async {
        guard !Task.isCancelled, !isFixed, !isSuspended() else { return }
        let start = Date()
        if (start.timeIntervalSinceReferenceDate / interval).rounded(.down)
            != (date.timeIntervalSinceReferenceDate / interval).rounded(.down) { date = start }
        while !Task.isCancelled {
            let elapsed = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: interval)
            do { try await Task.sleep(for: .seconds(interval - elapsed)) }
            catch { return }
            guard !Task.isCancelled, !isSuspended() else { return }
            date = Date()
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
    case title, header, controls, hero, strip, grid, firstRows, rows

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

private struct VisibleLiveTV: View {
    @ObservedObject var store: IPTVStore
    @ObservedObject var playback: LiveChannelPlayer
    let filters: LiveTVFilters
    let clock: LiveTVGuideClock
    let playbackActivity: Published<PlaybackState>.Publisher?
    let probe: LiveTVRenderProbe?
    @State private var problem: String?
    @State private var revision: UUID?
    @State private var loadedRevision: UUID?
    @State private var guideTask: Task<Void, Never>?
    @State private var stage = LiveTVStage.title
    private struct Request: Equatable { let selected: UUID?; let revision: UUID? }

    var body: some View {
        let _ = probe?.evaluated(stage.rawValue)
        let interval = clock.activeInterval(hasGuide: !store.guide.schedules.isEmpty, cadence: probe?.guideInterval ?? 60)
        // Use the pane proposal directly. Measuring the picture after mount
        // would feed a second width back into the entire first layout.
        GeometryReader { pane in
            VStack(alignment: .leading, spacing: 16) {
                header
                if stage >= .hero, store.selected != nil {
                    page(width: pane.size.width.rounded())
                } else if stage >= .header, store.selected == nil {
                    LiveTVEmptySource()
                    Spacer(minLength: 0)
                } else { Spacer(minLength: 0) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 36).padding(.top, 54).padding(.bottom, 20)
        .foregroundStyle(Theme.ink).background(Theme.canvas)
        .task {
            for next in LiveTVStage.allCases.dropFirst() {
                await nextLayoutTurn()
                guard !Task.isCancelled else { return }
                if next == .header {
                    playback.observeOtherPlayback(playbackActivity ?? PlayerBridge.shared.$state)
                }
                stage = next
            }
        }
        .task(id: interval) {
            if let interval { await clock.run(interval: interval) }
        }
        .task(id: Request(selected: store.document.selected, revision: revision)) {
            guard !SnapshotHarness.isActive else { return }
            let force = loadedRevision != revision
            if force { loadedRevision = revision }
            await store.load(force: force)
        }
        .onChange(of: store.document.selected) { _, _ in
            filters.query = ""
            filters.group = ""
            filters.favorites = false
            filters.invalidate()
            playback.stop()
            guideTask?.cancel()
        }
        .onDisappear {
            playback.stopObservingOtherPlayback()
            playback.stop(retiringPlayer: true)
            guideTask?.cancel()
            store.cancelLoads()
        }
    }

    private func nextLayoutTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue,
                                                              false, .max) { _, _ in continuation.resume() }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 14) {
                Text(verbatim: String(localized: "Live TV")).font(FFont.page).fixedSize()
                if stage >= .header, let source = store.selected {
                    LiveTVSourceMetadata(label: sourceLine(source))
                } else { Spacer(minLength: 12) }
                if stage >= .header {
                    LiveTVSourceControls(store: store, sources: store.document.sources, selected: store.selected,
                                         loading: store.loading, showEditorButton: stage >= .controls, problem: $problem,
                                         refresh: { revision = UUID() },
                                         saved: { playback.stop(); revision = UUID() })
                }
            }.frame(minHeight: 32)
            if stage >= .header, store.selected != nil,
               store.loading || store.awaitingLineup || store.error != nil || store.guideLoading || store.guideError != nil {
                LiveTVSourceStatus(loading: store.loading || store.awaitingLineup, error: store.error,
                                   guideLoading: store.guideLoading, guideError: store.guideError,
                                   retry: { revision = UUID() },
                                   retryGuide: {
                                       guard !store.guideLoading else { return }
                                       guideTask?.cancel()
                                       guideTask = Task { await store.loadGuide() }
                                   })
            }
        }
    }

    private func sourceLine(_ source: IPTVSource) -> String {
        guard let summary = store.summary, !store.awaitingLineup else { return source.kind.rawValue }
        return source.kind.rawValue + " · " + summary.label
    }

    // MARK: Page

    @ViewBuilder private func page(width: CGFloat) -> some View {
        let index = store.channelIndex
        let marks = store.favoriteIDs
        let playing = playback.channel
        LiveTVHero(playback: playback, schedule: playing.flatMap { store.guide.schedule(for: $0) },
                   number: playing.flatMap { index.position(of: $0.id) }.map { $0 + 1 },
                   isFavorite: playing.map { marks.contains($0.id) } ?? false,
                   guideLoading: store.guideLoading, clock: clock, width: width,
                   toggleFavorite: { channel in apply { try store.toggleFavorite(channel) } },
                   tune: { channel in PlayerBridge.shared.stop(); playback.tune(channel) })
        LiveTVChannelSearch(index: index, favoriteCount: index.favoriteCount(marks),
                            showsGroups: stage >= .strip, filters: filters)
        if stage >= .grid {
            LiveTVFilteredGuide(index: index, guide: store.guide, favorites: marks, playingID: playing?.id,
                                clock: clock, probe: probe, rowLimit: stage == .rows ? .max : stage == .firstRows ? 4 : 0,
                                filters: filters, loading: store.awaitingLineup, hasError: store.error != nil,
                                play: { channel in PlayerBridge.shared.stop(); playback.tune(channel) },
                                toggleFavorite: { channel in apply { try store.toggleFavorite(channel) } })
        } else {
            Spacer(minLength: 0)
        }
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
            Text(verbatim: label)
                .font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.ink2)
                .lineLimit(1).fixedSize()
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
            let label = String(localized: "Loading channels…")
            HStack(spacing: 6) {
                LiveTVLoadingSpinner(active: !ArtworkVisibility.shared.suspended)
                    .frame(width: 16, height: 16).accessibilityLabel(label)
                Text(verbatim: label).font(FFont.caption).accessibilityHidden(true)
            }
        }
        if let error { retryRow(error, action: retry) }
        if let guideError {
            retryRow(guideError, action: retryGuide)
        } else if guideLoading {
            Text(verbatim: String(localized: "Loading programme guide…")).font(FFont.caption).foregroundStyle(Theme.ink2)
                .frame(minHeight: 16)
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

private struct LiveTVHero: View {
    @ObservedObject var playback: LiveChannelPlayer
    let schedule: IPTVGuide.Schedule?
    let number: Int?
    let isFavorite: Bool
    let guideLoading: Bool
    let clock: LiveTVGuideClock
    let width: CGFloat
    let toggleFavorite: (IPTVChannel) -> Void
    let tune: (IPTVChannel) -> Void

    var body: some View {
        let wide = width == 0 || width >= 860
        let pictureWidth = wide ? min(600, max(320, (width - 28) * 0.42)) : min(max(width, 1), 560)
        let pictureHeight = (pictureWidth * 9 / 16).rounded()
        if playback.channel == nil {
            // Preserve the 16 pt stack spacing and the empty fact panel's
            // one-point anchor on narrow panes.
            picture.frame(width: pictureWidth, height: pictureHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, wide ? 0 : 17)
        } else {
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 28))
                              : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            layout {
                picture.frame(width: pictureWidth, height: pictureHeight)
                facts(wide: wide).padding(.top, wide ? 8 : 0)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .frame(height: wide ? pictureHeight : nil, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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
        } else {
            shape.fill(Theme.surface)
                .overlay { Text(verbatim: String(localized: "Select a channel to watch.")).font(FFont.body).foregroundStyle(Theme.ink2) }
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
    let showsGroups: Bool
    @Bindable var filters: LiveTVFilters

    var body: some View {
        // Start editing as soon as the picture appears. Preserve the field's
        // editing identity when groups load or the selection changes.
        HStack(spacing: 16) {
            if showsGroups {
                LiveTVGroupStrip(index: index, favoriteCount: favoriteCount,
                                 group: filters.group, favorites: filters.favorites, filters: filters)
                    .frame(maxWidth: .infinity)
            } else {
                Spacer(minLength: 0)
            }
            LiveTVFindField(query: $filters.query).frame(width: 220, height: 26)
        }
        .frame(height: 36)
    }
}

// MARK: - Guide grid

private enum LiveTVGridState: Equatable {
    case rows, loading, pending, empty(String)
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
        let filtered = request.needsFiltering
            ? filters.result.flatMap { $0.request == request ? $0.channels : nil } : nil
        let rows = request.needsFiltering
            ? filtered ?? IPTVChannelRows(index: index, positions: []) : index.channels(in: request.group)
        let state: LiveTVGridState = if loading && index.channels.isEmpty { .loading }
            else if !rows.isEmpty { .rows }
            else if request.needsFiltering && filtered == nil { .pending }
            else if hasError { .pending }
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
        }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            .task(id: request) { await filters.filter(request, in: index) }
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
        let column: CGFloat = width < 760 ? 176 : 248
        let timeline = max(0, width - column)
        let hasGuide = !guide.schedules.isEmpty
        let showsLine = hasGuide && state == .rows && window.contains(now) && timeline > 0
        let lineHeight = 3 + min(viewport, CGFloat(min(rows.count, rowLimit)) * Self.rowHeight)
        VStack(spacing: 0) {
            if hasGuide {
                ruler(window, now: now, column: column, timeline: timeline)
                Rectangle().fill(Theme.ink.opacity(0.08)).frame(height: 1)
            }
            switch state {
            // Retain the scroll host and its focus during filtering and source changes.
            case .rows, .pending, .loading:
                LiveTVChannelList(rows: rows, guide: guide, favorites: favorites, playingID: playingID,
                                  now: now, column: column, timeline: timeline, window: window,
                                  hasGuide: hasGuide, probe: probe, rowLimit: rowLimit, resetKey: resetKey,
                                  play: play, toggleFavorite: toggleFavorite)
                    .frame(width: size.width, height: size.rowsHeight)
                    .accessibilityHidden(state == .loading)
                    .overlay(alignment: .topLeading) {
                        if state == .loading {
                            LiveTVLoadingRows(column: column)
                                .frame(width: width, height: min(viewport, 6 * Self.rowHeight))
                                .allowsHitTesting(false)
                        }
                    }
            case .empty(let message):
                Text(message).font(FFont.body).foregroundStyle(Theme.ink2)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 16)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .topLeading) {
            if showsLine {
                // The single now line: same mapping as the ruler and every cell.
                Rectangle().fill(Theme.lamp).frame(width: 1, height: lineHeight)
                    .padding(.top, Self.rulerHeight - 2)
                    .offset(x: column + window.x(now, width: timeline).rounded())
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Programme guide")
    }

    // MARK: Ruler

    private func ruler(_ window: LiveTVGuideWindow, now: Date, column: CGFloat, timeline: CGFloat) -> some View {
        let nowX = window.contains(now) ? window.x(now, width: timeline).rounded() : nil
        return HStack(spacing: 0) {
            HStack(spacing: 2) {
                rulerButton("chevron.left", label: "Earlier", disabled: shift <= LiveTVGuideWindow.shifts.lowerBound) { shift -= 1 }
                if shift != 0 {
                    Button("Now") { shift = 0 }.buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.ink2)
                        .padding(.horizontal, 6).accessibilityLabel("Back to now")
                }
                rulerButton("chevron.right", label: "Later", disabled: shift >= LiveTVGuideWindow.shifts.upperBound) { shift += 1 }
            }
            .frame(width: column, alignment: .leading)
            LiveTVTimeLabels(interval: window, now: now, nowX: nowX, accent: NSColor(Theme.lamp))
                .frame(width: timeline, height: Self.rulerHeight)
                .clipped()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Guide from \(liveTVTime(window.start)) to \(liveTVTime(window.end))")
        }
        .frame(height: Self.rulerHeight)
    }

    private func rulerButton(_ icon: String, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(disabled ? Theme.ink3.opacity(0.5) : Theme.ink2)
        .disabled(disabled).accessibilityLabel(label)
    }
}

/// Keep the loading status the same height through the lineup and guide
/// requests. Only an active lineup request needs an indeterminate spinner.
private struct LiveTVLoadingSpinner: NSViewRepresentable {
    let active: Bool

    func makeNSView(context: Context) -> Ring {
        let ring = Ring(frame: .zero)
        ring.controlSize = .small
        ring.style = .spinning
        ring.isIndeterminate = true
        // Parsing already runs off the UI thread. Use AppKit's timer so
        // switching to the loaded guide needn't retire an animation thread.
        ring.usesThreadedAnimation = false
        ring.isDisplayedWhenStopped = true
        return ring
    }

    func updateNSView(_ ring: Ring, context: Context) {
        ring.updateAnimation(active && !context.environment.accessibilityReduceMotion)
    }

    static func dismantleNSView(_ ring: Ring, coordinator: ()) { ring.updateAnimation(false) }

    final class Ring: NSProgressIndicator {
        private var running = false
        func updateAnimation(_ next: Bool) {
            guard next != running else { return }
            running = next
            if next { startAnimation(nil) } else { stopAnimation(nil) }
        }
    }
}

/// One static drawing for the loading state. The eventual channel list owns
/// the viewport throughout a source switch.
private struct LiveTVLoadingRows: NSViewRepresentable {
    let column: CGFloat

    func makeNSView(context: Context) -> Strip {
        let view = Strip(frame: .zero)
        view.clipsToBounds = true
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.staticText)
        view.setAccessibilityLabel(String(localized: "Loading channels"))
        return view
    }

    func updateNSView(_ view: Strip, context: Context) {
        if view.column != column { view.column = column; view.needsDisplay = true }
    }

    final class Strip: NSView {
        var column: CGFloat = 0
        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            NSColor(Theme.surface).setFill()
            let widths: [CGFloat] = [112, 84, 128, 96, 104, 72]
            for (slot, width) in widths.enumerated() {
                let y = CGFloat(slot) * LiveTVGuideGrid.rowHeight
                guard y < bounds.height else { break }
                let channel = CGRect(x: 36, y: y + 17, width: width, height: 10)
                let programme = CGRect(x: column + 2, y: y + 4, width: max(0, bounds.width - column - 4), height: 36)
                NSBezierPath(roundedRect: channel, xRadius: 3, yRadius: 3).fill()
                if programme.width > 0 { NSBezierPath(roundedRect: programme, xRadius: 6, yRadius: 6).fill() }
            }
        }
    }
}

// AppKit draws all six ticks in one surface. It has no intrinsic document
// width, so neither very long localized times nor a clipped tick can drive
// the enclosing grid's geometry.
private struct LiveTVTimeLabels: NSViewRepresentable {
    let interval: LiveTVGuideWindow
    let now: Date
    let nowX: CGFloat?
    let accent: NSColor

    func makeNSView(context: Context) -> TimeView { TimeView() }
    func updateNSView(_ view: TimeView, context: Context) {
        if let old = view.values, old.interval == interval, old.now == now, old.nowX == nowX,
           old.accent == accent { return }
        view.values = self
        view.needsDisplay = true
    }

    final class TimeView: NSView {
        var values: LiveTVTimeLabels?
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            guard let values, bounds.width > 0 else { return }
            let text: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor(Theme.ink3)
            ]
            let accent: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: values.accent
            ]
            let clock = liveTVTime(values.now) as NSString
            var layout = LiveTVRulerLayout(width: bounds.width, nowX: values.nowX,
                                           nowWidth: clock.size(withAttributes: accent).width)
            func paint(_ label: NSString, _ x: CGFloat, _ style: [NSAttributedString.Key: Any]) {
                let h = label.size(withAttributes: style).height
                label.draw(at: NSPoint(x: x, y: (bounds.midY - h / 2).rounded()), withAttributes: style)
            }
            for tick in values.interval.ticks {
                let x = values.interval.x(tick, width: bounds.width)
                let label = liveTVTime(tick) as NSString
                if layout.placeTick(at: x, labelWidth: label.size(withAttributes: text).width) {
                    paint(label, x, text)
                }
            }
            if let x = layout.now?.lowerBound { paint(clock, x, accent) }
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
