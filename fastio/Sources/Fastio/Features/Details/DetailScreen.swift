import AppKit
import SwiftUI
import WebKit

/// Keep every navigation entry point on the same native stack. A change of
/// profile or title invalidates the entire presentation, including its loaders.
struct DetailScreen: View {
    let item: MediaItem
    let autoPlay: Bool
    let initialTab: DetailLowerTab
    let sources: DetailSourceRequest?
    @ObservedObject private var settings = Settings.shared
    @State private var entryProfile = Settings.shared.activeProfileID
    @State private var initialRouteValid = true

    init(item: MediaItem, autoPlay: Bool = false, initialTab: DetailLowerTab = .overview,
         sources: DetailSourceRequest? = nil) {
        self.item = item
        self.autoPlay = autoPlay
        self.initialTab = initialTab
        self.sources = sources
    }

    var body: some View {
        let key = DetailArtworkKey(item, profile: settings.activeProfileID)
        let useEntry = initialRouteValid && entryProfile == key.profile
        GeometryReader { proxy in
            DetailPage(item: item, key: key, viewport: proxy.size, autoPlay: useEntry && autoPlay,
                       initialTab: initialTab, sources: useEntry ? sources : nil)
                .id(key)
        }
        .onChange(of: key.profile) { _, _ in
            // A profile change must not replay the previous viewer's command.
            if initialRouteValid { initialRouteValid = false }
        }
        .background(DetailPalette.canvas.ignoresSafeArea())
        .navigationTitle(item.name)
        .pushedScreenChrome()
        .modifier(ForYouDetailsDwell(item: item))
    }
}

