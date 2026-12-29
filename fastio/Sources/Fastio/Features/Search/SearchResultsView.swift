import SwiftUI

/// The search rail and the inline search on Movies / Series share this view.
/// Catalogue pages supply their own field and navigation stack.
struct SearchResultsView: View {
    @ObservedObject var store: DiscoverSearchStore
    var highlightedID: String? = nil
    var onSeeAll: ((DiscoverSearchSection) -> Void)?
    var onOpenDetails: ((MediaItem) -> Void)?
    var onRetry: (() -> Void)?
    var horizontalPadding: CGFloat = 24
    var query: String = ""
    var topHitFocusGeneration: Int = 0
    var fieldCommand: SearchFieldCommand?
    var onFocusField: (() -> Void)?
    var onClear: (() -> Void)?
    var onSelectRecent: ((String) -> Void)?
    var onDiscover: (() -> Void)?
    var highlightedRecent: String?

    @Environment(\.screenIsActive) private var active
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.artworkIsVisible) private var selectedTab
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var searches = SearchHistoryStore.shared
    private let enrichment = EnrichmentStore.shared
    private let history = WatchHistory.shared
    private let library = LibraryStore.shared
    @State private var preservePane = false
    @State private var scope = SearchScope.all
    @State private var metadata = SearchFactSnapshot()
    @State private var playItem: MediaItem?
    @State private var person: SearchPerson?
    @State private var recent: [MediaItem] = []
    @State private var memory = SearchPaneMemory()

    private var working: Bool { store.isLoading || store.isPending || !store.loadingGroups.isEmpty }

    /// Freeze this decision on departure so enabling a provider in Settings
    /// cannot mount an inactive pane. Preserve provider and VoiceOver state.
    private var preservation: Bool? {
        guard mounted else { return nil }
        let posters = settings.posters
        return voiceOver || posters.artSource == .pictorium || posters.usesTemplate(on: .search)
    }

    var body: some View {
        // Retire the list and inspector only after the outgoing transition.
        // The field, typed scope, in-flight store, sheets and offsets survive.
        VStack(spacing: 0) {
            if mounted || preservePane || (selectedTab == true && ArtworkVisibility.shared.phase == .covered) {
                SearchLiveResults(history: history, library: library, enrichment: enrichment) { playback in
                    results(playback: playback)
                }
            }
            else { Color.clear }
        }
        .frame(height: onDiscover == nil ? 560 : nil, alignment: .top)
        .padding(.horizontal, horizontalPadding)
        .environment(\.customPosterSurface, .search)
        .onChange(of: preservation, initial: true) { _, keep in
            if let keep, preservePane != keep { preservePane = keep }
        }
        .onChange(of: scope) { _, _ in memory.resetSelection() }
        .onChange(of: query) { _, _ in memory.resetSelection() }
        .onChange(of: searches.enabled) { _, _ in updateRecent() }
        .sheet(item: $playItem) { item in
            DetailSheetPage { NavigationStack { DetailScreen(item: item, autoPlay: true) } }
        }
        .sheet(item: $person) { credit in
            if let id = credit.tmdbID {
                DetailSheetPage {
                    PersonDetailScreen(personID: id, onOpenDetails: { item in
                        person = nil
                        onOpenDetails?(item)
                    }, onClose: { person = nil })
                }
            }
        }
    }

    private func results(playback: SearchPlaybackIndex) -> some View {
        let display = query.isEmpty ? recent : store.displayItems
        let known = query.isEmpty || store.selectedAddon != nil ? [] : recent
        let sections = query.isEmpty ? [] : store.visibleSections
        let request = SearchFactRequest(query: query, profile: settings.activeProfileID, source: store.selectedAddon,
                                        generation: store.sessionID, sections: sections.map { "\($0.id):\($0.items.count)" },
                                        titles: (display + known).prefix(80).map(SearchFactsLogic.key),
                                        configured: enrichment.settings.isTMDBConfigured,
                                        language: enrichment.settings.tmdbLanguage, modules: enrichment.settings.tmdbModules)
        let facts = metadata.request?.matches(request) == true ? metadata.facts : [:]
        let waiting = working || (metadata.request != request && (!display.isEmpty || !known.isEmpty))
        let projection = SearchProjection(items: display, query: query, scope: scope,
                                          facts: facts, known: known, loading: waiting)
        let languages = chipLanguages(projection.counts)
        let showsPeople = projection.counts.people > 0 || scope == .people ||
            (request.configured && request.modules.contains(.credits))
        let order = SearchFilterRow.order(languages: languages, showsPeople: showsPeople)
        return VStack(alignment: .leading, spacing: 16) {
            SearchFilterRow(store: store, scope: $scope, counts: projection.counts, languages: languages,
                            showsPeople: showsPeople, showsCounts: !query.isEmpty && (!waiting || !display.isEmpty),
                            scrollMemory: memory.filters)
            SearchResultPane(projection: projection, query: query, order: order, scope: $scope, memory: memory,
                             fieldCommand: fieldCommand, focusGeneration: topHitFocusGeneration,
                             highlightedID: highlightedID, onFocusField: onFocusField, onClear: onClear, onRetry: onRetry,
                             onOpen: { onOpenDetails?($0) }, onPlay: { playItem = $0 }, onPerson: { person = $0 },
                             state: { playback.state(for: $0, facts: facts) },
                             trailing: {
                                 SearchResultFooter(store: store, query: query, scope: $scope,
                                                    empty: projection.hits.isEmpty, loading: waiting,
                                                    hasFallback: projection.fallbackMessage != nil,
                                                    onRetry: onRetry, onSeeAll: onSeeAll, onFocusField: onFocusField,
                                                    onSelectRecent: onSelectRecent, onDiscover: onDiscover,
                                                    highlightedRecent: highlightedRecent, recentScroll: memory.recents)
                             })
        }
        .onChange(of: active && mounted, initial: true) { _, _ in updateRecent() }
        .onChange(of: history.entries) { _, _ in updateRecent() }
        .onChange(of: library.items) { _, _ in updateRecent() }
        .task(id: active && mounted ? request : nil) {
            guard active, mounted, !store.isPending else { return }
            guard !display.isEmpty || !known.isEmpty else {
                metadata = SearchFactSnapshot(request: request)
                return
            }
            let cache = SearchFactCache(settings: enrichment.settings)
            let values = await cache.read(query: query, items: display + known, sections: sections)
            guard !Task.isCancelled, active, settings.activeProfileID == request.profile else { return }
            metadata = SearchFactSnapshot(request: request, facts: values)
        }
    }

    private func chipLanguages(_ counts: SearchChipCounts) -> [String] {
        let preferred = TrackLanguagePreferences(settings.playback).audio
        var codes = SearchFactsLogic.chipLanguages(preferred: preferred, counts: counts.languages)
        if case .language(let code) = scope, !codes.contains(code) { codes.append(code) }
        return codes
    }

    private func updateRecent() {
        guard searches.enabled else { recent = []; return }
        guard active, mounted else { return }
        guard !history.entries.isEmpty else {
            if !recent.isEmpty { recent = [] }
            return
        }
        let saved = Array(settings.home.seriesMetadata.values) + library.items.map(\.mediaItem)
        let next = SearchProjection.recent(entries: history.entries, saved: saved, enabled: true)
        if next != recent { recent = next }
    }
}

