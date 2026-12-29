import SwiftUI

enum LibraryTab: String, CaseIterable, Identifiable {
    case saved, continueWatching, watched, collections
    var id: String { rawValue }
    var title: String {
        switch self {
        case .saved: return "Library"
        case .continueWatching: return "Continue Watching"
        case .watched: return "Watched"
        case .collections: return "Collections"
        }
    }
}

enum LibraryQuickFilter: String, CaseIterable, Identifiable {
    case all = "All", movies = "Movies", series = "Series", progress = "In progress", watched = "Watched"
    var id: String { rawValue }
}

private enum LibraryExtraSort: String {
    case recentlyWatched = "Recently watched", rating = "Rating"
}

private struct LibraryPlayRequest: Hashable {
    let item: MediaItem
}

private enum LibraryBrowseRoute: Hashable {
    case cloud
    case calendar
    case home
    case search
}

private struct LibraryStreamRequest: Identifiable {
    let id = UUID()
    let item: MediaItem
    let entry: WatchHistoryEntry
}

private struct LibraryRemoval: Identifiable {
    let id = UUID()
    let item: LibraryItem
    let profileID: UUID?
}

private struct LibraryViewOptions: Equatable {
    let filters: LibraryFilters
    let type: String?
    let quick: LibraryQuickFilter
    let sort: LibrarySortOption
    let shuffleSeed: Int
    let extraSort: LibraryExtraSort?
    let shelves: Bool
}

/// Group changes made by the same action (for example a watched override
/// plus a history merge) into one projection while the wall is mounted.
struct LibraryWallInputs: Equatable {
    struct Playback: Equatable {
        let watched: [WatchedItem]
        let entries: [WatchHistoryEntry]
        let overrides: [String: Bool]
        let remoteWatched: Set<String>
        let dismissed: [String: Date]
        let furthest: Bool
    }

    let playback: Playback
    let local: [LibraryItem]
    let remote: [LibraryItem]
    let hidden: Set<String>
}

/// The stores remain owned outside the scroll view. Their high-frequency
/// notifications only affect the wall, never a hidden tab or a sheet owner.
private struct LibraryLiveContent<Content: View>: View {
    @ObservedObject var history: WatchHistory
    @ObservedObject var watched: WatchedStore
    @ObservedObject var cloud: DebridStore
    let render: () -> Content

    var body: some View { render() }
}

private protocol LibraryPosterRow {
    var libraryPosterKey: String { get }
    var posterMedia: MediaItem { get }
}

extension LibraryItem: LibraryPosterRow {
    fileprivate var libraryPosterKey: String { "\((MediaType(rawValue: type) ?? .movie).rawValue):\(id)" }
    fileprivate var posterMedia: MediaItem { mediaItem }
}

private struct LibraryPosterMenus {
    let saved: Set<BrowseTitleKey>
    let collections: [UserCollection]
}

/// Keep the viewport but do not construct or retain a retired subtree.
struct BrowseScrollHost<Content: View>: View {
    private let content: Content?

    init(mounted: Bool, @ViewBuilder content: () -> Content) {
        self.content = mounted ? content() : nil
    }

    /// A stack at its root can be recreated from its screen's retained state.
    /// Never detach a pushed detail, a live search or a presentation owner.
    init(mounted: Bool, path: NavigationPath, presenting: Bool, @ViewBuilder content: () -> Content) {
        self.init(mounted: mounted || !path.isEmpty || presenting, content: content)
    }

    var body: some View {
        if let content { content } else { Color.clear }
    }
}

/// Each page owns a scalar offset. Changing pages also replaces the scroll
/// view, so late geometry callbacks still write to the departing page.
@MainActor
final class LibraryVerticalOffsets {
    private enum Page: Hashable {
        case tab(LibraryTab)
        case section(String)
        case collection(String)
    }

    private var pages = [Page: BrowseScrollMemory]()
    let loading = BrowseScrollMemory()

    func memory(for tab: LibraryTab, section: String? = nil, collection: String? = nil) -> BrowseScrollMemory {
        let page: Page
        if tab == .saved, let section { page = .section(section) }
        else if tab == .collections, let collection { page = .collection(collection) }
        else { page = .tab(tab) }
        if let memory = pages[page] { return memory }
        let memory = BrowseScrollMemory()
        pages[page] = memory
        return memory
    }

    func resetSaved() {
        pages = pages.filter { page, _ in
            switch page {
            case .tab(.saved), .section: return false
            default: return true
            }
        }
    }
}

/// Retain offsets across hidden tabs, compact/regular switches and a trip
/// into an expanded shelf. The current source owns the entire set.
@MainActor
final class LibraryHorizontalOffsets {
    enum Row: Hashable {
        case filters(LibraryTab)
        case shelf(String)
        case continueWatching
    }

    private var rows: [Row: BrowseHorizontalScrollMemory] = [:]

    subscript(row: Row) -> BrowseHorizontalScrollMemory {
        if let memory = rows[row] { return memory }
        let memory = BrowseHorizontalScrollMemory()
        rows[row] = memory
        return memory
    }

    func retainShelves(_ sections: [LibrarySection]) {
        let ids = Set(sections.lazy.map(\.id))
        rows = rows.filter { row, _ in
            if case .shelf(let id) = row { return ids.contains(id) }
            return true
        }
    }
}