private struct DetailPage: View {
    let item: MediaItem
    let key: DetailArtworkKey
    let viewport: CGSize
    let sourceRequest: DetailSourceRequest?
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var collections = CollectionStore.shared
    @ObservedObject private var resume = ResumePlaybackCoordinator.shared
    @ObservedObject private var enrichmentSettings = EnrichmentStore.shared
    @StateObject private var loader: MetaDetailLoader
    @StateObject private var extra = MetaEnrichmentLoader()
    @StateObject private var sources = DetailSources()
    private let history = WatchHistory.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.pushTitle) private var pushTitle

    @State private var selectedSeason = -1
    @State private var sheet: DetailSheet?
    @State private var panel: DetailSourcePanel?
    @State private var panelOffered = false
    @State private var showingNewCollection = false
    @State private var newCollectionTitle = ""
    @State private var episodes = DetailEpisodeData()
    @State private var historyRevision = 0
    @State private var episodeDataRevision = 0
    @State private var preparedRevision: Int?
    @State private var metadataReady = false
    @State private var entryReady = false
    @State private var lowerReady = false
    @State private var enrichmentReady = false
    @State private var autoPlayPending: Bool
    @State private var scrollTarget: DetailLowerTab
    @State private var selectedSection: MetaSectionKey?
    @State private var pastHero = false
    @State private var episodeRuntimes = [String: Double]()
    @State private var sourceStatus: DetailSourceStatus?
    @State private var rememberedFormat: RememberedFormat?
    @State private var sourceMemoryRevision = 0
    @State private var sourceRetry = 0
    @State private var metadataRetry = 0
    @State private var enrichmentRetry = 0
    @State private var warming = false

    init(item: MediaItem, key: DetailArtworkKey, viewport: CGSize, autoPlay: Bool,
         initialTab: DetailLowerTab, sources: DetailSourceRequest?) {
        self.item = item
        self.key = key
        self.viewport = viewport
        sourceRequest = sources
        _loader = StateObject(wrappedValue: MetaDetailLoader(item: item))
        _autoPlayPending = State(initialValue: autoPlay)
        _scrollTarget = State(initialValue: initialTab)
        _selectedSection = State(initialValue: initialTab == .cast ? .cast : (initialTab == .details ? .details : nil))
    }

    private var current: MediaItem { extra.enrichment.applying(to: loader.item) }
    private var isSeries: Bool { item.type == .series || item.type == .tv }
    private var groups: [SeasonGroup] { episodes.groups }
    private var episodeSnapshot: DetailEpisodeSnapshot { episodes.snapshot }
    private var isSaved: Bool { library.isSaved(id: item.id, type: item.type.rawValue) }
    private var isWatched: Bool {
        isSeries && !mainSeasonVideos.isEmpty ? episodeSnapshot.regularWatched : episodeSnapshot.titleWatched
    }
    private var layout: DetailLayout {
        let reserve = panel != nil || (!panelOffered && !autoPlayPending && !SnapshotHarness.isActive)
        return DetailLayout(viewport: viewport, series: isSeries, reservePanel: reserve)
    }
    private var hasPlaybackTarget: Bool { !isSeries || sourceVideo != nil }
    private var isStarting: Bool { resume.startingKey != nil && resume.startingKey == watchEntry?.id }
    private var canUseReturn: Bool {
        screenIsActive && sheet == nil && !showingNewCollection && (panel == nil || layout.docksPanel)
    }
    private var target: DetailSourceTarget {
        DetailSourceTarget(item: current, video: sourceVideo, profile: key.profile)
    }
    private var playbackReady: Bool { metadataReady && preparedRevision == loader.episodeRevision }

    var body: some View {
        presentation
            .onAppear { AppNavigator.shared.opened(item) }
            .onDisappear {
                AppNavigator.shared.closed(item)
                suspendPage()
            }
            .onReceive(AppNavigator.shared.$backRequests.dropFirst()) { _ in
                guard screenIsActive, AppNavigator.shared.openTitles.last?.id == item.id else { return }
                goBack()
            }
            .onChange(of: screenIsActive) { _, active in
                if !active { suspendPage() }
            }
            .onReceive(history.$entries.dropFirst()) { _ in
                if screenIsActive { historyRevision &+= 1 }
            }
            .onChange(of: target) { previous, _ in
                guard screenIsActive, isSeries, let open = panel, open.followsTitle,
                      open.video?.id == previous.videoID, open.video?.season == previous.season,
                      open.video?.episode == previous.episode else { return }
                let next = DetailSourcePanel(video: sourceVideo, explicit: true, followsTitle: true)
                if panel != next { panel = next }
            }
            .onReceive(NotificationCenter.default.publisher(for: StreamSourceMemory.didRemember)
                .receive(on: DispatchQueue.main)) { note in
                guard screenIsActive, let request = rememberedRequest,
                      let change = note.object as? StreamSourceMemory.Change,
                      change.profileID == request.profileID, change.itemID == request.itemID,
                      change.mediaType == request.mediaType else { return }
                sourceMemoryRevision &+= 1
            }
    }

    private var presentation: some View {
        pageWithTasks
            .overlay(alignment: .top) { scrollBar }
            .overlay(alignment: .topLeading) {
                BackDroplet(action: goBack)
                    .background(.black.opacity(0.36), in: Circle())
                    .artContext()
                    .padding(.leading, layout.leading)
                    .padding(.top, 18)
            }
            .overlay { sourceOverlay }
            .accessibilityAction(.escape, escape)
            .onExitCommand { if screenIsActive { escape() } }
            .background {
                if screenIsActive {
                    Button("Back", action: goBack)
                        .keyboardShortcut("[", modifiers: .command)
                        .hidden()
                }
            }
            .sheet(item: $sheet) { destination in sheetContent(destination) }
            .alert("New Collection", isPresented: $showingNewCollection) {
                TextField("Collection name", text: $newCollectionTitle)
                Button("Create") {
                    let collection = collections.create(title: newCollectionTitle)
                    collections.add(current, to: collection.id)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Create a collection and add \(current.name).")
            }
    }

    private struct EpisodeRequest: Equatable {
        let metadata: Int
        let history: Int
        let furthest: Bool
    }

    private struct ExtraRequest: Equatable {
        let configuration: TmdbConfiguration
        let retry: Int
    }

    private var pageWithTasks: some View {
        let request = EpisodeRequest(metadata: loader.episodeRevision, history: historyRevision,
                                     furthest: settings.home.upNextFromFurthest)
        let extraKey = ExtraRequest(configuration: TmdbConfiguration(settings: enrichmentSettings.settings),
                                    retry: enrichmentRetry)
        return page
            .background {
                if !SnapshotHarness.isActive, hasPlaybackTarget {
                    DetailSourceMonitor(item: current, video: sourceVideo, target: target, retry: sourceRetry, loader: sources.loader) { next in
                        if sourceStatus == nil && next.checking && !next.playable { return }
                        if sourceStatus != next { sourceStatus = next }
                    }
                }
            }
            .task(id: screenIsActive) { if screenIsActive { await stageEntry() } }
            .task(id: screenIsActive ? metadataRetry : nil) {
                if screenIsActive { await loadMetadata() }
            }
            .task(id: screenIsActive ? request : nil) {
                if screenIsActive { await prepareEpisodes(request) }
            }
            .task(id: screenIsActive && lowerReady ? extraKey : nil) {
                if screenIsActive && lowerReady { await loadEnrichment() }
            }
            .task(id: screenIsActive ? rememberedLookup : nil) { await lookupSelection() }
            .task(id: screenIsActive ? episodeSnapshot.nextRelease : nil) {
                if screenIsActive { await waitForRelease() }
            }
            .onChange(of: readyToOffer, initial: true) { _, ready in
                if ready { offerSources() }
            }
    }

    private var page: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    heroCopy
                        .padding(.top, 72)
                        .frame(minHeight: layout.heroHeight, alignment: .bottomLeading)
                    if lowerReady {
                        lowerContent.padding(.bottom, 64)
                    }
                }
                .padding(.leading, layout.leading)
                .padding(.trailing, layout.trailing + layout.panelSpace)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .topLeading) {
                    DetailArtwork(key: key, catalog: item.background, metadata: loader.item.background,
                                  localized: extra.enrichment.backdrop, poster: current.poster,
                                  allowPoster: metadataReady && (enrichmentReady || !extra.isTMDBConfigured),
                                  viewport: viewport, height: layout.heroHeight + 60, panelSpace: layout.panelSpace)
                }
            }
            .onChange(of: enrichmentReady) { _, ready in
                guard ready, scrollTarget != .overview else { return }
                proxy.scrollTo(scrollTarget, anchor: .top)
                scrollTarget = .overview
            }
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y > layout.heroHeight - 110
            } action: { _, past in if pastHero != past { pastHero = past } }
            .scrollClipDisabled()
            .environment(\.customPosterSurface, .details)
            .artContext()
        }
    }

    @ViewBuilder private var scrollBar: some View {
        if pastHero {
            DetailScrollBar(item: current, playLabel: playLabel,
                            playSubtitle: playSubtitle, source: splitSource, hasPlaybackTarget: hasPlaybackTarget,
                            showsActions: settings.metaScreen.isEnabled(.actions),
                            isStarting: isStarting, sourcesOpen: panel != nil, acceptsReturn: canUseReturn,
                            leading: layout.leading, trailing: layout.trailing, copyWidth: layout.copyWidth,
                            onPlay: primaryPlay, onSources: toggleSources)
                .padding(.trailing, layout.panelSpace)
                .id(target)
        }
    }

    // The title and both targets mount immediately. Metadata, progress and
    // movie stream discovery run independently. Do not gate them on artwork.
    private func stageEntry() async {
        if !entryReady {
            if !reduceMotion && !SnapshotHarness.isActive && sourceRequest == nil && !autoPlayPending {
                do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            entryReady = true
        }
        if !lowerReady {
            do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
            lowerReady = true
        }
        guard !SnapshotHarness.isActive, !Task.isCancelled else { return }
        do { try await Task.sleep(for: .milliseconds(96)) } catch { return }
        WarmPlayer.shared.prepare()
        if !warming {
            warming = true
            PlaybackWarmer.shared.detailsOpened(current)
        }
    }

    private func suspendPage() {
        loader.cancelPending()
        extra.cancelPending()
        sources.loader.cancelPending()
        guard warming else { return }
        warming = false
        PlaybackWarmer.shared.detailsClosed()
    }

    private func loadMetadata() async {
        guard !Task.isCancelled, !metadataReady else { return }
        if metadataRetry > 0 { await loader.retry(settings: settings) }
        else { await loader.load(settings: settings) }
        guard !Task.isCancelled, settings.activeProfileID == key.profile else { return }
        if !metadataReady { metadataReady = true }
        extra.includeEmbeddedTrailer(from: loader.item)
        if isSeries && !SnapshotHarness.isActive { history.registerSeries(loader.item) }
    }

    private func prepareEpisodes(_ request: EpisodeRequest) async {
        let title = loader.item
        let rows = history.entries
        let old = episodes
        let task = Task.detached(priority: .userInitiated) { () -> DetailEpisodeData? in
            guard !Task.isCancelled else { return nil }
            let next = DetailEpisodeData(item: title, history: rows, preferFurthest: request.furthest)
            return next == old ? nil : next
        }
        let next = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, request.metadata == loader.episodeRevision,
              request.history == historyRevision, settings.activeProfileID == key.profile else { return }
        if let next {
            episodes = next
            episodeDataRevision &+= 1
            if next.group(selectedSeason) == nil,
               let season = DetailEpisodeState.initialSeason(groups: next.groups, preferredVideo: next.snapshot.selection.video) {
                selectedSeason = season
            }
        }
        if preparedRevision != request.metadata { preparedRevision = request.metadata }
    }

    private func waitForRelease() async {
        guard let release = episodeSnapshot.nextRelease else { return }
        while release.timeIntervalSinceNow > 0 {
            do { try await Task.sleep(for: .seconds(min(86_400, max(0.05, release.timeIntervalSinceNow)))) }
            catch { return }
        }
        guard !Task.isCancelled else { return }
        historyRevision &+= 1
    }

    private func loadEnrichment() async {
        await extra.load(item: loader.item, force: enrichmentRetry > 0 && !enrichmentReady)
        guard !Task.isCancelled else { return }
        if !enrichmentReady { enrichmentReady = true }
    }

    private func retryMetadata() {
        if metadataReady { metadataReady = false }
        metadataRetry &+= 1
    }

    private func goBack() {
        if sheet != nil { sheet = nil; return }
        dismiss()
    }

    private func openRelated(_ related: MediaItem) {
        guard let pushTitle else { sheet = .related(related); return }
        sheet = nil
        pushTitle(related)
    }

    private func escape() {
        if sheet == nil, panel != nil { closeSources() } else { goBack() }
    }

    private func openSources(_ video: Video?, explicit: Bool = false, startOver: Bool? = nil,
                             followsTitle: Bool = false) {
        if !panelOffered { panelOffered = true }
        let next = DetailSourcePanel(video: video, explicit: explicit, startOver: startOver, followsTitle: followsTitle)
        if panel != next { panel = next }
    }

    private func toggleSources() {
        if panel == nil { openSources(sourceVideo, explicit: true, followsTitle: true) }
        else { closeSources() }
    }

    private func closeSources() {
        if !panelOffered { panelOffered = true }
        if panel != nil { panel = nil }
    }

    private var readyToOffer: Bool {
        guard screenIsActive, !SnapshotHarness.isActive, entryReady, !panelOffered else { return false }
        if autoPlayPending { return isSeries ? playbackReady : preparedRevision != nil }
        // Keep watching can supply a history key rather than an addon's actual
        // video ID. Resolve its season and episode before asking for files.
        if sourceRequest?.video != nil && isSeries { return playbackReady }
        return sourceRequest != nil || !isSeries || sourceVideo != nil || playbackReady
    }

    private func offerSources() {
        guard readyToOffer else { return }
        if autoPlayPending {
            autoPlayPending = false
            panelOffered = true
            if hasPlaybackTarget { primaryPlay() }
            else { openSources(nil, explicit: true, followsTitle: true) }
        } else if let sourceRequest {
            let video = sourceRequest.resolvedVideo(in: episodes) ?? sourceVideo
            openSources(video, explicit: true, startOver: sourceRequest.startOver)
        } else if layout.docksPanel && hasPlaybackTarget {
            openSources(sourceVideo, explicit: true, followsTitle: true)
        } else {
            panelOffered = true
        }
    }

    private var sourceOverlay: some View {
        let width = StreamListView.width(in: viewport.width)
        let height = max(0, viewport.height - 32)
        return ZStack(alignment: .trailing) {
            if let panel {
                Group {
                    if isSeries && panel.video == nil {
                        DetailEpisodePrompt(item: current, groups: groups, loading: !playbackReady,
                                            error: loader.errorMessage, retry: retryMetadata, close: closeSources,
                                            choose: { openSources($0, explicit: true) })
                            .frame(width: width, height: height)
                    } else {
                        let panelTarget = DetailSourceTarget(item: current, video: panel.video, profile: key.profile)
                        let shares = hasPlaybackTarget && panelTarget == target
                        StreamListView(item: current, video: panel.video, onClose: closeSources,
                                       initialStartFromBeginning: panel.startOver, explicitSelection: panel.explicit,
                                       sheetHeight: height, containerWidth: viewport.width,
                                       originalLanguage: extra.enrichment.extra.originalLanguage,
                                       episodeRuntime: panel.video.flatMap { episodeRuntimes[$0.id] },
                                       loader: shares ? sources.loader : nil,
                                       reloadShared: shares ? { sourceRetry &+= 1 } : nil)
                            .id(DetailPanelIdentity(target: panelTarget, shared: shares, explicit: panel.explicit,
                                                    startOver: panel.startOver))
                    }
                }
                .padding(16)
                .transition(reduceMotion ? .identity : .move(edge: .trailing))
            }
        }
        .frame(width: viewport.width, height: viewport.height, alignment: .trailing)
        .animation(reduceMotion || NSApp?.currentEvent?.type == .keyDown ? nil :
            .spring(Spring(settlingDuration: 0.22, dampingRatio: 1)), value: panel != nil)
        .allowsHitTesting(panel != nil)
    }

    @ViewBuilder private func sheetContent(_ destination: DetailSheet) -> some View {
        switch destination {
        case .entity(let catalog):
            TMDBEntityCatalogScreen(catalog: catalog, initialMedia: current.type) { sheet = nil }
        case .person(let id):
            PersonDetailScreen(
                personID: id,
                onOpenDetails: openRelated,
                onClose: { sheet = nil }
            )
        case .related(let item):
            DetailSheetPage { NavigationStack { DetailScreen(item: item) } }
        case .play(let item):
            DetailSheetPage { NavigationStack { DetailScreen(item: item, autoPlay: true) } }
        case .trailer(let trailer):
            DetailTrailerSheet(trailer: trailer, onClose: { sheet = nil })
        case .collection(let collection):
            NavigationStack {
                MetaCollectionSheet(
                    collection: collection,
                    items: extra.enrichment.collectionItems,
                    onOpen: openRelated,
                    onClose: { sheet = nil }
                )
            }
        }
    }

    private struct RememberedRequest: Equatable {
        let profileID: UUID
        let itemID: String
        let mediaType: String
        let season: Int?
        let episode: Int?
    }

    private struct RememberedLookup: Equatable {
        let request: RememberedRequest
        let revision: Int
        let enabledAddons: [UUID]
    }

    private struct RememberedFormat: Equatable {
        let lookup: RememberedLookup
        // A successful lookup can find a playable file with no advertised marks.
        let marks: [DetailFormatMark]?
    }

    private var rememberedRequest: RememberedRequest? {
        guard let entry = watchEntry, let profileID = settings.activeProfileID else { return nil }
        return RememberedRequest(profileID: profileID, itemID: entry.itemID, mediaType: entry.mediaType,
                                 season: entry.season, episode: entry.episode)
    }

    private var rememberedLookup: RememberedLookup? {
        rememberedRequest.map {
            RememberedLookup(request: $0, revision: sourceMemoryRevision,
                             enabledAddons: settings.addons.filter(\.enabled).map(\.id))
        }
    }

    private func lookupSelection() async {
        guard screenIsActive, let lookup = rememberedLookup else { return }
        let request = lookup.request
        let memory = await StreamSourceMemory.shared.selectedSource(itemID: request.itemID,
            mediaType: request.mediaType, profileID: request.profileID)
        guard !Task.isCancelled else { return }
        let marks: [DetailFormatMark]?
        if let memory, memory.season == request.season, memory.episode == request.episode,
           settings.addons.contains(where: { $0.enabled && ($0.id == memory.addonID || $0.manifestURL == memory.addonManifest) }) {
            marks = await Task.detached(priority: .utility) { () -> [DetailFormatMark]? in
                let row = ScoredStream(stream: memory.stream, addonName: memory.addonName, addonLogo: nil)
                return row.canRecommendForPlayback ? DetailFormatMark.marks(for: memory.stream) : nil
            }.value
        } else {
            marks = nil
        }
        guard !Task.isCancelled, settings.activeProfileID == request.profileID, lookup == rememberedLookup else { return }
        let next = RememberedFormat(lookup: lookup, marks: marks)
        if rememberedFormat != next { rememberedFormat = next }
    }

    private var splitSource: DetailSplitSource {
        let selected = rememberedFormat.flatMap { $0.lookup == rememberedLookup ? $0 : nil }
        return .resolve(target: target, status: sourceStatus, selectedMarks: selected?.marks,
                        lookupPending: rememberedRequest != nil && selected == nil, hasTarget: hasPlaybackTarget,
                        metadataReady: playbackReady, discoveryEnabled: !SnapshotHarness.isActive)
    }

    private var heroCopy: some View {
        VStack(alignment: .leading, spacing: 0) {
            DetailHeroHeader(item: current, box: CGSize(width: min(440, layout.copyWidth),
                                                       height: isSeries ? 78 : 118))
            DetailHeroFacts(item: current, details: extra.enrichment.extra, seasonCount: episodes.seasonCount,
                            episodeCount: episodes.episodeCount, showRating: settings.metaScreen.showOverallRatings,
                            director: extra.director)
                .padding(.top, 14)
            if settings.metaScreen.isEnabled(.overview) {
                if let description = current.description, !description.isEmpty {
                    Text(description)
                        .font(.system(size: 15)).lineSpacing(5)
                        .foregroundStyle(DetailPalette.ink.opacity(0.92))
                        .lineLimit(4)
                        .frame(maxWidth: 540, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(description)
                        .padding(.top, 12)
                } else if !metadataReady {
                    DetailLoadingShape().frame(maxWidth: 420).frame(height: 14).padding(.top, 12)
                }
            }
            if settings.metaScreen.isEnabled(.actions) {
                actions.id(target).padding(.top, 24)
            }
            if isSeries {
                if settings.metaScreen.isEnabled(.episodes), let season = episodes.group(selectedSeason) {
                    DetailEpisodeTimeline(episodes: season.episodes, snapshot: episodeSnapshot,
                                          selectedID: (panel?.video ?? sourceVideo)?.id,
                                          availableWidth: layout.copyWidth) { video in
                        openSources(video, explicit: true)
                    }
                    .padding(.top, 26)
                }
            } else {
                DetailRuntimeLine(entry: watchEntry, runtime: DetailFormatting.runtimeMinutes(current.runtime),
                                  isWatched: isWatched, availableWidth: layout.copyWidth, onStartOver: startOver)
                    .padding(.top, 26)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actions: some View {
        DetailActionRow(
            playLabel: playLabel,
            playSubtitle: playSubtitle,
            source: splitSource,
            sourcesOpen: panel != nil,
            hasPlaybackTarget: hasPlaybackTarget,
            acceptsReturn: canUseReturn && !pastHero,
            watchedEnabled: !isSeries || !mainSeasonVideos.isEmpty || isWatched,
            isStarting: isStarting,
            isSaved: isSaved,
            isWatched: isWatched,
            onPlay: primaryPlay,
            onSources: toggleSources,
            onSave: toggleSaved,
            onWatched: toggleWatched,
            onShuffle: !seriesEpisodes.isEmpty ? { playRandomEpisode() } : nil,
            onTrailer: extra.firstTrailer.map { trailer in { playTrailer(trailer) } },
            onMarkEarlierSeasons: !hasEarlierUnwatched ? nil : { setEpisodesWatched(true, videos: earlierUnwatched) },
            onToggleSeasonWatched: !seasonVideos.isEmpty ? { toggleSeasonWatched() } : nil,
            onToggleAllWatched: !seriesEpisodes.isEmpty ? { toggleAllWatched() } : nil,
            seasonWatchedLabel: seasonFullyWatched ? "Mark season unwatched" : "Mark season watched",
            allWatchedLabel: allEpisodesWatched
                ? "Mark all episodes unwatched"
                : "Mark all episodes watched",
            collections: collections.ordered,
            isInCollection: { collectionID in
                collections.contains(
                    collectionID: collectionID,
                    id: current.id,
                    type: current.type.rawValue
                )
            },
            onToggleCollection: { collectionID in
                collections.toggle(current, in: collectionID)
            },
            onCreateCollection: {
                newCollectionTitle = ""
                showingNewCollection = true
            }
        )
    }

    private var sectionKeys: [MetaSectionKey] {
        settings.metaScreen.detailFlow(series: isSeries).filter { section in
            switch section {
            case .episodes: return isSeries
            case .cast: return !extra.enrichment.cast.isEmpty
            case .details: return showsAbout
            case .trailers: return !extra.rankedTrailers.isEmpty
            case .collection: return extra.enrichment.collection != nil
            case .moreLikeThis: return !extra.related.isEmpty
            case .comments: return !SnapshotHarness.isActive
            case .actions, .overview, .production: return false
            }
        }
    }

    private var lowerContent: some View {
        let keys = sectionKeys
        return LazyVStack(alignment: .leading, spacing: 52) {
            if settings.metaScreen.usesTabs, let first = keys.first {
                // An existing explicit section preference remains usable.
                let selected = selectedSection.flatMap { keys.contains($0) ? $0 : nil } ?? first
                VStack(alignment: .leading, spacing: 20) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(keys) { section in
                                FilterPill(title: section == .details ? "About" : section.title, isOn: selected == section) {
                                    if selectedSection != section { selectedSection = section }
                                }
                            }
                        }
                    }
                    lowerSection(selected)
                }
            } else {
                ForEach(keys) { section in lowerSection(section) }
            }
            if !extra.isTMDBConfigured && !SnapshotHarness.isActive { enrichmentHint }
            if let error = extra.errorMessage {
                HStack(spacing: 12) {
                    Text(error).font(FFont.body).foregroundStyle(DetailPalette.secondary)
                    PillButton(title: "Retry details", height: 32) {
                        enrichmentReady = false
                        enrichmentRetry &+= 1
                    }.disabled(extra.isLoading)
                }
            }
            if let error = resume.errorMessage {
                HStack(spacing: 12) {
                    Text(error).font(FFont.body).foregroundStyle(DetailPalette.secondary)
                    PillButton(title: "Choose source", height: 32, action: chooseSource)
                }
            }
            if let error = loader.errorMessage {
                HStack(spacing: 12) {
                    Text(error).font(FFont.body).foregroundStyle(DetailPalette.secondary)
                    PillButton(title: "Retry metadata", height: 32, action: retryMetadata)
                        .disabled(loader.isLoading)
                }
            }
        }
        .padding(.top, isSeries && settings.metaScreen.isEnabled(.episodes) ? 24 : 52)
    }

    private func chooseSource() { openSources(sourceVideo, explicit: true, followsTitle: true) }

    @ViewBuilder private func lowerSection(_ section: MetaSectionKey) -> some View {
        switch section {
        case .episodes:
            episodesSection
        case .cast:
            if !extra.enrichment.cast.isEmpty {
                DetailCardGrid(title: "Cast", items: extra.enrichment.cast, columns: layout.columns,
                               initialLimit: layout.columns) { person in
                    DetailMediaCard(title: person.name, subtitle: person.character, url: person.profileURL,
                                    ratio: 4 / 5, placeholder: person.name.split(separator: " ").prefix(2)
                                        .compactMap(\.first).map(String.init).joined()) {
                        sheet = .person(person.id)
                    }
                    .disabled(person.id <= 0)
                }
                .id(DetailLowerTab.cast)
            }
        case .details:
            if showsAbout { aboutSection.id(DetailLowerTab.details) }
        case .trailers:
            if !extra.rankedTrailers.isEmpty {
                DetailCardGrid(title: "Trailers", items: extra.rankedTrailers, columns: max(1, layout.columns / 2)) { trailer in
                    DetailMediaCard(title: trailer.name, subtitle: trailer.category == "Trailer" ? nil : trailer.category,
                                    url: URL(string: "https://img.youtube.com/vi/\(trailer.key)/hqdefault.jpg"),
                                    ratio: 16 / 9, isTrailer: true, fallbackURL: DetailArtworkChoice.url(current.background)) {
                        playTrailer(trailer)
                    }
                }
            }
        case .collection:
            if let collection = extra.enrichment.collection {
                DetailCardGrid(title: collection.name, items: extra.enrichment.collectionItems, columns: layout.columns,
                               actionTitle: "View collection", action: { sheet = .collection(collection) }) { related in
                    posterCard(related)
                }
            }
        case .moreLikeThis:
            if !extra.related.isEmpty {
                DetailCardGrid(title: "More like this", items: extra.related,
                               columns: layout.columns, initialLimit: layout.columns) { related in
                    posterCard(related)
                }
            }
        case .comments:
            if !SnapshotHarness.isActive {
                MetaCommentsSection(reviews: extra.comments, isLoading: extra.isLoadingComments,
                                    message: extra.commentsMessage, onRetry: { extra.requestCommentsRetry() })
                    .task(id: screenIsActive ? extra.commentsRetry : nil) {
                        guard screenIsActive else { return }
                        await extra.loadComments(item: current)
                    }
            }
        case .production, .actions, .overview:
            EmptyView()
        }
    }

    private var episodesSection: some View {
        DetailSeriesSection(item: current, groups: groups, episodeSnapshot: episodeSnapshot,
                            selectedGroup: episodes.group(selectedSeason), dataRevision: episodeDataRevision,
                            contentWidth: layout.copyWidth,
                            selectedSeason: $selectedSeason, seriesID: extra.enrichment.tmdbID,
                            seasonPosters: extra.enrichment.seasonPosters, selectedVideo: panel?.video,
                            onPlay: { openSources($0) },
                            onChooseSource: { openSources($0, explicit: true) },
                            onRuntimes: { updates in
                                let next = episodeRuntimes.merging(updates) { _, new in new }
                                if next != episodeRuntimes { episodeRuntimes = next }
                            },
                            onShuffle: seriesEpisodes.isEmpty ? nil : playRandomEpisode,
                            onMarkSeason: seasonVideos.isEmpty ? nil : toggleSeasonWatched,
                            onMarkAll: seriesEpisodes.isEmpty ? nil : toggleAllWatched,
                            onMarkEarlier: hasEarlierUnwatched ? { setEpisodesWatched(true, videos: earlierUnwatched) } : nil,
                            isSeasonWatched: seasonFullyWatched, isSeriesWatched: allEpisodesWatched,
                            isLoading: !playbackReady, errorMessage: loader.errorMessage,
                            onRetry: retryMetadata)
    }

    private var showsAbout: Bool {
        let info = extra.enrichment.extra
        return (settings.metaScreen.isEnabled(.details) && info.hasTableData)
            || (settings.metaScreen.isEnabled(.production) && (!extra.enrichment.crew.isEmpty || !info.companies.isEmpty
                || !info.networks.isEmpty || !info.countries.isEmpty || !info.languages.isEmpty))
            || (settings.metaScreen.showOverallRatings && ((current.rating ?? 0) > 0
                || (settings.metaScreen.usesExternalRatings(enrichmentSettings.settings)
                    && (current.imdbID ?? info.imdbID) != nil
                    && !settings.metaScreen.ratingProviders(enrichmentSettings.settings).isEmpty)))
    }

    private var aboutSection: some View {
        DetailAboutSection(item: current, extra: extra.enrichment.extra, crew: extra.enrichment.crew,
                           showProduction: settings.metaScreen.isEnabled(.production),
                           showDetails: settings.metaScreen.isEnabled(.details),
                           onPerson: { sheet = .person($0) }, onBrowse: { sheet = .entity($0) }) {
            if settings.metaScreen.showOverallRatings {
                let enabled = settings.metaScreen.usesExternalRatings(enrichmentSettings.settings)
                    ? settings.metaScreen.ratingProviders(enrichmentSettings.settings) : []
                if let rating = current.rating, rating.isFinite, rating > 0 {
                    let label = extra.enrichment.extra.voteAverage == rating ? "TMDB" : "Rating"
                    Text("\(label) \(String(format: "%.1f", rating))/10")
                        .font(.system(size: 13, weight: .medium)).monospacedDigit()
                        .foregroundStyle(DetailPalette.ink)
                }
                if screenIsActive, !SnapshotHarness.isActive, !enabled.isEmpty,
                   let imdbID = current.imdbID ?? extra.enrichment.extra.imdbID {
                    TitleRatingsRow(imdbID: imdbID, type: current.type, profile: key.profile, enabled: enabled)
                        .id(enabled)
                }
            }
        }
    }

    private func posterCard(_ related: MediaItem) -> some View {
        let entry = history.entry(itemID: related.id)
        let watched = entry?.isEffectivelyCompleted == true
        let progress = entry.flatMap { $0.durationSeconds.isFinite && $0.durationSeconds > 0
            && $0.durationSeconds / 60 < Double(Int.max) && $0.progress > 0 && !watched
            ? DetailFormatting.episodeRuntime(Int(ceil($0.durationSeconds * (1 - $0.progress) / 60))).map { "\($0) left" }
            : nil }
        let info = [related.year.map(String.init),
                    watched ? "Watched" : progress ?? related.rating.flatMap { $0 > 0 ? String(format: "%.1f", $0) : nil }]
            .compactMap { $0 }.joined(separator: " · ")
        return DetailMediaCard(title: related.name, subtitle: info, url: related.poster.flatMap(URL.init(string:)),
                               ratio: 2 / 3, media: related) {
            openRelated(related)
        }
        .contextMenu {
            Button("Play") { sheet = .play(related) }
            Button("Open details") { openRelated(related) }
            Button(watched ? "Mark unwatched" : "Mark watched") {
                history.setWatched(!watched, itemID: related.id, mediaType: related.type,
                                   title: related.name, poster: related.poster)
            }
            Button(library.isSaved(id: related.id, type: related.type.rawValue) ? "Remove from library" : "Add to library") {
                library.toggle(related)
            }
        }
    }

    private var enrichmentHint: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(Theme.accent)
            Text("Add a TMDB API key in Settings → Integrations to load cast, trailers, production and recommendations.")
                .jbs(12, .regular)
                .foregroundStyle(Theme.textSecondary)
            Spacer()
        }
        .padding(.vertical, 12)
    }

    private func playTrailer(_ trailer: MetaTrailer) {
        guard trailer.youtubeURL != nil else { return }
        sheet = .trailer(trailer)
    }

    // MARK: Episode actions (DetailActionButtons menus)

    private var seriesEpisodes: [Video] {
        episodeSnapshot.released
    }

    private var mainSeasonVideos: [Video] {
        episodeSnapshot.regular
    }

    private var seasonVideos: [Video] {
        episodeSnapshot.seasons[selectedSeason] ?? []
    }

    private var hasEarlierUnwatched: Bool {
        episodes.earliestUnwatchedSeason.map { $0 < selectedSeason } ?? false
    }

    private var earlierUnwatched: [Video] {
        guard selectedSeason > 1 else { return [] }
        return episodeSnapshot.regular.filter { ($0.season ?? 0) < selectedSeason && !episodeSnapshot.isWatched($0) }
    }

    private var seasonFullyWatched: Bool {
        episodeSnapshot.watchedSeasons.contains(selectedSeason)
    }

    private var allEpisodesWatched: Bool {
        episodeSnapshot.allWatched
    }

    private func setEpisodesWatched(_ watched: Bool, videos: [Video]) {
        if !watched, videos.contains(where: { ($0.season ?? 0) > 0 }) { history.remove(id: current.id) }
        for video in videos {
            guard let season = video.season, let episode = video.episode else { continue }
            history.setEpisodeWatched(
                watched,
                item: current,
                season: season,
                episode: episode,
                title: video.title, videoID: video.id
            )
        }
    }

    private func toggleSeasonWatched() {
        setEpisodesWatched(!seasonFullyWatched, videos: seasonVideos)
    }

    private func toggleAllWatched() {
        setEpisodesWatched(!allEpisodesWatched, videos: seriesEpisodes)
    }

    private func playRandomEpisode() {
        guard let video = seriesEpisodes.randomElement() else { return }
        openSources(video)
    }

    // MARK: Playback entry

    private var playbackSelection: DetailPlaybackSelection {
        episodeSnapshot.selection
    }

    private var playLabel: String {
        let verb = watchEntry != nil ? "Resume" : (playbackSelection.isUpNext ? "Next episode" : (isWatched ? "Play again" : "Play"))
        let code = sourceVideo.flatMap { DetailFormatting.episodeCode(season: $0.season, episode: $0.episode, separator: " ") }
        return [verb, code].compactMap { $0 }.joined(separator: " ")
    }

    private var watchEntry: WatchHistoryEntry? { playbackSelection.resumeEntry }

    private var playSubtitle: String? {
        guard let entry = watchEntry, entry.positionSeconds > 0 else { return nil }
        return DetailTimestamp.label(entry.positionSeconds)
    }

    private var sourceVideo: Video? { playbackSelection.video }

    private func toggleSaved() {
        library.toggle(current)
    }

    private func toggleWatched() {
        if isSeries, !mainSeasonVideos.isEmpty {
            let watched = !isWatched
            setEpisodesWatched(watched, videos: mainSeasonVideos)
            if watched {
                // Keep the existing title-level contract for other surfaces.
                // Unwatching an episode clears this aggregate mark below.
                history.setWatched(true, itemID: current.id, mediaType: current.type,
                                   title: current.name, poster: current.poster)
            }
            return
        }
        history.setWatched(
            !isWatched,
            itemID: current.id,
            mediaType: current.type,
            title: current.name,
            poster: current.poster
        )
    }

    private func primaryPlay() {
        let selection = playbackSelection
        if let entry = selection.resumeEntry {
            resume.play(entry, startOver: false, item: current,
                        onMissingSource: { openSources(selection.video, explicit: true) })
            return
        }
        guard !isSeries || selection.video != nil else { return }
        openSources(selection.video, startOver: isWatched ? true : nil)
    }

    private func startOver() {
        if let entry = watchEntry {
            resume.play(entry, startOver: true, item: current,
                        onMissingSource: { openSources(nil, explicit: true, startOver: true) })
        } else {
            openSources(nil, startOver: true)
        }
    }

}

