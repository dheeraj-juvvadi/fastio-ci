import FastioRecsBridge
import SwiftUI

// MARK: - Home tab
//
// Composes the ported Home surfaces: hero carousel, Continue Watching shelf and
// one poster row per installed/enabled movie|series catalog. Detail opens are
// routed through `onOpenDetails`; "See all" pushes `CatalogGridScreen` on this
// screen's own NavigationStack.

private struct ScreenWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct HomeSourceRequest: Hashable {
    let item: MediaItem
    let sources: DetailSourceRequest
}

private struct HomePlayRequest: Hashable {
    let item: MediaItem
}

struct HomeScreen: View {
    /// Detail navigation hook. AppShell wires this to its route/selection state;
    /// when nil the file still builds and the home content renders standalone.
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var snapshotRecommendations: RecsPage? = nil

    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var history = WatchHistory.shared
    @StateObject private var catalogHistory = CatalogGridHistory()
    @StateObject private var heroLoader = HomeHeroLoader()
    @ObservedObject private var collections = CollectionStore.shared
    @ObservedObject private var resumePlayback = ResumePlaybackCoordinator.shared
    @State private var showingResumeError = false
    @State private var collectionRequest: UserCollection?
    @State private var shuffleTarget: HomeShuffleTarget?
    @State private var viewportHeight: CGFloat = 900
    @State private var showingContinueWatching = false
    @FocusState private var focusedCard: String?
    @State private var rowItems: [String: [String]] = [:]

    @State private var path = NavigationPath()
    @State private var width: CGFloat = 0
    /// The hero's selected title, kept while switching Classic ↔ Gallery.
    @State private var heroSelection = HomeHeroSelection()
    @State private var forYouMemory = HomeForYouMemory()
    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Derived once per addon change instead of on every `body` pass (A6).
    @State private var sections: [HomeCatalogSection] = []

