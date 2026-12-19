import AVFoundation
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
            if active { self?.stop() }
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
            // The page is leaving and this player is never reused. Pause and
            // unregister observers synchronously, then let AVFoundation drain
            // the old item off the UI thread. Retuning still detaches inline.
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

    var group = ""
    var query = ""
    var favorites = false
    var result: Result?
}

/// One minute-aligned clock per Live TV session. Only the guide grid, the
/// ruler, the now line and the fact panel read it; the page body does not.
@MainActor @Observable final class LiveTVGuideClock {
    private(set) var date: Date
    @ObservationIgnored let isFixed: Bool

    init(fixed: Date? = nil) {
        date = fixed ?? Date()
        isFixed = fixed != nil
    }

    func run(interval: TimeInterval) async {
        guard !isFixed else { return }
        let start = Date()
        if (start.timeIntervalSinceReferenceDate / interval).rounded(.down)
            != (date.timeIntervalSinceReferenceDate / interval).rounded(.down) { date = start }
        while !Task.isCancelled {
            let elapsed = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: interval)
            do { try await Task.sleep(for: .seconds(interval - elapsed)) }
            catch { return }
            if !Task.isCancelled { date = Date() }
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
    @Bindable var filters: LiveTVFilters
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
        VStack(alignment: .leading, spacing: 16) {
            header
            if let source = store.selected {
                page(source)
            } else if stage >= .header {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Add your channel lineup").font(FFont.section.weight(.semibold))
                    Text("Connect an M3U playlist or Xtream account. An XMLTV guide adds now and next listings.")
                        .font(FFont.body).foregroundStyle(Theme.ink2)
                }.padding(.vertical, 36)
                Spacer(minLength: 0)
            } else { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
        .task(id: store.guide.schedules.isEmpty ? nil : probe?.guideInterval ?? 60) {
            if !store.guide.schedules.isEmpty { await clock.run(interval: probe?.guideInterval ?? 60) }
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
            filters.result = nil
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
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(verbatim: String(localized: "Live TV")).font(FFont.page.weight(.bold)).fixedSize()
                if stage >= .header, let source = store.selected {
                    Text(sourceLine(source))
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.ink2)
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 12)
                if stage >= .header {
                    LiveTVSourceControls(store: store, sources: store.document.sources, selected: store.selected,
                                         loading: store.loading, showEditorButton: stage >= .controls, problem: $problem,
                                         refresh: { revision = UUID() },
                                         saved: { playback.stop(); revision = UUID() })
                }
            }.frame(minHeight: 32)
            if stage >= .header, store.selected != nil { status }
        }
    }

    @ViewBuilder private var status: some View {
        if store.loading { ProgressView(String(localized: "Loading channels…")).controlSize(.small) }
        if let error = store.error { retryRow(error) { revision = UUID() } }
        if let error = store.guideError {
            retryRow(error) {
                guard !store.guideLoading else { return }
                guideTask?.cancel()
                guideTask = Task { await store.loadGuide() }
            }
        } else if store.guideLoading {
            Text("Loading programme guide…").font(FFont.caption).foregroundStyle(Theme.ink2)
        }
    }

    private func sourceLine(_ source: IPTVSource) -> String {
        var parts = [source.kind.rawValue]
        let count = store.channels.count
        if count > 0 || !store.loading { parts.append(count.formatted() + (count == 1 ? " channel" : " channels")) }
        if store.skipped > 0 { parts.append("\(store.skipped.formatted()) unsupported skipped") }
        if let fetched = store.guideFetchedAt { parts.append("guide " + liveTVTime(fetched)) }
        return parts.joined(separator: " · ")
    }

    private func retryRow(_ error: String, action: @escaping () -> Void) -> some View {
        HStack { Text(error).font(FFont.caption).foregroundStyle(Theme.warn); Button("Retry", action: action) }
    }

    // MARK: Page

    @ViewBuilder private func page(_ source: IPTVSource) -> some View {
        let index = store.channelIndex
        let marks = store.favoriteIDs
        let request = LiveTVFilters.Request(lineup: index.id, group: filters.group, query: filters.query,
                                            favorites: filters.favorites ? marks : nil)
        let filtered = filters.result.flatMap { $0.request == request ? $0.channels : nil }
        let rows = request.needsFiltering
            ? filtered ?? IPTVChannelRows(index: index, positions: []) : index.channels(in: request.group)
        let playing = playback.channel
        if stage >= .hero {
            LiveTVHero(playback: playback, schedule: playing.flatMap { store.guide.schedule(for: $0) },
                       number: playing.flatMap { index.position(of: $0.id) }.map { $0 + 1 },
                       isFavorite: playing.map { marks.contains($0.id) } ?? false,
                       guideLoading: store.guideLoading, clock: clock,
                       toggleFavorite: { channel in apply { try store.toggleFavorite(channel) } },
                       tune: { channel in PlayerBridge.shared.stop(); playback.tune(channel) })
        }
        if stage >= .strip {
            LiveTVGroupStrip(groups: index.groups, counts: index.groupCounts, all: index.channels.count,
                             favorites: index.favoriteCount(marks), filters: filters)
        }
        if stage >= .grid {
            let state: LiveTVGridState = if store.loading && index.channels.isEmpty { .loading }
                else if !rows.isEmpty { .rows }
                else if request.needsFiltering && filtered == nil { .pending }
                else if store.error != nil { .pending }
                else if !request.needsFiltering && request.group.isEmpty { .empty("No supported live channels in this source.") }
                else { .empty("No matching channels.") }
            LiveTVGuideGrid(rows: rows, guide: store.guide, favorites: marks, playingID: playing?.id, clock: clock,
                            probe: probe, rowLimit: stage == .rows ? .max : stage == .firstRows ? 4 : 0,
                            state: state, resetKey: request,
                            play: { channel in PlayerBridge.shared.stop(); playback.tune(channel) },
                            toggleFavorite: { channel in apply { try store.toggleFavorite(channel) } })
                .frame(maxHeight: .infinity, alignment: .top)
                .task(id: request) {
                    guard request.needsFiltering, filtered == nil,
                          let rows = try? await index.matches(group: request.group, query: request.query,
                                                              favorites: request.favorites),
                          !Task.isCancelled else { return }
                    filters.result = LiveTVFilters.Result(request: request, channels: rows)
                }
        } else {
            Spacer(minLength: 0)
        }
    }

    private func apply(_ operation: () throws -> Void) { do { try operation() } catch { problem = error.localizedDescription } }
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

    // The menus are available with the header. Keep the editor and its
    // presentations with the Add button, independent of the selected source.
    private var addSource: some View {
        PillButton(title: "Add source", icon: "plus", height: 32) { editor = Editor(source: nil) }
            .fixedSize()
            .environment(\.flatControls, true)
            .sheet(item: $editor) { edit in
                IPTVSourceEditor(source: edit.source, connection: edit.source.flatMap { store.connection($0.id) } ?? .init()) { name, kind, connection in
                    try store.save(id: edit.source?.id, name: name, kind: kind, connection: connection)
                    saved()
                }
            }
            .confirmationDialog("Remove this Live TV source from this profile?",
                                isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                                presenting: removal) { source in
                Button("Remove source", role: .destructive) { apply { try store.remove(source.id) } }
            }
            .alert("Live TV", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") { problem = nil }
            } message: { Text(problem ?? "") }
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
    let toggleFavorite: (IPTVChannel) -> Void
    let tune: (IPTVChannel) -> Void
    @State private var width: CGFloat = 0

    var body: some View {
        let wide = width == 0 || width >= 860
        let pictureWidth = wide ? min(600, max(320, (width - 28) * 0.42)) : min(max(width, 1), 560)
        let pictureHeight = (pictureWidth * 9 / 16).rounded()
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 28))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        layout {
            picture.frame(width: pictureWidth, height: pictureHeight)
            facts(wide: wide).padding(.top, wide ? 8 : 0)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: wide ? pictureHeight : nil, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width = $0 }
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

