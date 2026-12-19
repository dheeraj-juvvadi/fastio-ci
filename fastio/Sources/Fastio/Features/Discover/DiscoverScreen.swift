import SwiftUI

// MARK: - Discover tab
//
// The rail's "Search" destination. One 1:1 port of upstream `SearchScreen`:
// the same field hosts two modes — blank query shows the Discover browse
// (type/catalog/genre filters + paginated poster grid), a non-blank query
// shows the addon-scoped search result groups. Recent searches surface under
// the field while it is focused and empty.

struct DiscoverScreen: View {
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    /// The rail's Movies/Series tabs open Discover fixed to that catalog type.
    var initialType: String? = nil

    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var history = SearchHistoryStore.shared
    @ObservedObject private var focusRequest = SearchFocusState.shared
    @StateObject private var discover: DiscoverStore
    @StateObject private var searchStore = DiscoverSearchStore()

    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var lastFocusGeneration = 0
    @State private var keyboardSelection = SearchKeyboardSelection()
    @State private var path = NavigationPath()
    @State private var searchTask: Task<Void, Never>?
    @State private var lastRequested: String?
    @State private var width: CGFloat = 0
    @State private var nearEnd = false
    @State private var playItem: MediaItem?
    @State private var topHitFocusGeneration = 0

    init(onOpenDetails: ((MediaItem) -> Void)? = nil, initialType: String? = nil,
         store: DiscoverStore? = nil) {
        self.onOpenDetails = onOpenDetails
        self.initialType = initialType
        _discover = StateObject(wrappedValue: store ?? DiscoverStore())
    }

    private var trimmed: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var resultTargets: [MediaItem] {
        searchStore.displayItems
    }

    private var navigationCount: Int {
        if trimmed.isEmpty { return focused ? history.visible.count : 0 }
        return resultTargets.count
    }

    private var highlightedRecentQuery: String? {
        guard trimmed.isEmpty, focused,
              let index = keyboardSelection.resolvedIndex(count: history.visible.count) else { return nil }
        return history.visible[index]
    }

    private var highlightedResultID: String? {
        guard !trimmed.isEmpty,
              let index = keyboardSelection.resolvedIndex(count: resultTargets.count) else { return nil }
        let item = resultTargets[index]
        return "\(item.type.rawValue)/\(item.id)"
    }

    private var padding: CGFloat {
        24
    }

    private var trailingPadding: CGFloat {
        width + 76 < 1280 ? 32 : 48
    }


