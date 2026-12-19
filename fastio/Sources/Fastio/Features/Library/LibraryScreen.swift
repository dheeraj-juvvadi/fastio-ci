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

struct LibraryWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct LibraryScreen: View {
    @ObservedObject var store = LibraryStore.shared
    @ObservedObject var display = LibraryDisplaySettings.shared
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject var watched = WatchedStore.shared
    @ObservedObject var collections = CollectionStore.shared
    @ObservedObject var settings = Settings.shared
    @ObservedObject private var cloudSettings = DebridStore.shared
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
    @Environment(\.selectAppTab) private var selectAppTab
    @FocusState private var focusedPoster: String?
    @State private var quickFilter = LibraryQuickFilter.all
    @State private var shuffleSeed = 0
    @State private var extraSort: LibraryExtraSort?
    @State private var usingShelves = false
    @State var showingSourceFilters = false
    @State var watchedOverrides: [String: Bool] = [:]
    @State private var streamRequest: LibraryStreamRequest?
    @State private var lastPlayedItem: MediaItem?
    @State private var removal: LibraryRemoval?
    @State private var removalTask: Task<Void, Never>?
    @State private var removingKeys = Set<String>()
    @State private var hiddenRemovalKeys = Set<String>()
    @State private var gridRevision = UUID()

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

    var horizontalPadding: CGFloat { 24 }