// MARK: - Group strip

private struct LiveTVGroupStrip: View {
    let groups: [String]
    let counts: [Int]
    let all: Int
    let favorites: Int
    @Bindable var filters: LiveTVFilters

    var body: some View {
        HStack(spacing: 16) {
            // Lazy: a 300-group lineup builds only the pills in view.
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    LiveTVPill(title: "Favourites", count: favorites, isOn: filters.favorites) { filters.favorites.toggle() }
                    LiveTVPill(title: "All", count: all, isOn: filters.group.isEmpty) { filters.group = "" }
                    ForEach(groups.indices, id: \.self) { slot in
                        let group = groups[slot]
                        LiveTVPill(title: group, count: counts[slot], isOn: filters.group == group) { filters.group = group }
                    }
                }.padding(.vertical, 3).padding(.horizontal, 2)
            }
            .frame(height: 36)
            .scrollIndicators(.never)
            TextField(String(localized: "Find a channel"), text: $filters.query)
                .textFieldStyle(.roundedBorder).frame(minWidth: 140, idealWidth: 220, maxWidth: 260)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct LiveTVPill: View {
    let title: String
    let count: Int
    let isOn: Bool
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 13, weight: isOn ? .semibold : .regular)).lineLimit(1)
                Text(count.formatted()).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(isOn ? Theme.canvas.opacity(0.6) : Theme.ink3)
            }
            .foregroundStyle(isOn ? Theme.canvas : Theme.ink2)
            .padding(.horizontal, 13).frame(height: 30)
            .background(Capsule().fill(isOn ? Theme.ink : (hovering ? Theme.fill2 : Theme.fill)))
            .overlay { if focused { Capsule().strokeBorder(isOn ? Theme.canvas : Theme.ink, lineWidth: 1.5).padding(isOn ? 2 : 0) } }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($focused).focusEffectDisabled()
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityValue(count == 1 ? "1 channel" : "\(count) channels")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - Guide grid

