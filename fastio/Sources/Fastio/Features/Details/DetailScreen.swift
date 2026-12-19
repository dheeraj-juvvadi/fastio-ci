import AppKit
import SwiftUI
import WebKit

// MARK: - Detail screen
//
// Port of `MetaDetailsScreen`: hero header -> actions -> meta chips -> overview
// -> series seasons/episodes. Full meta is fetched through `AddonClient` on
// open (falling back to the catalog stub); Play and episode taps open the
// stream list, which hands the selected stream to `PlayerBridge`.

struct DetailScreen: View {
    let item: MediaItem

    /// Hero Play pushes details with `autoPlay` so the first source opens as
    /// soon as metadata (and therefore the right episode) has loaded.

    /// Only read when loading metadata; observing the whole settings document
    /// would re-render the detail screen on unrelated changes (audit A1).
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var collections = CollectionStore.shared
    @ObservedObject private var resume = ResumePlaybackCoordinator.shared
    @StateObject private var loader: MetaDetailLoader
    @ObservedObject private var enrichmentSettings = EnrichmentStore.shared
    @StateObject private var extra = MetaEnrichmentLoader()
    @StateObject private var sources = StreamsLoader()
    @State private var rememberedFormat: RememberedFormat?
    @State private var sourceMemoryRevision = 0
    @State private var cachedSplitSource = DetailSplitSource(hasPlayableSource: false, isChecking: true, marks: [])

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
    }

    private struct RememberedFormat: Equatable {
        let request: RememberedRequest
        // A successful lookup can find a playable file with no advertised marks.
        let marks: [DetailFormatMark]?
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.screenIsActive) private var screenIsActive

    @State private var selectedSeason = -1
    @State private var selectedMetaTab: MetaSectionKey = .cast
    @State private var sheet: DetailSheet?
    /// The sources beside the page. Separate from `sheet`, so opening a person
    /// or a trailer does not close it.
    @State private var panel: DetailSourcePanel?
    @State private var panelOffered = false
    private let sourceRequest: DetailSourceRequest?
    @State private var heroWidth: CGFloat = 1200
    @State private var heroHeight: CGFloat = 900
    @State private var showingNewCollection = false
    @State private var newCollectionTitle = ""
    /// Episode grouping, recomputed only when the meta changes instead of on
    /// every `body` pass driven by history writes (A6).
    @State private var groups: [SeasonGroup] = []
    @State private var episodeSnapshot = DetailEpisodeSnapshot()
    @State private var autoPlayPending: Bool
    @State private var lowerTab: DetailLowerTab
    @State private var pageVisible = false
    @State private var pastHero = false
    @Environment(\.pushTitle) private var pushTitle

    /// Room for the panel beside the page. Narrower windows lay it over the page.
    private var fitsPanel: Bool { heroWidth >= 1100 }
    /// Kept from the first frame while the panel is on its way, so the page
    /// is laid out once.
    private var panelSpace: CGFloat {
        guard fitsPanel, panel != nil || (!panelOffered && offersPanel) else { return 0 }
        return StreamListView.width(in: heroWidth) + 8
    }
    private var offersPanel: Bool { !SnapshotHarness.isActive && !autoPlayPending }
    private var contentWidth: CGFloat { heroWidth - panelSpace }
    private var compact: Bool { contentWidth < 1204 }
    private var artworkHeight: CGFloat { HeroMetrics.height(viewport: heroHeight) }
    private var trailing: CGFloat { compact ? 32 : 48 }
    private var backdropURL: URL? { (current.background ?? current.poster).flatMap(URL.init(string:)) }

    init(item: MediaItem, autoPlay: Bool = false, initialTab: DetailLowerTab = .overview,
         sources: DetailSourceRequest? = nil) {
        self.item = item
        sourceRequest = sources
        _lowerTab = State(initialValue: initialTab)
        _loader = StateObject(wrappedValue: MetaDetailLoader(item: item))
        _autoPlayPending = State(initialValue: autoPlay)
    }

    private var current: MediaItem {
        extra.enrichment.applying(to: loader.item)
    }

    private var isSeries: Bool {
        current.type == .series || current.type == .tv
    }

    /// Derived from the stores, never local `@State`, so reopening the screen
    /// (or a change from Home/Library) reflects the real membership (B2).
    private var isSaved: Bool {
        library.isSaved(id: current.id, type: current.type.rawValue)
    }

    private var isWatched: Bool {
        if isSeries, !mainSeasonVideos.isEmpty { return episodeSnapshot.regularWatched }
        return episodeSnapshot.titleWatched
    }

    private func refreshEpisodeState(_ rows: [WatchHistoryEntry]) {
        episodeSnapshot = DetailEpisodeSnapshot(item: current, groups: groups, entries: rows,
                                                preferFurthest: settings.home.upNextFromFurthest)
    }

    private func refreshGroups() {
        groups = DetailFormatting.groupedEpisodes(current.videos)
        refreshEpisodeState(history.entries)
        syncSeason()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                heroCopy
                    .padding(.top, 72)
                    .padding(.bottom, HeroMetrics.bottom)
                    // Anchored to the foot of the art, in the same place as the
                    // Home hero. A long page of copy grows the hero instead.
                    .frame(minHeight: artworkHeight, alignment: .bottomLeading)
                lowerContent
                    .padding(.bottom, 64)
            }
            .padding(.leading, HeroMetrics.leading)
            .padding(.trailing, trailing + panelSpace)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .top) {
                ArtBackdrop(url: backdropURL, height: artworkHeight + 24, trailingInset: panelSpace)
                    .frame(height: artworkHeight + 24)
            }
        }
        .environment(\.detailTrailing, trailing)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y > artworkHeight - 130
        } action: { _, past in pastHero = past }
        .scrollClipDisabled()
        .artPage()
        .environment(\.customPosterSurface, .details)
        .artContext(backdropURL != nil)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: DetailHeroWidthKey.self, value: geo.size.width)
                Color.clear.preference(key: DetailHeroHeightKey.self, value: geo.size.height)
            }
        )
        .onPreferenceChange(DetailHeroWidthKey.self) { heroWidth = max($0, 320) }
        .onPreferenceChange(DetailHeroHeightKey.self) { heroHeight = max($0, 640) }
        .navigationTitle(current.name)
        .pushedScreenChrome()
        .overlay(alignment: .top) {
            DetailScrollBar(item: current, shown: pastHero, playLabel: playLabel,
                            playSubtitle: playSubtitle, source: splitSource, hasPlaybackTarget: hasPlaybackTarget,
                            showsActions: settings.metaScreen.isEnabled(.actions),
                            isStarting: isStarting, sourcesOpen: panel != nil, acceptsReturn: screenIsActive && pastHero,
                            trailing: trailing, onPlay: primaryPlay, onSources: toggleSources)
                .padding(.trailing, panelSpace)
        }
        .overlay(alignment: .topLeading) {
            BackDroplet(action: goBack)
                .background(.black.opacity(0.36), in: Circle())
                .artContext()
                .padding(.leading, 20)
                .padding(.top, 20)
        }
        .modifier(ForYouDetailsDwell(item: item))
        .onAppear {
            pageVisible = true
            AppNavigator.shared.opened(item)
        }
        .onDisappear { AppNavigator.shared.closed(item) }
        .onReceive(AppNavigator.shared.$backRequests.dropFirst()) { _ in
            if AppNavigator.shared.openTitles.last?.id == item.id { goBack() }
        }
        .task(id: settings.activeProfileID) {
            if !SnapshotHarness.isActive { WarmPlayer.shared.prepare() }
            await loader.load(settings: settings)
            guard !Task.isCancelled else { return }
            refreshGroups()
            guard !SnapshotHarness.isActive else { return }
            WatchHistory.shared.registerSeries(current)
            if autoPlayPending {
                autoPlayPending = false
                panelOffered = true
                primaryPlay()
            } else {
                await offerSources()
            }
        }
        // Finishing an episode moves the page on to the next one; a panel
        // nobody pointed elsewhere follows it.
        .onChange(of: sourceVideo?.id) { old, _ in
            if let open = panel, open.explicit, open.startOver == nil, open.video?.id == old, isSeries {
                panel = DetailSourcePanel(video: sourceVideo, explicit: true)
            }
        }
        .task(id: MetaEnrichmentLoader.Request(itemID: item.id, type: item.type,
                                                configuration: TmdbConfiguration(settings: enrichmentSettings.settings))) {
            await extra.load(item: current)
            await extra.loadComments(item: current)
        }
        .task(id: "sources/\(settings.activeProfileID?.uuidString ?? "")/\(current.id)/\(sourceVideo?.id ?? "movie")") {
            guard !SnapshotHarness.isActive else { return }
            if !isSeries || !groups.isEmpty {
                await sources.load(item: current, video: sourceVideo, settings: settings)
            }
        }
        .task(id: screenIsActive ? rememberedLookup : nil) {
            guard screenIsActive, let request = rememberedRequest else { return }
            let memory = await StreamSourceMemory.shared.selectedSource(itemID: request.itemID,
                mediaType: request.mediaType, profileID: request.profileID)
            guard !Task.isCancelled else { return }
            let marks: [DetailFormatMark]?
            if let memory, memory.season == request.season, memory.episode == request.episode,
               settings.addons.contains(where: { $0.enabled && ($0.id == memory.addonID || $0.manifestURL == memory.addonManifest) }),
               ScoredStream(stream: memory.stream, addonName: memory.addonName, addonLogo: nil).canRecommendForPlayback {
                let stream = memory.stream
                let parser = Task.detached(priority: .utility) { DetailFormatMark.marks(for: stream) }
                marks = await parser.value
            } else {
                marks = nil
            }
            guard !Task.isCancelled else { return }
            let format = RememberedFormat(request: request, marks: marks)
            if rememberedFormat != format { rememberedFormat = format }
            syncSplitSource()
        }
        .onChange(of: computedSplitSource) { _, next in
            if cachedSplitSource != next { cachedSplitSource = next }
        }
        .onAppear { syncSplitSource() }
        .onReceive(NotificationCenter.default.publisher(for: StreamSourceMemory.didRemember).receive(on: DispatchQueue.main)) {
            guard screenIsActive, let request = rememberedRequest,
                  let change = $0.object as? StreamSourceMemory.Change,
                  change.profileID == request.profileID, change.itemID == request.itemID,
                  change.mediaType == request.mediaType else { return }
            sourceMemoryRevision &+= 1
        }
        // Warm the remembered link so Play needs one CDN range, not a walk.
        .task(id: "warm/\(current.id)") {
            if !SnapshotHarness.isActive { PlaybackWarmer.shared.detailsOpened(current) }
        }
        .onDisappear { if !SnapshotHarness.isActive { PlaybackWarmer.shared.detailsClosed() } }
        .onChange(of: loader.item) { _, _ in
            refreshGroups()
        }
        .onReceive(history.$entries) { refreshEpisodeState($0) }
        .onChange(of: settings.home.upNextFromFurthest) { _, _ in refreshEpisodeState(history.entries) }
        .task(id: episodeSnapshot.nextRelease) {
            guard let release = episodeSnapshot.nextRelease else { return }
            // Cap each sleep so a clock adjustment is eventually rechecked.
            while release.timeIntervalSinceNow > 0 {
                do { try await Task.sleep(for: .seconds(min(86_400, max(0.05, release.timeIntervalSinceNow)))) }
                catch { return }
            }
            refreshEpisodeState(history.entries)
        }
        .overlay { sourceOverlay }
        .accessibilityAction(.escape, escape)
        .onExitCommand(perform: escape)
        .background {
            Button("Back", action: goBack)
                .keyboardShortcut("[", modifiers: .command)
                .hidden()
        }
        .sheet(item: $sheet) { destination in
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

    private func goBack() {
        if sheet != nil { sheet = nil; return }
        dismiss()
    }

    /// Related titles stay in this stack, so Back always means the last title.
    private func openRelated(_ related: MediaItem) {
        guard let pushTitle else { sheet = .related(related); return }
        sheet = nil
        pushTitle(related)
    }

    /// Escape closes the panel first; Back leaves the page.
    private func escape() {
        if panel != nil { closeSources() } else { goBack() }
    }

    private func openSources(_ video: Video?, explicit: Bool = false, startOver: Bool? = nil) {
        panelOffered = true
        panel = DetailSourcePanel(video: video, explicit: explicit, startOver: startOver)
    }

    private func toggleSources() {
        if panel == nil {
            openSources(sourceVideo, explicit: true)
        } else {
            closeSources()
        }
    }

    private func closeSources() {
        panelOffered = true
        panel = nil
    }

    /// Sources accompany every title that can be played, once the page has
    /// arrived, or the exact episode another screen asked for.
    private func offerSources() async {
        let video = sourceRequest.map(requestedVideo) ?? sourceVideo
        guard !panelOffered, !isSeries || video != nil else { panelOffered = true; return }
        if let sourceRequest {
            openSources(video, explicit: false, startOver: sourceRequest.startOver)
            return
        }
        guard fitsPanel else { panelOffered = true; return }
        // Let the artwork land first.
        try? await Task.sleep(for: .milliseconds(reduceMotion ? 0 : 320))
        guard !Task.isCancelled, !panelOffered else { return }
        openSources(video, explicit: true)
    }

    private func requestedVideo(_ request: DetailSourceRequest) -> Video? {
        guard let wanted = request.video else { return nil }
        return current.videos?.first { $0.season == wanted.season && $0.episode == wanted.episode } ?? wanted
    }

    private var sourceOverlay: some View {
        GeometryReader { geometry in
            ZStack(alignment: .trailing) {
                if let panel {
                    StreamListView(item: current, video: panel.video, onClose: closeSources,
                                   initialStartFromBeginning: panel.startOver, explicitSelection: panel.explicit,
                                   sheetHeight: max(0, geometry.size.height - 32),
                                   containerWidth: geometry.size.width,
                                   originalLanguage: extra.enrichment.extra.originalLanguage,
                                   loader: hasPlaybackTarget && panel.video?.id == sourceVideo?.id ? sources : nil)
                        .id(panel.id)
                        .padding(16)
                        .transition(pickerTransition)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .trailing)
            // Only the panel moves. The page takes its new width in one step.
            .animation(Motion.animation(.spring(response: 0.26, dampingFraction: 1), reduceMotion: reduceMotion),
                       value: panel == nil)
        }
        .allowsHitTesting(panel != nil)
    }

    private var pickerTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 24))
    }

    private var heroCopy: some View {
        VStack(alignment: .leading, spacing: 0) {
            DetailHeroHeader(item: current, box: HeroMetrics.logo(width: contentWidth, height: artworkHeight))
                .rise(0, shown: pageVisible)
            HeroFacts(item: current, certification: extra.enrichment.extra.certification,
                      showRating: settings.metaScreen.showOverallRatings)
                .padding(.top, 18)
                .rise(1, shown: pageVisible)
            if settings.metaScreen.showOverallRatings, settings.metaScreen.usesExternalRatings(enrichmentSettings.settings),
               let imdbID = current.imdbID ?? extra.enrichment.extra.imdbID {
                let providers = settings.metaScreen.ratingProviders(enrichmentSettings.settings)
                if !providers.isEmpty {
                    TitleRatingsRow(imdbID: imdbID, type: current.type, profile: settings.activeProfileID, enabled: providers)
                        .id([settings.activeProfileID?.uuidString ?? "", current.type.rawValue, imdbID])
                }
            }
            Group {
                if let description = current.description, !description.isEmpty {
                    HeroOverview(text: description, lines: artworkHeight < 520 ? 2 : 3)
                } else if loader.isLoading {
                    DetailLoadingShape().frame(maxWidth: 480).frame(height: 38)
                }
            }
            .padding(.top, 12)
            .rise(2, shown: pageVisible)
            DetailBestSourceLine(
                source: sources.best(for: settings.streamSelection),
                additionalCount: max(0, sources.streams.count - 1),
                isLoading: sources.isLoading || sources.pendingPlugins > 0,
                message: sources.errorMessage ?? sources.emptyMessage,
                onRetry: sources.errorMessage == nil ? nil : {
                    Task { await sources.retry(item: current, video: sourceVideo, settings: settings) }
                }
            )
            .padding(.top, 12)
            .rise(3, shown: pageVisible)
            actions
                .padding(.top, 14)
                .rise(4, shown: pageVisible)
        }
        .frame(maxWidth: 720, alignment: .leading)
    }

    private var rememberedRequest: RememberedRequest? {
        guard let entry = watchEntry, let profileID = settings.activeProfileID else { return nil }
        return RememberedRequest(profileID: profileID, itemID: entry.itemID, mediaType: entry.mediaType,
                                 season: entry.season, episode: entry.episode)
    }

    private var rememberedLookup: RememberedLookup? {
        rememberedRequest.map { RememberedLookup(request: $0, revision: sourceMemoryRevision) }
    }

    private var hasPlaybackTarget: Bool { !isSeries || sourceVideo != nil }

    private var isStarting: Bool {
        resume.startingKey != nil && resume.startingKey == watchEntry?.id
    }

    private var computedSplitSource: DetailSplitSource {
        let requested = sources.hasRequested(item: current, video: sourceVideo, settings: settings)
        let request = rememberedRequest
        let selected = rememberedFormat.flatMap { $0.request == request ? $0 : nil }
        let checking = !requested || sources.isLoading || sources.pendingPlugins > 0
            || (request != nil && selected == nil)
        return DetailSplitSource(
            hasPlayableSource: selected?.marks != nil || (requested && sources.hasPlayableSource),
            isChecking: hasPlaybackTarget && checking,
            marks: selected?.marks ?? []
        )
    }

    private var splitSource: DetailSplitSource { cachedSplitSource }

    private func syncSplitSource() {
        let next = computedSplitSource
        if cachedSplitSource != next { cachedSplitSource = next }
    }

    private var actions: some View {
            DetailActionRow(
                playLabel: playLabel,
                playSubtitle: playSubtitle,
                source: splitSource,
                sourcesOpen: panel != nil,
                hasPlaybackTarget: hasPlaybackTarget,
                acceptsReturn: screenIsActive && !pastHero,
                watchedEnabled: !isSeries || !mainSeasonVideos.isEmpty || isWatched,
                isStarting: isStarting,
                isSaved: isSaved,
                isWatched: isWatched,
                onPlay: primaryPlay,
                onSources: toggleSources,
                onSave: toggleSaved,
                onWatched: toggleWatched,
                onShuffle: !seriesEpisodes.isEmpty ? { playRandomEpisode() } : nil,
                onTrailer: firstTrailer.map { trailer in { playTrailer(trailer) } },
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

    private var lowerContent: some View {
        VStack(alignment: .leading, spacing: 32) {
            TextTabs(items: DetailLowerTab.allCases.map { ($0, $0.rawValue) }, selection: $lowerTab)
            lowerSections
            if !extra.isTMDBConfigured { enrichmentHint }
            if let error = resume.errorMessage {
                HStack(spacing: 12) {
                    Text(error).font(FFont.body).foregroundStyle(Theme.ink2)
                    PillButton(title: "Choose source", height: 32) { openSources(sourceVideo, explicit: true) }
                }
            }
            if let error = loader.errorMessage {
                HStack(spacing: 12) {
                    Text(error).font(FFont.body).foregroundStyle(Theme.ink2)
                    PillButton(title: "Retry metadata", height: 32) {
                        Task { await loader.retry(settings: settings) }
                    }
                    .disabled(loader.isLoading)
                }
            }
        }
    }

    @ViewBuilder
    private var overviewSections: some View {
            if settings.metaScreen.usesTabs {
                metaTabPicker
                selectedSection
            } else {
                ForEach(overviewKeys, id: \.self) { key in
                    sectionView(key)
                }
            }
    }

    private var lowerSections: some View {
        VStack(alignment: .leading, spacing: 36) {
            switch lowerTab {
            case .overview:
                overviewSections
            case .cast:
                if !settings.metaScreen.isEnabled(.cast) {
                    Text("Cast is hidden in your details preferences.")
                        .font(FFont.body).foregroundStyle(Theme.ink3)
                }
                if !extra.enrichment.crew.isEmpty {
                    MetaCrewList(crew: extra.enrichment.crew, onSelect: { sheet = .person($0) })
                }
                if settings.metaScreen.isEnabled(.cast), !extra.enrichment.cast.isEmpty {
                    MetaCastWall(cast: extra.enrichment.cast, onSelect: { sheet = .person($0) })
                } else {
                    sectionView(.cast)
                }
            case .details:
                if let description = current.description, !description.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        SectionTitle("Synopsis")
                        Text(description).jbs(15).lineSpacing(6).foregroundStyle(Theme.ink.opacity(0.86))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .frame(maxWidth: 720, alignment: .leading)
                    }
                }
                sectionView(.production)
                sectionView(.details)
                if !settings.metaScreen.isEnabled(.production) && !settings.metaScreen.isEnabled(.details) {
                    Text("Production and title details are hidden in your preferences.")
                        .font(FFont.body).foregroundStyle(Theme.ink3)
                }
            }
        }
        .id(lowerTab)
        .transition(.opacity)
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.16), value: lowerTab)
    }

    private var stackedKeys: [MetaSectionKey] {
        settings.metaScreen.orderedKeys.filter { $0 != .actions && $0 != .overview }
    }

    private var overviewKeys: [MetaSectionKey] {
        // What you are watching, who is in it, what to see of it, what is next.
        let lead: [MetaSectionKey] = (isSeries ? [.episodes] : []) + [.cast, .trailers, .moreLikeThis]
        return lead.filter { settings.metaScreen.isEnabled($0) } + stackedKeys.filter {
            !lead.contains($0) && $0 != .production && $0 != .details && $0 != .episodes
        }
    }

    private var tabKeys: [MetaSectionKey] {
        stackedKeys.filter { settings.metaScreen.isEnabled($0) && hasContent(for: $0) }
    }

    @ViewBuilder
    private var metaTabPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(tabKeys, id: \.self) { key in
                    FilterPill(title: key.title, isOn: selectedMetaTab == key) { selectedMetaTab = key }
                }
            }
            .pillTrack(selectedMetaTab)
        }
    }

    @ViewBuilder
    private var selectedSection: some View {
        let key = tabKeys.contains(selectedMetaTab) ? selectedMetaTab : (tabKeys.first ?? .cast)
        sectionView(key)
            .id(key)
            .transition(.opacity)
            .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.16), value: key)
    }

    private func hasContent(for key: MetaSectionKey) -> Bool {
        switch key {
        case .actions, .overview:
            return true
        case .episodes:
            // Series always show the section: it owns its loading/error/retry states.
            return isSeries
        case .cast:
            return !extra.enrichment.cast.isEmpty
        case .trailers:
            return !extra.enrichment.trailers.isEmpty
        case .comments:
            return true
        case .production:
            let value = extra.enrichment.extra
            return !value.companies.isEmpty || !value.networks.isEmpty
                || !value.countries.isEmpty || !value.languages.isEmpty
        case .details:
            return extra.enrichment.extra.hasTableData
        case .collection:
            return extra.enrichment.collection != nil
        case .moreLikeThis:
            return !extra.enrichment.moreLikeThis.isEmpty
        }
    }

    @ViewBuilder
    private func sectionView(_ key: MetaSectionKey) -> some View {
        if settings.metaScreen.isEnabled(key) {
            if !hasContent(for: key) {
                sectionPlaceholder(key)
            } else {
            switch key {
            case .episodes:
                DetailSeriesSection(
                    item: current,
                    groups: groups,
                    episodeSnapshot: episodeSnapshot,
                    selectedSeason: $selectedSeason,
                    seriesID: extra.enrichment.tmdbID,
                    seasonPosters: extra.enrichment.seasonPosters,
                    onPlay: { video in openSources(video) },
                    isLoading: loader.isLoading,
                    errorMessage: loader.errorMessage,
                    onRetry: { Task { await loader.retry(settings: settings) } }
                )
            case .cast:
                MetaCastRail(cast: extra.enrichment.cast, onSelect: { sheet = .person($0) })
            case .trailers:
                MetaTrailerRail(trailers: extra.enrichment.trailers, onPlay: playTrailer)
            case .comments:
                MetaCommentsSection(
                    reviews: extra.comments,
                    isLoading: extra.isLoadingComments,
                    message: extra.commentsMessage,
                    onRetry: { Task { await extra.loadComments(item: current, force: true) } }
                )
            case .production:
                MetaProductionSection(
                    companies: extra.enrichment.extra.companies,
                    networks: extra.enrichment.extra.networks,
                    countries: extra.enrichment.extra.countries,
                    languages: extra.enrichment.extra.languages,
                    onBrowse: { sheet = .entity($0) }
                )
            case .details:
                MetaDetailsTable(extra: extra.enrichment.extra, mediaType: current.type)
            case .collection:
                if let collection = extra.enrichment.collection {
                    MetaCollectionSection(
                        collection: collection,
                        items: extra.enrichment.collectionItems,
                        onOpen: openRelated,
                        onViewCollection: { sheet = .collection(collection) }
                    )
                }
            case .moreLikeThis:
                MetaPosterRail(title: "More like this.", items: extra.enrichment.moreLikeThis,
                               onOpen: openRelated, usesBackdrops: true,
                               onPlay: { sheet = .play($0) })
            case .actions, .overview:
                EmptyView()
            }
            }
        }
    }

    @ViewBuilder
    private func sectionPlaceholder(_ key: MetaSectionKey) -> some View {
        if key != .episodes || isSeries {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(key.title)
                if extra.isLoading {
                    if key == .cast {
                        HStack(spacing: 18) {
                            ForEach(0..<6, id: \.self) { _ in
                                Circle().fill(Theme.ink.opacity(0.07))
                                    .frame(width: 108, height: 108)
                            }
                        }
                        .accessibilityLabel("Loading cast")
                    } else {
                        DetailLoadingShape().frame(maxWidth: 440).frame(height: 32)
                    }
                } else {
                    HStack(spacing: 12) {
                        Text(extra.errorMessage == nil ? "No \(key.title.lowercased()) available." : "Couldn't load \(key.title.lowercased()).")
                            .font(FFont.body).foregroundStyle(Theme.ink3)
                        if extra.errorMessage != nil {
                            PillButton(title: "Retry", height: 32) { Task { await extra.retry(item: current) } }
                        }
                    }
                }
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

    private var firstTrailer: MetaTrailer? {
        MetaTrailer.ranked(extra.enrichment.trailers).first { $0.youtubeURL != nil }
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
        episodeSnapshot.seasons.contains { season, episodes in
            season > 0 && season < selectedSeason && !episodes.isEmpty && !episodeSnapshot.watchedSeasons.contains(season)
        }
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

    private func isEpisodeWatched(_ video: Video) -> Bool {
        episodeSnapshot.isWatched(video)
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
        let code = sourceVideo.flatMap { DetailFormatting.episodeCode(season: $0.season, episode: $0.episode) }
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
        openSources(selection.video)
    }

    private func syncSeason() {
        guard !groups.contains(where: { $0.season == selectedSeason }),
              let season = DetailEpisodeState.initialSeason(groups: groups, preferredVideo: sourceVideo) else { return }
        selectedSeason = season
    }
}

/// Another screen asking for a title's page with a particular source list open.
struct DetailSourceRequest: Hashable {
    let video: Video?
    let startOver: Bool
}

private struct DetailSourcePanel: Equatable {
    var video: Video?
    /// Shown for browsing; nothing in it may start by itself.
    var explicit = false
    var startOver: Bool? = nil

    var id: String { "\(video?.id ?? "movie")/\(explicit)/\(startOver.map(String.init) ?? "-")" }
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

private struct DetailHeroWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct DetailHeroHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
