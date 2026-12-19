import SwiftUI
import AppKit
import Combine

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

    @ObservedObject private var settings = Settings.shared
    private let player = PlayerBridge.shared
    @State private var isPlaying = false
    @State private var playbackFailed = false
    @State private var historyEntry: WatchHistoryEntry?
    @ObservedObject private var externalPlayer = ExternalPlayerLauncher.shared
    @StateObject private var loader: StreamsLoader
    @State private var projection = DetailSourceProjection()
    @State private var memoryReady = false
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
    @State private var warmTask: Task<Void, Never>?
    @State private var autoPlayTask: Task<Void, Never>?
    @State private var discoveryTimer: Task<Void, Never>?
    @State private var discoveryElapsed = false
    @State private var userPickedStream = false
    @State private var showingSettings = false
    @State private var infoStream: ScoredStream?
    @State private var startFromBeginning = false
    @State private var autoplayCountdown: Int?
    @State private var selectedProviderID: String?
    @State private var showingAllStreams = false
    @State private var rememberedSource: RememberedStreamSource?
    @State private var selectedResolution: String?
    @State private var searchText = ""
    @State private var showsSearch = false
    @FocusState private var focusedStream: String?
    @FocusState private var searchFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.screenIsActive) private var screenIsActive

    /// `loader`: the list the page behind already holds for this same title or
    /// episode. Without one the picker asks the addons itself.
    init(item: MediaItem, video: Video? = nil, onClose: (() -> Void)? = nil,
         initialStartFromBeginning: Bool? = nil, explicitSelection: Bool = false,
         choosingReplacement: Bool = false, replacementPosition: Double? = nil,
         resumeRepair: ResumeRepairAttempt? = nil, sheetHeight: CGFloat = 620,
         containerWidth: CGFloat = 1440, roomRelease: PartyReleaseHint? = nil,
         originalLanguage: String? = nil, episodeRuntime: Double? = nil, loader: StreamsLoader? = nil,
         reloadShared: (() -> Void)? = nil) {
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
        DetailSourceQuery(target: target, version: loader.streamsVersion, selection: settings.streamSelection,
                          displaySelection: displaySelection, provider: selectedProviderID, showAll: showingAllStreams,
                          remembered: rememberedSource, resolution: selectedResolution, search: searchText,
                          roomRelease: roomRelease)
    }

    var body: some View {
        lifecycle
            .task(id: screenIsActive ? target : nil) { if screenIsActive { await loadPicker() } }
            .task(id: screenIsActive ? query : nil) { if screenIsActive { await prepareRows() } }
            .onChange(of: loader.settledTarget) { _, settled in
                if screenIsActive, settled == target, memoryReady { finishLookup() }
            }
            .onReceive(WatchHistory.shared.$entries) { entries in
                if screenIsActive { updateHistory(entries) }
            }
            .onChange(of: settings.streamSelection) { _, _ in cancelAutoplay() }
            .onChange(of: settings.playback.upNext) { _, _ in cancelAutoplay() }
            .onChange(of: screenIsActive) { _, active in if !active { stopTasks() } }
            .onDisappear(perform: stopTasks)
            .sheet(isPresented: $showingSettings) { StreamsSettingsScreen(onBack: { showingSettings = false }) }
            .sheet(item: $infoStream) { StreamInfoSheet(scored: $0) }
    }

    private var lifecycle: some View {
        panelBody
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
            .onKeyPress(.escape) { closePicker(); return .handled }
            .onKeyPress { _ in cancelAutoplay(); return .ignored }
            .onExitCommand(perform: closePicker)
    }

    private func stopTasks() {
        if !sharesLoader { loader.cancelPending() }
        warmTask?.cancel()
        retryTask?.cancel()
        startingTask?.cancel()
        if startingID != nil { startingID = nil }
        cancelAutoplay()
    }

    private var panelBody: some View {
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
        guard rowBudget != .max else { return }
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
        guard screenIsActive, !SnapshotHarness.isActive else { return }
        updateHistory(WatchHistory.shared.entries)
        let request = target
        if memoryReady { memoryReady = false }
        if !sharesLoader {
            _ = player.beginTimeline(playbackKey: WatchHistory.key(itemID: item.id, season: video?.season, episode: video?.episode))
        }
        let initial = initialStartFromBeginning ?? !settings.playback.alwaysResume
        if !hasInteracted && startFromBeginning != initial { startFromBeginning = initial }
        let saved: RememberedStreamSource?
        if let profileID = request.profile {
            saved = await StreamSourceMemory.shared.selectedSource(itemID: item.id, mediaType: item.type.rawValue, profileID: profileID)
        } else { saved = nil }
        guard !Task.isCancelled, request == target else { return }
        if rememberedSource != saved { rememberedSource = saved }
        memoryReady = true
        let wait = settings.streamSelection.discoveryWait
        if wait >= 0, !userPickedStream, pickerAutoplay.autoplayMode != .manual, !explicitSelection,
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
            await loader.load(item: item, video: video, settings: settings)
            guard !Task.isCancelled, request == target else { return }
            player.streamsReady(playbackKey: WatchHistory.key(itemID: item.id, season: video?.season, episode: video?.episode))
            finishLookup()
        }
    }

    private func finishLookup() {
        discoveryTimer?.cancel()
        scheduleAutoPlay()
    }

    private var pickerWidth: CGFloat { Self.width(in: containerWidth) }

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
            if showsSearch && !loader.streams.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink3)
                    TextField("Find a source", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(FFont.body)
                        .focused($searchFocused)
                        .onSubmit { focusedStream = visibleStreams.first?.id }
                    if !searchText.isEmpty {
                        Droplet(icon: "xmark", size: 32, accessibilityTitle: "Clear source search") {
                            searchText = ""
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
                    showsSearch.toggle()
                    if showsSearch { searchFocused = true }
                    else if !searchText.isEmpty { searchText = "" }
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
            .onChange(of: focusedStream) { _, streamID in
                if let streamID { proxy.scrollTo(streamID, anchor: .center) }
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
                DetailPlayButton(title: "Play", height: 36, isLoading: startingID == scored.id, white: false) {
                    play(scored)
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
                    selectedProviderID = nil
                    selectedResolution = nil
                    searchText = ""
                    showingAllStreams = true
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
        if focusedStream != streams[destination].id { focusedStream = streams[destination].id }
    }

    private func closePicker() {
        cancelAutoplay()
        if let onClose { onClose() }
        else { dismiss() }
    }

    private func displayedGroups(for streams: [ScoredStream]) -> [StreamProviderGroup] {
        StreamSelectionProjection.groups(streams, selection: displaySelection, showAll: showingAllStreams)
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
            if selectedProviderID != nil {
                PillButton(title: allProviderGroups.first(where: { $0.id == selectedProviderID })?.name ?? "Selected addon",
                           icon: "xmark", height: 32) { selectProvider(nil) }
            }
        }
    }

    private var resolutionFilters: some View {
        let counts = projection.counts
        return HStack(spacing: 0) {
            segment("All", note: "\(projection.total)", selected: selectedResolution == nil) {
                cancelAutoplay()
                selectedResolution = nil
            }
            ForEach(["2160p", "1080p", "720p"], id: \.self) { quality in
                segment(quality == "2160p" ? "4K" : quality, note: "\(counts[quality, default: 0])",
                        selected: selectedResolution == quality) {
                    cancelAutoplay()
                    selectedResolution = quality
                }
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
        let enabled = settings.streamSelection.cachedOnly && !showingAllStreams
        return Button {
            cancelAutoplay()
            showingAllStreams = false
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
                warmTask?.cancel()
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
        warmTask?.cancel()
        selectedProviderID = providerID
        showingAllStreams = false
    }

    private func cancelAutoplay() {
        if !hasInteracted { hasInteracted = true }
        if !userPickedStream { userPickedStream = true }
        discoveryTimer?.cancel()
        if discoveryTimer != nil { discoveryTimer = nil }
        if discoveryElapsed { discoveryElapsed = false }
        autoPlayTask?.cancel()
        if autoPlayTask != nil { autoPlayTask = nil }
        if autoplayCountdown != nil { autoplayCountdown = nil }
    }

    private func refresh() {
        cancelAutoplay()
        warmTask?.cancel()
        if let reloadShared { reloadShared(); return }
        retryTask?.cancel()
        retryTask = Task { await loader.retry(item: item, video: video, settings: settings) }
    }

    private func clearFilters() {
        cancelAutoplay()
        selectedResolution = nil
        selectedProviderID = nil
        searchText = ""
        // Empty search recovery should never erase the profile's exclusions.
        if projection.hidden > 0 { showingAllStreams = true }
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
            fileIdx: scored.stream.fileIdx,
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

    /// A5: the same pick the click will use, minted 300 ms after hover/focus.
    private func scheduleWarm(_ scored: ScoredStream, hot: Bool) {
        warmTask?.cancel()
        let scope = PlaybackSourceAttempt.Scope.current
        guard screenIsActive, hot, !choosingReplacement, !RejectedPlaybackSources.shared.excludes(scored.stream, scope: scope) else { return }
        cancelAutoplay()
        if settings.playback.torrent.enabled && TorrentSource.identity(scored.stream) != nil { return }
        if scored.stream.url != nil {
            // A link row: nvp warms the exact link the click will open.
            warmTask = Task {
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                warmLink(scored)
            }
            return
        }
        guard settings.debrid.instantPlaybackLimit > 0 else { return }
        guard let hash = scored.stream.infoHash?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hash.isEmpty,
              let provider = settings.makeDebridProvider() else { return }
        let season = video?.season
        let episode = video?.episode
        let playbackKey = WatchHistory.key(itemID: item.id, season: season, episode: episode)
        warmTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            guard PlaybackSourceAttempt.Scope.current == scope, !RejectedPlaybackSources.shared.excludes(scored.stream, scope: scope) else { return }
            await SpeculativeResolver.shared.prepare(
                hash: hash,
                fileIdx: scored.stream.fileIdx,
                season: season,
                episode: episode,
                title: item.name,
                playbackKey: playbackKey,
                budgetKey: playbackKey,
                sizeBytes: scored.stream.exactSizeBytes,
                provider: provider
            )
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
        guard screenIsActive, memoryReady, projection.request == query,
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
                guard screenIsActive, !Task.isCancelled, !userPickedStream, !player.isRunning else { return }
                autoplayCountdown = remaining
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
            guard screenIsActive, !Task.isCancelled, !userPickedStream, !player.isRunning else { return }
            guard PlaybackSourceAttempt.Scope.current == scope else { return }
            let available = RejectedPlaybackSources.shared.eligible(matches, scope: scope)
            guard let next = available.first else { autoplayCountdown = nil; return }
            play(next, automatic: true, matches: available)
        }
    }

    private func play(_ scored: ScoredStream, automatic: Bool = false, matches: [ScoredStream] = []) {
        guard screenIsActive, projection.request == query, startingID == nil else { return }
        if !userPickedStream { userPickedStream = true }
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
                                     startFromBeginning: startFromBeginning, resumeOverride: !startFromBeginning,
                                     replacementPosition: replacementPosition,
                                     resumeMatchProfile: !automatic && !startFromBeginning && roomRelease == nil && quick == nil ? profileID : nil,
                                     quickStart: quick.map { ($0.stream, playSource(for: $0)) }, startupFallback: fallback, onSourceConfirmed: remember)
        }
        onClose?()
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
        return NextEpisodePlan.make(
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
            fileIdx: scored.stream.fileIdx,
            // Exact only: this reaches nvp as the file length.
            sizeBytes: scored.stream.exactSizeBytes,
            durationSeconds: DetailFormatting.runtimeMinutes(item.runtime).map { Double($0) * 60 }
        )
    }
}