    @Environment(\.mountsBrowseContent) private var mountsBrowseContent
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.screenIsActive) private var active
    @State private var scrollMemory = BrowseScrollMemory()
    @State private var filterScroll = BrowseHorizontalScrollMemory()
    @State private var recentScroll = BrowseHorizontalScrollMemory()
    @State private var needsCatalog = true

    private var mayLoad: Bool { mountsBrowseContent && (tabVisible ?? true) }

    private var navigation: some View {
        NavigationStack(path: $path) {
            Group {
                // A live query owns its scope, selection and presented sheets.
                // The results pane retires its scroll content independently.
                if mountsBrowseContent || !trimmed.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            header
                            content.padding(.top, 18)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, trailingPadding - padding)
                        .padding(.bottom, 44)
                    }
                    .restoreBrowseScroll(scrollMemory)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                        if $0 > 0, width != $0 { width = $0 }
                    }
                    // The next page is asked for by scrolling towards it. A marker view
                    // under the grid "appears" after every page, so the whole catalog
                    // (4,164 titles) loaded itself and re-diffed the grid each time.
                    .onScrollGeometryChange(for: Bool.self) { geometry in
                        geometry.contentSize.height > 0 &&
                            geometry.contentOffset.y + geometry.containerSize.height > geometry.contentSize.height - 900
                    } action: { _, near in
                        nearEnd = near
                        if near, mayLoad, trimmed.isEmpty { discover.loadMore() }
                    }
                    .task(id: mayLoad && trimmed.isEmpty && !discover.isLoading) {
                        // A short page can leave the end still in view once laid out.
                        guard mayLoad, trimmed.isEmpty, !discover.isLoading else { return }
                        try? await Task.sleep(for: .milliseconds(250))
                        if !Task.isCancelled, nearEnd, trimmed.isEmpty { discover.loadMore() }
                    }
                    .background(Theme.canvas)
                    .artContext(false)
                    .background {
                        Button("Play top hit") { playItem = resultTargets.first }
                            .keyboardShortcut(.return, modifiers: .command)
                            .frame(width: 0, height: 0).opacity(0)
                            .disabled(!active || trimmed.isEmpty || resultTargets.isEmpty)
                            .accessibilityHidden(true)
                    }
                }
            }
            .navigationDestination(for: DiscoverGridTarget.self) { target in
                DiscoverCatalogGridScreen(target: target, store: searchStore, onOpenDetails: open)
            }
            .navigationDestination(for: MediaItem.self) { DetailScreen(item: $0) }
            .sheet(item: $playItem) { item in
                DetailSheetPage { NavigationStack { DetailScreen(item: item, autoPlay: true) } }
            }
        }
    }

    var body: some View {
        BrowseScrollHost(mounted: mountsBrowseContent, path: path, presenting: playItem != nil || !trimmed.isEmpty) {
            navigation
        }
        .environment(\.pushTitle, PushTitleAction { path.append($0) })
        .onReceive(AppNavigator.shared.$requestedQuery) { requested in
            guard let requested, initialType == nil else { return }
            AppNavigator.shared.requestedQuery = nil
            query = requested
        }
        .onChange(of: mayLoad, initial: true) { _, visible in
            guard visible else { searchTask?.cancel(); return }
            if needsCatalog {
                discover.refresh(addons: settings.addons, initialType: initialType)
                needsCatalog = false
            }
            if trimmed.count >= 2, lastRequested != trimmed { scheduleSearch() }
        }
        .onChange(of: active, initial: true) { _, _ in applyFocusRequest() }
        .onChange(of: focusRequest.generation) { _, _ in applyFocusRequest() }
        .onChange(of: settings.addons) { _, _ in
            if mayLoad {
                discover.refresh(addons: settings.addons, initialType: initialType)
            } else {
                needsCatalog = true
            }
            if !trimmed.isEmpty { scheduleSearch() }
        }
        .onChange(of: settings.activeProfileID) { _, _ in scrollMemory.reset() }
        .onChange(of: query) { _, _ in
            scrollMemory.reset()
            keyboardSelection.clear()
            scheduleSearch()
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { keyboardSelection.clear() }
            else if active && mayLoad && !SnapshotHarness.isActive {
                TitleIndexWarmer.shared.warmConnections(settings.addons)
            }
        }
        .onChange(of: searchStore.isLoading) { _, _ in recordIfSettled() }
        .onDisappear { searchTask?.cancel() }
        .onExitCommand { if !query.isEmpty { query = "" } else { focused = false } }
    }

    // MARK: Header + field

    private var header: some View {
        HStack(alignment: .center, spacing: 24) {
            if let initialType, trimmed.isEmpty {
                Text(discoverTypeLabel(discover.selectedType ?? initialType))
                    .jbs(34, .bold).tracking(-0.8).foregroundStyle(Theme.ink)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            SearchFieldView(
                query: $query,
                isFocused: $focused,
                onSubmit: submit,
                onMoveUp: { moveSelection(-1) },
                onMoveDown: {
                    let moved = moveSelection(1)
                    if moved && !trimmed.isEmpty {
                        topHitFocusGeneration &+= 1
                        focused = false
                    }
                    return moved
                },
                selectAllGeneration: initialType == nil ? focusRequest.generation : 0
            )
            // Browsing pages keep search to hand; the search page is made of it.
            .frame(maxWidth: initialType != nil && trimmed.isEmpty ? 340 : .infinity, alignment: .leading)
        }
        .padding(.horizontal, padding)
        .padding(.top, 44)
        .padding(.bottom, 8)
        .fMotion(Motion.sheet, value: trimmed.isEmpty)
    }

    // MARK: Mode content

    @ViewBuilder
    private var content: some View {
        if trimmed.isEmpty {
            VStack(alignment: .leading, spacing: 22) {
                if !history.visible.isEmpty || history.canUndoClear {
                    SearchRecentSearchesView(
                        recents: history.visible,
                        highlightedQuery: highlightedRecentQuery,
                        onSelect: { query = $0; submit() },
                        onRemove: { history.remove($0) },
                        horizontalPadding: padding,
                        scrollMemory: recentScroll
                    )
                }
                discoverBrowse
            }
        } else {
            SearchResultsView(
                store: searchStore,
                highlightedID: highlightedResultID,
                onSeeAll: { path.append(searchStore.gridTarget(for: $0)) },
                onOpenDetails: open,
                onRetry: { searchStore.search(query: trimmed, addons: settings.addons) },
                horizontalPadding: padding,
                query: trimmed,
                topHitFocusGeneration: topHitFocusGeneration,
                onFocusField: { focused = true }
            )
        }
    }

    // MARK: Discover browse

    private var discoverBrowse: some View {
        VStack(alignment: .leading, spacing: 18) {
            if initialType != nil, let lead = discover.items.first(where: { $0.background != nil }) {
                DiscoverLead(item: lead, width: width - padding - trailingPadding, onOpen: { open(lead) },
                             onPlay: { playItem = lead })
                    .padding(.horizontal, padding)
                    .id(lead.id)
                    .transition(.opacity)
            }
            filterRow
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                SectionTitle(discover.selectedCatalog?.catalogName ?? "Discover")
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let context = catalogContext {
                    Text(context).font(FFont.body).foregroundStyle(Theme.ink2).lineLimit(1)
                }
                Spacer(minLength: 0)
                if !discover.items.isEmpty {
                    Text("\(discover.items.count) titles")
                        .font(FFont.body).foregroundStyle(Theme.ink2).monospacedDigit()
                        .fixedSize()
                }
            }
            .padding(.horizontal, padding)
            discoverGridContent
        }
    }

    private var filterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(discover.typeOptions, id: \.self) { type in
                    FilterPill(title: discoverTypeLabel(type), isOn: discover.selectedType == type) {
                        discover.selectType(type)
                    }
                }
                catalogChip
                genreChip
                if discover.selectedGenre != nil {
                    PillButton(title: "Clear filters", icon: "xmark", height: 32) { discover.selectGenre(nil) }
                }
                Droplet(icon: "arrow.clockwise", size: 32, accessibilityTitle: "Refresh catalog") {
                    discover.refresh(addons: settings.addons, force: true)
                }.help("Refresh catalog").disabled(discover.isLoading)
            }
            .padding(.vertical, 4)
        }
        .restoreHorizontalBrowseScroll(filterScroll)
        .padding(.horizontal, padding)
        .fMotion(Motion.snap, value: discover.selectedType)
    }

    private var catalogChip: some View {
        DiscoverChip(
            label: discover.selectedCatalog?.catalogName ?? DiscoverText.catalogLabel,
            selectedKey: discover.selectedCatalogKey,
            options: discover.catalogOptions.map { DiscoverChipOption(key: $0.key, label: $0.catalogName) },
            enabled: !discover.catalogOptions.isEmpty,
            onSelect: { discover.selectCatalog($0.key) }
        )
    }

    private var genreChip: some View {
        let options = genreOptions
        return DiscoverChip(
            label: discover.selectedGenre ?? DiscoverText.allGenres,
            selectedKey: discover.selectedGenre ?? "",
            options: options,
            enabled: options.count > 1 || discover.selectedCatalog?.genreRequired == true,
            isOn: discover.selectedGenre != nil,
            onSelect: { discover.selectGenre($0.key.isEmpty ? nil : $0.key) }
        )
    }

    private var genreOptions: [DiscoverChipOption] {
        var options: [DiscoverChipOption] = []
        if discover.selectedCatalog?.genreRequired != true {
            options.append(DiscoverChipOption(key: "", label: DiscoverText.allGenres))
        }
        options.append(contentsOf: discover.genreOptions.map { DiscoverChipOption(key: $0, label: $0) })
        return options
    }

    private var catalogContext: String? {
        guard let catalog = discover.selectedCatalog else { return nil }
        return "\(catalog.addonName) · \(discoverTypeLabel(catalog.type))"
    }

    @ViewBuilder
    private var discoverGridContent: some View {
        if discover.isLoading && discover.items.isEmpty {
            DiscoverSkeletonGrid().padding(.horizontal, padding)
        } else if discover.items.isEmpty {
            DiscoverEmptyCard(
                title: emptyTitle,
                message: emptyMessage,
                actionLabel: discover.emptyReason == .requestFailed ? DiscoverText.retry : nil,
                onAction: discover.emptyReason == .requestFailed
                    ? { discover.refresh(addons: settings.addons, force: true) }
                    : nil
            )
            .padding(.horizontal, padding)
        } else {
            VStack(spacing: 18) {
                DiscoverPosterGrid(items: discover.items, onOpenDetails: open)
                    .padding(.horizontal, padding)
                discoverFooter
            }
        }
    }

    @ViewBuilder
    private var discoverFooter: some View {
        if let error = discover.errorMessage {
            DiscoverEmptyCard(title: "Could not load more titles", message: error,
                              actionLabel: "Retry", onAction: { discover.retryPage() })
                .padding(.horizontal, padding)
        } else if discover.isLoading {
            FLoader(label: "Loading more titles")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
    }

    private var emptyTitle: String {
        switch discover.emptyReason ?? .noResults {
        case .noActiveAddons: return DiscoverText.noSourcesTitle
        case .noDiscoverCatalogs: return DiscoverText.discoverNoCatalogsTitle
        case .requestFailed: return DiscoverText.discoverFailedTitle
        case .noResults: return DiscoverText.discoverNoResultsTitle
        }
    }

    private var emptyMessage: String {
        switch discover.emptyReason ?? .noResults {
        case .noActiveAddons: return DiscoverText.noSourcesMessage
        case .noDiscoverCatalogs: return DiscoverText.discoverNoCatalogsMessage
        case .requestFailed: return discover.errorMessage ?? DiscoverText.discoverFailedMessage
        case .noResults: return DiscoverText.discoverNoResultsMessage
        }
    }

    // MARK: Search scheduling

    private func moveSelection(_ delta: Int) -> Bool {
        let count = navigationCount
        guard count > 0 else {
            keyboardSelection.clear()
            return false
        }
        keyboardSelection.move(by: delta, count: count)
        return true
    }

    private func activateSelection() -> Bool {
        guard trimmed.isEmpty else {
            let targets = resultTargets
            guard let index = keyboardSelection.resolvedIndex(count: targets.count) else { return false }
            keyboardSelection.clear()
            open(targets[index])
            return true
        }
        let recents = history.visible
        guard let index = keyboardSelection.resolvedIndex(count: recents.count) else { return false }
        let value = recents[index]
        keyboardSelection.clear()
        query = value
        submit()
        return true
    }

    private func applyFocusRequest() {
        guard initialType == nil, active, mayLoad, focusRequest.generation != lastFocusGeneration else { return }
        lastFocusGeneration = focusRequest.generation
        focused = true
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        lastRequested = nil
        guard mayLoad, trimmed.count >= 2 else {
            searchStore.clear()
            return
        }
        searchStore.preview(query: trimmed, addons: settings.addons)
        searchTask = Task {
            try? await Task.sleep(for: DiscoverSearchStore.typingPause)
            guard !Task.isCancelled else { return }
            lastRequested = trimmed
            searchStore.search(query: trimmed, addons: settings.addons)
        }
    }

    private func submit() {
        if activateSelection() { return }
        searchTask?.cancel()
        let value = trimmed
        guard !value.isEmpty else { return }
        lastRequested = value
        if !SnapshotHarness.isActive { history.record(value) }
        searchStore.search(query: value, addons: settings.addons)
    }

    private func recordIfSettled() {
        guard active, mayLoad, !SnapshotHarness.isActive, let lastRequested,
              lastRequested == trimmed,
              !searchStore.isLoading,
              !searchStore.sections.isEmpty else { return }
        history.record(lastRequested)
    }
}

