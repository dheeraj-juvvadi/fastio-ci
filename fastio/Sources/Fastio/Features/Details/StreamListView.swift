import SwiftUI
import AppKit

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

    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var player = PlayerBridge.shared
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var externalPlayer = ExternalPlayerLauncher.shared
    @StateObject private var loader: StreamsLoader
    @State private var memo = PickerMemo()
    private let sharesLoader: Bool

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
    @State private var showsLowerResolutions = false
    @FocusState private var focusedStream: String?
    @FocusState private var searchFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `loader`: the list the page behind already holds for this same title or
    /// episode. Without one the picker asks the addons itself.
    init(item: MediaItem, video: Video? = nil, onClose: (() -> Void)? = nil,
         initialStartFromBeginning: Bool? = nil, explicitSelection: Bool = false,
         choosingReplacement: Bool = false, replacementPosition: Double? = nil,
         resumeRepair: ResumeRepairAttempt? = nil, sheetHeight: CGFloat = 620,
         containerWidth: CGFloat = 1440, roomRelease: PartyReleaseHint? = nil,
         originalLanguage: String? = nil, loader: StreamsLoader? = nil) {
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
        sharesLoader = loader != nil
        _loader = StateObject(wrappedValue: loader ?? StreamsLoader())
    }

    private var playbackTitle: String {
        if let video, let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode) {
            let name = video.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return "\(item.name) \(code)\(name.isEmpty ? "" : " \(name)")"
        }
        return item.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            selectionControls
            content
        }
        .padding(24)
        .frame(width: pickerWidth, height: max(360, sheetHeight), alignment: .topLeading)
        .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .environment(\.flatControls, true)
        .artContext(false)
        .presentationBackground(.clear)
        .task(id: "\(settings.activeProfileID?.uuidString ?? "")/\(video?.id ?? item.id)") {
            guard !SnapshotHarness.isActive else { return }
            if !sharesLoader { _ = player.beginTimeline(playbackKey: WatchHistory.key(itemID: item.id, season: video?.season, episode: video?.episode)) }
            cancelAutoplay()
            userPickedStream = false
            startFromBeginning = initialStartFromBeginning ?? !settings.playback.alwaysResume
            rememberedSource = nil
            if let profileID = settings.activeProfileID {
                let saved = await StreamSourceMemory.shared.source(itemID: item.id,
                    mediaType: item.type.rawValue, profileID: profileID)
                guard !Task.isCancelled, settings.activeProfileID == profileID else { return }
                rememberedSource = saved
            }
            let wait = settings.streamSelection.discoveryWait
            if wait >= 0, pickerAutoplay.autoplayMode != .manual, !explicitSelection, !choosingReplacement, roomRelease == nil {
                discoveryTimer = Task {
                    do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                    guard !Task.isCancelled, !userPickedStream else { return }
                    discoveryElapsed = true
                    scheduleAutoPlay()
                }
            }
            if sharesLoader { await loader.settle(item: item, video: video, settings: settings) }
            else { await loader.load(item: item, video: video, settings: settings) }
            guard !Task.isCancelled else { return }
            discoveryTimer?.cancel()
            if !sharesLoader { player.streamsReady(playbackKey: WatchHistory.key(itemID: item.id, season: video?.season, episode: video?.episode)) }
            scheduleAutoPlay()
        }
        .onChange(of: loader.streams.count) { _, _ in
            if discoveryElapsed { scheduleAutoPlay() }
        }
        .onChange(of: settings.streamSelection) { _, _ in cancelAutoplay() }
        .onChange(of: settings.playback.upNext) { _, _ in cancelAutoplay() }
        .simultaneousGesture(TapGesture().onEnded { cancelAutoplay() })
        .onKeyPress { _ in cancelAutoplay(); return .ignored }
        .onKeyPress(.escape) { closePicker(); return .handled }
        .onExitCommand(perform: closePicker)
        .onChange(of: player.isRunning) { _, running in
            if running { startingID = nil }
        }
        .onDisappear {
            warmTask?.cancel()
            cancelAutoplay()
        }
        .sheet(isPresented: $showingSettings) { StreamsSettingsScreen(onBack: { showingSettings = false }) }
        .sheet(item: $infoStream) { StreamInfoSheet(scored: $0) }
    }

    private var pickerWidth: CGFloat { Self.width(in: containerWidth) }

    static func width(in container: CGFloat) -> CGFloat {
        if container < 1100 { return max(320, min(520, container * 0.9)) }
        return container < 1280 ? 480 : 560
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Choose a source")
                        .font(FFont.page)
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text([playbackTitle, item.year.map(String.init), "\(pickerStreams.count) sources"]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
                headerActions
            }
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
            if showsSearch && loader.streams.count > 30 {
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
            if loader.streams.count > 30 {
                Droplet(icon: "magnifyingglass", size: 32, accessibilityTitle: "Find a source") {
                    cancelAutoplay()
                    showsSearch = true
                    searchFocused = true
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
        } else if player.isRunning {
            banner(text: "Playing in player", systemImage: "play.circle.fill", showStop: true)
        } else if case .failed = player.state {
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
        // Each of these sorts and filters every stream, so cache them per
        // data/filter key instead of re-sorting on every row-staging tick.
        let remembered = rememberedCandidate
        let projection = currentProjection(remembered: remembered)
        let streams = projection.streams
        let recommended = projection.recommended
        let groups = projection.groups
        let lowerCount = projection.lowerCount
        // Every row's menu lists the addons.
        let providers = allProviderGroups
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    statusBanner
                    resumeBanner
                    if let hint = roomRelease {
                        if let match = hint.match(in: streams) {
                            HStack {
                                Label("Matches host’s release", systemImage: "person.2.fill").font(FFont.body.weight(.semibold))
                                Spacer()
                                PillButton(title: "Play match", height: 32) { play(match) }
                            }.padding(12)
                        } else if !loader.isLoading {
                            Text("No exact release match among these sources.").font(FFont.caption).foregroundStyle(Theme.ink2)
                        }
                    }
                    if let remembered, streams.contains(where: { $0.id == remembered.id }),
                       !player.isRunning, startingID == nil {
                        RememberedSourceBanner(source: remembered) { play(remembered) }
                    }
                    if let recommended { bestMatchCard(recommended, providers: providers) }
                    if loader.isLoading && loader.streams.isEmpty {
                        loadingState
                    } else if let error = loader.errorMessage, loader.streams.isEmpty {
                        messageState(symbol: "wifi.exclamationmark", text: error, showRetry: true)
                    } else if let empty = loader.emptyMessage {
                        messageState(symbol: "antenna.radiowaves.left.and.right.slash", text: empty, showRetry: true)
                    } else if streams.isEmpty && !loader.isLoading && loader.pendingPlugins == 0 {
                        messageState(symbol: "line.3.horizontal.decrease", text: "No sources match your filters.", showRetry: false)
                        PillButton(title: "Clear filters", icon: "arrow.counterclockwise", action: clearFilters)
                    }
                    ForEach(groups) { group in
                        resolutionSection(group, bestID: recommended?.id, providers: providers)
                    }
                    if settings.streamSelection.sortMode != .preferenceScore && lowerCount > 0 && selectedResolution == nil && searchText.isEmpty {
                        PillButton(title: showsLowerResolutions ? "Show fewer" : "Show \(lowerCount) more",
                                   icon: showsLowerResolutions ? "chevron.up" : "chevron.down", height: 32) {
                            cancelAutoplay()
                            showsLowerResolutions.toggle()
                        }
                    }
                    if loader.isLoading || loader.pendingPlugins > 0 { pendingLookups }
                    filterRecovery
                    addonErrors
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
            .onChange(of: focusedStream) { _, streamID in
                if let streamID { proxy.scrollTo(streamID, anchor: .center) }
            }
            .onChange(of: groups.flatMap(\.streams).map(\.id)) { _, streamIDs in
                if let focusedStream, !streamIDs.contains(focusedStream) {
                    self.focusedStream = streamIDs.first
                }
            }
        }
    }

    private func resolutionSection(_ group: PickerResolutionGroup, bestID: String?,
                                   providers: [StreamProviderGroup]) -> some View {
        // Not a stack: each row stays a direct child of the lazy list, so only
        // the rows on screen are built.
        Group {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SectionTitle(group.title)
                Text("\(group.streams.count) sources")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink3)
            }
            .padding(.horizontal, 12)
            ForEach(group.streams) { scored in
                streamRow(scored, isBest: bestID == scored.id, providers: providers)
                    .padding(.top, -12)
                    .id(scored.id)
            }
        }
    }

    private func bestMatchCard(_ scored: ScoredStream, providers: [StreamProviderGroup]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SourcePickerTags(scored: scored, showsAddon: false)
            HStack(spacing: 6) {
                Text("Best match").font(FFont.body).fontWeight(.semibold).foregroundStyle(Theme.ink)
                Text("· \(scored.stream.sizeLabel ?? "Size unknown") · \(scored.addonName)")
                    .font(FFont.caption).foregroundStyle(Theme.ink2).lineLimit(1)
            }
            if settings.streamSelection.usesScore {
                Text("\(settings.streamSelection.scoreProfile.total(for: scored.stream)) points · Your stream preferences")
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
            }
            SourcePickerFileName(stream: scored.stream)
            HStack(spacing: 12) {
                SourcePickerAvailability(stream: scored.stream)
                Spacer(minLength: 0)
                PlayCapsule(title: "Play", sub: resumeSubtitle, isLoading: startingID == scored.id) { play(scored) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fGlass(RoundedRectangle(cornerRadius: 28, style: .continuous), style: .flat)
        .contextMenu { streamActions(scored, providers: providers) }
    }

    private var resumePosition: Double? {
        if let replacementPosition { return replacementPosition }
        guard let entry = history.entry(itemID: item.id, season: video?.season, episode: video?.episode),
              !entry.isEffectivelyCompleted else { return nil }
        return entry.positionSeconds
    }

    private var resumeSubtitle: String? {
        guard !startFromBeginning, let resumePosition, resumePosition >= 1 else { return nil }
        return "Resume · \(resumeTimestamp(resumePosition))"
    }

    private var pendingLookups: some View {
        let remaining = max(0, loader.totalAddons - loader.completedAddons)
        return HStack(spacing: 10) {
            if reduceMotion { ProgressPill(fraction: 0.5).frame(width: 32) }
            else { HomeShimmer(corner: 16).frame(width: 32, height: 8) }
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
                    showsLowerResolutions = true
                }
            }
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

    struct PickerResolutionGroup: Identifiable {
        let id: String
        let title: String
        let streams: [ScoredStream]
    }

    private var pickerCandidates: [ScoredStream] {
        displayedGroups.flatMap(\.streams)
    }

    private var pickerStreams: [ScoredStream] {
        currentProjection(remembered: rememberedCandidate).streams
    }

    private func currentProjection(remembered: ScoredStream?) -> PickerMemo.Projection {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterKey = PickerMemo.FilterKey(base: memoKey, query: query, resolution: selectedResolution,
                                             showsLower: showsLowerResolutions, hasSearch: !searchText.isEmpty)
        return memo.projection(filterKey) {
            let streams = pickerCandidates.filter { scored in
                matchesQuickFilters(scored) && (selectedResolution == nil || scored.stream.quality == selectedResolution)
            }
            let recommended = bestMatch(in: streams, remembered: remembered)
            let groups = visibleResolutionGroups(of: streams)
            return PickerMemo.Projection(streams: streams, recommended: recommended, groups: groups,
                                         lowerCount: lowerResolutionCount(in: streams))
        }
    }

    private func matchesQuickFilters(_ scored: ScoredStream) -> Bool {
        let query = loader.streams.count > 30 ? searchText.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return query.isEmpty || [scored.addonName, scored.stream.behaviorHints?.filename ?? "",
                                scored.stream.name ?? "", scored.stream.title ?? "", scored.stream.description ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private func bestMatch(in rows: [ScoredStream], remembered: ScoredStream?) -> ScoredStream? {
        let streams = rows.filter(\.canRecommendForPlayback)
        if settings.streamSelection.usesScore {
            return settings.streamSelection.scoreProfile.ranked(streams).first
        }
        if let remembered, streams.contains(where: { $0.id == remembered.id }) {
            return remembered
        }
        return settings.streamSelection.sorted(streams).first
    }

    /// One pass over the streams; this used to rebuild the whole filtered
    /// list once per resolution.
    private func resolutionGroups(of streams: [ScoredStream]) -> [PickerResolutionGroup] {
        var byQuality: [String: [ScoredStream]] = [:]
        for scored in streams { byQuality[scored.stream.quality ?? "Other", default: []].append(scored) }
        return byQuality.keys.sorted {
            let leftRank = StreamOrdering.qualityRank($0)
            let rightRank = StreamOrdering.qualityRank($1)
            return leftRank == rightRank ? $0 < $1 : leftRank > rightRank
        }.map { quality in
            PickerResolutionGroup(id: quality, title: quality == "2160p" ? "4K." : "\(quality).",
                                  streams: byQuality[quality] ?? [])
        }
    }

    private func lowerResolutionCount(in streams: [ScoredStream]) -> Int {
        streams.filter { StreamOrdering.qualityRank($0.stream.quality) <= StreamOrdering.qualityRank("720p") }.count
    }

    private var visibleResolutionGroups: [PickerResolutionGroup] {
        currentProjection(remembered: rememberedCandidate).groups
    }

    private func visibleResolutionGroups(of streams: [ScoredStream]) -> [PickerResolutionGroup] {
        if settings.streamSelection.sortMode == .preferenceScore {
            return streams.isEmpty ? [] : [PickerResolutionGroup(id: "ranked", title: "Ranked sources",
                streams: settings.streamSelection.scoreProfile.ranked(streams))]
        }
        return resolutionGroups(of: streams).filter { group in
            showsLowerResolutions || selectedResolution != nil || !searchText.isEmpty
                || StreamOrdering.qualityRank(group.id) > StreamOrdering.qualityRank("720p")
        }
    }

    private var visibleStreams: [ScoredStream] {
        visibleResolutionGroups.flatMap(\.streams)
    }

    private func moveFocus(_ direction: MoveCommandDirection, from scored: ScoredStream) {
        let streams = visibleStreams
        guard let index = streams.firstIndex(where: { $0.id == scored.id }) else { return }
        let delta: Int
        switch direction {
        case .up: delta = -1
        case .down: delta = 1
        default: return
        }
        cancelAutoplay()
        let destination = min(max(0, index + delta), streams.count - 1)
        focusedStream = streams[destination].id
    }

    private func closePicker() {
        cancelAutoplay()
        if let onClose { onClose() }
        else { dismiss() }
    }

    private var displayedGroups: [StreamProviderGroup] {
        memo.displayed(memoKey) { displayedGroups(for: loader.streams) }
    }

    private func displayedGroups(for streams: [ScoredStream]) -> [StreamProviderGroup] {
        var selection = settings.streamSelection
        if settings.debrid.enabled && settings.debrid.hasCredentials {
            selection.resultLimit = min(selection.resultLimit, max(5, min(settings.debrid.maxResults, 50)))
            if settings.debrid.useCachedStreams && selection.sortMode != .preferenceScore { selection.sortMode = .cachedFirst }
        }
        return StreamSelectionProjection.groups(streams, selection: selection,
                                                selectedProviderID: selectedProviderID, showAll: showingAllStreams)
    }

    private var memoKey: PickerMemo.Key {
        PickerMemo.Key(version: loader.streamsVersion, selection: settings.streamSelection, debrid: settings.debrid,
                       provider: selectedProviderID, showAll: showingAllStreams, remembered: rememberedSource,
                       season: video?.season, episode: video?.episode)
    }

    private var allProviderGroups: [StreamProviderGroup] {
        memo.providers(memoKey) {
            StreamSelectionProjection.groups(loader.streams, selection: settings.streamSelection, showAll: true)
        }
    }

    private var rememberedCandidate: ScoredStream? {
        guard let rememberedSource else { return nil }
        return memo.remembered(memoKey) {
            let eligible = settings.streamSelection.sorted(loader.streams.filter {
                (showingAllStreams || settings.streamSelection.includes($0))
                    && (selectedProviderID == nil || selectedProviderID == $0.providerID)
            })
            return rememberedSource.preferred(in: eligible, season: video?.season, episode: video?.episode)
        }
    }

    private var hiddenStreamCount: Int {
        max(0, loader.streams.count - displayedGroups.reduce(0) { $0 + $1.streams.count })
    }

    private var selectionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    resolutionFilters
                    Spacer(minLength: 6)
                    instantFilter
                }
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
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = memo.resolutionSummary(memoKey, query: query) {
            let candidates = pickerCandidates.filter(matchesQuickFilters)
            let counts = Dictionary(grouping: candidates, by: { $0.stream.quality ?? "" }).mapValues(\.count)
            return PickerMemo.ResolutionSummary(total: candidates.count, counts: counts)
        }
        return HStack(spacing: 6) {
            FilterPill(title: "All \(summary.total)", isOn: selectedResolution == nil) {
                cancelAutoplay()
                selectedResolution = nil
            }
            ForEach(["2160p", "1080p", "720p"], id: \.self) { quality in
                let count = summary.counts[quality, default: 0]
                FilterPill(title: "\(quality == "2160p" ? "4K" : quality) \(count)", isOn: selectedResolution == quality) {
                    cancelAutoplay()
                    selectedResolution = quality
                }
            }
        }
        .pillTrack(selectedResolution ?? "all")
        .fixedSize()
    }

    private var instantFilter: some View {
        let enabled = settings.streamSelection.cachedOnly && !showingAllStreams
        return FilterPill(title: "Instant only", icon: enabled ? "bolt.fill" : "bolt", isOn: enabled) {
            cancelAutoplay()
            showingAllStreams = false
            var selection = settings.streamSelection
            selection.cachedOnly = !enabled
            settings.streamSelection = selection
        }
    }

    @ViewBuilder
    private var resumeBanner: some View {
        if let resumePosition, resumePosition >= 1 {
            HStack {
                Text("Resume at \(resumeTimestamp(resumePosition))")
                Spacer()
                FilterPill(title: "Resume", isOn: !startFromBeginning) {
                    cancelAutoplay()
                    startFromBeginning = false
                }
                FilterPill(title: "Start over", isOn: startFromBeginning) {
                    cancelAutoplay()
                    startFromBeginning = true
                }
            }
            .pillTrack(startFromBeginning)
            .font(FFont.caption)
            .foregroundStyle(Theme.ink2)
        }
    }

    private func streamRow(_ scored: ScoredStream, isBest: Bool, providers: [StreamProviderGroup]) -> some View {
        HStack(spacing: 6) {
            StreamRow(scored: scored, isStarting: startingID == scored.id,
                      isBest: isBest,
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
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.ink3)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        // Not .borderlessButton: that is an AppKit pop-up button per row.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: 32, height: 32)
        .fGlass(Circle())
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
        userPickedStream = true
        discoveryTimer?.cancel()
        discoveryTimer = nil
        discoveryElapsed = false
        autoPlayTask?.cancel()
        autoPlayTask = nil
        autoplayCountdown = nil
    }

    private func resumeTimestamp(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0))
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    private func refresh() {
        cancelAutoplay()
        warmTask?.cancel()
        Task { await loader.retry(item: item, video: video, settings: settings) }
    }

    private func clearFilters() {
        cancelAutoplay()
        selectedResolution = nil
        selectedProviderID = nil
        searchText = ""
        showingAllStreams = false
        var selection = settings.streamSelection
        selection.clearFilters()
        settings.streamSelection = selection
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

    private var loadingState: some View {
        VStack(spacing: 6) {
            ForEach(0..<4, id: \.self) { _ in
                if reduceMotion {
                    Capsule().fill(Theme.fill).frame(height: 68)
                } else {
                    HomeShimmer(corner: 34).frame(height: 68)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading sources")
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
        guard hot, !choosingReplacement, !RejectedPlaybackSources.shared.excludes(scored.stream, scope: scope) else { return }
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
        guard autoPlayTask == nil, !explicitSelection, !choosingReplacement, roomRelease == nil,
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
                guard !Task.isCancelled, !userPickedStream, !player.isRunning else { return }
                autoplayCountdown = remaining
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
            guard !Task.isCancelled, !userPickedStream, !player.isRunning else { return }
            guard PlaybackSourceAttempt.Scope.current == scope else { return }
            let available = RejectedPlaybackSources.shared.eligible(matches, scope: scope)
            guard let next = available.first else { autoplayCountdown = nil; return }
            play(next, automatic: true, matches: available)
        }
    }

    private func play(_ scored: ScoredStream, automatic: Bool = false, matches: [ScoredStream] = []) {
        userPickedStream = true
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
                                     replacementPosition: replacementPosition, quickStart: quick.map { ($0.stream, playSource(for: $0)) }, startupFallback: fallback, onSourceConfirmed: remember)
        }
        onClose?()
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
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

/// Filtering and sorting every source is the picker's largest cost, and one
/// redraw needs the result about seven times.
@MainActor
private final class PickerMemo {
    struct Key: Equatable {
        let version: Int
        let selection: StreamSelectionSettings
        let debrid: DebridSettings
        let provider: String?
        let showAll: Bool
        let remembered: RememberedStreamSource?
        let season: Int?
        let episode: Int?
    }

    struct FilterKey: Equatable {
        let base: Key
        let query: String
        let resolution: String?
        let showsLower: Bool
        let hasSearch: Bool
    }

    struct Projection {
        let streams: [ScoredStream]
        let recommended: ScoredStream?
        let groups: [StreamListView.PickerResolutionGroup]
        let lowerCount: Int
    }

    struct ResolutionSummary {
        let total: Int
        let counts: [String: Int]
    }

    private var key: Key?
    private var displayed: [StreamProviderGroup]?
    private var providers: [StreamProviderGroup]?
    private var remembered: ScoredStream??
    private var projectionKey: FilterKey?
    private var projectionValue: Projection?
    private var resolutionKey: (Key, String)?
    private var resolutionSummary: ResolutionSummary?

    private func use(_ next: Key) {
        guard key != next else { return }
        key = next
        displayed = nil
        providers = nil
        remembered = .none
        projectionKey = nil
        projectionValue = nil
        resolutionKey = nil
        resolutionSummary = nil
    }

    func projection(_ key: FilterKey, _ make: () -> Projection) -> Projection {
        use(key.base)
        if projectionKey == key, let projectionValue { return projectionValue }
        let made = make()
        projectionKey = key
        projectionValue = made
        return made
    }

    func resolutionSummary(_ base: Key, query: String, _ make: () -> ResolutionSummary) -> ResolutionSummary {
        use(base)
        if let resolutionKey, resolutionKey.0 == base, resolutionKey.1 == query, let resolutionSummary {
            return resolutionSummary
        }
        let made = make()
        resolutionKey = (base, query)
        resolutionSummary = made
        return made
        }

    func displayed(_ key: Key, _ make: () -> [StreamProviderGroup]) -> [StreamProviderGroup] {
        use(key)
        if let displayed { return displayed }
        let made = make()
        displayed = made
        return made
    }

    func providers(_ key: Key, _ make: () -> [StreamProviderGroup]) -> [StreamProviderGroup] {
        use(key)
        if let providers { return providers }
        let made = make()
        providers = made
        return made
    }

    func remembered(_ key: Key, _ make: () -> ScoredStream?) -> ScoredStream? {
        use(key)
        if let remembered { return remembered }
        let made = make()
        remembered = .some(made)
        return made
    }
}
