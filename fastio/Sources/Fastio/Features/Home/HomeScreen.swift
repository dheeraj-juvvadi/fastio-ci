import FastioRecsBridge
import Foundation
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

/// Used only in the key and focus handlers. Attaching a lazy shelf must not
/// invalidate the hero or the rest of the catalog.
private final class HomeKeyboardRows {
    var items: [String: [String]] = [:]
}

/// Snapshot only the inputs that affect Home's source and shelf order. Width,
/// scroll, watch history, artwork arrivals and hero style don't rebuild it.
struct HomeSectionPlan {
    struct Revision: Equatable {
        let profile: UUID?
        let addons: [InstalledAddon]
        let shelves: [HomeShelfPreference]
        let followAddons: Bool
        let hideUnreleased: Bool
        let collections: [UserCollection]

        init(profile: UUID?, addons: [InstalledAddon], home: HomePreferences, collections: [UserCollection]) {
            self.profile = profile
            self.addons = addons
            shelves = home.shelves
            followAddons = home.followAddonsOrder
            hideUnreleased = home.hideUnreleased
            self.collections = collections
        }
    }

    let revision: Revision
    let pages: HomeCatalogPages
    private let available: [HomeCatalogSection]
    let layout: HomeShelfLayout
    let hero: [HomeCatalogSection]
    let fallback: [HomeCatalogSection]
    let heroKey: String?

    init(_ revision: Revision, reusing previous: HomeSectionPlan? = nil) {
        self.revision = revision
        if let previous, previous.revision.profile == revision.profile, previous.revision.addons == revision.addons {
            pages = previous.pages
            available = previous.available
        } else {
            pages = HomeCatalogPages(profile: revision.profile)
            available = HomeCatalogSection.sections(addons: revision.addons.filter(\.enabled))
        }
        let preferences = HomePreferences(followAddons: revision.followAddons, hideUnreleased: revision.hideUnreleased,
                                          shelves: revision.shelves)
        // CollectionStore's pinned group already preserves insertion order.
        let layout = HomeShelfLayout(preferences, available: available, pinned: revision.collections.filter(\.pinToTop))
        self.layout = layout
        fallback = layout.ids.compactMap { layout.catalogs[$0] }
        hero = preferences.ordered(fallback, heroOnly: true)
        if hero.isEmpty {
            heroKey = nil
        } else if let previous, previous.pages === pages, previous.revision.hideUnreleased == revision.hideUnreleased,
                  previous.hero == hero, previous.fallback == fallback {
            heroKey = previous.heroKey
        } else {
            heroKey = UUID().uuidString
        }
    }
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
    @State private var keyboard = HomeKeyboardRows()
    @State private var scrollActivity = HomeScrollActivity()
    @State private var premiereFeed = NuvioPremiereFeed()
    @State private var shuffled: NuvioHomeShuffle?
    @State private var shuffleVisit = UUID()
    private var shuffleRequest: NuvioHomeShuffle.Request? {
        guard Theme.isNuvio, mayPrepare, settings.home.showContinueWatching,
              settings.metaScreen.shuffleAvailable else { return nil }
        return .init(owner: .current, settings: settings.metaScreen, rows: history.continueWatching)
    }
    @State private var releaseTick: Date?
    private var premiereCandidates: [NuvioPremiereCandidate] {
        guard Theme.isNuvio, mayPrepare, settings.home.showPremieres, settings.home.showContinueWatching else { return [] }
        return NuvioPosterMembership.shared.index?.candidates ?? []
    }

    private var premiereRequest: NuvioPremiereFeed.Request? {
        let candidates = premiereCandidates
        guard !candidates.isEmpty else { return nil }
        return .init(owner: .current, candidates: candidates)
    }

    @State private var path = NavigationPath()
    @State private var width: CGFloat = 0
    @State private var forYouMemory = HomeForYouMemory()
    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// nil means the profile hasn't hydrated. A ready plan can legitimately
    /// have no sources, in which case Home never starts an empty hero task.
    @State private var sectionPlan: HomeSectionPlan?
    private var currentPlan: HomeSectionPlan? {
        guard let sectionPlan, sectionPlan.revision.profile == settings.activeProfileID else { return nil }
        return sectionPlan
    }

