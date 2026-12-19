import SwiftUI

struct SearchResultFooter: View {
    @ObservedObject var store: DiscoverSearchStore
    let query: String
    @Binding var scope: SearchScope
    let empty: Bool
    let loading: Bool
    let hasFallback: Bool
    let onRetry: (() -> Void)?
    let onSeeAll: ((DiscoverSearchSection) -> Void)?
    let onFocusField: (() -> Void)?
    let onSelectRecent: ((String) -> Void)?
    let onDiscover: (() -> Void)?
    let highlightedRecent: String?
    let recentScroll: BrowseHorizontalScrollMemory
    @ObservedObject private var history = SearchHistoryStore.shared
    @Environment(\.screenIsActive) private var active

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if query.isEmpty {
                recent
            } else {
                if empty && !loading { emptyResult }
                if hasFallback { link("Search all languages") { scope = .all } }
                if store.selectedAddon != nil {
                    link("Search all addons for “\(query)”") { store.selectedAddon = nil }
                }
                ForEach(store.failures) { failure in failureRow(failure) }
                if scope != .people {
                    ForEach(store.visibleSections) { section in page(section) }
                }
            }
            if loading && active {
                if empty { skeleton }
                else if store.isLoading || store.isPending { FLoader(label: "Asking your addons") }
            }
        }
        .padding(.top, empty ? 0 : 12)
        .padding(.horizontal, 12)
    }

    @ViewBuilder private var recent: some View {
        let hasSearches = history.enabled && (!history.visible.isEmpty || history.canUndoClear)
        if hasSearches, let onSelectRecent {
            SearchRecentSearchesView(recents: history.visible, highlightedQuery: highlightedRecent, onSelect: onSelectRecent,
                                     onRemove: { history.remove($0) }, horizontalPadding: 0, scrollMemory: recentScroll)
        }
        if empty && !loading {
            if scope != .all {
                Text("No recent titles match this filter.").font(FFont.body).foregroundStyle(Theme.ink2)
                link("Show all recent titles") { scope = .all }
            } else if !hasSearches {
                DiscoverEmptyCard(title: "Search titles", message: "Enter a movie or series name to search your library and addons.")
            }
        }
        if let onDiscover { link("Browse catalogues", action: onDiscover) }
    }

    private var skeleton: some View {
        VStack(spacing: 12) {
            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: 14) {
                    HomeShimmer(corner: 5).frame(width: 36, height: 54)
                    VStack(alignment: .leading, spacing: 8) {
                        HomeShimmer(corner: 4).frame(maxWidth: 190).frame(height: 14)
                        HomeShimmer(corner: 4).frame(maxWidth: 124).frame(height: 10)
                    }
                    Spacer()
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading search results")
    }

    @ViewBuilder private var emptyResult: some View {
        let filtered = scope != .all || store.selectedAddon != nil
        if filtered {
            Text(noMatches).jbs(14, .regular).foregroundStyle(Theme.ink2).padding(.top, 12)
            if scope != .all {
                link(scope == .people ? "Show titles" : "Show all results") { scope = .all }
            }
        } else if query.count == 1 && store.emptyReason == nil {
            Text("Type another character or press Return to search.").font(FFont.body).foregroundStyle(Theme.ink2)
        } else {
            DiscoverEmptyCard(title: emptyTitle, message: emptyMessage,
                              actionLabel: store.emptyReason == .requestFailed ? DiscoverText.retry : nil,
                              onAction: store.emptyReason == .requestFailed ? onRetry : nil)
            if store.emptyReason == .noResults || store.emptyReason == nil {
                link("Edit spelling") {
                    if let onFocusField { onFocusField() } else { SearchFocusState.shared.request() }
                }
            }
        }
    }

    private var noMatches: String {
        switch scope {
        case .people: "No matching credits for “\(query)”."
        case .language(let code): "No confirmed \(SearchFactsLogic.languageName(code)) matches for “\(query)”."
        default: "No titles match these filters."
        }
    }

    private func failureRow(_ failure: SearchGroupFailure) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.ink2)
            VStack(alignment: .leading, spacing: 4) {
                Text(failure.title).jbs(13, .semibold)
                Text(failure.message).jbs(12, .regular).foregroundStyle(Theme.ink2)
            }
            Spacer()
            PillButton(title: "Retry", icon: "arrow.clockwise", height: 32) {
                store.loadMore(failure.id, retry: true)
            }
            .disabled(store.isLoading || store.loadingGroups.contains(failure.id))
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder private func page(_ section: DiscoverSearchSection) -> some View {
        let matches = SearchListModel.titles(section.items, scope: scope, languages: [:])
        let canPage = !store.isLoading && store.nextOffsets[section.id] != nil &&
            !store.failures.contains(where: { $0.id == section.id })
        if !matches.isEmpty || isLanguage {
            HStack(spacing: 12) {
                if let onSeeAll, !store.combined {
                    link("\(section.addonName) · \(section.title)") { onSeeAll(section) }
                }
                if store.loadingGroups.contains(section.id) {
                    FLoader(label: "Loading more")
                } else if canPage {
                    PillButton(title: "Load more · \(section.addonName)", icon: "plus", height: 32) {
                        store.loadMore(section.id)
                    }
                    .onScrollVisibilityChange(threshold: 0.5) { visible in
                        guard visible, active, !empty, !hasFallback else { return }
                        store.loadMore(section.id)
                    }
                }
            }
        }
    }

    private var isLanguage: Bool {
        if case .language = scope { return true }
        return false
    }

    private func link(_ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(text).lineLimit(1)
                Image(systemName: "arrow.right").font(.system(size: 11))
            }
            .font(FFont.body).foregroundStyle(Theme.ink2)
            .frame(minHeight: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var emptyTitle: String {
        switch store.emptyReason ?? .noResults {
        case .noActiveAddons: DiscoverText.noSourcesTitle
        case .noSearchCatalogs: DiscoverText.searchNoCatalogsTitle
        case .requestFailed: DiscoverText.searchFailedTitle
        case .noResults: "Nothing for “\(query)”"
        }
    }

    private var emptyMessage: String {
        switch store.emptyReason ?? .noResults {
        case .noActiveAddons: DiscoverText.noSourcesMessage
        case .noSearchCatalogs: DiscoverText.searchNoCatalogsMessage
        case .requestFailed: store.errorMessage ?? DiscoverText.searchFailedMessage
        case .noResults: DiscoverText.searchNoResultsMessage
        }
    }
}
