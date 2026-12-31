import Foundation
import SwiftUI
import AppKit
import Combine

struct StreamButtonPreheat {
    let id: String
    let intent: PreheatPlayback

    static func permitsHover(explicit: Bool, picked: Bool, autoplay: StreamAutoplayMode?,
                             replacing: Bool, inPlayer: Bool, playing: Bool, external: Bool) -> Bool {
        !replacing && !inPlayer && !playing && !external && (explicit || picked || autoplay == .manual)
    }

    // ScoredStream.id can contain signed URLs. The predictor only needs an
    // opaque, process-local identity that changes with the link or position.
    static func id(for row: ScoredStream, target: DetailSourceTarget, startOver: Bool) -> String {
        var hash = Hasher()
        hash.combine(target)
        hash.combine(row.id)
        hash.combine(row.stream.url)
        hash.combine(startOver)
        return "stream/" + String(hash.finalize(), radix: 16)
    }

    static func allowsLink(_ stream: Stream) -> Bool {
        stream.availability.canStartAutomatically && QuickStart.isLinkStream(stream) && TorrentSource.identity(stream) == nil
    }
}

/// One owner for the existing hover/focus delay and a possible early prediction.
/// A late exit from the previous row must not cancel the next row's task.
@MainActor
final class StreamHoverWarmup {
    private var current: String?
    private var claimed = false
    private var scrolling = false
    var task: Task<Void, Never>?

    func setScrolling(_ moving: Bool) {
        if moving { cancel() }
        scrolling = moving
    }

    func update(_ id: String, hot: Bool) -> Bool {
        guard !scrolling else { return false }
        guard hot else {
            if current == id { cancel() }
            return false
        }
        guard id != current else { return false }
        cancel()
        current = id
        return true
    }

    func claim(_ id: String, predicted: Bool) -> Bool {
        guard current == id, !claimed else { return false }
        claimed = true
        if predicted { task?.cancel() }
        task = nil
        return true
    }

    func cancel() {
        task?.cancel()
        task = nil
        current = nil
        claimed = false
        scrolling = false
    }
}

struct StreamListView: View {
    let item: MediaItem
    var video: Video? = nil
    var onClose: (() -> Void)? = nil
    var initialStartFromBeginning: Bool? = nil
    var explicitSelection = false
    var choosingReplacement = false
    var replacementPosition: Double? = nil
    var resumeRepair: ResumeRepairAttempt? = nil
    /// Fixed sheet height so loading content never decides the initial size.
    var sheetHeight: CGFloat = 620
    var containerWidth: CGFloat = 1440
    var roomRelease: PartyReleaseHint? = nil
    var originalLanguage: String? = nil
    let episodeRuntime: Double?
    /// A source chosen from the active player's side panel must still belong
    /// to that session at selection time, including after delayed responses.
    private let playerPanel: PlayerCatalogPresentation?
    private let desktopSourceScale: CGFloat?
    private let snapshotStreams: [ScoredStream]?
    private let detailVisit: DetailSourceVisit?
    @State private var bookmark: DetailSourceBookmark

    @ObservedObject private var settings = Settings.shared
    private let player = PlayerBridge.shared
    @State private var isPlaying = false
    @State private var playbackFailed = false
    @State private var historyEntry: WatchHistoryEntry?
    @ObservedObject private var externalPlayer = ExternalPlayerLauncher.shared
    @StateObject private var loader: StreamsLoader
    @State private var projection = DetailSourceProjection()
    @State private var memoryReady = false
    @State private var pickerTimelineID: UUID?
    @State private var retryTask: Task<Void, Never>?
    @State private var startingTask: Task<Void, Never>?
    @State private var hasInteracted = false
    private let sharesLoader: Bool
    private let reloadShared: (() -> Void)?
    @State private var rowBudget = 0
    private static let stagedRowCount = 8

    private var showsRows: Bool {
        guard loader.hasRequested(item: item, video: video, settings: settings) else { return false }
        if loader.streams.isEmpty { return loader.errorMessage != nil || loader.emptyMessage != nil }
        return projection.request?.target == target && rowBudget > 0
    }