/// These subscriptions and the playback index go away with the result rows.
/// Projecting new provider pages never rebuilds unchanged watch history.
private struct SearchLiveResults<Content: View>: View {
    @ObservedObject var history: WatchHistory
    @ObservedObject var library: LibraryStore
    @ObservedObject var enrichment: EnrichmentStore
    @ObservedObject private var watched = WatchedStore.shared
    @State private var cache = SearchPlaybackCache()
    let render: (SearchPlaybackIndex) -> Content

    var body: some View {
        render(cache.index(history: history.entries, watched: watched.items, library: library.items))
    }
}

private final class SearchPlaybackCache {
    private var history: [WatchHistoryEntry] = []
    private var watched: [WatchedItem] = []
    private var library: [LibraryItem] = []
    private var value = SearchPlaybackIndex(history: [], watched: [], library: [])

    func index(history: [WatchHistoryEntry], watched: [WatchedItem], library: [LibraryItem]) -> SearchPlaybackIndex {
        guard self.history != history || self.watched != watched || self.library != library else { return value }
        self.history = history
        self.watched = watched
        self.library = library
        value = SearchPlaybackIndex(history: history, watched: watched, library: library)
        return value
    }
}

/// A row looks up only its own episodes, watched types and exact saved key.
struct SearchPlaybackIndex {
    private let history: [WatchHistoryEntry]
    private let entriesByID: [String: [Int]]
    private let watchedByID: [String: Set<String>]
    private let saved: Set<BrowseTitleKey>

    init(history: [WatchHistoryEntry], watched: [WatchedItem], library: [LibraryItem]) {
        self.history = history
        entriesByID = Dictionary(grouping: history.indices) { history[$0].itemID }
        var types: [String: Set<String>] = [:]
        for item in watched { types[item.itemID, default: []].insert(item.type) }
        watchedByID = types
        saved = Set(library.lazy.map(BrowseTitleKey.init))
    }

    func state(for item: MediaItem, facts: [String: SearchTitleFacts]) -> SearchTitleState {
        let type = item.type.rawValue
        let aliases = watchedTypeAliases(type)
        let entries = (entriesByID[item.id] ?? []).compactMap { offset in
            aliases.contains(history[offset].mediaType) ? history[offset] : nil
        }
        let marked = watchedByID[item.id]?.isDisjoint(with: aliases) == false ||
            entries.contains(where: \.isEffectivelyCompleted)
        var progress = HomeHeroProgress.progress(for: item, entries: entries.filter { $0.progress > 0 || $0.watched })
        if item.type == .movie, progress.runtimeMinutes == nil,
           let seconds = entries.max(by: { $0.updatedAt < $1.updatedAt })?.durationSeconds,
           seconds >= WatchHistory.minRealContentDurationSeconds, seconds < 24 * 3600 {
            progress.runtimeMinutes = Int((seconds / 60).rounded())
        }
        return SearchTitleState(item: item, facts: facts[SearchFactsLogic.key(item)] ?? SearchTitleFacts(),
                                progress: progress, watched: marked, saved: saved.contains(BrowseTitleKey(item)))
    }
}

private struct SearchFactRequest: Equatable {
    let query: String
    let profile: UUID?
    let source: UUID?
    let generation: UUID
    let sections: [String]
    let titles: [String]
    let configured: Bool
    let language: String
    let modules: Set<TmdbModule>

    /// Keep settled facts while the next page of this same query arrives.
    func matches(_ other: Self) -> Bool {
        generation == other.generation && profile == other.profile && source == other.source &&
            query == other.query && configured == other.configured && language == other.language && modules == other.modules
    }
}

private struct SearchFactSnapshot {
    var request: SearchFactRequest?
    var facts: [String: SearchTitleFacts] = [:]
}