    private var padding: CGFloat { homeSectionHorizontalPadding(width) }
    private var mayPrepare: Bool { mounted && (tabVisible ?? screenIsActive) && path.isEmpty }
    private var resumeRequest: [WatchHistoryEntry]? {
        guard mayPrepare, settings.home.showContinueWatching, !SnapshotHarness.isActive else { return nil }
        return history.continueWatching
    }
    /// `nil` entries means the hero is still loading; an empty result hides it
    /// so Keep watching moves up under the window chrome.
    private var heroVisible: Bool {
        guard settings.home.showHero else { return false }
        guard let entries = heroLoader.entries else { return true }
        return !entries.isEmpty
    }
    private var heroSections: [HomeCatalogSection] { settings.home.ordered(sections, heroOnly: true) }
    private var heroKey: String {
        "\(settings.activeProfileID?.uuidString ?? "")/\(settings.home.showHero)/\(settings.home.hideUnreleased)/"
            + heroSections.map { String($0.requestIdentity.hashValue) }.joined(separator: ",")
            + "/" + sections.map { String($0.requestIdentity.hashValue) }.joined(separator: ",")
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if heroVisible {
                        if let entries = heroLoader.entries {
                            // Both styles take the same height, so switching
                            // never moves the shelves below.
                            ZStack {
                                if settings.home.heroStyle == .gallery {
                                    HomeHeroGallery(entries: entries, height: heroHeight, selection: heroSelection,
                                                    onOpenDetails: open, onPlay: playTitle)
                                        .transition(.opacity)
                                } else {
                                    HomeHeroSection(
                                        entries: entries,
                                        height: heroHeight,
                                        onOpenDetails: open,
                                        onPlay: playTitle,
                                        trailerAutoplay: settings.home.playsBannerTrailers,
                                        trailerRouteActive: path.isEmpty && collectionRequest == nil
                                            && shuffleTarget == nil && !showingContinueWatching && !showingResumeError,
                                        selection: heroSelection
                                    )
                                    .transition(.opacity)
                                }
                            }
                            .frame(height: heroHeight)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: settings.home.heroStyle)
                        } else {
                            HomeHeroSkeletonView(height: heroHeight)
                        }
                    }
                    content
                        .padding(.top, heroVisible ? 4 : 56)
                        .padding(.bottom, 48)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: ScreenWidthKey.self, value: geo.size.width)
                    }
                )
                .id("home-top")
            }
            .scrollClipDisabled()
            .artPage()
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { viewportHeight = geometry.size.height }
                        .onChange(of: geometry.size.height) { _, height in viewportHeight = height }
                }
            }
            .onChange(of: screenIsActive) { _, isActive in
                guard isActive, !settings.home.preservesHomeFocus else { return }
                proxy.scrollTo("home-top", anchor: .top)
            }
            .onChange(of: focusedCard) { previous, current in
                let previousRow = rowItems.first { $0.value.contains(previous ?? "") }?.key
                let currentRow = rowItems.first { $0.value.contains(current ?? "") }?.key
                // Calm: scroll only as far as needed to show the row. A row
                // that is already on screen does not move at all.
                if let currentRow, previousRow != currentRow {
                    withAnimation(reduceMotion ? nil : Motion.sheet) { proxy.scrollTo(currentRow) }
                }
            }
            .navigationDestination(for: HomeCatalogSection.self) { section in
                CatalogGridScreen(section: section, onOpenDetails: open, onPlay: playTitle,
                                  loader: catalogHistory.loader(for: section, profile: settings.activeProfileID))
            }
            .navigationDestination(for: MediaItem.self) { item in
                DetailScreen(item: item)
            }
            .navigationDestination(for: HomeSourceRequest.self) { request in
                DetailScreen(item: request.item, sources: request.sources)
            }
            .navigationDestination(for: HomePlayRequest.self) { request in
                DetailScreen(item: request.item, autoPlay: true)
            }
            }
        }
        .environment(\.pushTitle, PushTitleAction { path.append($0) })
        .onReceive(AppNavigator.shared.$requestedTitle) { request in
            guard let request else { return }
            AppNavigator.shared.requestedTitle = nil
            path.append(request.item)
        }
        .task {
            if sections.isEmpty { sections = HomeCatalogSection.sections(from: settings) }
        }
        .task(id: mayPrepare ? heroKey : nil) {
            if mayPrepare, settings.home.showHero {
                await heroLoader.load(sections: heroSections, fallback: sections, key: heroKey)
            }
        }
        .onChange(of: settings.addons) { _, _ in
            sections = HomeCatalogSection.sections(from: settings)
        }
        .onChange(of: resumeRequest, initial: true) { _, rows in
            ContinueWatchingPrefetcher.shared.prefetch(rows ?? [])
            guard let rows else { return }
            ContinueWatchingMetadata.shared.enrich(rows)
        }
        .onPreferenceChange(ScreenWidthKey.self) { width = $0 }
        .onChange(of: resumePlayback.errorMessage) { _, error in showingResumeError = error != nil }
        .alert("Could not resume", isPresented: $showingResumeError) {
            Button("OK", role: .cancel) {}
        } message: { Text(resumePlayback.errorMessage ?? "") }
        .sheet(item: $collectionRequest) { collection in
            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))]) {
                        ForEach(collection.items.filter { settings.home.permits($0.mediaItem) }) { item in
                            HomePosterCard(item: item.mediaItem, onOpenDetails: {
                                open($0); collectionRequest = nil
                            }, onPlay: {
                                playTitle($0); collectionRequest = nil
                            })
                        }
                    }.padding()
                }.environment(\.customPosterSurface, .collections).navigationTitle(collection.title)
                .toolbar { Button("Done") { collectionRequest = nil }.buttonStyle(.glass) }
            }.frame(minWidth: 600, minHeight: 400)
        }
        .sheet(item: $shuffleTarget) { HomeShuffleSheet(target: $0) }
        .sheet(isPresented: $showingContinueWatching) {
            NavigationStack {
                ScrollView {
                    HomeContinueWatchingSection(entries: history.continueWatching,
                                                sectionPadding: 24, onOpenDetails: { item in
                        showingContinueWatching = false
                        open(item)
                    }, onPlay: { entry, startOver in
                        showingContinueWatching = false
                        play(entry, startOver)
                    }, expanded: true)
                    .padding(.vertical, 24)
                }
                .background(Theme.canvas)
                .navigationTitle("Keep watching")
                .toolbar { Button("Done") { showingContinueWatching = false }.buttonStyle(.glass) }
            }
            .frame(minWidth: 800, minHeight: 420)
        }
    }

    /// Keep artwork prominent while leaving the first shelf visible.
    private var heroHeight: CGFloat { HeroMetrics.height(viewport: viewportHeight) }

    @ViewBuilder
    private var content: some View {
        let home = settings.home
        let shelfPlan = displayedShelves
        let rows = home.showContinueWatching ? history.continueWatching : []
        let separatesUpcoming = home.continueWatchingSort == .upcoming
        let mainEntries = separatesUpcoming ? rows.filter { $0.progress > 0 } : rows
        let upcomingEntries = separatesUpcoming ? upcomingEntries(in: rows, preferences: home) : []
        LazyVStack(alignment: .leading, spacing: 26) {
            if !mainEntries.isEmpty {
                HomeContinueWatchingSection(
                    entries: mainEntries,
                    sectionPadding: padding,
                    onSeeAll: { showingContinueWatching = true },
                    onOpenDetails: open,
                    onPlay: play, rowFocus: $focusedCard, rowID: "continue-watching"
                )
                .id("continue-watching")
            }
            if !upcomingEntries.isEmpty {
                HomeContinueWatchingSection(entries: upcomingEntries, sectionPadding: padding,
                                            onSeeAll: { showingContinueWatching = true },
                                            onOpenDetails: open, title: "Upcoming.", onPlay: play,
                                            rowFocus: $focusedCard, rowID: "upcoming")
                    .id("upcoming")
            }

            if path.isEmpty, collectionRequest == nil, shuffleTarget == nil,
               !showingContinueWatching {
                HomeForYouSlot(snapshotPage: snapshotRecommendations, memory: forYouMemory,
                               padding: padding, width: width, heroHeight: heroHeight,
                               focus: $focusedCard, open: open, play: playTitle, playEpisode: playFeaturedEpisode) {
                    if shelfPlan.ids.isEmpty { emptyState }
                }
            } else if shelfPlan.ids.isEmpty {
                emptyState
            }
            if !shelfPlan.ids.isEmpty {
                ForEach(shelfPlan.ids, id: \.self) { id in
                    if let section = shelfPlan.catalogs[id] {
                        HomeCatalogSectionView(section: section, sectionPadding: padding,
                                               isTop10: section.id == shelfPlan.top10,
                                               onSeeAll: { path.append($0) }, onOpenDetails: open,
                                               onShuffle: { shuffleTarget = HomeShuffleTarget(item: $0) },
                                               onPlay: playTitle, rowFocus: $focusedCard)
                            .id(id)
                    } else if let collection = shelfPlan.collections[id] {
                        HomeCatalogRowSection(title: collectionTitle(collection, shelfID: id),
                                              items: Array(collection.items.lazy.map(\.mediaItem).filter { home.permits($0) }.prefix(18)),
                                              sectionPadding: padding, onSeeAll: { collectionRequest = collection }, onOpenDetails: open,
                                              onShuffle: {
                                                  if let item = collection.items.map(\.mediaItem).filter({ settings.home.permits($0) }).randomElement() {
                                                      shuffleTarget = HomeShuffleTarget(item: item)
                                                  }
                                              }, onPlay: playTitle, rowFocus: $focusedCard, rowID: id)
                            .id(id)
                    }
                }
            }
        }
        .onPreferenceChange(HomeRowItemsKey.self) { if rowItems != $0 { rowItems = $0 } }
        .onKeyPress(.upArrow) { moveRow(-1) }
        .onKeyPress(.downArrow) { moveRow(1) }
    }

    private func moveRow(_ direction: Int) -> KeyPress.Result {
        let page = snapshotRecommendations ?? ForYouHost.shared.page
        let forYou = page?.rows.map { "for-you/" + $0.id } ?? []
        let order = ["continue-watching", "upcoming", HomeSpotlightLayout.rowID] + forYou + displayedShelves.ids
        let rows = order.compactMap { rowItems[$0] }.filter { !$0.isEmpty }
        guard let current = focusedCard,
              let rowIndex = rows.firstIndex(where: { $0.contains(current) }),
              let column = rows[rowIndex].firstIndex(of: current) else { return .ignored }
        let target = min(max(rowIndex + direction, 0), rows.count - 1)
        focusedCard = rows[target][min(column, rows[target].count - 1)]
        return .handled
    }

    private func playTitle(_ item: MediaItem) {
        if let onOpenDetails { onOpenDetails(item) }
        else { path.append(HomePlayRequest(item: item)) }
    }

    private func playFeaturedEpisode(_ item: MediaItem, _ video: Video) {
        path.append(HomeSourceRequest(item: item, sources: DetailSourceRequest(video: video, startOver: false)))
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "popcorn.fill")
                .font(.system(size: 34))
                .foregroundStyle(Theme.textTertiary)
            Text(emptyTitle)
                .jbs(20, .semibold)
                .foregroundStyle(Theme.textPrimary)
            Text(emptyMessage)
                .jbs(13, .regular)
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
        .padding(.horizontal, padding)
    }

    private var emptyTitle: String {
        if settings.addons.isEmpty { return "No catalogs yet" }
        if hasEnabledCatalogAddons { return "No catalogs selected" }
        if hasDisabledCatalogAddons { return "All catalog addons are off" }
        return "No movie or series catalogs"
    }

    private var emptyMessage: String {
        if settings.addons.isEmpty {
            return "Install an addon in Settings → Addons and its catalogs appear here."
        }
        if hasEnabledCatalogAddons {
            return "Enable a movie or series catalog in Settings → Addons to show it here."
        }
        if hasDisabledCatalogAddons {
            return "Enable a catalog addon in Settings → Addons to show it here."
        }
        return "The installed addons don't advertise any movie or series catalogs."
    }

    private var hasEnabledCatalogAddons: Bool {
        catalogAddons.contains { $0.enabled }
    }

    private var hasDisabledCatalogAddons: Bool {
        catalogAddons.contains { !$0.enabled }
    }

    private var catalogAddons: [InstalledAddon] {
        settings.addons.filter { addon in
            (addon.manifest?.catalogs ?? []).contains { $0.type == "movie" || $0.type == "series" }
        }
    }

    /// Hero, poster cards and Continue Watching cards all route here; when the
    /// shell supplies `onOpenDetails` it wins, otherwise the item pushes onto
    /// this screen's own navigation path.
    // Details owns the only full-size artwork. A late card thumbnail must
    // never cover the new page, including when Resume opens its source list.
    private func open(_ item: MediaItem) {
        if let onOpenDetails { onOpenDetails(item) } else { path.append(item) }
    }

    private var displayedShelves: HomeShelfLayout {
        HomeShelfLayout(settings.home, available: sections, pinned: collections.ordered.filter(\.pinToTop))
    }

    private func upcomingEntries(in rows: [WatchHistoryEntry], preferences: HomePreferences) -> [WatchHistoryEntry] {
        var dated: [(row: WatchHistoryEntry, release: Date)] = []
        for row in rows where row.progress == 0 {
            let date = homeReleaseDate(homeEpisode(row, preferences: preferences)?.released) ?? Date.distantFuture
            dated.append((row, date))
        }
        dated.sort { left, right in
            if left.release == right.release { return left.row.id < right.row.id }
            return left.release < right.release
        }
        return dated.map { $0.row }
    }

    private func play(_ entry: WatchHistoryEntry, _ startOver: Bool) {
        let item = settings.home.seriesMetadata[entry.itemID] ?? entry.mediaItem
        resumePlayback.play(entry, startOver: startOver, item: item) {
            // On the title's own page, beside its art, not over Home.
            path.append(HomeSourceRequest(item: item, sources: DetailSourceRequest(
                video: entry.isEpisode ? Video(id: entry.id, season: entry.season, episode: entry.episode) : nil,
                startOver: startOver)))
        }
    }
    private func collectionTitle(_ collection: UserCollection, shelfID: String) -> String {
        let custom = settings.home.shelves.first(where: { $0.id == shelfID })?.title ?? ""
        return custom.isEmpty ? collection.title : custom
    }
}