private enum LiveTVGridState: Equatable {
    case rows, loading, pending, empty(String)
}

/// A virtualized guide. The content frame is `rows.count × rowHeight` tall,
/// but only the rows in the viewport (plus overscan) exist as views, keyed
/// by slot. A 30k lineup and a 4-row group cost the same per turn.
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

    static let rowHeight: CGFloat = 44
    static let rulerHeight: CGFloat = 32

    @State private var width: CGFloat = 0
    @State private var viewport: CGFloat = 0
    @State private var topRow = 0
    @State private var shift = 0
    @State private var selection: Int?
    @State private var scroll = ScrollPosition(edge: .top)
    @FocusState private var focused: Bool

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
            // Filtering changes the rows, not the scroll view or its focus.
            case .rows, .pending: list(window, now: now, column: column, timeline: timeline, hasGuide: hasGuide)
            case .loading: skeleton(column: column, timeline: timeline)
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
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width = $0 }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.downArrow) { move(by: 1) }
        .onKeyPress(.upArrow) { move(by: -1) }
        .onKeyPress(.pageDown) { move(by: max(1, Int(viewport / Self.rowHeight) - 1)) }
        .onKeyPress(.pageUp) { move(by: -max(1, Int(viewport / Self.rowHeight) - 1)) }
        .onKeyPress(.return) { playSelection() }
        .onKeyPress(.space) { playSelection() }
        .onChange(of: resetKey) { _, _ in
            selection = nil
            scroll.scrollTo(edge: .top)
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
            Canvas { context, size in
                let font = Font.system(size: 11, design: .monospaced)
                let clock = nowX.map { _ in
                    context.resolve(Text(verbatim: liveTVTime(now)).font(font.weight(.semibold)))
                }
                var layout = LiveTVRulerLayout(width: size.width, nowX: nowX,
                                               nowWidth: clock?.measure(in: size).width ?? 0)
                for tick in window.ticks {
                    let x = window.x(tick, width: timeline)
                    var text = context.resolve(Text(verbatim: liveTVTime(tick)).font(font))
                    guard layout.placeTick(at: x, labelWidth: text.measure(in: size).width) else { continue }
                    text.shading = .color(Theme.ink3)
                    context.draw(text, at: CGPoint(x: x, y: size.height / 2), anchor: .leading)
                }
                if var clock, let x = layout.now?.lowerBound {
                    clock.shading = .color(Theme.lamp)
                    context.draw(clock, at: CGPoint(x: x, y: size.height / 2), anchor: .leading)
                }
            }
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

    // MARK: Rows

    private func list(_ window: LiveTVGuideWindow, now: Date, column: CGFloat, timeline: CGFloat, hasGuide: Bool) -> some View {
        let built = LiveTVRowWindow(offset: CGFloat(topRow) * Self.rowHeight, viewport: viewport,
                                    rowHeight: Self.rowHeight, total: min(rows.count, rowLimit))
        let count = rows.count
        return ScrollView(.vertical) {
            VStack(spacing: 0) {
                ForEach(built.range, id: \.self) { slot in
                    let channel = rows[slot]
                    LiveTVGuideRow(channel: channel, number: rows.position(at: slot) + 1,
                                   schedule: guide.schedule(for: channel), window: window, now: now,
                                   column: column, timeline: timeline, hasGuide: hasGuide,
                                   isFavorite: favorites.contains(channel.id), isPlaying: channel.id == playingID,
                                   isSelected: focused && selection == slot, probe: probe,
                                   play: { play(channel) }, toggleFavorite: { toggleFavorite(channel) })
                        .equatable()
                        .frame(height: Self.rowHeight)
                }
            }
            .offset(y: CGFloat(built.first) * Self.rowHeight)
            .frame(height: CGFloat(count) * Self.rowHeight, alignment: .top)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollPosition($scroll)
        .onScrollGeometryChange(for: Int.self) { geometry in
            Int((max(0, geometry.contentOffset.y + geometry.contentInsets.top) / Self.rowHeight).rounded(.down))
        } action: { _, row in topRow = row }
        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { viewport = $0 }
    }

    private func skeleton(column: CGFloat, timeline: CGFloat) -> some View {
        let widths: [CGFloat] = [112, 84, 128, 96, 104, 72]
        return Canvas { context, _ in
            let fill = GraphicsContext.Shading.color(Theme.surface)
            for (slot, width) in widths.enumerated() {
                let y = CGFloat(slot) * Self.rowHeight
                let channel = CGRect(x: 36, y: y + 17, width: width, height: 10)
                let programme = CGRect(x: column + 2, y: y + 4, width: max(0, timeline - 4), height: 36)
                context.fill(Path(roundedRect: channel, cornerRadius: 3), with: fill)
                context.fill(Path(roundedRect: programme, cornerRadius: 6), with: fill)
            }
        }
        .frame(height: CGFloat(widths.count) * Self.rowHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading channels")
    }

    // MARK: Keyboard

    private func move(by delta: Int) -> KeyPress.Result {
        let count = min(rows.count, rowLimit)
        guard count > 0 else { return .ignored }
        let base = selection ?? (delta > 0 ? topRow - 1 : topRow + 1)
        let slot = min(count - 1, max(0, base + delta))
        selection = slot
        let visible = max(1, Int(viewport / Self.rowHeight))
        if slot < topRow {
            scroll.scrollTo(y: CGFloat(slot) * Self.rowHeight)
        } else if slot >= topRow + visible {
            scroll.scrollTo(y: CGFloat(slot - visible + 1) * Self.rowHeight)
        }
        return .handled
    }

    private func playSelection() -> KeyPress.Result {
        guard let selection, selection < rows.count else { return .ignored }
        play(rows[selection])
        return .handled
    }
}

private struct LiveTVGuideRow: View, Equatable {
    let channel: IPTVChannel
    let number: Int
    let schedule: IPTVGuide.Schedule?
    let window: LiveTVGuideWindow
    let now: Date
    let column: CGFloat
    let timeline: CGFloat
    let hasGuide: Bool
    let isFavorite: Bool
    let isPlaying: Bool
    let isSelected: Bool
    let probe: LiveTVRenderProbe?
    let play: () -> Void
    let toggleFavorite: () -> Void
    @State private var hovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.channel == rhs.channel && lhs.number == rhs.number && lhs.schedule === rhs.schedule
            && lhs.window == rhs.window && lhs.now == rhs.now && lhs.column == rhs.column
            && lhs.timeline == rhs.timeline && lhs.hasGuide == rhs.hasGuide && lhs.isFavorite == rhs.isFavorite
            && lhs.isPlaying == rhs.isPlaying && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        // Only rows in the viewport exist, so only they follow the clock.
        let _ = schedule.map { _ in probe?.refreshed() }
        let cells = schedule.map { window.cells($0.programmes(from: window.start, to: window.end), width: timeline) } ?? []
        let current = cells.first { $0.isCurrent(at: now) }?.programme
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: play) {
                    HStack(spacing: 0) {
                        Text(number, format: .number.grouping(.never)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.ink3)
                            .lineLimit(1).frame(width: 40, alignment: .leading)
                        Text(channel.name).font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isPlaying ? Theme.ink : Theme.ink.opacity(0.9)).lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    .frame(maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play " + channel.name)
                .accessibilityValue(current.map { "On now, " + $0.title } ?? "")
                Button(action: toggleFavorite) {
                    Image(systemName: isFavorite ? "star.fill" : "star").font(.system(size: 12))
                        .foregroundStyle(isFavorite ? Theme.ink2 : Theme.ink3)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isFavorite || hovering || isSelected ? 1 : 0)
                .padding(.trailing, 12)
                .accessibilityLabel("Toggle favorite for " + channel.name)
                .accessibilityValue(isFavorite ? "Favourite" : "")
            }
            .frame(width: column, alignment: .leading)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.ink, lineWidth: 1.5).padding(.vertical, 4)
                }
            }
            Button(action: play) { programmes(cells) }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
        }
        .frame(width: column + timeline, height: 44, alignment: .leading)
        .background(isPlaying ? Theme.ink.opacity(0.035) : hovering ? Theme.ink.opacity(0.025) : .clear)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.ink.opacity(0.05)).frame(height: 1) }
        .onHover { hovering = $0 }
    }

    @ViewBuilder private func programmes(_ cells: [LiveTVGuideCell]) -> some View {
        ZStack(alignment: .topLeading) {
            if schedule == nil {
                if hasGuide {
                    RoundedRectangle(cornerRadius: 6).fill(Theme.surface.opacity(0.5))
                        .overlay(alignment: .leading) {
                            Text("No guide").font(.system(size: 12)).foregroundStyle(Theme.ink3).padding(.horizontal, 10)
                        }
                        .frame(width: max(0, timeline - 4), height: 36).offset(x: 2, y: 4)
                } else if !channel.group.isEmpty {
                    Text(channel.group).font(FFont.caption).foregroundStyle(Theme.ink3).lineLimit(1)
                        .frame(height: 44)
                }
            } else {
                LiveTVProgrammeStrip(cells: cells, now: now, nowX: window.x(now, width: timeline), isPlaying: isPlaying)
                    .equatable()
            }
        }
        .frame(width: timeline, height: 44, alignment: .topLeading)
        .clipped()
        .contentShape(Rectangle())
    }
}