    @Environment(\.railWidth) private var railWidth
    @Environment(\.catalogCardStyle) private var posterStyle
    @Environment(\.nuvioTopNavigation) private var topNavigation
    private var desktopLayout: NuvioHeroLayout {
        NuvioHeroLayout(width: width > 0 ? width : 1280 - railWidth, height: viewportHeight, rail: railWidth)
    }
    private var padding: CGFloat {
        if Theme.isNuvio {
            let scale = desktopLayout.scale
            return NuvioHeroLayout.inset(width / scale) * scale
        }
        return homeSectionHorizontalPadding(width)
    }
    private var mayPrepare: Bool { mounted && (tabVisible ?? screenIsActive) && path.isEmpty }
    private var resumeRequest: [WatchHistoryEntry]? {
        guard mayPrepare, settings.home.showContinueWatching, !SnapshotHarness.isActive else { return nil }
        return history.continueWatching
    }
    /// `nil` entries means the hero is still loading; an empty result hides it
    /// so Keep watching moves up under the window chrome.
    private var heroEntries: [HomeHeroEntry]? {
        guard let plan = currentPlan else { return nil }
        guard let key = plan.heroKey else { return [] }
        guard heroLoader.activeKey == key else { return nil }
        return heroLoader.visibleEntries(desktop: Theme.isNuvio)
    }

