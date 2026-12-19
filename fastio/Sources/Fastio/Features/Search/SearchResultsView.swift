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
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var enrichment = EnrichmentStore.shared
    @ObservedObject private var searches = SearchHistoryStore.shared
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var watched = WatchedStore.shared
    @State private var scope = SearchScope.all
    @State private var metadata = SearchFactSnapshot()
    @State private var playItem: MediaItem?
    @State private var person: SearchPerson?
    @State private var recent: [MediaItem] = []

    private var working: Bool { store.isLoading || store.isPending || !store.loadingGroups.isEmpty }

    var body: some View {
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
        VStack(alignment: .leading, spacing: 16) {
            SearchFilterRow(store: store, scope: $scope, counts: projection.counts, languages: languages,
                            showsPeople: showsPeople, showsCounts: !query.isEmpty && (!waiting || !display.isEmpty))
            SearchResultPane(projection: projection, query: query, order: order, scope: $scope,
                             fieldCommand: fieldCommand, focusGeneration: topHitFocusGeneration,
                             highlightedID: highlightedID, onFocusField: onFocusField, onClear: onClear, onRetry: onRetry,
                             onOpen: { onOpenDetails?($0) }, onPlay: { playItem = $0 }, onPerson: { person = $0 },
                             state: { state(for: $0, facts: facts) },
                             trailing: {
                                 SearchResultFooter(store: store, query: query, scope: $scope,
                                                    empty: projection.hits.isEmpty, loading: waiting,
                                                    hasFallback: projection.fallbackMessage != nil,
                                                    onRetry: onRetry, onSeeAll: onSeeAll, onFocusField: onFocusField,
                                                    onSelectRecent: onSelectRecent, onDiscover: onDiscover,
                                                    highlightedRecent: highlightedRecent)
                             })
        }
        .frame(height: onDiscover == nil ? 560 : nil, alignment: .top)
        .padding(.horizontal, horizontalPadding)
        .environment(\.customPosterSurface, .search)
        .onChange(of: active, initial: true) { _, _ in updateRecent() }
        .onChange(of: searches.enabled) { _, _ in updateRecent() }
        .onChange(of: history.entries) { _, _ in updateRecent() }
        .onChange(of: library.items) { _, _ in updateRecent() }
        .task(id: active ? request : nil) {
            guard active, !store.isPending else { return }
            guard !display.isEmpty || !known.isEmpty else {
                metadata = SearchFactSnapshot(request: request)
                return
            }
            let cache = SearchFactCache(settings: enrichment.settings)
            let values = await cache.read(query: query, items: display + known, sections: sections)
            guard !Task.isCancelled, active, settings.activeProfileID == request.profile else { return }
            metadata = SearchFactSnapshot(request: request, facts: values)
        }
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

    private func chipLanguages(_ counts: SearchChipCounts) -> [String] {
        let preferred = TrackLanguagePreferences(settings.playback).audio
        var codes = SearchFactsLogic.chipLanguages(preferred: preferred, counts: counts.languages)
        if case .language(let code) = scope, !codes.contains(code) { codes.append(code) }
        return codes
    }

    private func updateRecent() {
        guard searches.enabled else { recent = []; return }
        guard active else { return }
        let saved = Array(settings.home.seriesMetadata.values) + library.items.map(\.mediaItem)
        recent = SearchProjection.recent(entries: history.entries, saved: saved, enabled: true)
    }

    private func state(for item: MediaItem, facts: [String: SearchTitleFacts]) -> SearchTitleState {
        let type = item.type.rawValue
        let aliases = watchedTypeAliases(type)
        let entries = history.entries.filter { $0.itemID == item.id && aliases.contains($0.mediaType) }
        let marked = watched.items.contains { $0.itemID == item.id && aliases.contains($0.type) } ||
            entries.contains(where: \.isEffectivelyCompleted)
        var progress = HomeHeroProgress.progress(for: item, entries: entries.filter { $0.progress > 0 || $0.watched })
        if item.type == .movie, progress.runtimeMinutes == nil,
           let seconds = entries.max(by: { $0.updatedAt < $1.updatedAt })?.durationSeconds,
           seconds >= WatchHistory.minRealContentDurationSeconds, seconds < 24 * 3600 {
            progress.runtimeMinutes = Int((seconds / 60).rounded())
        }
        return SearchTitleState(item: item, facts: facts[SearchFactsLogic.key(item)] ?? SearchTitleFacts(),
                                progress: progress, watched: marked, saved: library.isSaved(id: item.id, type: type))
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