/// The whole timeline is one play button. Draw its noninteractive contents
/// together so search and group changes need only one layout per visible row.
/// The channel button still exposes the current programme to VoiceOver.
private struct LiveTVProgrammeStrip: View, Equatable {
    let cells: [LiveTVGuideCell]
    let now: Date
    let nowX: CGFloat
    let isPlaying: Bool

    var body: some View {
        Canvas { context, _ in
            for cell in cells where cell.frame.width > 0 {
                draw(cell, in: &context)
            }
        }
        .lineLimit(1)
    }

    private func draw(_ cell: LiveTVGuideCell, in context: inout GraphicsContext) {
        let programme = cell.programme
        let live = cell.isCurrent(at: now)
        let frame = cell.frame
        let shape = Path(roundedRect: frame, cornerRadius: 6, style: .continuous)
        context.fill(shape, with: .color(live ? Theme.raised : Theme.surface))
        if frame.width > 1 {
            let border = Path(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 5.5, style: .continuous)
            context.stroke(border, with: .color(Theme.ink.opacity(live && isPlaying ? 0.14 : 0.06)), lineWidth: 1)
        }
        if live && isPlaying {
            var progress = context
            progress.clip(to: shape)
            let underline = CGRect(x: frame.minX, y: frame.maxY - 2, width: cell.progressWidth(nowX: nowX), height: 2)
            progress.fill(Path(underline), with: .color(Theme.lamp))
        }
        guard frame.width >= 28 else { return }
        let lineSize = CGSize(width: frame.width, height: 22)
        var title = context.resolve(Text(verbatim: programme.title).font(.system(size: 13)))
        title.shading = .color(live ? Theme.ink : programme.stop <= now ? Theme.ink3 : Theme.ink2)
        let time = frame.width >= 140
            ? context.resolve(Text(verbatim: liveTVTime(programme.start)).font(.system(size: 11, design: .monospaced)))
            : nil
        let titleFrame = cell.titleFrame(size: title.measure(in: lineSize), timeWidth: time?.measure(in: lineSize).width)
        context.draw(title, in: titleFrame)
        if var time {
            time.shading = .color(Theme.ink3)
            context.draw(time, at: CGPoint(x: titleFrame.maxX + 8, y: frame.midY), anchor: .leading)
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