private struct DetailPanelIdentity: Hashable {
    let target: DetailSourceTarget
    let shared: Bool
    let explicit: Bool
    let startOver: Bool?
}

/// Another screen asking for a title's page with a particular source list open.
struct DetailSourceRequest: Hashable {
    let video: Video?
    let startOver: Bool

    func resolvedVideo(in data: DetailEpisodeData) -> Video? {
        guard let video, let season = video.season, let number = video.episode else { return video }
        return data.group(season)?.episodes.first { $0.episode == number } ?? video
    }
}

private struct DetailSourcePanel: Equatable {
    var video: Video?
    /// Shown for browsing; nothing in it may start by itself.
    var explicit = false
    var startOver: Bool? = nil

    var followsTitle = false
}

private enum DetailSheet: Identifiable {
    case person(Int)
    case entity(TMDBEntityCatalog)
    case related(MediaItem)
    case play(MediaItem)
    case trailer(MetaTrailer)
    case collection(MetaCollection)

    var id: String {
        switch self {
        case .entity(let catalog): return "entity/\(catalog.id)"
        case .person(let id): return "person/\(id)"
        case .related(let item): return "related/\(item.id)"
        case .play(let item): return "play/\(item.id)"
        case .trailer(let trailer): return "trailer/\(trailer.id)"
        case .collection(let collection): return "collection/\(collection.id)"
        }
    }
}

