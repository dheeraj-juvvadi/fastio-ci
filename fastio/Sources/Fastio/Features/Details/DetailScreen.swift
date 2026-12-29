import AppKit
import Combine
import SwiftUI
import WebKit

/// Keep every navigation entry point on the same native stack. A change of
/// profile or title invalidates the entire presentation, including its loaders.
struct DetailScreen: View {
    let item: MediaItem
    let autoPlay: Bool
    let initialTab: DetailLowerTab
    let sources: DetailSourceRequest?
    private let snapshotStreams: [ScoredStream]?
    @ObservedObject private var settings = Settings.shared
    @State private var entryKey: DetailArtworkKey
    @State private var initialRouteValid = true

    init(item: MediaItem, autoPlay: Bool = false, initialTab: DetailLowerTab = .overview,
         sources: DetailSourceRequest? = nil, snapshotStreams: [ScoredStream]? = nil) {
        self.item = item
        _entryKey = State(initialValue: DetailArtworkKey(item, profile: Settings.shared.activeProfileID))
        self.autoPlay = autoPlay
        self.initialTab = initialTab
        self.sources = sources
        self.snapshotStreams = SnapshotHarness.isActive ? snapshotStreams : nil
    }

    var body: some View {
        let key = DetailArtworkKey(item, profile: settings.activeProfileID)
        let useEntry = initialRouteValid && entryKey == key
        GeometryReader { proxy in
            DetailPage(item: item, key: key, viewport: proxy.size, autoPlay: useEntry && autoPlay,
                       initialTab: initialTab, sources: useEntry ? sources : nil,
                       snapshotStreams: useEntry ? snapshotStreams : nil)
                .id(key)
                .transition(.identity)
        }
        .onChange(of: key) { _, _ in
            // A replacement title or profile must not inherit the original route command.
            if initialRouteValid { initialRouteValid = false }
        }
        .background(DetailPalette.canvas.ignoresSafeArea())
        .navigationTitle(item.name)
        .pushedScreenChrome()
        .nuvioImmersivePage()
        .modifier(ForYouDetailsDwell(item: item))
    }
}

private struct DetailPage: View {
    let item: MediaItem
    let key: DetailArtworkKey
    let viewport: CGSize
    let sourceRequest: DetailSourceRequest?
    let snapshotStreams: [ScoredStream]?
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
    @Environment(\.detailContentVisible) private var contentVisible
    @Environment(\.pushTitle) private var pushTitle
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @Environment(\.railWidth) private var railWidth
    @State private var trailerMuted = true
    @State private var trailerReady = false
    @State private var trailerFinished = false