extension DiscoverScreen {
    /// Search and Discover results open details here. The shell's handler wins;
    /// otherwise the item pushes onto this screen's own navigation path.
    fileprivate func open(_ item: MediaItem) {
        if let onOpenDetails { onOpenDetails(item) } else { path.append(item) }
    }
}

/// The first title of the chosen catalog, at the size of a poster on a wall. It
/// follows the filters, so it always belongs to the grid beneath it.
private struct DiscoverLead: View {
    let item: MediaItem
    let width: CGFloat
    let onOpen: () -> Void
    let onPlay: () -> Void
    @State private var hovering = false

    private var height: CGFloat { min(340, max(220, width * 0.27)) }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            CachedImage(url: item.background.flatMap(URL.init(string:)), contentMode: .fill,
                        targetSize: CGSize(width: max(1, width), height: height),
                        focus: UnitPoint(x: 0.5, y: 0.25),
                        placeholder: { HomeShimmer(corner: 18) }, failure: { Theme.raised })
                .frame(width: max(1, width), height: height)
            LinearGradient(stops: [.init(color: .black.opacity(0.72), location: 0), .init(color: .black.opacity(0.34), location: 0.4),
                                   .init(color: .clear, location: 0.7)], startPoint: .leading, endPoint: .trailing)
            VStack(alignment: .leading, spacing: 14) {
                TitleLogo(title: item.name, logo: item.logo, box: CGSize(width: 320, height: 84), titleSize: 34)
                HeroFacts(item: item)
                HStack(spacing: 10) {
                    PlayCapsule(title: "Play", accessibilityTitle: "Play \(item.name)", action: onPlay)
                    PillButton(title: "Details", icon: "info.circle", height: 48, action: onOpen)
                }
            }
            .padding(28)
        }
        .frame(width: max(1, width), height: height)
        .artCard(18, hovering: false)
        .onTapGesture(perform: onOpen)
        .artContext()
    }
}
