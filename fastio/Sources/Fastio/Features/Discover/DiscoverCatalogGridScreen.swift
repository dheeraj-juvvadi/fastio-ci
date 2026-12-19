import SwiftUI

// MARK: - Discover "See all" grid page
//
// Destination pushed from a result-section header. Uses the shared adaptive
// poster grid (Poster Customization width), the same layout as
// `Features/Home/CatalogGridScreen.swift`.

struct DiscoverCatalogGridScreen: View {
    let target: DiscoverGridTarget
    @ObservedObject var store: DiscoverSearchStore

    private var active: Bool { target.searchSessionID == store.sessionID }
    private var items: [MediaItem] {
        guard let id = target.searchSectionID else { return target.items }
        return active ? (store.sections.first { $0.id == id }?.items ?? []) : []
    }
    var onOpenDetails: ((MediaItem) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var width: CGFloat = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                header
                if items.isEmpty {
                    DiscoverEmptyCard(
                        title: DiscoverText.discoverNoResultsTitle,
                        message: DiscoverText.discoverNoResultsMessage
                    )
                } else {
                    DiscoverPosterGrid(items: items, onOpenDetails: onOpenDetails)
                    footer
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, width + 76 < 1280 ? 32 : 48)
            .padding(.top, 36)
            .padding(.bottom, 44)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background(Theme.canvas)
        .artContext(false)
        .pushedScreenChrome()
        .onExitCommand { dismiss() }
    }

    @ViewBuilder private var footer: some View {
        if active, let id = target.searchSectionID {
            if store.loadingGroups.contains(id) || store.isLoading {
                FLoader(label: "Loading more titles")
            } else if let failure = store.failures.first(where: { $0.id == id }) {
                DiscoverEmptyCard(title: "Could not load more titles", message: failure.message,
                                  actionLabel: "Retry", onAction: { store.loadMore(id, retry: true) })
            } else if store.nextOffsets[id] != nil {
                PillButton(title: "Load more", icon: "chevron.down") { store.loadMore(id) }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            BackDroplet()
            ScreenChrome(title: target.title, subtitle: subtitle)
        }
    }

    private var subtitle: String {
        [target.subtitle, "\(items.count) titles"].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension DiscoverSearchSection {
    var gridTarget: DiscoverGridTarget {
        DiscoverGridTarget(
            id: "grid:\(id)",
            title: title,
            subtitle: addonName,
            items: items
        )
    }
}