    @State private var startingID: String?
    @State private var hoverWarmup = StreamHoverWarmup()
    @State private var autoPlayTask: Task<Void, Never>?
    @State private var discoveryTimer: Task<Void, Never>?
    @State private var discoveryElapsed = false
    @State private var userPickedStream = false
    @State private var showingSettings = false
    @State private var infoStream: ScoredStream?
    @State private var startFromBeginning = false
    @State private var autoplayCountdown: Int?
    @State private var rememberedSource: RememberedStreamSource?
    @State private var focusRestored = false
    @State private var restoringRow: String?
    @FocusState private var providerFocus: DetailSourceBookmark.Focus?
    @FocusState private var focusedStream: String?
    @FocusState private var searchFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.detailContentVisible) private var detailVisible

    // An embedded catalogue belongs to the player even while the browse
    // surface is suspended. Only the Details picker follows tab visibility.
    private var contentVisible: Bool {
        guard let detailVisit else { return playerPanel == nil ? detailVisible : screenIsActive }
        return detailVisible && detailVisit.active && detailVisit.target == target
    }

    private var acceptsPlayback: Bool {
        screenIsActive && contentVisible && detailVisit?.acceptsPlayback != false
    }

    private struct Work<Input: Equatable>: Equatable {
        let input: Input
        let visit: ObjectIdentifier?
    }

    private func work<Input: Equatable>(_ input: Input) -> Work<Input>? {
        contentVisible ? Work(input: input, visit: detailVisit.map { ObjectIdentifier($0) }) : nil
    }

    /// `loader`: the list the page behind already holds for this same title or
    /// episode. Without one the picker asks the addons itself.
    init(item: MediaItem, video: Video? = nil, onClose: (() -> Void)? = nil,
         initialStartFromBeginning: Bool? = nil, explicitSelection: Bool = false,
         choosingReplacement: Bool = false, replacementPosition: Double? = nil,
         resumeRepair: ResumeRepairAttempt? = nil, sheetHeight: CGFloat = 620,
         containerWidth: CGFloat = 1440, roomRelease: PartyReleaseHint? = nil,
         originalLanguage: String? = nil, episodeRuntime: Double? = nil, loader: StreamsLoader? = nil,
         reloadShared: (() -> Void)? = nil, playerPanel: PlayerCatalogPresentation? = nil,
         desktopSourceScale: CGFloat? = nil, snapshotStreams: [ScoredStream]? = nil,
         detailVisit: DetailSourceVisit? = nil) {
        self.item = item
        self.video = video
        self.onClose = onClose
        self.initialStartFromBeginning = initialStartFromBeginning
        self.explicitSelection = explicitSelection
        self.choosingReplacement = choosingReplacement
        self.replacementPosition = replacementPosition
        self.resumeRepair = resumeRepair
        self.sheetHeight = sheetHeight
        self.containerWidth = containerWidth
        self.roomRelease = roomRelease
        self.originalLanguage = originalLanguage
        self.episodeRuntime = episodeRuntime
        self.playerPanel = playerPanel
        self.desktopSourceScale = desktopSourceScale
        self.detailVisit = detailVisit
        _bookmark = State(initialValue: detailVisit?.bookmark ?? DetailSourceBookmark())
        self.snapshotStreams = SnapshotHarness.isActive ? snapshotStreams : nil
        sharesLoader = loader != nil
        self.reloadShared = reloadShared
        _loader = StateObject(wrappedValue: loader ?? StreamsLoader())
    }

    private var playbackTitle: String {
        if let video, let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode) {
            let name = video.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return "\(item.name) \(code)\(name.isEmpty ? "" : " \(name)")"
        }
        return item.name
    }

    private var target: DetailSourceTarget {
        DetailSourceTarget(item: item, video: video, profile: settings.activeProfileID)
    }

    private var query: DetailSourceQuery {
        bookmark.applyFilters(to: DetailSourceQuery(target: target, version: loader.streamsVersion,
            selection: settings.streamSelection, displaySelection: displaySelection, remembered: rememberedSource,
            roomRelease: roomRelease, groupByProvider: desktopSourceScale != nil || playerPanel != nil))
    }

    var body: some View {
        pickerCommands
            .task(id: work(target)) { if contentVisible { await loadPicker() } }
            .task(id: work(query)) { if contentVisible { await prepareRows() } }
            .onChange(of: loader.settledTarget) { _, settled in
                if screenIsActive, settled == target, memoryReady { finishLookup() }
            }
            .onReceive(WatchHistory.shared.$entries) { entries in
                if contentVisible { updateHistory(entries) }
            }
            .onChange(of: settings.streamSelection) { _, _ in hoverWarmup.cancel(); cancelAutoplay() }
            .onChange(of: startFromBeginning) { _, _ in hoverWarmup.cancel() }
            .onChange(of: settings.playback.upNext) { _, _ in cancelAutoplay() }
            .onChange(of: contentVisible) { _, visible in if !visible { stopTasks() } }
            .onChange(of: acceptsPlayback) { _, active in
                if !active {
                    hoverWarmup.cancel()
                    suspendAutoplay()
                    focusRestored = false
                } else if memoryReady && (discoveryElapsed || loader.settledTarget == target) {
                    scheduleAutoPlay()
                }
            }
            .onDisappear(perform: stopTasks)
            .sheet(isPresented: $showingSettings) { StreamsSettingsScreen(onBack: { showingSettings = false }) }
            .sheet(item: $infoStream) { StreamInfoSheet(scored: $0) }
    }

    // Embedded pickers let the owning Details or player route consume Back.
    // A standalone sheet needs its own command handler.
    @ViewBuilder private var pickerCommands: some View {
        if detailVisit != nil || playerPanel != nil {
            lifecycle
        } else {
            lifecycle
                .onKeyPress(keys: [.escape], phases: .down) { _ in closePicker(); return .handled }
                .onExitCommand(perform: closePicker)
        }
    }

    private var lifecycle: some View {
        panelBody
            .task(id: focusDestination) { await restorePickerFocus() }
            .onChange(of: focusedStream) { _, id in
                if acceptsPlayback, let id { bookmark.focus = .stream(id) }
            }
            .onChange(of: searchFocused) { _, focused in
                if acceptsPlayback, focused { bookmark.focus = .search }
            }
            .onChange(of: providerFocus) { _, focus in
                if acceptsPlayback, let focus { bookmark.focus = focus }
            }
            .background {
                if screenIsActive {
                    // Ignore frame and telemetry publishes. Only these two
                    // changes affect the content of a visible source panel.
                    Color.clear
                        .onReceive(player.$isRunning.removeDuplicates()) { running in
                            if isPlaying != running { isPlaying = running }
                            if running && startingID != nil { startingID = nil }
                        }
                        .onReceive(player.$state.removeDuplicates()) { state in
                            let failed: Bool
                            if case .failed = state { failed = true } else { failed = false }
                            if playbackFailed != failed { playbackFailed = failed }
                        }
                }
            }
            .simultaneousGesture(TapGesture().onEnded { cancelAutoplay() })
            .onKeyPress { _ in cancelAutoplay(); return .ignored }
    }

    private var focusDestination: DetailSourceBookmark.Focus? {
        guard detailVisit != nil, acceptsPlayback, !focusRestored, !showingSettings, infoStream == nil,
              desktopSourceScale != nil || showsRows else { return nil }
        let settled = loader.settledTarget == target && (loader.streams.isEmpty || projection.request == query)
        return bookmark.restoredFocus(in: projection, settled: settled, desktop: desktopSourceScale != nil)
    }

    private func restorePickerFocus() async {
        guard let destination = focusDestination else { return }
        if case .stream = destination, desktopSourceScale == nil { rowBudget = .max }
        await BrowseMount.afterLayout()
        guard !Task.isCancelled, focusDestination == destination else { return }
        switch destination {
        case .search: searchFocused = true
        case .provider, .resolution: providerFocus = destination
        case .stream(let id):
            restoringRow = id
            focusedStream = id
        }
        focusRestored = true
    }

    private func stopTasks() {
        focusRestored = false
        if let pickerTimelineID {
            player.dismissPickerTimeline(pickerTimelineID)
            self.pickerTimelineID = nil
        }
        if !sharesLoader { loader.cancelPending() }
        hoverWarmup.cancel()
        retryTask?.cancel()
        startingTask?.cancel()
        if startingID != nil { startingID = nil }
        suspendAutoplay()
    }

    @ViewBuilder private var panelBody: some View {
        if let playerPanel {
            playbackSources(playerPanel)
        } else if let desktopSourceScale {
            desktopSources(desktopSourceScale)
        } else {
            detailsSources
        }
    }

    /// Both presentations use the same source request, preference projection
    /// and selection path. The player never warms a hovered alternative or
    /// automatically changes source while the viewer is choosing.
    private func playbackSources(_ panel: PlayerCatalogPresentation) -> some View {
        let scale = NuvioDesktop.scale(width: 1_600, height: sheetHeight)
        let rows = projection.streams
        return VStack(alignment: .leading, spacing: 16 * scale) {
            PlayerPanelHeader(text: panel.selection == nil ? "Sources" : "Streams",
                              scale: scale, close: { panel.close() })
            HStack(spacing: 12 * scale) {
                if panel.selection != nil {
                    Button { panel.back() } label: { Image(systemName: "chevron.backward") }
                        .buttonStyle(.plain).accessibilityLabel(NuvioText.string("Back"))
                }
                Text(playbackTitle).font(NuvioDesktop.font(16 * scale)).lineLimit(1).foregroundStyle(Theme.ink2)
            }
            HStack(spacing: 10 * scale) {
                providerFilters(scale)
                Button { if panel.route.current { refresh() } } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 40 * scale, height: 40 * scale)
                }
                .buttonStyle(.plain).disabled(loader.isLoading).accessibilityLabel(NuvioText.string("Refresh"))
            }.fixedSize(horizontal: false, vertical: true)
            if !showsRows {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                Text(loader.errorMessage ?? loader.emptyMessage ?? NuvioText.string("No streams found"))
                    .foregroundStyle(Theme.ink2).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                nuvioResults(scale, inPlayer: true)
            }
        }
        .padding(24 * scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func providerFilters(_ scale: CGFloat) -> some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12 * scale) {
                    PlayerPanelChip(title: NuvioText.string("All"), selected: bookmark.provider == nil, scale: scale) {
                        if bookmark.provider != nil { selectProvider(nil) }
                    }
                    .focused($providerFocus, equals: .provider(nil))
                    .id(DetailSourceBookmark.Focus.provider(nil))
                    ForEach(allProviderGroups) { group in
                        PlayerPanelChip(title: group.name, selected: bookmark.provider == group.id, scale: scale) {
                            if bookmark.provider != group.id { selectProvider(group.id) }
                        }
                        .focused($providerFocus, equals: .provider(group.id))
                        .id(DetailSourceBookmark.Focus.provider(group.id))
                    }
                }
                .padding(.vertical, 4 * scale)
            }
            .onChange(of: providerFocus) { _, focus in
                if let focus { reader.scrollTo(focus) }
            }
        }
        .frame(height: 48 * scale)
    }

    private func desktopSources(_ scale: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12 * scale) {
            desktopSourceHeader(scale)
            providerFilters(scale)
            if bookmark.showsSearch {
                TextField("Find a source", text: $bookmark.search)
                    .textFieldStyle(.roundedBorder)
                    .font(NuvioDesktop.font(14 * scale))
                    .focused($searchFocused)
                    .onSubmit { focusedStream = visibleStreams.first?.id }
            }
            resumeBanner
            nuvioResults(scale, inPlayer: false)
        }
        .padding(.horizontal, 20 * scale)
        .padding(.top, 18 * scale)
        .frame(width: containerWidth, height: sheetHeight, alignment: .topLeading)
        .preference(key: PreheatSourcePickerKey.self, value: canPredictSource)
    }

    private func desktopSourceHeader(_ scale: CGFloat) -> some View {
        HStack(spacing: 8 * scale) {
            Text(NuvioText.string("Sources"))
                .font(NuvioDesktop.font(22 * scale, .semibold)).foregroundStyle(Theme.ink)
                .lineLimit(1).minimumScaleFactor(0.75).accessibilityAddTraits(.isHeader)
            if loader.isLoading || loader.pendingPlugins > 0 { FLoader() }
            Spacer(minLength: 0)
            Droplet(icon: "magnifyingglass", size: 36 * scale, isOn: bookmark.showsSearch,
                    accessibilityTitle: "Find a source") {
                cancelAutoplay()
                bookmark.showsSearch.toggle()
                if bookmark.showsSearch { searchFocused = true }
                else { bookmark.search = "" }
            }
            .keyboardShortcut("f", modifiers: .command)
            Droplet(icon: "arrow.clockwise", size: 36 * scale, accessibilityTitle: "Refresh sources", action: refresh)
                .disabled(loader.isLoading)
            Menu {
                Button("Source settings") { cancelAutoplay(); showingSettings = true }
                Divider()
                ForEach(["All resolutions", "2160p", "1080p", "720p"], id: \.self) { label in
                    let quality: String? = label == "All resolutions" ? nil : label
                    Button {
                        cancelAutoplay()
                        bookmark.resolution = quality
                    } label: {
                        if bookmark.resolution == quality { Label(label, systemImage: "checkmark") }
                        else { Text(label) }
                    }
                }
                Divider()
                Button("Clear filters", action: clearFilters)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .frame(width: 36 * scale, height: 36 * scale).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .accessibilityLabel("Source filters and settings")
        }
        .frame(height: 40 * scale)
    }

    private func nuvioResults(_ scale: CGFloat, inPlayer: Bool) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12 * scale) {
                    if !inPlayer { statusBanner }
                    if !showsRows {
                        desktopLoading(scale)
                    } else if loader.streams.isEmpty {
                        emptySources
                    } else if projection.streams.isEmpty {
                        Text(NuvioText.string("No streams found"))
                            .font(NuvioDesktop.font(15 * scale)).foregroundStyle(Theme.ink2)
                        Button(NuvioText.string("Clear filters"), action: clearFilters)
                    } else {
                        ForEach(projection.streams) { row in
                            nuvioCard(row, scale: scale, inPlayer: inPlayer)
                                .id(row.id)
                        }
                    }
                    if hiddenStreamCount > 0 && !bookmark.showAll {
                        Button(NuvioText.string("Show all")) { cancelAutoplay(); bookmark.showAll = true }
                    }
                    if !inPlayer && !loader.streams.isEmpty { addonErrors }
                }
                .padding(.bottom, 16 * scale)
                .nuvioStickScrollTarget()
            }
            .modifier(DetailSourceScroll(memory: detailVisit?.bookmark.scroll, active: acceptsPlayback))
            .onScrollPhaseChange { _, phase in
                hoverWarmup.setScrolling(phase == .interacting || phase == .decelerating)
            }
            .onChange(of: focusedStream) { _, id in
                if let id, id != restoringRow { reader.scrollTo(id) }
                restoringRow = nil
            }
        }
    }

    private func nuvioCard(_ row: ScoredStream, scale: CGFloat, inPlayer: Bool) -> some View {
        let info = { cancelAutoplay(); infoStream = row }
        return NuvioSourceCard(scored: row, scale: scale, isStarting: startingID == row.id,
                               onSelect: { play(row) }, focus: $focusedStream,
                               onMove: { moveFocus($0, from: row) }, onInfo: info,
                               preheat: inPlayer ? nil : sourcePreheat(for: row),
                               onWarm: { hot in if !inPlayer { scheduleWarm(row, hot: hot) } }) {
            if inPlayer {
                Button(action: info) {
                    Image(systemName: "info.circle").frame(width: 32 * scale, height: 32 * scale)
                }
                .buttonStyle(.plain).accessibilityLabel("Stream info")
            } else {
                streamMenu(row, providers: allProviderGroups)
            }
        }
        .contextMenu {
            if inPlayer { Button("Stream info", action: info) }
            else { streamActions(row, providers: allProviderGroups) }
        }
    }

    private func desktopLoading(_ scale: CGFloat) -> some View {
        ForEach(0..<4, id: \.self) { index in
            VStack(alignment: .leading, spacing: 10 * scale) {
                if loader.pendingAddonNames.indices.contains(index) {
                    Text(loader.pendingAddonNames[index]).font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.ink2)
                } else { placeholderBar(68 * scale) }
                placeholderBar()
                placeholderBar(120 * scale)
            }
            .padding(16 * scale)
            .frame(maxWidth: .infinity, minHeight: 100 * scale, alignment: .leading)
            .background(Theme.backgroundCard, in: RoundedRectangle(cornerRadius: 12 * scale))
            .accessibilityElement(children: .ignore).accessibilityLabel("Loading sources")
        }
    }

    private var detailsSources: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 22)
                .padding(.top, 18)
            VStack(alignment: .leading, spacing: 10) {
                if !showsRows { selectionPlaceholders }
                else if !loader.streams.isEmpty { selectionControls }
                if !showsRows || !loader.streams.isEmpty { resumeBanner }
            }
            .padding(.horizontal, pickerWidth < 400 ? 18 : 22)
            .padding(.top, !showsRows || !loader.streams.isEmpty ? 14 : 0)
            if showsRows {
                content.padding(.top, 12)
                filterRecovery
            } else {
                sourcePlaceholders.padding(.horizontal, 12).padding(.top, 12)
            }
        }
        .frame(width: pickerWidth, height: max(0, sheetHeight), alignment: .topLeading)
        .background(DetailPalette.canvas, in: RoundedRectangle(cornerRadius: 20))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20).strokeBorder(DetailPalette.line).allowsHitTesting(false)
        }
        .environment(\.flatControls, true)
        .artContext(false)
        .presentationBackground(.clear)
    }

    private func prepareRows() async {
        let input = query
        guard !loader.streams.isEmpty, loader.hasRequested(item: item, video: video, settings: settings) else {
            if rowBudget != 0 { rowBudget = 0 }
            if projection.request != nil { projection = DetailSourceProjection() }
            if focusedStream != nil { focusedStream = nil }
            return
        }
        if projection.request != input {
            let streams = loader.streams
            let preparation = Task.detached(priority: .userInitiated) {
                DetailSourceProjection(streams, query: input)
            }
            let result = await withTaskCancellationHandler { await preparation.value } onCancel: { preparation.cancel() }
            guard !Task.isCancelled, query == input else { return }
            projection = result
            if let focusedStream, result.indices[focusedStream] == nil { self.focusedStream = result.visibleIDs.first }
            if rowBudget == 0 { rowBudget = 1 }
            if memoryReady && (discoveryElapsed || loader.settledTarget == target) { scheduleAutoPlay() }
        }
        // The desktop rows are mounted lazily and construct no per-row
        // platform popups. They can be interactive on the first layout.
        guard playerPanel == nil, desktopSourceScale == nil, rowBudget != .max else { return }
        // Real rows and their stand-ins share one 48 pt slot. Give the best
        // match and each small pair of native menus separate layout turns.
        let limit = min(Self.stagedRowCount, projection.visible.count) + 1
        while rowBudget < limit {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            guard !Task.isCancelled, rowBudget != .max else { return }
            rowBudget = min(limit, rowBudget + 2)
        }
        do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        guard !Task.isCancelled else { return }
        rowBudget = .max
    }

    private func updateHistory(_ entries: [WatchHistoryEntry]) {
        let playbackKey = WatchHistory.key(itemID: item.id, season: video?.season, episode: video?.episode)
        let latest = entries.first { $0.id == playbackKey }
        if historyEntry != latest { historyEntry = latest }
    }

    private func loadPicker() async {
        guard contentVisible else { return }
        updateHistory(WatchHistory.shared.entries)
        if SnapshotHarness.isActive {
            if let snapshotStreams { loader.presentSnapshot(snapshotStreams, target: target) }
            return
        }
        let request = target
        if memoryReady { memoryReady = false }
        if !sharesLoader {
            let key = WatchHistory.key(itemID: item.id, season: video?.season, episode: video?.episode)
            pickerTimelineID = player.beginPickerTimeline(playbackKey: key)
        }
        let initial = initialStartFromBeginning ?? !settings.playback.alwaysResume
        if !hasInteracted && startFromBeginning != initial { startFromBeginning = initial }
        // Standalone pickers own discovery. Start it while the memory actor
        // reads the profile, but keep autoplay gated on memoryReady. Shared
        // Details loaders remain exclusively owned by the page.
        let ownedLoader = loader, media = item, episode = video, shared = sharesLoader
        async let discovery: Void = Self.loadSources(ownedLoader, item: media, video: episode,
                                                     shared: shared, profile: request.profile)
        let saved: RememberedStreamSource?
        if let profileID = request.profile {
            saved = await StreamSourceMemory.shared.selectedSource(itemID: item.id, mediaType: item.type.rawValue, profileID: profileID)
        } else { saved = nil }
        guard !Task.isCancelled, contentVisible, request == target else { return }
        if rememberedSource != saved { rememberedSource = saved }
        memoryReady = true
        let wait = settings.streamSelection.discoveryWait
        if screenIsActive, wait >= 0, !userPickedStream, pickerAutoplay.autoplayMode != .manual, !explicitSelection,
           !choosingReplacement, roomRelease == nil {
            discoveryTimer = Task {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                guard !Task.isCancelled, !userPickedStream, target == request else { return }
                if !discoveryElapsed { discoveryElapsed = true }
                scheduleAutoPlay()
            }
        }
        if sharesLoader {
            // The page may still be launching this exact request. Its
            // completion signal covers both "already ready" and late results.
            if loader.settledTarget == request { finishLookup() }
        } else {
            await discovery
            guard !Task.isCancelled, contentVisible, request == target else { return }
            player.streamsReady(playbackKey: WatchHistory.key(itemID: item.id, season: video?.season, episode: video?.episode))
            finishLookup()
        }
    }

    @MainActor private static func loadSources(_ loader: StreamsLoader, item: MediaItem, video: Video?,
                                               shared: Bool, profile: UUID?) async {
        guard !shared, !Task.isCancelled, Settings.shared.activeProfileID == profile else { return }
        await loader.load(item: item, video: video, settings: Settings.shared)
    }

    private func finishLookup() {
        discoveryTimer?.cancel()
        scheduleAutoPlay()
    }

    private var pickerWidth: CGFloat { playerPanel == nil ? Self.width(in: containerWidth) : containerWidth }

    static func width(in container: CGFloat) -> CGFloat { DetailLayout.pickerWidth(in: container) }

    private var sourceSubtitle: String {
        if let video, let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode, separator: " ") {
            return [code, video.title].compactMap { $0 }.joined(separator: " · ")
        }
        return [item.name, item.year.map(String.init)].compactMap { $0 }.joined(separator: " · ")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                Text("Sources")
                    .font(.system(size: 20, weight: .semibold))
                    .tracking(-0.4)
                    .foregroundStyle(DetailPalette.ink)
                    .accessibilityAddTraits(.isHeader)
                if showsRows && !loader.streams.isEmpty {
                    Text("\(projection.streams.count) of \(loader.streams.count)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(DetailPalette.muted)
                        .fixedSize()
                }
                Spacer(minLength: 0)
                headerActions
            }
            Text(sourceSubtitle)
                .font(.system(size: 12))
                .foregroundStyle(DetailPalette.secondary)
                .lineLimit(1)
            if let attempt = resumeRepair {
                HStack(spacing: 12) {
                    Text("This release returned a short provider video. Choose another source or retry this release.")
                        .font(FFont.caption).foregroundStyle(Theme.ink2)
                    if attempt.context.canRetry {
                        Button("Retry this release") {
                            cancelAutoplay()
                            player.retryResumeRelease(attempt.id)
                        }
                        .fixedSize()
                    }
                }
            }
            if bookmark.showsSearch && !loader.streams.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink3)
                    TextField("Find a source", text: $bookmark.search)
                        .textFieldStyle(.plain)
                        .font(FFont.body)
                        .focused($searchFocused)
                        .onSubmit { focusedStream = visibleStreams.first?.id }
                    if !bookmark.search.isEmpty {
                        Droplet(icon: "xmark", size: 32, accessibilityTitle: "Clear source search") {
                            bookmark.search = ""
                        }
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .frame(height: 36)
                .fGlass(Capsule())
            }
        }
    }

    private var headerActions: some View {
        HStack(spacing: 4) {
            if !loader.streams.isEmpty {
                Droplet(icon: "magnifyingglass", size: 32, accessibilityTitle: "Find a source") {
                    cancelAutoplay()
                    bookmark.showsSearch.toggle()
                    if bookmark.showsSearch { searchFocused = true }
                    else if !bookmark.search.isEmpty { bookmark.search = "" }
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            Droplet(icon: "slider.horizontal.3", size: 32, accessibilityTitle: "Source settings") {
                cancelAutoplay()
                showingSettings = true
            }
            Droplet(icon: "arrow.clockwise", size: 32, accessibilityTitle: "Refresh sources", action: refresh)
                .disabled(loader.isLoading)
            Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close source picker", action: closePicker)
        }
    }

    private var statusBanner: some View {
        statusContent
            .font(FFont.body)
            .foregroundStyle(Theme.ink2)
    }

    @ViewBuilder
    private var statusContent: some View {
        if let error = externalPlayer.errorMessage {
            Text(error).foregroundStyle(Theme.warn)
        } else if let autoplayCountdown {
            HStack {
                Text("Playing in \(autoplayCountdown)s…")
                Spacer()
                PillButton(title: "Cancel", height: 32, action: cancelAutoplay)
            }
        } else if startingID != nil {
            banner(text: "Starting playback", systemImage: "hourglass", showStop: false)
        } else if isPlaying {
            banner(text: "Playing in player", systemImage: "play.circle.fill", showStop: true)
        } else if playbackFailed {
            HStack {
                Text("Playback failed. Try another stream or refresh.")
                Spacer()
                PillButton(title: "Retry", icon: "arrow.clockwise", height: 32, action: refresh)
            }
        }
    }

    private func banner(text: String, systemImage: String, showStop: Bool) -> some View {
        HStack(spacing: 10) {
            // Shimmers with a running time while playback starts.
            StatusLine(label: text, icon: systemImage, active: !showStop, timer: !showStop,
                       ink: showStop ? Theme.ink : Theme.ink2, shine: Theme.ink)
            Spacer()
            if showStop {
                PillButton(title: "Stop", icon: "stop.fill", height: 32) { PlayerBridge.shared.stop() }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .fGlass(Capsule(), style: .flat)
        .id(startingID)
    }

    @ViewBuilder
    private var content: some View {
        let streams = projection.streams
        let remembered = projection.remembered
        let recommended = projection.recommended
        let groups = projection.groups
        let providers = projection.providers
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    statusBanner
                    if roomRelease != nil {
                        if let match = projection.roomMatch {
                            HStack {
                                Label("Matches host’s release", systemImage: "person.2.fill").font(FFont.body.weight(.semibold))
                                Spacer()
                                PillButton(title: "Play match", height: 32) { play(match) }
                            }.padding(12)
                        } else if !loader.isLoading {
                            Text("No exact release match among these sources.").font(FFont.caption).foregroundStyle(Theme.ink2)
                        }
                    }
                    if let remembered, remembered.id != recommended?.id,
                       !isPlaying, startingID == nil {
                        RememberedSourceBanner(source: remembered) { play(remembered) }
                    }
                    if let recommended { bestMatchCard(recommended, providers: providers) }
                    if loader.streams.isEmpty {
                        if loader.errorMessage != nil || loader.emptyMessage != nil {
                            emptySources
                        } else {
                            loadingState
                        }
                    } else if streams.isEmpty && !loader.isLoading && loader.pendingPlugins == 0 {
                        messageState(symbol: "line.3.horizontal.decrease", text: "No sources match your filters.", showRetry: false)
                        PillButton(title: "Clear filters", icon: "arrow.counterclockwise", action: clearFilters)
                    }
                    ForEach(groups) { group in
                        if rowBudget == .max || group.offset < Self.stagedRowCount {
                            resolutionSection(group, more: group.id == recommended?.stream.quality, providers: providers)
                        }
                    }
                    if loader.isLoading || loader.pendingPlugins > 0 { pendingLookups }
                    if !loader.streams.isEmpty { addonErrors }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            .modifier(DetailSourceScroll(memory: detailVisit?.bookmark.scroll, active: acceptsPlayback))
            .onScrollPhaseChange { _, phase in
                hoverWarmup.setScrolling(phase == .interacting || phase == .decelerating)
            }
            .onChange(of: focusedStream) { _, streamID in
                if let streamID, streamID != restoringRow { proxy.scrollTo(streamID, anchor: .center) }
                restoringRow = nil
            }
        }
    }

    private func resolutionSection(_ group: DetailSourceProjection.Group, more: Bool,
                                   providers: [StreamProviderGroup]) -> some View {
        let countToMount = rowBudget == .max ? group.streams.count : max(0, Self.stagedRowCount - group.offset)
        let mounted = group.streams.prefix(countToMount)
        let count = "\(group.streams.count)" + (more ? " more" : "")
        return Group {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(group.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(DetailPalette.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(count).font(.system(size: 12)).monospacedDigit().foregroundStyle(DetailPalette.muted)
            }
            .padding(.horizontal, 10)
            ForEach(mounted) { scored in
                Group {
                    if rowBudget == .max || (projection.indices[scored.id] ?? 0) < rowBudget - 1 {
                        streamRow(scored, providers: providers)
                    } else { sourceRowPlaceholder }
                }
                .overlay(alignment: .bottom) {
                    Rectangle().fill(DetailPalette.line).frame(height: 1).allowsHitTesting(false)
                }
                .padding(.horizontal, 10)
                .padding(.top, -16)
                .id(scored.id)
            }
        }
    }

    private func bestMatchCard(_ scored: ScoredStream, providers: [StreamProviderGroup]) -> some View {
        let facts = projection.facts[scored.id] ?? DetailSourceFacts(scored.stream)
        let reason = projection.reason
        let playbackDuration = historyEntry.flatMap { $0.durationSeconds > 1 ? $0.durationSeconds : nil }
        let metadataDuration = video == nil ? DetailFormatting.runtimeMinutes(item.runtime).map { Double($0) * 60 } : episodeRuntime
        let runtime = metadataDuration ?? playbackDuration
        let bitrate = facts.averageBitrate(seconds: runtime)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(Text("Best match").fontWeight(.semibold).foregroundColor(DetailPalette.ink)) · \(reason)")
                        .font(.system(size: 12)).foregroundStyle(DetailPalette.secondary).lineLimit(2)
                    Text(facts.title)
                        .font(.system(size: 20, weight: .semibold)).tracking(-0.4)
                        .foregroundStyle(DetailPalette.ink).lineLimit(1)
                }
                Spacer(minLength: 4)
                streamMenu(scored, providers: providers)
                let button = sourcePreheat(for: scored)
                DetailPlayButton(title: "Play", height: 36, isLoading: startingID == scored.id, white: false) {
                    play(scored)
                }
                .preheatStreamButton(button)
                .onHover { hot in
                    // This button has no legacy dwell. Only arm the claim.
                    if let button { _ = hoverWarmup.update(button.id, hot: hot) }
                }
            }
            if pickerWidth < 400 {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        sourceFact("Range", facts.range).frame(maxWidth: .infinity, alignment: .leading)
                        sourceFact("Audio", facts.audio).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(alignment: .top, spacing: 8) {
                        sourceFact("Size", facts.size(), mono: true).frame(maxWidth: .infinity, alignment: .leading)
                        if let bitrate {
                            sourceFact("Average", bitrate, mono: true).frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                        }
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 8) {
                    sourceFact("Range", facts.range).frame(maxWidth: .infinity, alignment: .leading)
                    sourceFact("Audio", facts.audio).frame(maxWidth: .infinity, alignment: .leading)
                    sourceFact("Size", facts.size(), mono: true).frame(maxWidth: .infinity, alignment: .leading)
                    if let bitrate {
                        sourceFact("Average", bitrate, mono: true).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let name = facts.filename {
                Text(name)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DetailPalette.muted)
                    .lineLimit(1).truncationMode(.middle).help(name)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: bestCardHeight, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(DetailPalette.line).allowsHitTesting(false) }
        .contextMenu {
            streamActions(scored, providers: providers)
        }
    }

    private func sourceFact(_ label: String, _ value: String?, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11)).foregroundStyle(DetailPalette.secondary)
            Text(value ?? "—").font(.system(size: 12, design: mono ? .monospaced : .default))
                .foregroundStyle(DetailPalette.ink)
                .lineLimit(1).minimumScaleFactor(0.84)
        }
        .accessibilityElement(children: .combine)
    }

    private var emptySources: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No sources found")
                .font(.system(size: 17, weight: .semibold)).foregroundStyle(DetailPalette.ink)
            if let message = loader.errorMessage ?? loader.emptyMessage {
                Text(message).font(.system(size: 12)).foregroundStyle(DetailPalette.secondary)
            }
            ForEach(loader.addonOutcomes) { addon in
                VStack(spacing: 0) {
                    Rectangle().fill(DetailPalette.line).frame(height: 1)
                    HStack {
                        Text(addon.name).foregroundStyle(DetailPalette.ink)
                        Spacer()
                        if let count = addon.count {
                            Text("\(count)").monospacedDigit()
                        } else {
                            Text("Could not be reached")
                            Button("Retry", action: refresh).buttonStyle(.plain).fontWeight(.semibold)
                        }
                    }
                    .font(.system(size: 12)).foregroundStyle(DetailPalette.secondary)
                    .frame(minHeight: 38)
                }
            }
            HStack {
                PillButton(title: "Retry", icon: "arrow.clockwise", height: 32, action: refresh)
                PillButton(title: "Source settings", height: 32) { showingSettings = true }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var resumePosition: Double? {
        if let replacementPosition { return replacementPosition }
        guard let entry = historyEntry,
              !entry.isEffectivelyCompleted else { return nil }
        return entry.positionSeconds
    }

    private var pendingLookups: some View {
        let remaining = max(0, loader.totalAddons - loader.completedAddons)
        return HStack(spacing: 10) {
            if !reduceMotion && screenIsActive {
                HomeShimmer(corner: 16).frame(width: 32, height: 8)
            }
            Text(remaining > 0 ? "Asking \(remaining) more addons…" :
                 loader.pendingPlugins > 0 ? "Asking \(loader.pendingPlugins) more plugins…" : "Checking source availability…")
                .font(FFont.caption)
                .foregroundStyle(Theme.ink3)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 32)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var filterRecovery: some View {
        if hiddenStreamCount > 0 {
            HStack(spacing: 8) {
                Text("\(hiddenStreamCount) hidden by source settings")
                    .font(FFont.caption).foregroundStyle(Theme.ink3)
                Spacer(minLength: 0)
                PillButton(title: "Show all", height: 32) {
                    cancelAutoplay()
                    bookmark.provider = nil
                    bookmark.resolution = nil
                    bookmark.search = ""
                    bookmark.showAll = true
                }
            }
            .padding(.horizontal, 22)
            .frame(height: 44)
            .overlay(alignment: .top) { Rectangle().fill(DetailPalette.line).frame(height: 1) }
        }
    }

    @ViewBuilder
    private var addonErrors: some View {
        if !loader.failedAddons.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(loader.failedAddons.enumerated()), id: \.offset) { failure in
                    Text("\(failure.element) could not be reached.")
                        .font(FFont.caption).foregroundStyle(Theme.ink3).lineLimit(1)
                }
                PillButton(title: "Retry failed lookups", icon: "arrow.clockwise", height: 32, action: refresh)
                    .disabled(loader.isLoading)
            }
        }
    }

    private var visibleStreams: [ScoredStream] { projection.visible }
    private var displayedGroups: [StreamProviderGroup] { projection.displayed }
    private var allProviderGroups: [StreamProviderGroup] { projection.providers }
    private var rememberedCandidate: ScoredStream? { projection.remembered }
    private var hiddenStreamCount: Int { projection.hidden }

    private func moveFocus(_ direction: MoveCommandDirection, from scored: ScoredStream) {
        let streams = visibleStreams
        guard let index = projection.indices[scored.id] else { return }
        let delta: Int
        switch direction {
        case .up: delta = -1
        case .down: delta = 1
        default: return
        }
        cancelAutoplay()
        let destination = min(max(0, index + delta), streams.count - 1)
        if rowBudget != .max { rowBudget = .max }
        if focusedStream != streams[destination].id {
            focusedStream = streams[destination].id
            if desktopSourceScale != nil, playerPanel == nil { scheduleWarm(streams[destination], hot: true) }
        }
    }

    private func closePicker() {
        cancelAutoplay()
        if let onClose { onClose() }
        else { dismiss() }
    }

    private func displayedGroups(for streams: [ScoredStream]) -> [StreamProviderGroup] {
        StreamSelectionProjection.groups(streams, selection: displaySelection, showAll: bookmark.showAll)
    }

    private var displaySelection: StreamSelectionSettings {
        var selection = settings.streamSelection
        if settings.debrid.enabled && settings.debrid.hasCredentials {
            selection.resultLimit = min(selection.resultLimit, max(5, min(settings.debrid.maxResults, 50)))
            if settings.debrid.useCachedStreams && selection.sortMode != .preferenceScore { selection.sortMode = .cachedFirst }
        }
        return selection
    }

    private var selectionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if pickerWidth >= 440 {
                HStack(spacing: 6) {
                    resolutionFilters
                    Spacer(minLength: 2)
                    instantFilter
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) { resolutionFilters }
                    }
                    HStack { Spacer(); instantFilter }
                }
            }
            if bookmark.provider != nil {
                PillButton(title: allProviderGroups.first(where: { $0.id == bookmark.provider })?.name ?? "Selected addon",
                           icon: "xmark", height: 32) { selectProvider(nil) }
            }
        }
    }

    private var resolutionFilters: some View {
        let counts = projection.counts
        return HStack(spacing: 0) {
            segment("All", note: "\(projection.total)", selected: bookmark.resolution == nil) {
                cancelAutoplay()
                bookmark.resolution = nil
            }
            .focused($providerFocus, equals: .resolution(nil))
            ForEach(["2160p", "1080p", "720p"], id: \.self) { quality in
                segment(quality == "2160p" ? "4K" : quality, note: "\(counts[quality, default: 0])",
                        selected: bookmark.resolution == quality) {
                    cancelAutoplay()
                    bookmark.resolution = quality
                }
                .focused($providerFocus, equals: .resolution(quality))
            }
        }
        .padding(3)
        .background(.white.opacity(0.06), in: Capsule())
        .overlay { Capsule().strokeBorder(DetailPalette.line).allowsHitTesting(false) }
        .fixedSize()
    }

    private func segment(_ title: String, note: String? = nil, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                if let note { Text(note).font(.system(size: 11, design: .monospaced)).foregroundStyle(DetailPalette.secondary) }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(selected ? .white : DetailPalette.secondary)
            .padding(.horizontal, pickerWidth < 400 ? 6 : 10)
            .frame(height: 29)
            .background(.white.opacity(selected ? 0.15 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var instantFilter: some View {
        let enabled = settings.streamSelection.cachedOnly && !bookmark.showAll
        return Button {
            cancelAutoplay()
            bookmark.showAll = false
            var selection = settings.streamSelection
            selection.cachedOnly = !enabled
            settings.streamSelection = selection
        } label: {
            Label(pickerWidth < 400 ? "Instant" : "Instant only", systemImage: "bolt.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(enabled ? .white : DetailPalette.secondary)
                .padding(.horizontal, 8).frame(height: 30)
                .background(.white.opacity(enabled ? 0.13 : 0), in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Instant only")
        .accessibilityAddTraits(enabled ? .isSelected : [])
    }

    @ViewBuilder
    private var resumeBanner: some View {
        if let resumePosition, resumePosition >= 1 {
            HStack {
                Text("Start at")
                Spacer()
                HStack(spacing: 0) {
                    segment("Resume", note: DetailTimestamp.label(resumePosition), selected: !startFromBeginning) {
                        cancelAutoplay()
                        startFromBeginning = false
                    }
                    segment("Start over", selected: startFromBeginning) {
                        cancelAutoplay()
                        startFromBeginning = true
                    }
                }
                .padding(3)
                .background(.white.opacity(0.06), in: Capsule())
            }
            .font(.system(size: 12))
            .foregroundStyle(DetailPalette.secondary)
        }
    }

    private func streamRow(_ scored: ScoredStream, providers: [StreamProviderGroup]) -> some View {
        HStack(spacing: 6) {
            StreamRow(scored: scored, preparedFacts: projection.facts[scored.id],
                      isStarting: startingID == scored.id, compact: pickerWidth < 400,
                      onSelect: { play(scored) }, onWarm: { hot in scheduleWarm(scored, hot: hot) },
                      focus: $focusedStream, onMove: { moveFocus($0, from: scored) },
                      onInfo: { cancelAutoplay(); infoStream = scored })
                .preheatStreamButton(sourcePreheat(for: scored))
                .contextMenu { streamActions(scored, providers: providers) }
            streamMenu(scored, providers: providers)
        }
    }

    /// Same actions as the pointer context menu, but reachable by Tab/Space so
    /// the long-press menu is not the only route to copy/download/info.
    private func streamMenu(_ scored: ScoredStream, providers: [StreamProviderGroup]) -> some View {
        Menu {
            streamActions(scored, providers: providers)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.ink3)
                .frame(width: 22, height: 32)
                .contentShape(Rectangle())
        }
        // Not .borderlessButton: that is an AppKit pop-up button per row.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: 22, height: 32)
        .help("Stream actions")
        .accessibilityLabel("Actions for \(scored.stream.name ?? "stream")")
    }

    @ViewBuilder
    private func streamActions(_ scored: ScoredStream, providers: [StreamProviderGroup]) -> some View {
        Button("Play") { play(scored) }
        if let media = castMedia(scored) {
            Button("Cast to TV…", systemImage: "tv") {
                cancelAutoplay()
                hoverWarmup.cancel()
                let oldSession = player.telemetry?.sessionID
                CastController.shared.prepare(media) { [weak player] in
                    if let player, let oldSession, player.telemetry?.sessionID == oldSession { player.stop() }
                }
                openWindow(id: "cast-controls")
            }
        }
        Button("Copy link") {
            cancelAutoplay()
            if let link = scored.stream.actionURL {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.absoluteString, forType: .string)
            }
        }
        .disabled(scored.stream.actionURL == nil)
        Button("Open externally") { openExternally(scored) }
            .disabled(scored.stream.actionURL == nil)
        Button("Play with external player") {
            cancelAutoplay()
            if let link = scored.stream.bestURL { ExternalPlayerLauncher.shared.open(link) }
        }
        .disabled(scored.stream.url == nil)
        Button("Download") { download(scored) }
            .disabled(downloadURL(scored) == nil && !hasDownloadHash(scored))
        Button("Refresh", action: refresh).disabled(loader.isLoading)
        Button("Stream info") { cancelAutoplay(); infoStream = scored }
        Menu("Filter by addon") {
            Button("All addons") { selectProvider(nil) }
            ForEach(providers) { group in
                Button("\(group.name) (\(group.streams.count))") { selectProvider(group.id) }
            }
        }
    }

    private func castMedia(_ scored: ScoredStream) -> CastMedia? {
        let seconds = startFromBeginning ? 0 : resumePosition ?? 0
        return CastMedia(stream: scored.stream, title: playbackTitle, start: seconds)
    }

    private func selectProvider(_ providerID: String?) {
        cancelAutoplay()
        hoverWarmup.cancel()
        bookmark.provider = providerID
        if desktopSourceScale != nil { bookmark.focus = .provider(providerID) }
        bookmark.showAll = false
    }

    private func cancelAutoplay() {
        if !hasInteracted { hasInteracted = true }
        if !userPickedStream { userPickedStream = true }
        suspendAutoplay()
    }

    /// Switching apps is not a choice of source: stop the countdown, and let
    /// it start again when the panel has focus.
    private func suspendAutoplay() {
        discoveryTimer?.cancel()
        if discoveryTimer != nil { discoveryTimer = nil }
        if discoveryElapsed { discoveryElapsed = false }
        autoPlayTask?.cancel()
        if autoPlayTask != nil { autoPlayTask = nil }
        if autoplayCountdown != nil { autoplayCountdown = nil }
    }

    private func refresh() {
        guard !SnapshotHarness.isActive else { return }
        cancelAutoplay()
        hoverWarmup.cancel()
        if let reloadShared { reloadShared(); return }
        retryTask?.cancel()
        retryTask = Task { await loader.retry(item: item, video: video, settings: settings) }
    }

    private func clearFilters() {
        cancelAutoplay()
        bookmark.resolution = nil
        bookmark.provider = nil
        bookmark.search = ""
        // Empty search recovery should never erase the profile's exclusions.
        if projection.hidden > 0 { bookmark.showAll = true }
    }

    private func downloadURL(_ scored: ScoredStream) -> URL? {
        guard let link = scored.stream.actionURL ?? scored.stream.bestURL,
              ["http", "https"].contains(link.scheme?.lowercased() ?? "") else { return nil }
        return link
    }

    private func hasDownloadHash(_ scored: ScoredStream) -> Bool {
        scored.stream.infoHash?.isEmpty == false
    }

    private func download(_ scored: ScoredStream) {
        cancelAutoplay()
        let link = downloadURL(scored)
        guard link != nil || hasDownloadHash(scored) else { return }
        let subtitle = [video?.title, scored.stream.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        DownloadManager.shared.enqueue(
            title: item.name,
            subtitle: subtitle.isEmpty ? scored.addonName : subtitle,
            poster: item.poster,
            url: link,
            requestHeaders: scored.stream.behaviorHints?.proxyHeaders?.request ?? [:],
            infoHash: scored.stream.infoHash,
            fileIdx: scored.stream.debridFileIdx,
            sizeBytes: scored.stream.sizeBytes,
            itemID: item.id,
            mediaType: item.type.rawValue,
            season: video?.season,
            episode: video?.episode
        )
    }

    private func openExternally(_ scored: ScoredStream) {
        cancelAutoplay()
        guard let link = scored.stream.actionURL else { return }
        player.stop()
        NSWorkspace.shared.open(link)
    }

    private var selectionPlaceholders: some View {
        HStack(spacing: 8) {
            placeholderBar(54, height: 22)
            placeholderBar(44, height: 22)
            placeholderBar(48, height: 22)
            placeholderBar(46, height: 22)
        }
        .frame(height: pickerWidth >= 440 ? 35 : 73, alignment: .top)
        .accessibilityHidden(true)
    }

    private var bestCardHeight: CGFloat { pickerWidth < 400 ? 182 : 144 }

    private var sourcePlaceholders: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    placeholderBar(64).frame(height: 14)
                    placeholderBar(112, height: 16).frame(height: 24)
                }
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(0..<(pickerWidth < 400 ? 2 : 1), id: \.self) { _ in
                        HStack(spacing: 8) {
                            ForEach(0..<(pickerWidth < 400 ? 2 : 4), id: \.self) { _ in
                                VStack(alignment: .leading, spacing: 4) {
                                    placeholderBar(28)
                                    placeholderBar(44)
                                }
                                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                            }
                        }
                    }
                }
                placeholderBar(140).frame(height: 13)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: bestCardHeight, alignment: .leading)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(DetailPalette.line) }
            VStack(alignment: .leading, spacing: 0) {
                placeholderBar(40).frame(height: 18)
                loadingState.padding(.horizontal, -10)
            }
            .padding(.horizontal, 10)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading sources")
        .allowsHitTesting(false)
    }

    private func placeholderBar(_ width: CGFloat? = nil, height: CGFloat = 8) -> some View {
        Capsule().fill(.white.opacity(0.09)).frame(width: width, height: height)
    }

    private var loadingState: some View {
        VStack(spacing: 0) {
            ForEach(0..<5, id: \.self) { _ in
                sourceRowPlaceholder
                    .overlay(alignment: .bottom) { Rectangle().fill(DetailPalette.line).frame(height: 1) }
            }
        }
        .padding(.horizontal, 10)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading sources")
    }

    private var sourceRowPlaceholder: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                placeholderBar(42)
                placeholderBar(52)
                placeholderBar(54)
                Spacer(minLength: 2)
                placeholderBar(42)
            }
            HStack(spacing: 18) {
                placeholderBar()
                placeholderBar(36)
            }
        }
        .frame(height: StreamRow.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func messageState(symbol: String, text: String, showRetry: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 30))
                .foregroundStyle(Theme.ink3)
            Text(text)
                .jbs(14, .regular)
                .foregroundStyle(Theme.ink2)
                .multilineTextAlignment(.center)
            if showRetry {
                PillButton(title: "Retry", icon: "arrow.clockwise", height: 32, action: refresh)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // A stationary pointer on a newly mounted card must not suppress autoplay,
    // including selection from a remembered release group.
    private var permitsHover: Bool {
        guard !SnapshotHarness.isActive, acceptsPlayback, !showingSettings, infoStream == nil,
              startingID == nil, !ArtworkVisibility.shared.suspended else { return false }
        return StreamButtonPreheat.permitsHover(explicit: explicitSelection, picked: userPickedStream,
            autoplay: memoryReady ? pickerAutoplay.autoplayMode : nil,
            replacing: choosingReplacement || replacementPosition != nil || resumeRepair != nil,
            inPlayer: playerPanel != nil, playing: isPlaying || player.isRunning, external: settings.playback.externalPlayerEnabled)
    }

    private var canPredictSource: Bool {
        memoryReady && permitsHover && roomRelease == nil && detailVisit?.permitsPlayback(for: target, automatic: false) == true &&
            projection.request == query
    }

    private func stillVisible(_ row: ScoredStream, scope: PlaybackSourceAttempt.Scope) -> Bool {
        guard scope.profile != nil, scope == .current, permitsHover, projection.request == query,
              settings.streamSelection.includes(row) else { return false }
        // Classic shows its recommended row separately from the grouped list.
        if let index = projection.indices[row.id] {
            guard projection.visible[index] == row else { return false }
        } else if projection.recommended != row { return false }
        return !RejectedPlaybackSources.shared.excludes(row.stream, scope: scope)
    }

    private func sourcePreheat(for row: ScoredStream) -> StreamButtonPreheat? {
        guard canPredictSource, StreamButtonPreheat.allowsLink(row.stream) else { return nil }
        let scope = PlaybackSourceAttempt.Scope.current
        guard scope.profile != nil, !RejectedPlaybackSources.shared.excludes(row.stream, scope: scope) else { return nil }
        let source = refreshSource(for: row) ?? PlayerBridge.PlaybackSource(
            addonBase: nil, type: item.type.rawValue, id: item.id, season: video?.season, episode: video?.episode,
            matchToken: nil, matchName: nil)
        let startOver = startFromBeginning
        let id = StreamButtonPreheat.id(for: row, target: target, startOver: startOver)
        let intent = PreheatPlayback(item: item, action: .stream(row.stream, source: source, startFromBeginning: startOver),
                                     scope: scope, claimStream: {
            guard canPredictSource, startOver == startFromBeginning, stillVisible(row, scope: scope) else { return false }
            return hoverWarmup.claim(id, predicted: true)
        })
        return StreamButtonPreheat(id: id, intent: intent)
    }

    /// Direct links retain their 600 ms fallback. Hash-only rows stay on the
    /// original opt-in resolver path and never register a prediction target.
    private func scheduleWarm(_ scored: ScoredStream, hot: Bool) {
        let id = StreamButtonPreheat.id(for: scored, target: target, startOver: startFromBeginning)
        guard !hot || permitsHover, hoverWarmup.update(id, hot: hot) else { return }
        let scope = PlaybackSourceAttempt.Scope.current
        guard !RejectedPlaybackSources.shared.excludes(scored.stream, scope: scope) else { return }
        cancelAutoplay()
        if settings.playback.torrent.enabled && TorrentSource.identity(scored.stream) != nil { return }
        if scored.stream.url != nil {
            // A link row: nvp warms the exact link the click will open.
            guard StreamButtonPreheat.allowsLink(scored.stream) else { return }
            hoverWarmup.task = Task {
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled, stillVisible(scored, scope: scope),
                      hoverWarmup.claim(id, predicted: false) else { return }
                warmLink(scored)
            }
            return
        }
        guard settings.debrid.instantPlaybackLimit > 0 else { return }
        let season = video?.season
        let episode = video?.episode
        guard scored.stream.availability.canStartAutomatically, !settings.playback.externalPlayerEnabled,
              let selection = scored.stream.debridSelection(season: season, episode: episode),
              let provider = settings.makeDebridProvider() else { return }
        let playbackKey = WatchHistory.key(itemID: item.id, season: season, episode: episode)
        hoverWarmup.task = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, stillVisible(scored, scope: scope) else { return }
            await SpeculativeResolver.shared.prepare(selection: selection, title: item.name,
                playbackKey: playbackKey, budgetKey: playbackKey, startFromBeginning: startFromBeginning,
                durationSeconds: episodeRuntime ?? DetailFormatting.runtimeMinutes(item.runtime).map { Double($0) * 60 },
                provider: provider)
        }
    }

    /// Same source and identity as `play`, so the click reuses the warm.
    private func warmLink(_ scored: ScoredStream) {
        PlaybackWarmer.shared.warm(stream: scored.stream, source: playSource(for: scored),
                                   itemID: item.id, mediaType: item.type,
                                   season: video?.season, episode: video?.episode,
                                   startFromBeginning: startFromBeginning)
    }

    private var rememberedGroup: EpisodeReleaseGroup? {
        EpisodeReleaseGroup.saved(rememberedSource, for: video, preferences: settings.playback.upNext)
    }

    private var pickerAutoplay: StreamSelectionSettings {
        var selection = settings.streamSelection
        if selection.autoplayMode == .manual, rememberedGroup != nil { selection.autoplayMode = .firstStream }
        return selection
    }

    private func scheduleAutoPlay() {
        guard acceptsPlayback, memoryReady, projection.request == query,
              autoPlayTask == nil, !explicitSelection, !choosingReplacement, roomRelease == nil,
              pickerAutoplay.canSelectSource(discoveryElapsed: discoveryElapsed,
                  loading: loader.isLoading, pendingPlugins: loader.pendingPlugins),
              !userPickedStream,
              !player.isRunning,
              !Task.isCancelled else { return }
        let selection = pickerAutoplay
        let scope = PlaybackSourceAttempt.Scope.current
        let accepted = RejectedPlaybackSources.shared.eligible(loader.streams, scope: scope)
        let sameEpisode = rememberedSource?.season == video?.season && rememberedSource?.episode == video?.episode
        let previous = sameEpisode ? rememberedCandidate : nil
        let candidates = selection.autoplayMode == .bestScore
            ? accepted
            : RejectedPlaybackSources.shared.eligible([previous].compactMap { $0 }, scope: scope)
                + displayedGroups(for: accepted).flatMap(\.streams)
        let matches = EpisodeReleaseGroup.pickerCandidates(candidates, selection: settings.streamSelection,
            group: rememberedGroup, explicitSelection: explicitSelection || choosingReplacement)
        guard let first = matches.first else { return }
        warmLink(first)
        autoPlayTask = Task {
            for remaining in (1...3).reversed() {
                guard acceptsPlayback, !Task.isCancelled, !userPickedStream, !player.isRunning else { return }
                autoplayCountdown = remaining
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
            guard acceptsPlayback, !Task.isCancelled, !userPickedStream, !player.isRunning else { return }
            guard PlaybackSourceAttempt.Scope.current == scope else { return }
            let available = RejectedPlaybackSources.shared.eligible(matches, scope: scope)
            guard let next = available.first else { autoplayCountdown = nil; return }
            play(next, automatic: true, matches: available)
        }
    }

    private func play(_ scored: ScoredStream, automatic: Bool = false, matches: [ScoredStream] = []) {
        guard !SnapshotHarness.isActive, acceptsPlayback, projection.request == query, startingID == nil,
              detailVisit?.permitsPlayback(for: target, automatic: automatic) != false,
              !automatic || (!explicitSelection && !choosingReplacement && roomRelease == nil) else { return }
        if !automatic, let event = NSApp?.currentEvent, event.type == .keyDown, event.isARepeat { return }
        var selectedPosition = replacementPosition
        if let panel = playerPanel {
            guard !automatic, !panel.closing, panel.route.current, panel.route.identity.itemID == item.id else { return }
            selectedPosition = panel.route.position(for: video, sample: player.playbackControlSample,
                                                    profile: settings.activeProfileID)
        }
        if !userPickedStream { userPickedStream = true }
        hoverWarmup.cancel()
        autoPlayTask?.cancel()
        autoplayCountdown = nil
        startingID = scored.id
        let selection = settings.streamSelection
        let allowsFallback = automatic && selection.retriesStartup && !settings.playback.externalPlayerEnabled
        let attempts = allowsFallback ? Array(matches.prefix(selection.maximumAttempts)) : [scored]
        let currentAddons = settings.addons
        let selectedAt = Date()
        let profileID = settings.activeProfileID
        let media = item, episode = video
        let remember: @MainActor (Stream) -> Void = { stream in
            guard let profileID, Settings.shared.activeProfileID == profileID,
                  var row = attempts.first(where: { $0.stream == stream }) else { return }
            if let addon = currentAddons.first(where: { $0.id == row.addonID }) { row.addonBase = addon.manifestURL }
            let memory = row
            Task { await StreamSourceMemory.shared.remember(memory, item: media, video: episode, profileID: profileID, linkMintedAt: selectedAt) }
        }
        let fallback = allowsFallback ? profileID.map { profile in
            PlayerBridge.StartupFallback(alternatives: attempts.dropFirst().map { ($0.stream, playSource(for: $0)) },
                timeout: selection.startupTimeout, profile: profile)
        } : nil
        let source = playSource(for: scored)
        if scored.stream.url == nil && scored.stream.infoHash == nil,
           let link = scored.stream.actionURL {
            player.stop()
            NSWorkspace.shared.open(link)
        } else {
            // Quick start: a large pick begins on a moderate source of the same
            // title and switches to the pick once it is warm (QuickStart.swift).
            let listed = automatic ? matches : displayedGroups.flatMap(\.streams)
            let quickCandidates = RejectedPlaybackSources.shared.eligible(listed, scope: .current)
            let quick = QuickStart.startSource(for: scored.stream, among: quickCandidates.map(\.stream),
                automatic: automatic && fallback == nil && selection.autoplayMode != .bestScore)
                .flatMap { start in quickCandidates.first { $0.stream == start } }
            PlayerBridge.shared.play(stream: scored.stream, title: playbackTitle, source: source,
                                     itemID: item.id, mediaType: item.type, poster: item.poster,
                                     season: video?.season, episode: video?.episode, videoID: video?.id, originalLanguage: originalLanguage,
                                     displayDetails: NuvioPlaybackDetails(item: item, episode: video, provider: scored.addonName),
                                     startFromBeginning: startFromBeginning, resumeOverride: !startFromBeginning,
                                     replacementPosition: selectedPosition,
                                     resumeMatchProfile: !automatic && !startFromBeginning && roomRelease == nil && quick == nil ? profileID : nil,
                                     quickStart: quick.map { ($0.stream, playSource(for: $0)) }, startupFallback: fallback, onSourceConfirmed: remember)
        }
        if desktopSourceScale != nil, detailVisit != nil, !settings.playback.externalPlayerEnabled,
           scored.stream.url != nil || scored.stream.infoHash != nil {
            // The native player covers this stage. Back from playback returns
            // to the very same provider, row and offset. A second Back closes it.
            bookmark.focus = .stream(scored.id)
        } else {
            onClose?()
        }
        startingTask?.cancel()
        startingTask = Task {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            if startingID == scored.id, !player.isRunning { startingID = nil }
        }
    }

    private func playSource(for scored: ScoredStream) -> PlayerBridge.PlaybackSource? {
        var source = refreshSource(for: scored)
        if let next = nextEpisodePlan {
            if source == nil {
                source = PlayerBridge.PlaybackSource(
                    addonBase: nil,
                    type: item.type.rawValue,
                    id: item.id,
                    season: video?.season,
                    episode: video?.episode,
                    matchToken: nil,
                    matchName: nil
                )
            }
            source?.providerID = scored.providerID
            source?.nextEpisode = next
        }
        return source
    }

    /// Preserve the ordered remaining episodes when the selected source starts.
    private var nextEpisodePlan: NextEpisodePlan? {
        guard item.type == .series,
              let current = video,
              let videos = item.videos else { return nil }
        let manifests = settings.addons
            .filter(\.enabled)
            .map(\.manifestURL)
        return NextEpisodePlan.forPlayback(
            videos: videos, matchingID: current.id,
            season: current.season, episode: current.episode,
            item: item, manifests: manifests, otherProviders: PluginStore.shared.offersStreams(type: "series") || !MediaServerStore.shared.matches(item).isEmpty
        )
    }

    /// Context the player needs to re-mint this exact stream when the signed
    /// URL expires: the addon endpoint plus a UUID/name to match it by.
    private func refreshSource(for scored: ScoredStream) -> PlayerBridge.PlaybackSource? {
        let raw = scored.stream.url?.trimmingCharacters(in: .whitespacesAndNewlines)
        var token: String?
        if let raw, let url = URL(string: raw) {
            let last = url.lastPathComponent
            if last.count >= 16 { token = last }
            if token == nil, let query = url.query, query.count >= 16 {
                token = query.split(separator: "&").first.map(String.init)
            }
        }
        let name = scored.stream.behaviorHints?.filename ?? scored.stream.name
        guard scored.addonBase != nil || token != nil else { return nil }
        return PlayerBridge.PlaybackSource(
            addonBase: settings.addons.first(where: { $0.id == scored.addonID })?.manifestURL ?? scored.addonBase,
            type: item.type.rawValue,
            id: item.id,
            season: video?.season,
            episode: video?.episode,
            matchToken: token,
            matchName: name,
            infoHash: scored.stream.infoHash,
            fileIdx: scored.stream.debridFileIdx,
            // Exact only: this reaches nvp as the file length.
            sizeBytes: scored.stream.exactSizeBytes,
            durationSeconds: episodeRuntime ?? DetailFormatting.runtimeMinutes(item.runtime).map { Double($0) * 60 }
        )
    }
}