    @State private var shuffleVisit = UUID()
    @State private var chosenShuffleID: String?
    @State private var sheet: DetailSheet?
    @State private var sourceNavigation = DetailSourcePresentation()
    @State private var reveal: CGFloat = 0
    @State private var scrollPosition = ScrollPosition()
    @State private var userScrolling = false
    @State private var restoring = false
    @FocusState private var focusedControl: DetailFocus?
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
         initialTab: DetailLowerTab, sources: DetailSourceRequest?, snapshotStreams: [ScoredStream]?) {
        self.item = item
        self.key = key
        self.viewport = viewport
        sourceRequest = sources
        self.snapshotStreams = snapshotStreams
        _loader = StateObject(wrappedValue: MetaDetailLoader(item: item))
        _autoPlayPending = State(initialValue: autoPlay)
        _scrollTarget = State(initialValue: initialTab)
        _selectedSection = State(initialValue: initialTab == .cast ? .cast : (initialTab == .details ? .details : nil))
    }

    private var selectedSeason: Int { sourceNavigation.selectedSeason }
    private var panel: DetailSourcePanel? { sourceNavigation.panel }
    private var modal: Bool { desktopScale != nil || !layout.docksPanel }
    private var covered: Bool { modal && sourceNavigation.retained != nil }
    private var restoreReady: Bool { restoring && screenIsActive && contentVisible && sourceNavigation.retained == nil }

    private var current: MediaItem { extra.enrichment.applying(to: loader.item) }
    private var isSeries: Bool { item.type == .series || item.type == .tv }
    private var groups: [SeasonGroup] { episodes.groups }
    private var episodeSnapshot: DetailEpisodeSnapshot { episodes.snapshot }
    private var isSaved: Bool { library.isSaved(id: item.id, type: item.type.rawValue) }
    private var isWatched: Bool {
        isSeries && !mainSeasonVideos.isEmpty ? episodeSnapshot.regularWatched : episodeSnapshot.titleWatched
    }
    private var layout: DetailLayout {
        // The desktop source page covers this retained stack without resizing it.
        let reserve = desktopScale == nil && (sourceNavigation.retained != nil || (!panelOffered && !autoPlayPending && !SnapshotHarness.isActive))
        return DetailLayout(viewport: viewport, series: isSeries, reservePanel: reserve, desktopScale: desktopScale)
    }
    private var hasPlaybackTarget: Bool { !isSeries || sourceVideo != nil }
    private var isStarting: Bool { resume.startingKey != nil && resume.startingKey == watchEntry?.id }
    private var canUseReturn: Bool {
        guard screenIsActive, !restoring, sheet == nil, !showingNewCollection,
              sourceNavigation.retained == nil else { return false }
        return focusedControl == nil || focusedControl == .play || focusedControl == .barPlay
    }
    private var target: DetailSourceTarget {
        DetailSourceTarget(item: current, video: sourceVideo, profile: key.profile)
    }
    // A history update from the player must not recycle a shared loader
    // underneath the file list the user is still browsing.
    private var discoveryVideo: Video? {
        if let retained = sourceNavigation.retained, retained.sharesLoader { return retained.video }
        return sourceVideo
    }
    private var discoveryTarget: DetailSourceTarget {
        DetailSourceTarget(item: current, video: discoveryVideo, profile: key.profile)
    }
    private var playbackReady: Bool { metadataReady && preparedRevision == loader.episodeRevision }

    var body: some View {
        presentation
            .onAppear { AppNavigator.shared.opened(item) }
            .onDisappear {
                AppNavigator.shared.closed(item)
                sourceNavigation.cancelResumeFallback()
                suspendPage()
            }
            .onReceive(AppNavigator.shared.$backRequests.dropFirst()) { _ in
                guard screenIsActive, AppNavigator.shared.openTitles.last?.id == item.id else { return }
                goBackImmediately()
            }
            .onChange(of: contentVisible) { _, active in
                if !active {
                    sourceNavigation.scroll.hold()
                    suspendPage()
                } else if sourceNavigation.retained == nil {
                    restoring = true
                } else if !covered {
                    // A docked classic drawer leaves the document interactive.
                    scrollPosition.scrollTo(y: sourceNavigation.scroll.restore())
                }
            }
            .onChange(of: covered) { _, nowCovered in
                guard sourceNavigation.isOpen else { return }
                if nowCovered { sourceNavigation.scroll.hold() }
                else if contentVisible { scrollPosition.scrollTo(y: sourceNavigation.scroll.restore()) }
            }
            .onReceive(history.$entries.dropFirst()) { _ in
                if contentVisible { historyRevision &+= 1 }
            }
            .onChange(of: target) { _, _ in
                guard contentVisible, isSeries, let open = panel, open.followsTitle,
                      open.video == nil, let sourceVideo else { return }
                openSources(sourceVideo, explicit: true, startOver: open.startOver, followsTitle: true)
            }
            .task(id: restoreReady) { if restoreReady { await restoreDetails() } }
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
        let picker = sourceOverlay
        let width = StreamListView.width(in: viewport.width) + 32
        return pageWithTasks
            .overlay(alignment: .top) { scrollBar.environment(\.detailBar, true) }
            .environment(\.detailFocus, $focusedControl)
            .environment(\.detailRestoring, restoring || covered || sourceNavigation.moving != nil)
            .disabled(covered)
            .allowsHitTesting(!covered)
            .accessibilityHidden(covered)
            .transaction { transaction in
                if sourceNavigation.moving != nil { transaction.animation = nil }
            }
            .modifier(DetailSourceSurface(progress: reveal, desktop: desktopScale != nil,
                                          docked: layout.docksPanel, width: width,
                                          mounted: sourceNavigation.retained != nil,
                                          artwork: { backdrop($0) }, picker: { picker }))
            .nuvioControllerContext(screenIsActive && desktopScale != nil ? (covered ? .modal : .detail) : [])
            .overlay(alignment: .topLeading) {
                if let desktopScale {
                    NuvioDetailBackButton(scale: desktopScale, padding: layout.leading, back: goBack)
                        .focused($focusedControl, equals: .back)
                } else if !covered {
                    BackDroplet(action: goBack)
                        .focused($focusedControl, equals: .back)
                        .background(.black.opacity(0.36), in: Circle())
                        .artContext()
                        .padding(.leading, layout.leading)
                        .padding(.top, 18)
                }
            }
            .accessibilityAction(.escape, goBackImmediately)
            .onKeyPress(keys: [.escape], phases: .down) { _ in
                guard screenIsActive, sourceNavigation.retained != nil else { return .ignored }
                goBackImmediately()
                return .handled
            }
            .onExitCommand { if screenIsActive { goBackImmediately() } }
            .background {
                if screenIsActive {
                    Button("Back", action: goBackImmediately)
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

    private var desktopLayout: NuvioHeroLayout? {
        desktopScale.map {
            NuvioHeroLayout(width: viewport.width, height: viewport.height, rail: railWidth,
                            detailHeight: layout.heroHeight, desktopScale: $0)
        }
    }

    private func backdrop(_ pose: DetailSourcePose) -> some View {
        DetailArtwork(key: key, catalog: item.background, metadata: loader.item.background,
                      localized: extra.enrichment.backdrop, poster: current.poster,
                      allowPoster: metadataReady && (enrichmentReady || !extra.isTMDBConfigured),
                      viewport: viewport, height: desktopLayout?.backdropHeight ?? layout.heroHeight + 60,
                      panelSpace: layout.panelSpace, desktop: desktopLayout, mode: settings.metaScreen.backgroundMode,
                      scroll: sourceNavigation.scroll, pose: pose, moving: sourceNavigation.moving != nil)
            .id(key)
            .transition(.identity)
    }

    private struct EpisodeRequest: Equatable {
        let metadata: Int
        let history: Int
        let furthest: Bool
        let shuffle: NuvioShowShuffle
        let visit: UUID
    }

    private struct ExtraRequest: Equatable {
        let configuration: TmdbConfiguration
        let retry: Int
    }

    private var pageWithTasks: some View {
        let request = EpisodeRequest(metadata: loader.episodeRevision, history: historyRevision,
                                     furthest: settings.home.upNextFromFurthest,
                                     shuffle: shuffle, visit: shuffleVisit)
        let extraKey = ExtraRequest(configuration: TmdbConfiguration(settings: enrichmentSettings.settings),
                                    retry: enrichmentRetry)
        return page
            .background {
                if !SnapshotHarness.isActive, !isSeries || discoveryVideo != nil {
                    DetailSourceMonitor(item: current, video: discoveryVideo, target: discoveryTarget,
                                        retry: sourceRetry, loader: sources.loader) { next in
                        if sourceStatus == nil && next.checking && !next.playable { return }
                        if sourceStatus != next { sourceStatus = next }
                    }
                }
            }
            .task(id: contentVisible) { if contentVisible { await stageEntry() } }
            .task(id: screenIsActive && lowerReady) { if screenIsActive && lowerReady { await warmEntry() } }
            .task(id: contentVisible ? metadataRetry : nil) {
                if contentVisible { await loadMetadata() }
            }
            .task(id: contentVisible ? request : nil) {
                if contentVisible { await prepareEpisodes(request) }
            }
            .task(id: contentVisible && lowerReady ? extraKey : nil) {
                if contentVisible && lowerReady { await loadEnrichment() }
            }
            .task(id: contentVisible ? rememberedLookup : nil) { await lookupSelection() }
            .task(id: contentVisible ? episodeSnapshot.nextRelease : nil) {
                if contentVisible { await waitForRelease() }
            }
            .onChange(of: readyToOffer, initial: true) { _, ready in
                if ready { offerSources() }
            }
    }

    private var page: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let desktopScale {
                        NuvioDetailHero(item: current, scale: desktopScale, availableWidth: layout.copyWidth,
                                        seasons: episodes.seasonCount, certification: extra.enrichment.extra.certification,
                                        settings: settings.metaScreen, loading: !metadataReady) {
                            actions
                        }
                        .padding(.top, 88 * desktopScale)
                        .frame(minHeight: layout.heroHeight, alignment: .bottomLeading)
                        .overlay(alignment: .topTrailing) {
                            NuvioDetailHeroTools(scale: desktopScale, muted: $trailerMuted,
                                                 showMute: trailerReady && desktopTrailer != nil)
                        }
                    } else {
                        heroCopy
                            .padding(.top, 72)
                            .frame(minHeight: layout.heroHeight, alignment: .bottomLeading)
                    }
                    if lowerReady {
                        lowerContent.padding(.bottom, 64)
                            .environment(\.nuvioDetailWidth, desktopScale == nil ? 0 : viewport.width)
                            .environment(\.nuvioDetailGutter, desktopScale == nil ? 0 : layout.leading)
                    }
                }
                .padding(.leading, layout.leading)
                .padding(.trailing, layout.trailing + layout.panelSpace)
                .nuvioStickScrollTarget()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .topLeading) {
                    if let desktopLayout {
                        NuvioDetailTrailer(layout: desktopLayout, trailer: desktopTrailer,
                                           muted: trailerMuted, ready: $trailerReady, finished: $trailerFinished)
                    }
                }
            }
            .scrollDisabled(covered)
            .scrollPosition($scrollPosition)
            .onScrollPhaseChange { _, phase in
                userScrolling = phase == .interacting || phase == .decelerating
            }
            .onScrollGeometryChange(for: DetailScrollSample?.self) { geometry in
                DetailScrollSample(geometry)
            } action: { _, sample in
                guard let sample, contentVisible else { return }
                let memory = sourceNavigation.scroll
                if let y = memory.record(sample.offset, maximum: sample.maximum, userInitiated: userScrolling) {
                    scrollPosition.scrollTo(y: y)
                }
                let past = memory.offset > layout.heroHeight - 110
                if pastHero != past { pastHero = past }
            }
            .onChange(of: enrichmentReady) { _, ready in
                guard ready, !covered, !restoring, scrollTarget != .overview else { return }
                // Leave room for the fixed desktop back control when a
                // shortcut requests the Cast or Details section directly.
                if let desktopScale {
                    let y = min(0.45, (92 * desktopScale) / max(1, viewport.height))
                    proxy.scrollTo(scrollTarget, anchor: UnitPoint(x: 0, y: y))
                } else { proxy.scrollTo(scrollTarget, anchor: .top) }
                scrollTarget = .overview
            }
            .scrollClipDisabled()
            .environment(\.customPosterSurface, .details)
            .artContext()
        }
    }

    private var desktopTrailer: String? {
        guard desktopScale != nil, screenIsActive, !reduceMotion, !pastHero, !trailerFinished,
              settings.metaScreen.heroTrailer, sheet == nil, sourceNavigation.retained == nil,
              !restoring, !SnapshotHarness.isActive,
              !IsolatedRun.isActive else { return nil }
        return extra.firstTrailer?.key
    }

    @ViewBuilder private var scrollBar: some View {
        if pastHero && desktopScale == nil {
            DetailScrollBar(item: current, playLabel: playLabel,
                            playSubtitle: playSubtitle, source: splitSource, hasPlaybackTarget: hasPlaybackTarget,
                            showsActions: settings.metaScreen.isEnabled(.actions),
                            isStarting: isStarting, sourcesOpen: panel != nil, acceptsReturn: canUseReturn,
                            leading: layout.leading, trailing: layout.trailing, copyWidth: layout.copyWidth,
                            onPlay: primaryPlay, onSources: toggleSources)
                .padding(.trailing, layout.panelSpace)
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
    }

    /// Preparing a player is only worth it for the window in use.
    private func warmEntry() async {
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
        let marks = request.shuffle.enabled ? WatchedStore.shared.items : []
        let task = Task.detached(priority: .userInitiated) { () -> (DetailEpisodeData, NuvioShufflePool?)? in
            guard !Task.isCancelled else { return nil }
            let next = DetailEpisodeData(item: title, history: rows, preferFurthest: request.furthest)
            if !request.shuffle.enabled && next == old { return nil }
            let pool = request.shuffle.enabled
                ? NuvioShufflePool(id: title.id, videos: title.videos ?? [], entries: rows, marks: marks) : nil
            return (next, pool)
        }
        let prepared = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, request.metadata == loader.episodeRevision, request.shuffle == shuffle,
              request.history == historyRevision, settings.activeProfileID == key.profile else { return }
        if let prepared {
            var next = prepared.0
            if let pool = prepared.1 {
                if let resume = pool.resume { next.snapshot.selection = resume }
                else {
                    let video = NuvioShuffleSequence.select(pool: pool, id: item.id, settings: request.shuffle,
                                                            surface: .detail, visit: request.visit,
                                                            preferredID: chosenShuffleID).first
                    next.snapshot.selection = DetailPlaybackSelection(video: video)
                }
            }
            if next == old {
                if preparedRevision != request.metadata { preparedRevision = request.metadata }
                return
            }
            episodes = next
            episodeDataRevision &+= 1
            if next.group(selectedSeason) == nil,
               let season = DetailEpisodeState.initialSeason(groups: next.groups, preferredVideo: next.snapshot.selection.video) {
                sourceNavigation.selectSeason(season)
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

    private var animateSources: Bool {
        DetailSourcePresentation.shouldAnimate(reduced: reduceMotion, keyboard: NSApp?.currentEvent?.type == .keyDown,
                                               snapshot: SnapshotHarness.isActive)
    }

    private func goBack() { back(animated: animateSources) }
    private func goBackImmediately() { back(animated: false) }

    private func back(animated: Bool) {
        if sheet != nil { sheet = nil; return }
        if sourceNavigation.retained != nil {
            closeSources(animated: animated)
            return
        }
        guard !restoring else { return }
        // Consume a pending automatic offer before dismiss starts to unwind.
        panelOffered = true
        autoPlayPending = false
        sourceNavigation.cancelResumeFallback()
        dismiss()
    }

    private func openRelated(_ related: MediaItem) {
        guard let pushTitle else { sheet = .related(related); return }
        sheet = nil
        pushTitle(related)
    }

    private func openSources(_ video: Video?, explicit: Bool = false, startOver: Bool? = nil,
                             followsTitle: Bool = false, origin: DetailFocus? = nil) {
        guard settings.activeProfileID == key.profile else { return }
        panelOffered = true
        autoPlayPending = false
        restoring = false
        if scrollTarget != .overview, modal || origin != nil { scrollTarget = .overview }
        let requested = DetailSourceTarget(item: current, video: video, profile: key.profile)
        let shares = hasPlaybackTarget && requested == target && snapshotStreams == nil
        let next = DetailSourcePanel(video: video, explicit: explicit, startOver: startOver,
                                     followsTitle: followsTitle, sharesLoader: shares)
        if modal { sourceNavigation.scroll.hold() }
        let focus: DetailFocus?
        switch focusedControl {
        case .episodePlay(let id), .episodeMenu(let id):
            focus = origin == .episode(id) ? focusedControl : origin
        case .seasonMenu: focus = .seasonMenu
        default: focus = origin ?? focusedControl
        }
        let move = sourceNavigation.open(next, target: requested, focus: focus,
                                         animated: animateSources)
        driveSources(move)
    }

    private func toggleSources() {
        if panel == nil {
            openSources(sourceVideo, explicit: true, followsTitle: true,
                        origin: pastHero && desktopScale == nil ? .barSources : .sources)
        } else { closeSources() }
    }

    private func closeSources() { closeSources(animated: animateSources) }

    private func closeSources(animated: Bool) {
        guard sourceNavigation.retained != nil else { return }
        sourceNavigation.scroll.hold()
        driveSources(sourceNavigation.close(animated: animated))
    }

    private func driveSources(_ move: DetailSourcePresentation.Move?) {
        guard let move else { return }
        if move.animated {
            withAnimation(.smooth(duration: 0.22), completionCriteria: .removed) {
                reveal = move.destination
            } completion: {
                finishSources(move)
            }
        } else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                reveal = move.destination
                finishSources(move)
            }
        }
    }

    private func finishSources(_ move: DetailSourcePresentation.Move) {
        guard sourceNavigation.finish(move), !move.opening else { return }
        restoring = true
    }

    private func restoreDetails() async {
        // Focus may cause a native scroll-to-visible. Restore the exact point
        // after that layout, retaining it while a player covers the window.
        await BrowseMount.afterLayout()
        guard !Task.isCancelled, restoreReady else { return }
        if let focus = sourceNavigation.takeReturnFocus() { focusedControl = focus }
        await BrowseMount.afterLayout()
        guard !Task.isCancelled, restoreReady else { return }
        let y = sourceNavigation.scroll.restore()
        scrollPosition.scrollTo(y: y)
        restoring = false
    }

    private var readyToOffer: Bool {
        guard contentVisible, entryReady, !panelOffered else { return false }
        if SnapshotHarness.isActive { return snapshotStreams != nil && sourceRequest != nil && !autoPlayPending }
        if autoPlayPending { return screenIsActive && !restoring && (isSeries ? playbackReady : preparedRevision != nil) }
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
            if let season = video?.season, episodes.group(season) != nil { sourceNavigation.selectSeason(season) }
            openSources(video, explicit: true, startOver: sourceRequest.startOver)
        } else if desktopScale == nil && layout.docksPanel && hasPlaybackTarget {
            openSources(sourceVideo, explicit: true, followsTitle: true)
        } else {
            panelOffered = true
        }
    }

    private var sourceOverlay: some View {
        let width = StreamListView.width(in: viewport.width)
        let height = max(0, viewport.height - 32)
        let interactive = sourceNavigation.isOpen && sourceNavigation.moving == nil
        return ZStack(alignment: .trailing) {
            if let panel = sourceNavigation.retained, let visit = sourceNavigation.visit {
                if let desktopScale {
                    let layout = NuvioSourceLayout(viewport: viewport, scale: desktopScale)
                    NuvioSourceStage(item: current, video: panel.video, layout: layout) {
                        picker(for: panel, visit: visit, size: layout.results.size, scale: desktopScale)
                    }
                } else {
                    picker(for: panel, visit: visit, size: CGSize(width: width, height: height), scale: nil)
                        .padding(16)
                }
            }
        }
        .frame(width: viewport.width, height: viewport.height, alignment: .trailing)
        .disabled(!interactive)
        .allowsHitTesting(interactive)
        .accessibilityHidden(!interactive)
        .transaction { transaction in
            if !interactive {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }

    @ViewBuilder private func picker(for panel: DetailSourcePanel, visit: DetailSourceVisit,
                                     size: CGSize, scale: CGFloat?) -> some View {
        if isSeries && panel.video == nil {
            DetailEpisodePrompt(item: current, groups: groups, loading: !playbackReady,
                                error: loader.errorMessage, retry: retryMetadata, close: closeSources,
                                choose: { openSources($0, explicit: true) })
                .frame(width: size.width, height: size.height)
        } else {
            let shares = panel.sharesLoader
            StreamListView(item: current, video: panel.video, onClose: {
                               if visit.active { closeSources() }
                           },
                           initialStartFromBeginning: panel.startOver, explicitSelection: panel.explicit,
                           sheetHeight: size.height, containerWidth: scale == nil ? viewport.width : size.width,
                           originalLanguage: extra.enrichment.extra.originalLanguage,
                           episodeRuntime: panel.video.flatMap { episodeRuntimes[$0.id] },
                           loader: shares ? sources.loader : nil,
                           reloadShared: shares ? { sourceRetry &+= 1 } : nil,
                           desktopSourceScale: scale, snapshotStreams: snapshotStreams, detailVisit: visit)
                .id(DetailPanelIdentity(target: visit.target, shared: shares, explicit: panel.explicit,
                                        startOver: panel.startOver))
                .transition(.identity)
        }
    }

    @ViewBuilder private func sheetContent(_ destination: DetailSheet) -> some View {
        switch destination {
        case .shuffle:
            NuvioEpisodeShuffleSheet(item: current, owner: .current, blur: settings.metaScreen.blurUnwatched,
                allowManual: settings.streamSelection.autoplayMode != .manual, dismiss: { sheet = nil }, start: startShuffle)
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
        guard contentVisible, let lookup = rememberedLookup else { return }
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
                .frame(height: 36, alignment: .bottomLeading)
                .padding(.top, 14)
            if settings.metaScreen.isEnabled(.overview) {
                Group {
                    if let description = current.description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: 15)).lineSpacing(5)
                            .foregroundStyle(DetailPalette.ink.opacity(0.92))
                            .lineLimit(4)
                            .frame(maxWidth: 540, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .help(description)
                    } else if !metadataReady {
                        DetailLoadingShape().frame(maxWidth: 420).frame(height: 14)
                    } else {
                        Color.clear.frame(height: 0)
                    }
                }
                .frame(height: 90, alignment: .topLeading)
                .padding(.top, 12)
            }
            if settings.metaScreen.isEnabled(.actions) {
                actions.padding(.top, 24)
            }
            if isSeries {
                if settings.metaScreen.isEnabled(.episodes) {
                    DetailEpisodeTimeline(episodes: episodes.group(selectedSeason)?.episodes ?? [], snapshot: episodeSnapshot,
                                          selectedID: (panel?.video ?? sourceNavigation.selectedVideo ?? sourceVideo)?.id,
                                          availableWidth: layout.copyWidth) { video in
                        openSources(video, explicit: true, origin: .timeline(video.id))
                    }
                    .padding(.top, 26)
                }
            } else {
                DetailRuntimeLine(entry: watchEntry, runtime: DetailFormatting.runtimeMinutes(current.runtime),
                                  isWatched: isWatched, availableWidth: layout.copyWidth, onStartOver: startOver)
                    .frame(height: 41)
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
            onShuffle: canShuffle ? playRandomEpisode : nil, shuffleEnabled: shuffle.enabled,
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
        let meta = settings.metaScreen
        let keys = desktopScale == nil ? meta.detailFlow(series: isSeries) : meta.orderedKeys
        return keys.filter { section in
            switch section {
            case .episodes: return isSeries
            case .cast: return !extra.enrichment.cast.isEmpty
            case .details: return showsAbout
            case .trailers: return !extra.rankedTrailers.isEmpty
            case .collection: return extra.enrichment.collection != nil
            case .moreLikeThis: return !extra.related.isEmpty
            case .comments: return !SnapshotHarness.isActive
            case .production: return desktopScale != nil && hasProduction
            case .actions, .overview: return false
            }
        }
    }

    private var lowerContent: some View {
        let keys = sectionKeys
        return LazyVStack(alignment: .leading, spacing: desktopScale.map { 24 * $0 } ?? 52) {
            if let desktopScale {
                ForEach(settings.metaScreen.desktopGroups(available: keys)) { group in
                    NuvioSectionGroup(group: group, preferred: selectedSection, scale: desktopScale) { key in
                        lowerSection(key)
                    }
                }
            } else if settings.metaScreen.usesTabs, let first = keys.first {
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
                        .focused($focusedControl, equals: .retry)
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
        .padding(.top, desktopScale == nil ? (isSeries && settings.metaScreen.isEnabled(.episodes) ? 24 : 52) : 0)
    }

    private func chooseSource() { openSources(sourceVideo, explicit: true, followsTitle: true, origin: .retry) }

    @ViewBuilder private func lowerSection(_ section: MetaSectionKey) -> some View {
        switch section {
        case .episodes:
            episodesSection
        case .cast:
            if !extra.enrichment.cast.isEmpty {
                DetailCardGrid(title: "Cast", items: extra.enrichment.cast, columns: layout.columns,
                               initialLimit: layout.columns, desktopKind: .cast) { person in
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
                DetailCardGrid(title: "Trailers", items: extra.rankedTrailers, columns: max(1, layout.columns / 2),
                               desktopKind: .trailers) { trailer in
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
                    .task(id: contentVisible ? extra.commentsRetry : nil) {
                        guard contentVisible else { return }
                        await extra.loadComments(item: current)
                    }
            }
        case .production:
            if hasProduction {
                DetailAboutSection(item: current, extra: extra.enrichment.extra, crew: extra.enrichment.crew,
                                   showProduction: true, showDetails: false,
                                   onPerson: { sheet = .person($0) }, onBrowse: { sheet = .entity($0) },
                                   title: "Production") { EmptyView() }
            }
        case .actions, .overview:
            EmptyView()
        }
    }

    private var episodesSection: some View {
        DetailSeriesSection(item: current, groups: groups, episodeSnapshot: episodeSnapshot,
                            selectedGroup: episodes.group(selectedSeason), dataRevision: episodeDataRevision,
                            contentWidth: layout.copyWidth,
                            selectedSeason: Binding(get: { selectedSeason }, set: sourceNavigation.selectSeason),
                            filter: $sourceNavigation.episodeFilter,
                            episodeScroll: sourceNavigation.episodeScroll, seriesID: extra.enrichment.tmdbID,
                            seasonPosters: extra.enrichment.seasonPosters,
                            selectedVideo: panel?.video ?? sourceNavigation.selectedVideo,
                            onPlay: { openSources($0, origin: .episode($0.id)) },
                            onChooseSource: { openSources($0, explicit: true, origin: .episode($0.id)) },
                            onRuntimes: { updates in
                                let next = episodeRuntimes.merging(updates) { _, new in new }
                                if next != episodeRuntimes { episodeRuntimes = next }
                            },
                            onShuffle: canShuffle ? playRandomEpisode : nil,
                            onMarkSeason: seasonVideos.isEmpty ? nil : toggleSeasonWatched,
                            onMarkAll: seriesEpisodes.isEmpty ? nil : toggleAllWatched,
                            onMarkEarlier: hasEarlierUnwatched ? { setEpisodesWatched(true, videos: earlierUnwatched) } : nil,
                            isSeasonWatched: seasonFullyWatched, isSeriesWatched: allEpisodesWatched,
                            isLoading: !playbackReady, errorMessage: loader.errorMessage,
                            onRetry: retryMetadata)
    }

    private var hasProduction: Bool {
        let info = extra.enrichment.extra
        return !extra.enrichment.crew.isEmpty || !info.companies.isEmpty || !info.networks.isEmpty ||
            !info.countries.isEmpty || !info.languages.isEmpty
    }

    private var showsAbout: Bool {
        let info = extra.enrichment.extra
        return (settings.metaScreen.isEnabled(.details) && info.hasTableData)
            || (desktopScale == nil && settings.metaScreen.isEnabled(.production) && hasProduction)
            || (settings.metaScreen.showOverallRatings && ((current.rating ?? 0) > 0
                || (settings.metaScreen.usesExternalRatings(enrichmentSettings.settings)
                    && (current.imdbID ?? info.imdbID) != nil
                    && !settings.metaScreen.ratingProviders(enrichmentSettings.settings).isEmpty)))
    }

    private var aboutSection: some View {
        DetailAboutSection(item: current, extra: extra.enrichment.extra, crew: extra.enrichment.crew,
                           showProduction: desktopScale == nil && settings.metaScreen.isEnabled(.production),
                           showDetails: settings.metaScreen.isEnabled(.details),
                           onPerson: { sheet = .person($0) }, onBrowse: { sheet = .entity($0) },
                           title: desktopScale == nil ? "About" : "Details") {
            if settings.metaScreen.showOverallRatings {
                let enabled = settings.metaScreen.usesExternalRatings(enrichmentSettings.settings)
                    ? settings.metaScreen.ratingProviders(enrichmentSettings.settings) : []
                if let rating = current.rating, rating.isFinite, rating > 0 {
                    let label = extra.enrichment.extra.voteAverage == rating ? "TMDB" : "Rating"
                    Text("\(label) \(String(format: "%.1f", rating))/10")
                        .font(.system(size: 13, weight: .medium)).monospacedDigit()
                        .foregroundStyle(DetailPalette.ink)
                }
                if contentVisible, !SnapshotHarness.isActive, !enabled.isEmpty,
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

    private var shuffle: NuvioShowShuffle {
        guard desktopScale != nil else { return NuvioShowShuffle() }
        return settings.metaScreen.shuffle(for: item.id, type: item.type)
    }

    private var canShuffle: Bool {
        guard desktopScale != nil else { return !seriesEpisodes.isEmpty }
        return settings.metaScreen.shuffleAvailable && (item.type == .series || item.type == .tv)
            && (shuffle.enabled || !seriesEpisodes.isEmpty)
    }

    private func playRandomEpisode() {
        guard desktopScale != nil else {
            if let video = seriesEpisodes.randomElement() { openSources(video) }
            return
        }
        guard canShuffle, key.profile == settings.activeProfileID else { return }
        if shuffle.enabled {
            var next = settings.metaScreen
            next.shuffleShows[item.id] = NuvioShowShuffle(enabled: false, includeWatched: shuffle.includeWatched)
            NuvioShuffleSequence.clear(id: item.id)
            chosenShuffleID = nil
            settings.metaScreen = next
        } else { sheet = .shuffle }
    }

    private func startShuffle(_ video: Video, _ includeWatched: Bool, _ intent: NuvioEpisodeShuffleSheet.Start) {
        guard settings.metaScreen.shuffleAvailable, key.profile == settings.activeProfileID,
              key.profile != nil, !item.id.isEmpty, video.available != false else { return }
        var next = settings.metaScreen
        next.shuffleShows[item.id] = NuvioShowShuffle(enabled: true, includeWatched: includeWatched)
        NuvioShuffleSequence.clear(id: item.id)
        chosenShuffleID = video.id
        shuffleVisit = UUID()
        settings.metaScreen = next
        sheet = nil
        if intent == .manual {
            openSources(video, explicit: true)
        } else if let entry = episodeSnapshot.entry(for: video), !entry.isEffectivelyCompleted && entry.progress > 0 {
            resumePlayback(entry, video: video, startOver: intent == .beginning, origin: .shuffle)
        } else {
            openSources(video, startOver: intent == .beginning ? true : nil)
        }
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

    private func resumePlayback(_ entry: WatchHistoryEntry, video: Video?, startOver: Bool, origin: DetailFocus) {
        let request = sourceNavigation.beginResume()
        resume.play(entry, startOver: startOver, item: current) {
            guard sourceNavigation.consumeResumeFallback(request), key.profile == settings.activeProfileID else { return }
            openSources(video, explicit: true, startOver: startOver, origin: origin)
        }
    }

    private func primaryPlay() {
        guard !covered, !restoring, screenIsActive, !isStarting else { return }
        if !panelOffered { panelOffered = true }
        let origin: DetailFocus = pastHero && desktopScale == nil ? .barPlay : .play
        let selection = playbackSelection
        if let entry = selection.resumeEntry {
            resumePlayback(entry, video: selection.video, startOver: false, origin: origin)
            return
        }
        guard !isSeries || selection.video != nil else { return }
        openSources(selection.video, startOver: isWatched ? true : nil, origin: origin)
    }

    private func startOver() {
        guard !covered, !restoring, screenIsActive, !isStarting else { return }
        if let entry = watchEntry {
            resumePlayback(entry, video: nil, startOver: true, origin: .startOver)
        } else {
            openSources(nil, startOver: true, origin: .startOver)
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

private enum DetailSheet: Identifiable {
    case shuffle
    case person(Int)
    case entity(TMDBEntityCatalog)
    case related(MediaItem)
    case play(MediaItem)
    case trailer(MetaTrailer)
    case collection(MetaCollection)

    var id: String {
        switch self {
        case .shuffle: return "shuffle"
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