struct LibraryScreen: View {
    @ObservedObject var store = LibraryStore.shared
    @ObservedObject var display = LibraryDisplaySettings.shared
    private let history = WatchHistory.shared
    private let watched = WatchedStore.shared
    @ObservedObject var collections = CollectionStore.shared
    @ObservedObject var settings = Settings.shared
    private let cloudSettings = DebridStore.shared
    @ObservedObject var credentials = TrackingCredentialStore.shared
    @ObservedObject var servers = MediaServerStore.shared
    @StateObject var remote = RemoteLibraryStore()
    @State var source = LibrarySource.local
    @State var filters = LibraryFilters()
    @State var showingProviderLists = false
    @State var showingCollectionTransfer = false
    @State private var editingDefinition: UserCollection?
    @State var showingTracking = false
    @State var showingServers = false
    @State var refreshID = UUID()
    @State private var pendingDeleteID: String?
    @State private var collectionDescription = ""
    @ObservedObject private var resumePlayback = ResumePlaybackCoordinator.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.mountsBrowseContent) private var mountsBrowseContent
    @State private var verticalOffsets = LibraryVerticalOffsets()
    @State private var horizontalOffsets = LibraryHorizontalOffsets()
    @Environment(\.selectAppTab) private var selectAppTab
    @FocusState private var focusedPoster: String?
    @State private var quickFilter = LibraryQuickFilter.all
    @State private var shuffleSeed = 0
    @State private var extraSort: LibraryExtraSort?
    @State private var usingShelves = false
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @State private var desktopHeight: CGFloat = 820
    @State private var facets = NuvioLibraryFacets()
    @State var showingSourceFilters = false
    @State var watchedOverrides: [String: Bool] = [:]
    @State private var streamRequest: LibraryStreamRequest?
    @State private var lastPlayedItem: MediaItem?
    @State private var removal: LibraryRemoval?
    @State private var removalTask: Task<Void, Never>?
    @State private var removingKeys = Set<String>()
    @State private var hiddenRemovalKeys = Set<String>()
    @State private var gridRevision = UUID()
    @State private var loadedRemoteTaskID: String?
    @State private var visibleItems: [LibraryItem] = []
    @State var playbackIndex = LibraryPlaybackIndex()
    @State private var wallReady = false
    @State private var initialFocusPending = true

    @State private var tab: LibraryTab = .saved
    @State private var path = NavigationPath()
    @State var selectedType: String? = nil
    @State var expandedSection: String? = nil
    @State private var selectedCollectionID: String? = nil
    /// The collection tile under the pointer; its folder fans its posters out.
    @State private var hoveredCollectionID: String? = nil
    @State private var showingNewCollection = false
    @State private var newCollectionTitle = ""
    @State private var pendingCollectionItem: MediaItem? = nil
    @State private var renameCollectionID: String? = nil
    @State private var renameTitle = ""
    @State private var showingRename = false
    @State private var width: CGFloat = 0
    /// Grouping + sorting for the horizontal shelves, recomputed only when the
    /// source collection or the sort option changes (A6).
    @State private var sortedSections: [LibrarySection] = []

    var horizontalPadding: CGFloat { desktopScale.map { $0 * 16 } ?? (width >= 1120 ? 48 : width >= 700 ? 28 : 16) }
    private var rightPadding: CGFloat { horizontalPadding }
    private var gridWidth: CGFloat { max(1, width - horizontalPadding - rightPadding) }
    private var wallLayout: LibraryWallLayout {
        if let desktopScale {
            return LibraryWallLayout(desktop: CGSize(width: width, height: desktopHeight), scale: desktopScale,
                                     preferredWidth: settings.posters.width)
        }
        return LibraryWallLayout(width: gridWidth, preferredWidth: settings.posters.width)
    }
    private var columns: [GridItem] { wallLayout.columns }

    private var remoteTaskID: String {
        "\(sourceIdentity)\(refreshID.uuidString)"
    }

    private var canRefreshLibrary: Bool { mountsBrowseContent && screenIsActive }

    private var wallOptions: LibraryViewOptions {
        LibraryViewOptions(filters: filters, type: selectedType, quick: quickFilter, sort: display.sortOption,
                           shuffleSeed: shuffleSeed, extraSort: extraSort, shelves: usingShelves)
    }

    private var wallInputs: LibraryWallInputs {
        let snapshot = source != .local && remote.identity == sourceIdentity ? remote.snapshot : nil
        let playback = LibraryWallInputs.Playback(watched: watched.items, entries: history.entries,
            overrides: watchedOverrides, remoteWatched: snapshot?.watchedKeys ?? [],
            dismissed: settings.home.dismissedEntries, furthest: settings.home.upNextFromFurthest)
        return LibraryWallInputs(playback: playback, local: store.items, remote: snapshot?.items ?? [],
                                 hidden: hiddenRemovalKeys)
    }

    private var desktopInput: NuvioLibraryInput? {
        guard desktopScale != nil && canRefreshLibrary else { return nil }
        let items = remote.identity == sourceIdentity ? remote.snapshot?.items ?? [] : []
        return NuvioLibraryInput(local: store.items, remote: items, source: source)
    }

    private var libraryScrollContent: some View {
        let input = desktopInput
        return VStack(alignment: .leading, spacing: 0) {
            if let desktopScale { desktopHeader(scale: desktopScale) }
            libraryScroller
        }
        .task(id: input) {
            guard let input else { return }
            let work = Task.detached(priority: .utility) { NuvioLibraryFacets(input: input) }
            let next = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, facets != next else { return }
            facets = next
        }
        .onChange(of: desktopScale == nil ? nil : display.layoutMode, initial: true) { _, next in
            guard let next, usingShelves != (next == .horizontal) else { return }
            usingShelves = next == .horizontal
        }
    }

    private var libraryScroller: some View {
        // A placeholder is too short to restore a deep saved-grid offset.
        // Mount the real scroll view once the projection has arrived.
        let loading = tab == .saved && (!wallReady || (source != .local && sourceConnected &&
            (remote.loading || remote.identity != sourceIdentity)))
        let memory = loading ? verticalOffsets.loading :
            verticalOffsets.memory(for: tab, section: expandedSection, collection: selectedCollectionID)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Group {
                        if let desktopScale {
                            NuvioLibraryFilters(scale: desktopScale, vertical: !usingShelves && tab == .saved,
                                facets: facets, type: $selectedType, filters: $filters) {
                                    if tab == .saved { sortControl }
                                    else { Text(tab.title).font(NuvioDesktop.font(18 * desktopScale, .semibold)) }
                                } sources: { sourceControls }
                                .environment(\.horizontalBrowseMemory, horizontalOffsets[.filters(tab)])
                        } else { header }
                    }
                    .id("library-top")
                    if let error = collections.persistenceError {
                        Text(error)
                            .foregroundStyle(Theme.ink2)
                            .padding(.horizontal, horizontalPadding)
                    }
                    if width > 0 { content }
                }
                .padding(.top, desktopScale.map { 16 * $0 } ?? 36)
                .padding(.bottom, 48)
                .nuvioStickScrollTarget()
            }
            .restoreBrowseScroll(memory)
            .id(ObjectIdentifier(memory))
            .onChange(of: gridRevision) { _, _ in
                if tab == .saved { proxy.scrollTo("library-top", anchor: .top) }
            }
            .onChange(of: focusedPoster) { _, key in
                if let key, screenIsActive { proxy.scrollTo(key) }
            }
        }
        // Do not retain previous collections for SwiftUI equality checks
        // while hidden. The activation task refreshes from current stores.
        .onChange(of: wallInputs) { previous, next in
            if previous.playback != next.playback { refreshSections() }
            else { refreshProjection() }
        }
    }

    private var libraryRoot: some View {
        BrowseScrollHost(mounted: mountsBrowseContent) {
            LibraryLiveContent(history: history, watched: watched, cloud: cloudSettings) { libraryScrollContent }
        }
        .background(Theme.canvas)
        .environment(\.artContext, false)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            if size.width > 0, width != size.width { width = size.width }
            if desktopScale != nil, size.height > 0, desktopHeight != size.height { desktopHeight = size.height }
        }
        .navigationDestination(for: MediaItem.self) { AnyView(DetailScreen(item: $0)) }
        .navigationDestination(for: LibraryPlayRequest.self) { AnyView(DetailScreen(item: $0.item, autoPlay: true)) }
        .navigationDestination(for: LibraryBrowseRoute.self) { route in
            AnyView(browseDestination(for: route))
        }
        .navigationDestination(for: CollectionFolderRoute.self) { route in
            AnyView(CollectionFolderScreen(folder: route.folder, viewMode: route.viewMode, showAll: route.showAll))
        }
        .overlay(alignment: .bottom) { removalNotice }
    }

    @ViewBuilder
    private func browseDestination(for route: LibraryBrowseRoute) -> some View {
        switch route {
        case .home: HomeScreen()
        case .search: SearchScreen()
        case .calendar: LibraryReleaseCalendar()
        case .cloud: DebridCloudScreen(isSheet: false)
        }
    }

    private var presenting: Bool {
        editingDefinition != nil || showingCollectionTransfer || showingProviderLists ||
            showingNewCollection || showingTracking || showingServers || showingSourceFilters ||
            streamRequest != nil || pendingDeleteID != nil || showingRename
    }

    private var libraryNavigationStack: some View {
        BrowseScrollHost(mounted: mountsBrowseContent, path: path, presenting: presenting) {
            NavigationStack(path: $path) { libraryRoot }
        }
        .environment(\.pushTitle, PushTitleAction { path.append($0) })
        .task(id: canRefreshLibrary ? remoteTaskID : nil) {
            guard canRefreshLibrary, !Task.isCancelled else { return }
            refreshSections()
            if source != .local, loadedRemoteTaskID != remoteTaskID || remote.identity != sourceIdentity {
                await loadRemoteAndRefresh()
            }
        }
    }

    private var libraryContentWithProfileObservers: some View {
        libraryNavigationStack
            .onChange(of: settings.activeProfileID) { _, _ in resetForProfileChange() }
            .onChange(of: sourceIdentity) { _, _ in
                if desktopScale != nil { facets = NuvioLibraryFacets() }
                // Identity includes the profile, provider and connected account.
                // Late callbacks write only to the old row references.
                horizontalOffsets = LibraryHorizontalOffsets()
                verticalOffsets = LibraryVerticalOffsets()
                if remote.identity != sourceIdentity { remote.release() }
                showingProviderLists = false
                visibleItems = []
                sortedSections = []
                loadedRemoteTaskID = nil
                refreshSections()
            }
            .onChange(of: wallOptions) { _, _ in refreshProjection(); resetGrid() }
            .onChange(of: source) { _, _ in resetForSourceChange() }
    }

    private var libraryContent: some View {
        libraryContentWithProfileObservers
            .onChange(of: tab) { _, _ in focusedPoster = nil }
            .onChange(of: expandedSection) { _, _ in focusedPoster = nil }
            .onChange(of: selectedCollectionID) { _, _ in focusedPoster = nil }
            .onChange(of: mountsBrowseContent || presenting) { _, retained in
                if !retained { releaseWall() }
            }
            .onChange(of: screenIsActive) { _, isActive in
                if !isActive {
                    focusedPoster = nil
                    lastPlayedItem = nil
                }
            }
            .onChange(of: resumePlayback.errorMessage) { _, message in
                guard screenIsActive, message != nil, let item = lastPlayedItem else { return }
                lastPlayedItem = nil
                path.append(LibraryPlayRequest(item: item))
            }
    }

    private func loadRemoteAndRefresh() async {
        let requested = remoteTaskID
        await remote.load(
            source: source,
            profileID: settings.activeProfileID,
            identity: sourceIdentity,
            connected: sourceConnected,
            reuseCached: loadedRemoteTaskID == requested
        )
        guard !Task.isCancelled, canRefreshLibrary, requested == remoteTaskID,
              remote.identity == sourceIdentity else { return }
        loadedRemoteTaskID = requested
        refreshSections()
    }

    private func releaseWall() {
        visibleItems = []
        sortedSections = []
        playbackIndex = LibraryPlaybackIndex()
        facets = NuvioLibraryFacets()
        hoveredCollectionID = nil
        wallReady = false
        if remote.loading || remote.error != nil { loadedRemoteTaskID = nil }
        remote.release()
    }

    private func resetForProfileChange() {
        showingProviderLists = false
        showingCollectionTransfer = false
        editingDefinition = nil
        showingNewCollection = false
        showingRename = false
        pendingDeleteID = nil
        pendingCollectionItem = nil
        renameCollectionID = nil
        collectionDescription = ""
        newCollectionTitle = ""
        renameTitle = ""
        showingSourceFilters = false
        loadedRemoteTaskID = nil
        visibleItems = []
        sortedSections = []
        playbackIndex = LibraryPlaybackIndex()
        wallReady = false
        initialFocusPending = true
        path = NavigationPath()
        expandedSection = nil
        selectedCollectionID = nil
        filters = LibraryFilters()
        selectedType = nil
        quickFilter = .all
        extraSort = nil
        removalTask?.cancel()
        removal = nil
        removingKeys = []
        hiddenRemovalKeys = []
        watchedOverrides = [:]
        lastPlayedItem = nil
        streamRequest = nil
        refreshSections()
        resetGrid()
    }

    private func resetForSourceChange() {
        expandedSection = nil
        filters.listID = nil
        tab = .saved
        selectedCollectionID = nil
        resetGrid()
    }

    // Resolve each editor's view types when its sheet is opened. Keep
    // the library and its repeating rows statically typed throughout.
    var body: some View {
        libraryContent
        .sheet(item: $editingDefinition) { collection in
            AnyView(CollectionDefinitionEditor(draft: collection, storageFile: CollectionStore.fileURL))
        }
        .sheet(isPresented: $showingCollectionTransfer) {
            AnyView(CollectionTransferSheet(storageFile: CollectionStore.fileURL))
        }
        .sheet(isPresented: $showingProviderLists) {
            AnyView(ProviderListManagementSheet(identity: sourceIdentity, profileID: settings.activeProfileID,
                                                candidates: providerListCandidates) { refreshID = UUID() })
        }
        .sheet(isPresented: $showingNewCollection) { AnyView(newCollectionSheet) }
        .sheet(isPresented: $showingTracking) {
            AnyView(TrackingSettingsView(onBack: { showingTracking = false }).frame(width: 680, height: 600))
        }
        .sheet(isPresented: $showingServers) { AnyView(MediaServersSettingsScreen(onBack: { showingServers = false })) }
        .popover(isPresented: $showingSourceFilters) { AnyView(sourceFilterPopover) }
        .sheet(item: $streamRequest) { request in AnyView(streamPicker(for: request)) }
        .alert("Delete collection?", isPresented: deleteCollectionPresented) {
            Button("Cancel", role: .cancel) { pendingDeleteID = nil }
            Button("Delete", role: .destructive) {
                if let pendingDeleteID { collections.delete(id: pendingDeleteID) }
                pendingDeleteID = nil
            }
        } message: { Text("Only this collection is removed. Saved titles and watch history are kept.") }
        .alert("Rename Collection", isPresented: $showingRename) {
            TextField("Title", text: $renameTitle)
            TextField("Description", text: $collectionDescription)
            Button("Save") {
                if let id = renameCollectionID {
                    collections.rename(id: id, title: renameTitle)
                    collections.describe(id: id, description: collectionDescription)
                }
                renameCollectionID = nil
            }
            Button("Cancel", role: .cancel) { renameCollectionID = nil }
        }
    }

    private var deleteCollectionPresented: Binding<Bool> {
        Binding(get: { pendingDeleteID != nil }, set: { if !$0 { pendingDeleteID = nil } })
    }

    private func streamPicker(for request: LibraryStreamRequest) -> some View {
        let video: Video? = request.entry.isEpisode
            ? Video(id: request.entry.id, season: request.entry.season, episode: request.entry.episode)
            : nil
        return StreamListView(item: request.item, video: video,
                              onClose: { streamRequest = nil }, initialStartFromBeginning: false)
    }

    // MARK: Header + source row

    private func desktopHeader(scale: CGFloat) -> some View {
        NuvioLibraryHeader(scale: scale, source: source, saved: tab == .saved, shelves: usingShelves,
            hasServers: !servers.connections.isEmpty,
            lists: {
                if source == .local { showLibraryTab(.collections) }
                else if source == .mdblist { showingProviderLists = true }
                else { showingSourceFilters = true }
            },
            layout: { showLibraryLayout(usingShelves ? .vertical : .horizontal) },
            calendar: source == .local ? { path.append(LibraryBrowseRoute.calendar) } : nil,
            downloads: { selectAppTab?(.downloads) },
            showSaved: {
                if source.isMediaServer { source = .local }
                if tab != .saved || expandedSection != nil { showLibraryTab(.saved) }
            },
            showCloud: { path.append(LibraryBrowseRoute.cloud) },
            showServers: {
                if let row = servers.connections.first { source = row.provider.librarySource }
                else { showingServers = true }
            })
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(tab.title).").jbs(30, .semibold).tracking(-0.6).foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                    .lineLimit(1).minimumScaleFactor(0.75)
                if wallReady && !remote.loading {
                    Text(titleCount).jbs(14).monospacedDigit().foregroundStyle(Theme.ink2)
                        .lineLimit(1)
                        .contentTransition(.numericText())
                }
                Spacer(minLength: 0)
                if cloudSettings.settings.cloudLibraryEnabled {
                    Droplet(icon: "cloud", size: 32, accessibilityTitle: "Cloud library") {
                        path.append(LibraryBrowseRoute.cloud)
                    }
                }
                if source == .local {
                    Droplet(icon: "calendar", size: 32, accessibilityTitle: "Release calendar") {
                        path.append(LibraryBrowseRoute.calendar)
                    }
                }
            }
            if width >= 840 {
                HStack(spacing: 8) {
                    quickFilters
                    Spacer(minLength: 12)
                    wallControls
                }
                .padding(.vertical, 4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        quickFilters
                        wallControls
                    }.padding(4)
                }
                .restoreHorizontalBrowseScroll(horizontalOffsets[.filters(tab)])
            }
        }
        .padding(.leading, horizontalPadding)
        .padding(.trailing, rightPadding)
    }

    private var titleCount: String {
        let count: Int
        switch tab {
        case .saved:
            if let expandedSection { count = visibleItems.lazy.filter { $0.type == expandedSection }.count }
            else { count = visibleItems.count }
        case .continueWatching: count = history.continueWatching.count
        case .watched: count = watchedPosterItems.count
        case .collections:
            if let selectedCollectionID { count = collections.collection(id: selectedCollectionID)?.items.count ?? 0 }
            else {
                let total = collections.collections.count
                return "\(total) \(total == 1 ? "collection" : "collections")"
            }
        }
        return "\(count) \(count == 1 ? "title" : "titles")"
    }

    private var quickFilters: some View {
        HStack(spacing: 6) {
            ForEach(LibraryQuickFilter.allCases) { filter in
                LibraryWallFilter(filter: filter, selected: tab == .saved && quickFilter == filter) {
                    selectQuickFilter(filter)
                }
                .onKeyPress(.downArrow) {
                    guard screenIsActive, let first = keyboardItems.first else { return .ignored }
                    focusedPoster = first.libraryPosterKey
                    return .handled
                }
            }
        }
    }

    @ViewBuilder private var wallControls: some View {
        if tab == .saved {
            let count = filters.count + (selectedType == nil ? 0 : 1)
            Droplet(icon: "line.3.horizontal.decrease", size: 32, isOn: count > 0,
                    accessibilityTitle: count == 0 ? "Search and filters" : "\(count) filters applied") {
                showingSourceFilters = true
            }
            sortControl
        }
        sourceControls
    }

    private var sortControl: some View {
        LibraryFilterChip(title: "Sort library", label: sortTitle) {
            Button("Recently added") { selectSort(.addedDesc) }
            Button("Recently watched") { extraSort = .recentlyWatched }
            Button("Title") { selectSort(.titleAsc) }
            Button("Year") { selectSort(.releasedDesc) }
            Button("Rating") { extraSort = .rating }
            Menu("More sort options") {
                ForEach(availableLibrarySortOptions(), id: \.self) { option in
                    Button(option.label) { selectSort(option) }
                }
            }
        }
    }

    func showLibraryTab(_ destination: LibraryTab) {
        // A second click returns to the tab's root. A round trip through
        // another tab preserves the open shelf or collection.
        if destination == tab {
            if destination == .saved { expandedSection = nil }
            if destination == .collections { selectedCollectionID = nil }
        }
        tab = destination
    }

    func presentNewCollection() {
        pendingCollectionItem = nil
        showingNewCollection = true
    }

    func showLibraryLayout(_ mode: LibraryLayoutMode) {
        display.setLayoutMode(mode)
        usingShelves = mode == .horizontal
        if usingShelves {
            quickFilter = .all
            tab = .saved
        }
    }

    var libraryLoadingGrid: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
            ForEach(0..<(wallLayout.count * 2), id: \.self) { _ in
                VStack(alignment: .leading, spacing: 9) {
                    if reduceMotion || !screenIsActive {
                        RoundedRectangle(cornerRadius: Radius.artwork).fill(Theme.surface)
                            .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    } else {
                        HomeShimmer(corner: Radius.artwork).aspectRatio(2.0 / 3.0, contentMode: .fit)
                    }
                    Capsule().fill(Theme.surface).frame(width: 100, height: 12)
                    Capsule().fill(Theme.surface).frame(width: 72, height: 10)
                }
            }
        }
        .padding(.leading, horizontalPadding)
        .padding(.trailing, rightPadding)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading \(source.rawValue) library")
    }

    private var sortTitle: String {
        if let extraSort { return extraSort.rawValue }
        if desktopScale != nil {
            if source == .local && display.sortOption == .default { return "Recently Added" }
            return display.sortOption.label
        }
        switch display.sortOption {
        case .default, .addedDesc: return "Recently added"
        case .titleAsc: return "Title"
        case .releasedDesc: return "Year"
        default: return display.sortOption.label
        }
    }

    private func selectSort(_ option: LibrarySortOption) {
        extraSort = nil
        if option == .shuffle {
            shuffleSeed &+= 1
        }
        display.setSortOption(option)
    }

    private func selectQuickFilter(_ filter: LibraryQuickFilter) {
        tab = .saved
        quickFilter = filter
        expandedSection = nil
        selectedCollectionID = nil
        usingShelves = false
        selectedType = nil
        filters.watched = nil
    }

    private func resetGrid() {
        focusedPoster = nil
        verticalOffsets.resetSaved()
        gridRevision = UUID()
    }

    private func titleIsWatched(_ item: LibraryItem) -> Bool {
        playbackIndex.isWatched(item)
    }

    private func projectItems(using index: LibraryPlaybackIndex) -> [LibraryItem] {
        var candidates = sourceItems
        if source == .local && quickFilter == .progress {
            var seen = Set(candidates.map(\.displayKey))
            for entry in index.resumable.values {
                let media = watchedTypeAliases("series").contains(entry.mediaType)
                    ? settings.home.seriesMetadata[entry.itemID] ?? entry.mediaItem : entry.mediaItem
                let item = media.toLibraryItem(savedAt: entry.updatedAt)
                if seen.insert(item.displayKey).inserted { candidates.append(item) }
            }
        } else if source == .local && quickFilter == .watched {
            var seen = Set(candidates.map(\.displayKey))
            for entry in watchedPosterItems {
                let item = entry.toLibraryItem(savedAt: index.latest[LibraryPlaybackIndex.key(entry.id, entry.type.rawValue)] ?? .distantPast)
                if seen.insert(item.displayKey).inserted { candidates.append(item) }
            }
        }
        let matches = index.filtered(candidates, quick: quickFilter, type: selectedType,
                                     filters: filters, hidden: hiddenRemovalKeys)
        let sorted = sortLibraryItems(matches, option: display.sortOption == .default ? .addedDesc : display.sortOption, shuffleSeed: shuffleSeed)
        guard let extraSort else { return sorted }
        return sorted.sorted { left, right in
            if extraSort == .rating {
                let leftRating = left.rating ?? -1, rightRating = right.rating ?? -1
                if leftRating != rightRating { return leftRating > rightRating }
            } else {
                let leftDate = index.latest[LibraryPlaybackIndex.key(left.id, left.type)] ?? .distantPast
                let rightDate = index.latest[LibraryPlaybackIndex.key(right.id, right.type)] ?? .distantPast
                if leftDate != rightDate { return leftDate > rightDate }
            }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    private var posterMenus: LibraryPosterMenus {
        LibraryPosterMenus(saved: desktopScale == nil ? Set(store.items.lazy.map(BrowseTitleKey.init)) : facets.saved,
                           collections: collections.ordered)
    }

    /// Only build MediaItem values for the cells SwiftUI actually requests.
    /// The keyboard uses the same filtered indices as the rendered grid.
    private func posterGrid<Row: LibraryPosterRow>(_ items: [Row]) -> some View {
        let rows = hiddenRemovalKeys.isEmpty ? items : items.filter { !hiddenRemovalKeys.contains($0.libraryPosterKey) }
        let layout = wallLayout
        let menus = posterMenus
        return LazyVGrid(columns: layout.columns, alignment: .leading, spacing: desktopScale.map { $0 * 12 } ?? 18) {
            ForEach(rows.enumerated(), id: \.element.libraryPosterKey) { index, row in
                posterCard(row.posterMedia, width: layout.cardWidth, menus: menus) { direction in
                    if let next = layout.destination(from: index, direction: direction, total: rows.count) {
                        focusedPoster = rows[next].libraryPosterKey
                    }
                }
                    .onAppear {
                        guard screenIsActive, initialFocusPending, path.isEmpty, tab == .saved,
                              index == 0 else { return }
                        initialFocusPending = false
                        focusedPoster = row.libraryPosterKey
                    }
            }
        }
        .padding(.leading, horizontalPadding)
        .padding(.trailing, rightPadding)
    }

    @ViewBuilder private var libraryEmptyState: some View {
        if source == .local, store.items.allSatisfy({ hiddenRemovalKeys.contains($0.displayKey) }),
           quickFilter == .all, filters.count == 0, selectedType == nil {
            LibraryWallEmpty(layout: wallLayout, onSearch: {
                if let selectAppTab {
                    selectAppTab(.search)
                    SearchFocusState.shared.request()
                } else { path.append(LibraryBrowseRoute.search) }
            }, onHome: {
                if let selectAppTab { selectAppTab(.home) } else { path.append(LibraryBrowseRoute.home) }
            })
            .padding(.horizontal, horizontalPadding)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                if source != .local, sourceItems.isEmpty {
                    SectionTitle("No titles from \(source.rawValue).")
                    PillButton(title: "Refresh", icon: "arrow.clockwise", action: refreshSource)
                } else {
                    SectionTitle(quickFilter == .progress ? "No titles in progress." : "No matching titles.")
                    PillButton(title: "Reset filters", icon: "arrow.counterclockwise") {
                        filters = LibraryFilters()
                        selectQuickFilter(.all)
                    }
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 24)
        }
    }

    private var keyboardItems: [MediaItem] {
        if tab == .collections, let id = selectedCollectionID, let collection = collections.collection(id: id) {
            return collection.items.map(\.mediaItem)
        }
        if tab == .saved, let expandedSection {
            return visibleItems.filter { $0.type == expandedSection }.map(\.mediaItem)
        }
        if tab == .watched { return watchedPosterItems }
        if usingShelves && tab == .saved { return sortedSections.flatMap { $0.items.prefix(Self.previewLimit).map(\.mediaItem) } }
        return visibleItems.map(\.mediaItem)
    }

    private func moveFocus(from item: MediaItem, direction: MoveCommandDirection) {
        let items = keyboardItems.filter { !hiddenRemovalKeys.contains($0.libraryPosterKey) }
        guard let index = items.firstIndex(where: { $0.libraryPosterKey == item.libraryPosterKey }) else { return }
        let layout = usingShelves && expandedSection == nil && tab == .saved ? LibraryWallLayout(width: 1) : wallLayout
        if let next = layout.destination(from: index, direction: direction, total: items.count) {
            focusedPoster = items[next].libraryPosterKey
        }
    }

    private func play(_ item: MediaItem) {
        lastPlayedItem = item
        if let entry = playbackIndex.resume(item) {
            resumePlayback.play(entry, startOver: false, item: item) {
                streamRequest = LibraryStreamRequest(item: item, entry: entry)
            }
        } else {
            path.append(LibraryPlayRequest(item: item))
        }
    }

    private func toggleWatched(_ item: MediaItem) {
        let nowWatched = !titleIsWatched(item.toLibraryItem())
        var posterEntry = history.entries.first {
            $0.itemID == item.id && !$0.isEpisode && watchedTypeAliases(item.type.rawValue).contains($0.mediaType)
        } ?? WatchHistoryEntry(id: WatchHistory.key(itemID: item.id, season: nil, episode: nil),
                               itemID: item.id, mediaType: item.type.rawValue, title: item.name, poster: item.poster)
        posterEntry.watched = nowWatched
        posterEntry.updatedAt = Date()
        watchedOverrides[item.libraryPosterKey] = nowWatched
        history.mergeRemote([posterEntry], overwriteProgress: true)
    }

    private func toggleLibrary(_ item: MediaItem) {
        guard let saved = store.item(id: item.id, type: item.type.rawValue) else {
            store.save(item)
            return
        }
        commitRemoval()
        let pending = LibraryRemoval(item: saved, profileID: settings.activeProfileID)
        removal = pending
        withAnimation(Motion.animation(.easeOut(duration: 0.16), reduceMotion: reduceMotion)) {
            _ = removingKeys.insert(saved.displayKey)
        }
        removalTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(160))
                guard removal?.id == pending.id, settings.activeProfileID == pending.profileID else { return }
                withAnimation(Motion.animation(.easeOut(duration: 0.2), reduceMotion: reduceMotion)) {
                    _ = hiddenRemovalKeys.insert(saved.displayKey)
                }
                try await Task.sleep(for: .milliseconds(4840))
                guard removal?.id == pending.id, settings.activeProfileID == pending.profileID else { return }
                commitRemoval()
            } catch { }
        }
    }

    private func commitRemoval() {
        removalTask?.cancel()
        guard let pending = removal else { return }
        if settings.activeProfileID == pending.profileID {
            store.remove(id: pending.item.id, type: pending.item.type)
        }
        removingKeys.remove(pending.item.displayKey)
        hiddenRemovalKeys.remove(pending.item.displayKey)
        removal = nil
    }

    private func undoRemoval() {
        removalTask?.cancel()
        guard let pending = removal else { return }
        withAnimation(Motion.animation(.easeOut(duration: 0.2), reduceMotion: reduceMotion)) {
            hiddenRemovalKeys.remove(pending.item.displayKey)
            removingKeys.remove(pending.item.displayKey)
            removal = nil
        }
    }

    @ViewBuilder private var removalNotice: some View {
        if let removal {
            HStack(spacing: 10) {
                Text("Removed ·").font(FFont.body).foregroundStyle(Theme.ink2)
                PillButton(title: "Undo", height: 32, accessibilityTitle: "Undo removal of \(removal.item.name)", action: undoRemoval)
            }
            .padding(8)
            .padding(.leading, 8)
            .fGlass(Capsule())
            .padding(.bottom, 24)
            .transition(.opacity)
        }
    }

    // MARK: Content dispatch

    @ViewBuilder
    private var content: some View {
        if source != .local {
            remoteContent
        } else {
            switch tab {
            case .saved:
                if let section = expandedSection {
                    sectionGrid(section)
                } else {
                    savedContent
                }
            case .continueWatching:
                continueWatchingContent
            case .watched:
                watchedContent
            case .collections:
                collectionsContent
            }
        }
    }

    // MARK: Saved content

    static let previewLimit = 18

    private func refreshSections() {
        guard canRefreshLibrary else { return }
        let remoteMarks = source != .local && remote.identity == sourceIdentity ? remote.snapshot?.watchedKeys : nil
        let index = LibraryPlaybackIndex(entries: history.entries, watched: watched.items,
                                         overrides: watchedOverrides, remoteWatched: remoteMarks ?? [],
                                         preferences: settings.home)
        playbackIndex = index
        refreshProjection()
    }

    private func refreshProjection() {
        guard canRefreshLibrary else { return }
        let projected = projectItems(using: playbackIndex)
        visibleItems = projected
        wallReady = true
        if usingShelves {
            sortedSections = Dictionary(grouping: projected, by: \.type).map { type, items in
                LibrarySection(type: type, displayTitle: libraryDisplayTitle(type), items: items)
            }.sorted { $0.displayTitle < $1.displayTitle }
            if source == .local || (remote.identity == sourceIdentity && !remote.loading) {
                horizontalOffsets.retainShelves(sortedSections)
            }
        } else {
            sortedSections = []
        }
    }

    @ViewBuilder
    var savedContent: some View {
        let matches = visibleItems
        if !wallReady {
            libraryLoadingGrid
        } else if matches.isEmpty {
            libraryEmptyState
        } else if usingShelves {
            horizontalShelves
        } else {
            posterGrid(matches)
        }
    }

    private var horizontalShelves: some View {
        let menus = posterMenus
        return VStack(alignment: .leading, spacing: 26) {
            ForEach(sortedSections) { section in
                let items = hiddenRemovalKeys.isEmpty ? section.items : section.items.filter { !hiddenRemovalKeys.contains($0.displayKey) }
                if !items.isEmpty {
                    shelf(LibrarySection(type: section.type, displayTitle: section.displayTitle, items: items), menus: menus)
                }
            }
        }
    }

    private func shelf(_ section: LibrarySection, menus: LibraryPosterMenus) -> some View {
        let preview = Array(section.items.prefix(Self.previewLimit))
        let metrics = NuvioPosterMetrics(style: settings.posters, scale: desktopScale)
        let posterWidth = desktopScale == nil ? min(176, max(128, settings.posters.width)) : metrics.size.width
        return VStack(alignment: .leading, spacing: desktopScale.map { 10 * $0 } ?? 10) {
            Group {
                if let desktopScale {
                    NuvioShelfHeader(title: section.displayTitle, scale: desktopScale,
                                     onSeeAll: section.items.count > Self.previewLimit ? { expandedSection = section.type } : nil)
                } else {
                    HStack(spacing: 8) {
                        SectionTitle(section.displayTitle)
                        Spacer(minLength: 8)
                        if section.items.count > Self.previewLimit {
                            PillButton(title: "View all", icon: "chevron.right", height: 32) { expandedSection = section.type }
                        }
                    }
                }
            }
            .padding(.horizontal, horizontalPadding)

            if let desktopScale {
                HomeHorizontalRow(id: "library/" + section.id,
                                  itemIDs: preview.map { "\($0.type):\($0.id)" },
                                  sectionPadding: horizontalPadding, spacing: metrics.spacing,
                                  trailingPadding: horizontalPadding, desktopOverdraw: 12 * desktopScale) { _ in
                    ForEach(preview) { item in
                        posterCard(item.mediaItem, width: posterWidth, menus: menus) {
                            moveFocus(from: item.mediaItem, direction: $0)
                        }
                        .id("\(item.type):\(item.id)")
                    }
                }
                .environment(\.horizontalBrowseMemory, horizontalOffsets[.shelf(section.id)])
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(preview) { item in
                            posterCard(item.mediaItem, width: posterWidth, menus: menus) {
                                moveFocus(from: item.mediaItem, direction: $0)
                            }
                        }
                    }
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, 6)
                }
                .restoreHorizontalBrowseScroll(horizontalOffsets[.shelf(section.id)])
            }
        }
    }

    func sectionGrid(_ sectionType: String) -> some View {
        let items = visibleItems.filter { $0.type == sectionType }
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Droplet(icon: "chevron.backward", size: 32, accessibilityTitle: "Back to library") { expandedSection = nil }
                SectionTitle(libraryDisplayTitle(sectionType))
            }
            .padding(.horizontal, horizontalPadding)

            posterGrid(items)
        }
    }

    private func posterCard(_ item: MediaItem, width cardWidth: CGFloat, menus: LibraryPosterMenus,
                            onMove: @escaping (MoveCommandDirection) -> Void) -> some View {
        let saved = (desktopScale != nil && source == .local && tab == .saved && quickFilter == .all)
            || menus.saved.contains(BrowseTitleKey(item))
        let metadata = item.type == .series || item.type == .tv ? settings.home.seriesMetadata[item.id] : nil
        return LibraryPosterCard(
            item: item,
            width: cardWidth,
            posterSurface: tab == .collections && selectedCollectionID != nil ? .collections : .library,
            isWatched: titleIsWatched(item.toLibraryItem()),
            isSaved: saved,
            status: playbackIndex.caption(for: item, metadata: metadata, saved: saved),
            collections: menus.collections,
            posters: settings.posters,
            profile: settings.activeProfileID,
            focus: $focusedPoster,
            onOpen: { open(item) },
            onPlay: { play(item) },
            onMove: onMove,
            onToggleLibrary: { toggleLibrary(item) },
            onToggleWatched: { toggleWatched(item) },
            onToggleCollection: { collectionID in
                _ = collections.toggle(item, in: collectionID)
            },
            onCreateCollection: {
                pendingCollectionItem = item
                showingNewCollection = true
            }
        )
        .id(item.libraryPosterKey)
        .opacity(removingKeys.contains(item.libraryPosterKey) ? 0 : 1)
        .scaleEffect(removingKeys.contains(item.libraryPosterKey) && !reduceMotion ? 0.96 : 1)
        .transition(.opacity)
    }

    // MARK: Open + Next Up registration

    private func open(_ item: MediaItem) {
        if item.type == .series || item.type == .tv {
            Task { await registerSeriesEpisodes(item) }
        }
        path.append(item)
    }

    /// Fetches the series meta so `WatchHistory` can resolve the next episode
    /// for the Continue Watching "Next Up" card.
    private func registerSeriesEpisodes(_ item: MediaItem) async {
        let candidates = DetailAddonCapability.candidates(
            settings: Settings.shared,
            resource: "meta",
            type: item.type.rawValue,
            id: item.id
        )
        for addon in candidates {
            guard let client = addon.makeClient() else { continue }
            if let response = try? await client.meta(type: item.type.rawValue, id: item.id),
               let meta = response.meta {
                history.registerSeries(meta)
                return
            }
        }
    }

    private func emptyState(symbol: String, title: String, message: String) -> some View {
        VStack(spacing: 16) {
            GhostPile(kind: symbol == "play.circle" ? .wide : .posters)
            SectionTitle(title)
            Text(message).font(FFont.body).foregroundStyle(Theme.ink2).multilineTextAlignment(.center)
            if tab == .collections && selectedCollectionID == nil {
                PillButton(title: "New collection", icon: "plus", action: presentNewCollection)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320)
        .padding(.horizontal, horizontalPadding)
    }

    // MARK: Continue Watching

    @ViewBuilder
    private var continueWatchingContent: some View {
        let entries = history.continueWatching
        if entries.isEmpty {
            emptyState(
                symbol: "play.circle",
                title: "Nothing in progress",
                message: "Start a title and it will appear here."
            )
        } else {
            HomeContinueWatchingSection(
                entries: entries,
                sectionPadding: horizontalPadding,
                onOpenDetails: open
            )
            .environment(\.horizontalBrowseMemory, horizontalOffsets[.continueWatching])
            .task(id: entries.map(\.id).joined(separator: ",")) {
                ContinueWatchingMetadata.shared.enrich(entries)
            }
        }
    }

    // MARK: Watched

    private var watchedPosterItems: [MediaItem] {
        var seen = Set<String>()
        var result: [MediaItem] = []
        let saved = Dictionary(store.items.lazy.map { (BrowseTitleKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        for item in watched.items.sorted(by: { $0.markedAt > $1.markedAt }) {
            let key = "\(item.type):\(item.itemID)"
            if seen.contains(key) { continue }
            seen.insert(key)
            result.append(saved[BrowseTitleKey(id: item.itemID, type: item.type)]?.mediaItem ?? item.mediaItem)
        }
        for entry in history.entries where entry.isEffectivelyCompleted || watchedOverrides["\(entry.mediaType):\(entry.itemID)"] == true {
            let key = "\(entry.mediaType):\(entry.itemID)"
            if seen.insert(key).inserted {
                result.append(saved[BrowseTitleKey(id: entry.itemID, type: entry.mediaType)]?.mediaItem ?? entry.mediaItem)
            }
        }
        return result.filter { watchedOverrides[$0.libraryPosterKey] != false }
    }

    @ViewBuilder
    private var watchedContent: some View {
        let items = watchedPosterItems
        if items.isEmpty {
            emptyState(
                symbol: "checkmark.circle",
                title: "No watched titles",
                message: "Mark a title watched and it will show up here."
            )
        } else {
            VStack(alignment: .leading, spacing: 26) {
                WatchActivityGrid(dates: history.entries.filter { $0.positionSeconds > 0 || $0.isEffectivelyCompleted }
                                                        .map(\.updatedAt))
                    .padding(.horizontal, horizontalPadding)
                posterGrid(items)
            }
        }
    }

    // MARK: Collections

    @ViewBuilder
    private var collectionsContent: some View {
        if let id = selectedCollectionID, let collection = collections.collection(id: id) {
            collectionDetail(collection)
        } else if collections.collections.isEmpty {
            emptyState(
                symbol: "rectangle.stack.badge.plus",
                title: "No collections yet",
                message: "Create a collection for saved titles and folders of live catalog sources."
            )
        } else {
            collectionList
        }
    }

    private var collectionList: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 260, maximum: 360), spacing: 18)],
            alignment: .leading,
            spacing: 18
        ) {
            ForEach(collections.ordered) { collection in
                collectionTile(collection)
            }
        }
        .padding(.horizontal, horizontalPadding)
    }

    private func collectionTile(_ collection: UserCollection) -> some View {
        Button { selectedCollectionID = collection.id } label: {
            VStack(alignment: .leading, spacing: 12) {
                collectionArtwork(collection)
                HStack(spacing: 8) {
                    if collection.pinToTop {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(collection.title)
                            .jbs(15, .semibold)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text("\(collection.items.count) saved · \(collection.folders.count) folders")
                            .jbs(12, .regular)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoveredCollectionID = collection.id }
            else if hoveredCollectionID == collection.id { hoveredCollectionID = nil }
        }
        .contextMenu {
            Button("Edit folders and sources…", systemImage: "folder") { editingDefinition = collection }
            Button("Move up") { collections.move(id: collection.id, by: -1) }
            Button("Move down") { collections.move(id: collection.id, by: 1) }
            Button {
                renameCollectionID = collection.id
                renameTitle = collection.title
                collectionDescription = collection.description ?? ""
                showingRename = true
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Button {
                collections.setPinned(!collection.pinToTop, id: collection.id)
            } label: {
                Label(collection.pinToTop ? "Unpin" : "Pin to top", systemImage: "pin")
            }
            Button(role: .destructive) {
                pendingDeleteID = collection.id
            } label: {
                Label("Delete Collection", systemImage: "trash")
            }
        }
    }

    private func collectionDetail(_ collection: UserCollection) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Back to collections") { selectedCollectionID = nil }
                SectionTitle(collection.title)
                Spacer()
                Text("\(collection.items.count) saved · \(collection.folders.count) folders")
                    .jbs(13, .regular).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, horizontalPadding)

            Text("Private · stored on this Mac only").font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, horizontalPadding)
            if let description = collection.description, !description.isEmpty {
                Text(description).padding(.horizontal, horizontalPadding)
            }
            HStack {
                PillButton(title: "Edit folders and sources", icon: "folder", height: 32) { editingDefinition = collection }
            }.padding(.horizontal, horizontalPadding)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 158, maximum: 220), spacing: 18)], alignment: .leading, spacing: 18) {
                ForEach(collection.folders) { folder in
                    NavigationLink(value: CollectionFolderRoute(folder: folder, viewMode: collection.viewMode, showAll: collection.showAllTab)) {
                        CollectionFolderTile(folder: folder)
                    }.buttonStyle(.plain)
                }
            }.padding(.horizontal, horizontalPadding)
            if collection.items.isEmpty && collection.folders.isEmpty {
                emptyState(
                    symbol: "rectangle.stack",
                    title: "This collection is empty",
                    message: "Use a poster's context menu to add titles."
                )
            } else {
                posterGrid(collection.items)
            }
        }
    }

    @ViewBuilder
    /// Rare UI's folder: three of the collection's posters tucked into a
    /// folder that fans them out on hover.
    private func collectionArtwork(_ collection: UserCollection) -> some View {
        PosterFolder(
            posters: collection.items.compactMap(\.poster).prefix(3).compactMap(URL.init(string:)),
            hovered: hoveredCollectionID == collection.id
        )
        .frame(height: 190)
        .frame(maxWidth: .infinity)
        .padding(.top, 14) // room for the posters lifting out of the folder
    }

    // MARK: New / rename collection sheets

    private var newCollectionSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitle("New collection.")
            if let item = pendingCollectionItem {
                Text("Adding “\(item.name)”").jbs(13, .regular).foregroundStyle(Theme.textSecondary)
            }
            TextField("Collection name", text: $newCollectionTitle)
                .textFieldStyle(.plain)
                .font(FFont.body)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .fGlass(Capsule(), interactive: true)
                .onSubmit {
                    if !newCollectionTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        createCollection()
                    }
                }
            TextField("Description", text: $collectionDescription)
                .textFieldStyle(.plain)
                .font(FFont.body)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .fGlass(Capsule(), interactive: true)
            Text("Local collections are private and are not published to a service.").font(FFont.caption).foregroundStyle(Theme.ink2)
            HStack {
                Spacer()
                PillButton(title: "Cancel", height: 32) {
                    showingNewCollection = false
                    newCollectionTitle = ""
                    pendingCollectionItem = nil
                    collectionDescription = ""
                }
                PillButton(title: "Create", icon: "plus", height: 32, isOn: true) { createCollection() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(newCollectionTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 380)
        .background(Theme.canvas)
    }

    private func createCollection() {
        let collection = collections.create(title: newCollectionTitle)
        collections.describe(id: collection.id, description: collectionDescription)
        if let item = pendingCollectionItem {
            collections.add(item, to: collection.id)
        }
        newCollectionTitle = ""
        collectionDescription = ""
        pendingCollectionItem = nil
        showingNewCollection = false
    }
}

extension MediaItem: LibraryPosterRow {
    fileprivate var libraryPosterKey: String { "\(type.rawValue):\(id)" }
    fileprivate var posterMedia: MediaItem { self }
}

struct CollectionFolderRoute: Hashable {
    let folder: CollectionFolderDefinition
    let viewMode: String
    let showAll: Bool
}