    var body: some View {
        let revision = HomeSectionPlan.Revision(profile: settings.activeProfileID, addons: settings.addons,
                                                home: settings.home, collections: collections.collections)
        let plan = currentPlan
        let heroRequest = mayPrepare && settings.home.showHero ? plan?.heroKey : nil
        let entries = heroEntries
        let heroVisible = settings.home.showHero && entries?.isEmpty != true
        NavigationStack(path: $path) {
            HomeScrollSurface(activity: scrollActivity) {
                VStack(alignment: .leading, spacing: 0) {
                    if heroVisible {
                        if let entries {
                            // Both styles take the same height, so switching
                            // never moves the shelves below.
                            ZStack {
                                if !Theme.isNuvio && settings.home.heroStyle == .gallery {
                                    HomeHeroGallery(entries: entries, height: heroHeight, selection: heroLoader.selection,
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
                                        selection: heroLoader.selection,
                                        desktopLayout: Theme.isNuvio ? desktopLayout : nil,
                                        desktopBackground: settings.home.homeBackgroundMode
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
                        .padding(.top, Theme.isNuvio ? (heroVisible ? 12 * desktopLayout.scale : topNavigation ? 112 : 56) : heroVisible ? 4 : 56)
                        .padding(.bottom, 48)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .id("home-top")
            }
            .onDisappear { scrollActivity.reset() }
            .background {
                if Theme.isNuvio {
                    NuvioPageBackground(tint: scrollActivity.surfaceTint, ambient: scrollActivity.ambient).ignoresSafeArea()
                } else {
                    PageWash(art: scrollActivity.ambient).ignoresSafeArea()
                }
            }
            .preference(key: ArtContextPreferenceKey.self, value: scrollActivity.overArt)
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .preference(key: ScreenWidthKey.self, value: geometry.size.width)
                        .onAppear { viewportHeight = geometry.size.height }
                        .onChange(of: geometry.size.height) { _, height in viewportHeight = height }
                }
            }
            .onChange(of: screenIsActive) { _, isActive in
                guard isActive, !settings.home.preservesHomeFocus else { return }
                scrollActivity.page?.reveal("home-top", animated: false)
            }
            .onChange(of: focusedCard) { previous, current in
                let rowItems = keyboard.items
                let previousRow = rowItems.first { $0.value.contains(previous ?? "") }?.key
                let currentRow = rowItems.first { $0.value.contains(current ?? "") }?.key
                // Calm: scroll only as far as needed to show the row. A row
                // that is already on screen does not move at all.
                if let currentRow, previousRow != currentRow {
                    scrollActivity.page?.reveal(currentRow, animated: !reduceMotion)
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
        .overlay(alignment: .bottom) {
            if Theme.isNuvio && mayPrepare && screenIsActive && !showingContinueWatching &&
                collectionRequest == nil && shuffleTarget == nil {
                NuvioLaunchPrompt { play($0, false) }
            }
        }
        .environment(\.pushTitle, PushTitleAction { path.append($0) })
        .onReceive(AppNavigator.shared.$requestedTitle) { request in
            guard let request else { return }
            AppNavigator.shared.requestedTitle = nil
            path.append(request.item)
        }
        .onChange(of: revision, initial: true) { _, next in
            guard sectionPlan?.revision != next else { return }
            sectionPlan = HomeSectionPlan(next, reusing: sectionPlan)
        }
        .task(id: heroRequest) {
            guard let plan, let heroRequest else { return }
            await heroLoader.load(sections: plan.hero, fallback: plan.fallback, key: heroRequest, pages: plan.pages,
                                  preferences: HomePreferences(hideUnreleased: plan.revision.hideUnreleased))
        }
        .task(id: shuffleRequest) { [shuffleRequest] in
            guard let request = shuffleRequest else { return }
            let result = await NuvioHomeShuffle.load(request, visit: shuffleVisit)
            guard !Task.isCancelled, let result, result.request == self.shuffleRequest else { return }
            if shuffled?.request != result.request || shuffled?.episodes != result.episodes { shuffled = result }
        }
        .onChange(of: mayPrepare) { _, active in
            if active && settings.metaScreen.shuffleAvailable { shuffleVisit = UUID() }
        }
        .task(id: premiereRequest) { [premiereRequest] in
            if let premiereRequest { await premiereFeed.update(premiereRequest) }
        }
        .onChange(of: resumeRequest, initial: true) { _, rows in
            ContinueWatchingPrefetcher.shared.prefetch(rows ?? [])
            guard let rows else { return }
            ContinueWatchingMetadata.shared.enrich(rows)
        }
        .onPreferenceChange(ScreenWidthKey.self) { if width != $0 { width = $0 } }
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
                    }, onChooseSource: { entry in
                        showingContinueWatching = false
                        playManually(entry)
                    }, expanded: true)
                    .padding(.vertical, 24)
                }
                .background(Theme.canvas)
                .navigationTitle(Theme.isNuvio ? "Continue Watching" : "Keep watching")
                .toolbar { Button("Done") { showingContinueWatching = false }.buttonStyle(.glass) }
            }
            .frame(minWidth: 800, minHeight: 420)
        }
    }

    /// Keep artwork prominent while leaving the first shelf visible.
    private var heroHeight: CGFloat {
        Theme.isNuvio ? desktopLayout.heroHeight : HeroMetrics.height(viewport: viewportHeight)
    }

    @ViewBuilder
    private var content: some View {
        let home = settings.home
        let plan = currentPlan
        let hasCatalogs = plan?.layout.ids.isEmpty != true
        let shelfLimit = NuvioPosterMetrics(style: posterStyle, scale: Theme.isNuvio ? desktopLayout.scale : nil)
            .previewLimit(width: width, padding: padding)
        let source = home.showContinueWatching ? history.continueWatching : []
        let selected = shuffled?.request == shuffleRequest ? shuffled : nil
        let rows = selected?.apply(to: source) ?? source
        let separatesUpcoming = home.continueWatchingSort == .upcoming
        let now = max(releaseTick ?? .distantPast, Date())
        let desktop = Theme.isNuvio ? NuvioContinueRows(history: rows, preferences: home,
            candidates: premiereCandidates, fetched: premiereFeed.episodes, now: now) : nil
        let previews = (desktop?.episodes ?? [:]).merging(selected?.episodes ?? [:]) { _, picked in picked }
        let mainEntries = desktop?.main ?? (separatesUpcoming ? rows.filter { $0.progress > 0 } : rows)
        let upcomingEntries = desktop?.upcoming ?? (separatesUpcoming ? upcomingEntries(in: rows, preferences: home) : [])
        let firstShelf = mainEntries.isEmpty && upcomingEntries.isEmpty ? plan?.layout.ids.first : nil
        VStack(alignment: .leading, spacing: 26) {
            if !mainEntries.isEmpty {
                HomeContinueWatchingSection(
                    entries: mainEntries,
                    sectionPadding: padding,
                    onSeeAll: { showingContinueWatching = true },
                    onOpenDetails: open,
                    onPlay: play, onChooseSource: playManually, rowFocus: $focusedCard, rowID: "continue-watching", pageWidth: width, premieres: previews
                )
                .id("continue-watching")
                .background(HomeShelfMarker(id: "continue-watching"))
            }
            if !upcomingEntries.isEmpty {
                HomeContinueWatchingSection(entries: upcomingEntries, sectionPadding: padding,
                                            onSeeAll: { showingContinueWatching = true },
                                            onOpenDetails: open, title: "Upcoming.", onPlay: play,
                                            onChooseSource: playManually, rowFocus: $focusedCard, rowID: "upcoming",
                                            pageWidth: width, premieres: desktop?.episodes ?? [:], firstShelf: mainEntries.isEmpty)
                    .id("upcoming")
                    .background(HomeShelfMarker(id: "upcoming"))
            }

            if !Theme.isNuvio { forYouSlot(hasCatalogs: hasCatalogs) }
            if let plan, !plan.layout.ids.isEmpty {
                let shelfPlan = plan.layout
                ForEach(shelfPlan.ids, id: \.self) { id in
                    if let section = shelfPlan.catalogs[id] {
                        HomeCatalogSectionView(section: section, pages: plan.pages, firstShelf: id == firstShelf,
                                               sectionPadding: padding, previewLimit: shelfLimit,
                                               isTop10: !Theme.isNuvio && section.id == shelfPlan.top10,
                                               onSeeAll: { path.append($0) }, onOpenDetails: open,
                                               onShuffle: { shuffleTarget = HomeShuffleTarget(item: $0) },
                                               onPlay: playTitle, rowFocus: $focusedCard)
                            .id(id)
                    } else if let collection = shelfPlan.collections[id] {
                        let preview = HomeShelfPreview(collection.items.lazy.map(\.mediaItem), limit: shelfLimit) {
                            home.permits($0, now: now)
                        }
                        HomeCatalogRowSection(title: collectionTitle(collection, shelfID: id),
                                              items: preview.items,
                                              sectionPadding: padding, onSeeAll: { collectionRequest = collection },
                                              showSeeAll: !Theme.isNuvio || preview.hasOverflow, onOpenDetails: open,
                                              onShuffle: {
                                                  if let item = collection.items.map(\.mediaItem).filter({ settings.home.permits($0) }).randomElement() {
                                                      shuffleTarget = HomeShuffleTarget(item: item)
                                                  }
                                              }, onPlay: playTitle, rowFocus: $focusedCard, rowID: id)
                            .modifier(HomeShelfDemand(id: id, first: id == firstShelf))
                            .id(id)
                            .background(HomeShelfMarker(id: id))
                    }
                }
            }
            if Theme.isNuvio { forYouSlot(hasCatalogs: hasCatalogs) }
        }
        .task(id: mayPrepare ? desktop?.nextChange : nil) {
            guard mayPrepare, let date = desktop?.nextChange else { return }
            do { try await Task.sleep(for: .seconds(max(0.1, date.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled { releaseTick = Date() }
        }
        .onPreferenceChange(HomeRowItemsKey.self) { [keyboard] rows in keyboard.items = rows }
        .onReceive(scrollActivity.moveRequests) { origin, direction in _ = moveRow(direction, from: origin) }
        .onKeyPress(.upArrow) { moveRow(-1) }
        .onKeyPress(.downArrow) { moveRow(1) }
    }

    @ViewBuilder private func forYouSlot(hasCatalogs: Bool) -> some View {
        if path.isEmpty, collectionRequest == nil, shuffleTarget == nil, !showingContinueWatching {
            HomeForYouSlot(snapshotPage: snapshotRecommendations, memory: forYouMemory,
                           padding: padding, width: width, heroHeight: heroHeight,
                           focus: $focusedCard, open: open, play: playTitle, playEpisode: playFeaturedEpisode) {
                if !hasCatalogs { emptyState }
            }
        } else if !hasCatalogs {
            emptyState
        }
    }

    private func moveRow(_ direction: Int, from origin: String? = nil) -> KeyPress.Result {
        let page = snapshotRecommendations ?? ForYouHost.shared.page
        let forYou = page?.rows.map { "for-you/" + $0.id } ?? []
        let recommendations = [HomeSpotlightLayout.rowID] + forYou
        let catalogs = currentPlan?.layout.ids ?? []
        let order = ["continue-watching", "upcoming"] + (Theme.isNuvio ? catalogs + recommendations : recommendations + catalogs)
        let rows = order.filter { keyboard.items[$0]?.isEmpty == false }
        guard let current = origin ?? focusedCard,
              let rowIndex = rows.firstIndex(where: { keyboard.items[$0]?.contains(current) == true }),
              let column = keyboard.items[rows[rowIndex]]?.firstIndex(of: current) else { return .ignored }
        let target = min(max(rowIndex + direction, 0), rows.count - 1)
        let id = rows[target]
        guard let items = keyboard.items[id], !items.isEmpty else { return .ignored }
        let index = min(column, items.count - 1)
        if !scrollActivity.focus(row: id, index: index) { focusedCard = items[index] }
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

    private func playManually(_ entry: WatchHistoryEntry) {
        let item = settings.home.seriesMetadata[entry.itemID] ?? entry.mediaItem
        let video = entry.isEpisode ? Video(id: entry.sourceVideoID ?? entry.id, season: entry.season, episode: entry.episode) : nil
        path.append(HomeSourceRequest(item: item, sources: DetailSourceRequest(video: video, startOver: false)))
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