    private var rightPadding: CGFloat { width + 76 < 1280 ? 32 : 48 }
    private var gridWidth: CGFloat { max(128, width - horizontalPadding - rightPadding) }
    private var columnCount: Int { max(1, Int((gridWidth + 20) / 186)) }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: max(128, gridCardWidth - 0.5), maximum: 210), spacing: 20)]
    }

    private var remoteTaskID: String {
        "\(sourceIdentity)\(refreshID.uuidString)"
    }

    private var libraryScrollContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    header.id("library-top")
                    if let error = collections.persistenceError {
                        Text(error)
                            .foregroundStyle(Theme.ink2)
                            .padding(.horizontal, horizontalPadding)
                    }
                    content
                        .id(gridRevision)
                        .transition(.opacity)
                }
                .padding(.top, 56)
                .padding(.bottom, 48)
            }
            .onChange(of: gridRevision) { _, _ in proxy.scrollTo("library-top", anchor: .top) }
            .onChange(of: focusedPoster) { _, key in
                if let key {
                    if reduceMotion {
                        proxy.scrollTo(key, anchor: .center)
                    } else {
                        withAnimation(Motion.snap) {
                            proxy.scrollTo(key, anchor: .center)
                        }
                    }
                }
            }
        }
        .background(Theme.canvas)
        .environment(\.artContext, false)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: LibraryWidthKey.self, value: geo.size.width)
            }
        )
        .onPreferenceChange(LibraryWidthKey.self) { width = $0 }
        .navigationDestination(for: MediaItem.self) { DetailScreen(item: $0) }
        .navigationDestination(for: LibraryPlayRequest.self) { DetailScreen(item: $0.item, autoPlay: true) }
        .navigationDestination(for: LibraryBrowseRoute.self) { route in
            browseDestination(for: route)
        }
        .navigationDestination(for: CollectionFolderRoute.self) { route in
            CollectionFolderScreen(folder: route.folder, viewMode: route.viewMode, showAll: route.showAll)
        }
        .overlay(alignment: .bottom) { removalNotice }
    }

    @ViewBuilder
    private func browseDestination(for route: LibraryBrowseRoute) -> some View {
        switch route {
        case .home: HomeScreen()
        case .calendar: LibraryReleaseCalendar()
        case .cloud: DebridCloudScreen(isSheet: false)
        }
    }

    private var libraryNavigationStack: some View {
        NavigationStack(path: $path) {
            libraryScrollContent
        }
        .environment(\.pushTitle, PushTitleAction { path.append($0) })
        .task(id: remoteTaskID) {
            await loadRemoteAndRefresh()
        }
    }

    private var libraryContentWithProfileObservers: some View {
        libraryNavigationStack
            .onChange(of: settings.activeProfileID) { _, _ in resetForProfileChange() }
            .onChange(of: sourceIdentity) { _, _ in showingProviderLists = false }
            .onChange(of: filters) { _, _ in refreshSections(); resetGrid() }
            .onChange(of: selectedType) { _, _ in refreshSections(); resetGrid() }
            .onChange(of: quickFilter) { _, _ in resetGrid() }
            .onChange(of: source) { _, _ in resetForSourceChange() }
            .onChange(of: remote.snapshot?.items) { _, _ in refreshSections() }
            .onChange(of: watched.items) { _, _ in refreshSections() }
            .onChange(of: history.entries) { _, _ in refreshSections() }
            .onChange(of: store.items) { _, _ in refreshSections() }
    }

    private var libraryContent: some View {
        libraryContentWithProfileObservers
            .onChange(of: display.sortOption) { _, _ in refreshSections(); resetGrid() }
            .onChange(of: shuffleSeed) { _, _ in refreshSections(); resetGrid() }
            .onChange(of: extraSort) { _, _ in resetGrid() }
            .onChange(of: tab) { _, _ in resetGrid() }
            .onChange(of: expandedSection) { _, _ in resetGrid() }
            .onChange(of: selectedCollectionID) { _, _ in resetGrid() }
            .onChange(of: usingShelves) { _, _ in resetGrid() }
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
        await remote.load(
            source: source,
            profileID: settings.activeProfileID,
            identity: sourceIdentity,
            connected: sourceConnected
        )
        refreshSections()
    }

    private func resetForProfileChange() {
        showingProviderLists = false
        showingCollectionTransfer = false
        editingDefinition = nil
        showingNewCollection = false
        showingRename = false
        pendingDeleteID = nil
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

    var body: some View {
        libraryContent
        .sheet(item: $editingDefinition) { collection in
            CollectionDefinitionEditor(draft: collection, storageFile: CollectionStore.fileURL)
        }
        .sheet(isPresented: $showingCollectionTransfer) { CollectionTransferSheet(storageFile: CollectionStore.fileURL) }
        .sheet(isPresented: $showingProviderLists) {
            ProviderListManagementSheet(identity: sourceIdentity, profileID: settings.activeProfileID, candidates: providerListCandidates) { refreshID = UUID() }
        }
        .sheet(isPresented: $showingNewCollection) { newCollectionSheet }
        .sheet(isPresented: $showingTracking) { TrackingSettingsView(onBack: { showingTracking = false }).frame(width: 680, height: 600) }
        .sheet(isPresented: $showingServers) { MediaServersSettingsScreen(onBack: { showingServers = false }) }
        .popover(isPresented: $showingSourceFilters) { sourceFilterPopover }
        .sheet(item: $streamRequest) { request in
            streamPicker(for: request)
        }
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

    private var header: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text("Library").jbs(34, .bold).tracking(-0.8).foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Text("\(sourceItems.count) titles, \(inProgressCount) in progress")
                    .jbs(15).monospacedDigit().foregroundStyle(Theme.ink2)
                    .contentTransition(.numericText())
                Spacer(minLength: 0)
                if cloudSettings.settings.cloudLibraryEnabled {
                    PillButton(title: "Cloud library", icon: "cloud", height: 32) { path.append(LibraryBrowseRoute.cloud) }
                }
                if source == .local {
                    PillButton(title: "Release calendar", icon: "calendar", height: 32) { path.append(LibraryBrowseRoute.calendar) }
                }
            }
            // What to show on the left; how to show it on the right.
            HStack(spacing: 12) {
                TextTabs(items: LibraryQuickFilter.allCases.map { (Optional($0), $0.rawValue) },
                         selection: Binding(get: { tab == .saved ? quickFilter : nil },
                                            set: { if let filter = $0 { selectQuickFilter(filter) } }))
                Spacer(minLength: 12)
                sortControl
                sourceControls
            }
        }
        .padding(.leading, horizontalPadding)
        .padding(.trailing, rightPadding)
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
        tab = destination
        expandedSection = nil
        selectedCollectionID = nil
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
            ForEach(0..<16, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 9) {
                    if reduceMotion {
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
        withAnimation(Motion.animation(.easeOut(duration: 0.16), reduceMotion: reduceMotion)) {
            gridRevision = UUID()
        }
    }

    private var inProgressEntries: [WatchHistoryEntry] {
        history.continueWatching.filter { $0.progress > 0 && !$0.isEffectivelyCompleted }
    }

    private var inProgressCount: Int {
        if source == .local {
            return Set(inProgressEntries.filter { watchedOverrides["\($0.mediaType):\($0.itemID)"] != true }
                .map { "\($0.mediaType):\($0.itemID)" }).count
        }
        let entries = inProgressEntries
        return sourceItems.lazy.filter { resumeEntry(for: $0.mediaItem, among: entries) != nil }.count
    }

    private func resumeEntry(for item: MediaItem, among entries: [WatchHistoryEntry]? = nil) -> WatchHistoryEntry? {
        if watchedOverrides[item.libraryPosterKey] == true { return nil }
        let aliases = watchedTypeAliases(item.type.rawValue)
        return (entries ?? inProgressEntries).first { $0.itemID == item.id && aliases.contains($0.mediaType) }
    }

    private func titleIsWatched(_ item: LibraryItem) -> Bool {
        watchedOverrides[item.displayKey] ?? (watched.isPosterWatched(id: item.id, type: item.type)
            || (source != .local && remote.snapshot?.watchedKeys.contains(item.displayKey) == true)
        )
    }

    private var visibleItems: [LibraryItem] {
        var candidates = sourceItems
        let progressEntries = quickFilter == .progress ? inProgressEntries : []
        if source == .local && quickFilter == .progress {
            var seen = Set(candidates.map(\.displayKey))
            for entry in progressEntries {
                let item = (settings.home.seriesMetadata[entry.itemID] ?? entry.mediaItem).toLibraryItem(savedAt: entry.updatedAt)
                if seen.insert(item.displayKey).inserted { candidates.append(item) }
            }
        } else if source == .local && quickFilter == .watched {
            var seen = Set(candidates.map(\.displayKey))
            for entry in watchedPosterItems {
                let item = entry.toLibraryItem()
                if seen.insert(item.displayKey).inserted { candidates.append(item) }
            }
        }
        let matches = candidates.filter { item in
            guard !hiddenRemovalKeys.contains(item.displayKey),
                  (selectedType == nil || item.type == selectedType),
                  filters.includes(item, isWatched: titleIsWatched(item)) else { return false }
            switch quickFilter {
            case .all: return true
            case .movies: return watchedTypeAliases("movie").contains(item.type)
            case .series: return watchedTypeAliases("series").contains(item.type)
            case .progress: return resumeEntry(for: item.mediaItem, among: progressEntries) != nil
            case .watched: return titleIsWatched(item)
            }
        }
        let sorted = sortLibraryItems(matches, option: display.sortOption == .default ? .addedDesc : display.sortOption, shuffleSeed: shuffleSeed)
        guard let extraSort else { return sorted }
        let latestHistory = Dictionary(grouping: history.entries, by: \.itemID).mapValues {
            $0.map(\.updatedAt).max() ?? .distantPast
        }
        let latestWatched = Dictionary(grouping: watched.items, by: \.itemID).mapValues {
            $0.map(\.markedAt).max() ?? .distantPast
        }
        return sorted.sorted { left, right in
            if extraSort == .rating {
                let leftRating = left.rating ?? -1, rightRating = right.rating ?? -1
                if leftRating != rightRating { return leftRating > rightRating }
            } else {
                let leftDate = max(latestHistory[left.id] ?? .distantPast, latestWatched[left.id] ?? .distantPast)
                let rightDate = max(latestHistory[right.id] ?? .distantPast, latestWatched[right.id] ?? .distantPast)
                if leftDate != rightDate { return leftDate > rightDate }
            }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    private func posterGrid(_ items: [MediaItem]) -> some View {
        let progress = inProgressEntries
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 28) {
            ForEach(items.filter { !hiddenRemovalKeys.contains($0.libraryPosterKey) }, id: \.libraryPosterKey) { item in
                posterCard(item, width: gridCardWidth, progress: progress)
            }
        }
        .padding(.leading, horizontalPadding)
        .padding(.trailing, rightPadding)
    }

    private var libraryEmptyState: some View {
        VStack(spacing: 16) {
            GhostPile(kind: .posters)
            SectionTitle(quickFilter == .progress ? "No titles in progress." :
                         sourceItems.isEmpty && filters.count == 0 && quickFilter == .all ? "Nothing here yet." : "No matching titles.")
            if sourceItems.isEmpty && quickFilter == .all && filters.count == 0 {
                PillButton(title: "Browse Home", icon: "house") {
                    if let selectAppTab { selectAppTab(.home) } else { path.append(LibraryBrowseRoute.home) }
                }
            } else {
                PillButton(title: "Reset filters", icon: "arrow.counterclockwise") {
                    filters = LibraryFilters()
                    selectQuickFilter(.all)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320)
        .padding(.horizontal, horizontalPadding)
    }

    private var keyboardItems: [MediaItem] {
        if let id = selectedCollectionID, let collection = collections.collection(id: id) {
            return collection.items.map(\.mediaItem)
        }
        if let expandedSection {
            return sortLibraryItems(filteredItems.filter { $0.type == expandedSection }, option: display.sortOption, shuffleSeed: shuffleSeed).map(\.mediaItem)
        }
        if tab == .watched { return watchedPosterItems }
        if usingShelves { return sortedSections.flatMap { $0.items.prefix(Self.previewLimit).map(\.mediaItem) } }
        return visibleItems.map(\.mediaItem)
    }

    private func moveFocus(from item: MediaItem, direction: MoveCommandDirection) {
        let items = keyboardItems.filter { !hiddenRemovalKeys.contains($0.libraryPosterKey) }
        guard let index = items.firstIndex(where: { $0.libraryPosterKey == item.libraryPosterKey }) else { return }
        let distance = usingShelves ? 1 : columnCount
        let next: Int
        switch direction {
        case .left: next = index - 1
        case .right: next = index + 1
        case .up: next = index - distance
        case .down: next = index + distance
        @unknown default: return
        }
        if items.indices.contains(next) { focusedPoster = items[next].libraryPosterKey }
    }

    private func play(_ item: MediaItem) {
        lastPlayedItem = item
        if let entry = resumeEntry(for: item) {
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
        sortedSections = sortLibrarySections(sourceSections, option: display.sortOption, shuffleSeed: shuffleSeed)
            .filter { !$0.items.isEmpty }
    }

    @ViewBuilder
    var savedContent: some View {
        let matches = visibleItems
        if matches.isEmpty {
            libraryEmptyState
        } else if usingShelves {
            horizontalShelves
        } else {
            posterGrid(matches.map(\.mediaItem))
        }
    }

    private var horizontalShelves: some View {
        VStack(alignment: .leading, spacing: 26) {
            ForEach(sortedSections) { section in
                let items = section.items.filter { !hiddenRemovalKeys.contains($0.displayKey) }
                if !items.isEmpty {
                    shelf(LibrarySection(type: section.type, displayTitle: section.displayTitle, items: items))
                }
            }
        }
    }

    private func shelf(_ section: LibrarySection) -> some View {
        let preview = Array(section.items.prefix(Self.previewLimit))
        let progress = inProgressEntries
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SectionTitle(section.displayTitle)
                Spacer(minLength: 8)
                if section.items.count > Self.previewLimit {
                    PillButton(title: "View all", icon: "chevron.right", height: 32) { expandedSection = section.type }
                }
            }
            .padding(.horizontal, horizontalPadding)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(preview) { item in
                        posterCard(item.mediaItem, width: min(176, max(128, settings.posters.width)), progress: progress)
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, 6)
            }
        }
    }

    func sectionGrid(_ sectionType: String) -> some View {
        let items = sortLibraryItems(filteredItems.filter { $0.type == sectionType }, option: display.sortOption, shuffleSeed: shuffleSeed)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Back to library") { expandedSection = nil }
                SectionTitle(libraryDisplayTitle(sectionType))
            }
            .padding(.horizontal, horizontalPadding)

            posterGrid(items.map(\.mediaItem))
        }
    }

    private var gridCardWidth: CGFloat { min(210, (gridWidth - CGFloat(columnCount - 1) * 20) / CGFloat(columnCount)) }

    private func posterCard(_ item: MediaItem, width cardWidth: CGFloat, progress: [WatchHistoryEntry]) -> some View {
        LibraryPosterCard(
            item: item,
            width: cardWidth,
            posterSurface: selectedCollectionID == nil ? .library : .collections,
            isWatched: titleIsWatched(item.toLibraryItem()),
            isSaved: store.isSaved(id: item.id, type: item.type.rawValue),
            progress: resumeEntry(for: item, among: progress)?.progress,
            collections: collections.ordered,
            focus: $focusedPoster,
            onOpen: { open(item) },
            onPlay: { play(item) },
            onMove: { moveFocus(from: item, direction: $0) },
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
            .task(id: entries.map(\.id).joined(separator: ",")) {
                ContinueWatchingMetadata.shared.enrich(entries)
            }
        }
    }

    // MARK: Watched

    private var watchedPosterItems: [MediaItem] {
        var seen = Set<String>()
        var result: [MediaItem] = []
        for item in watched.items.sorted(by: { $0.markedAt > $1.markedAt }) {
            let key = "\(item.type):\(item.itemID)"
            if seen.contains(key) { continue }
            seen.insert(key)
            result.append(store.item(id: item.itemID, type: item.type)?.mediaItem ?? item.mediaItem)
        }
        for entry in history.entries where entry.isEffectivelyCompleted || watchedOverrides["\(entry.mediaType):\(entry.itemID)"] == true {
            let key = "\(entry.mediaType):\(entry.itemID)"
            if seen.insert(key).inserted {
                result.append(store.item(id: entry.itemID, type: entry.mediaType)?.mediaItem ?? entry.mediaItem)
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
                posterGrid(collection.items.map(\.mediaItem))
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

private extension MediaItem {
    var libraryPosterKey: String { "\(type.rawValue):\(id)" }
}

struct CollectionFolderRoute: Hashable {
    let folder: CollectionFolderDefinition
    let viewMode: String
    let showAll: Bool
}