enum DetailLowerTab: String, CaseIterable {
    case overview = "Overview"
    case cast = "Cast & crew"
    case details = "Details"
}

private struct DetailTrailerSheet: View {
    let trailer: MetaTrailer
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Text(trailer.name).font(FFont.section).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer()
                Droplet(icon: "xmark", accessibilityTitle: "Close trailer", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            DetailTrailerWebView(videoKey: trailer.key)
                .id(trailer.id)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Embedded trailer player")
            HStack(spacing: 12) {
                Text("If the trailer cannot play here, open it in your browser.")
                    .font(FFont.caption).foregroundStyle(Theme.ink3)
                Spacer()
                PillButton(title: "Open in browser", icon: "arrow.up.right", height: 32) {
                    if let url = trailer.youtubeURL { NSWorkspace.shared.open(url) }
                }
            }
        }
        .padding(24)
        .frame(width: 760, height: 520)
        .background(Theme.canvas)
        .artContext(false)
    }
}

private struct DetailTrailerWebView: NSViewRepresentable {
    let videoKey: String

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        var components = URLComponents(string: "https://www.youtube-nocookie.com")
        components?.path = "/embed/\(videoKey)"
        if let url = components?.url {
            var request = URLRequest(url: url)
            let identity = Bundle.main.bundleIdentifier ?? "app.fastio.desktop"
            request.setValue("https://\(identity)/", forHTTPHeaderField: "Referer")
            view.load(request)
        }
        return view
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: ()) {
        nsView.stopLoading()
        nsView.loadHTMLString("", baseURL: nil)
    }
}
