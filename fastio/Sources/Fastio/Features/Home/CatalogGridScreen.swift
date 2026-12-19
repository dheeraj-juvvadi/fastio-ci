import SwiftUI

// MARK: - Grid screen
//
// "See all" destination: adaptive poster grid with skip-based pagination,
// opened from a catalog row header.

struct CatalogGridScreen: View {
    let section: HomeCatalogSection
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onPlay: ((MediaItem) -> Void)? = nil

    @ObservedObject var loader: CatalogGridLoader = CatalogGridLoader()
    @State private var scroll = ScrollPosition()
    @State private var observedOffset: CGFloat?
    @ObservedObject private var settings = Settings.shared
    @FocusState private var focusedCard: String?
    @Environment(\.dismiss) private var dismiss
    @State private var width: CGFloat = 0
    @State private var gridWidth: CGFloat = 0

    private var currentSection: HomeCatalogSection? {
        HomeCatalogSection.sections(from: settings).first { $0.id == section.id }
    }

    private var posterWidth: CGFloat { settings.posters.width }
    private var visibleItems: [MediaItem] { loader.items.filter { settings.home.permits($0) } }
    private var columnCount: Int { max(1, Int((gridWidth + 18) / (posterWidth + 18))) }
    private var cardWidth: CGFloat {
        guard gridWidth > 0 else { return posterWidth }
        return min(posterWidth + 40, max(1, (gridWidth - CGFloat(columnCount - 1) * 18) / CGFloat(columnCount)))
    }
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: posterWidth, maximum: posterWidth + 40), spacing: 18)]
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                header
                if loader.failed && loader.items.isEmpty {
                    errorState
                } else if loader.items.isEmpty {
                    if loader.loading { shimmerGrid } else { emptyState }
                } else {
                    if visibleItems.isEmpty { emptyState } else { grid }
                    footer
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, width + 76 < 1280 ? 32 : 48)
            .padding(.top, 36)
            .padding(.bottom, 44)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .scrollPosition($scroll)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            max(0, geometry.contentOffset.y + geometry.contentInsets.top)
        } action: { _, offset in observedOffset = offset }
        .onDisappear {
            if let observedOffset { loader.scrollOffset = observedOffset }
        }
        .background(Theme.canvas)
        .artContext(false)
        .pushedScreenChrome()
        .onExitCommand { dismiss() }
        .task(id: currentSection?.requestIdentity) {
            if let currentSection {
                await loader.loadFirst(section: currentSection)
                if !Task.isCancelled && loader.scrollOffset > 0 {
                    scroll.scrollTo(y: loader.scrollOffset)
                }
            }
            else { loader.clear() }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            BackDroplet()
            ScreenChrome(title: section.title, subtitle: section.addon.name)
        }
    }

    private var grid: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
            ForEach(visibleItems) { item in
                HomePosterCard(
                    item: item, width: cardWidth,
                    detailLine: homeFormatRelease(item.releaseInfo, year: item.year),
                    onOpenDetails: onOpenDetails, onPlay: onPlay,
                    rowFocus: $focusedCard, focusID: item.id
                )
                .onMoveCommand { direction in moveFocus(from: item, direction: direction) }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
    }

    private func moveFocus(from item: MediaItem, direction: MoveCommandDirection) {
        let items = visibleItems
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        let next: Int
        switch direction {
        case .left: next = index - 1
        case .right: next = index + 1
        case .up: next = index - columnCount
        case .down: next = index + columnCount
        @unknown default: return
        }
        guard items.indices.contains(next) else { return }
        focusedCard = items[next].id
    }

    @ViewBuilder
    private var footer: some View {
        if let currentSection, currentSection.supportsSkip || !loader.reachedEnd {
            VStack(spacing: 10) {
                if loader.loading {
                    FLoader(label: "Loading more titles")
                } else if loader.failed {
                    Text("Couldn’t load more titles. Your loaded titles are kept.")
                        .font(FFont.caption).foregroundStyle(Theme.ink3)
                    PillButton(title: "Retry", icon: "arrow.clockwise") {
                        Task { await loader.loadMore(section: currentSection) }
                    }
                } else if loader.reachedEnd {
                    Text("End of catalog")
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink3)
                } else {
                    PillButton(title: "Load more", icon: "chevron.down") {
                        Task { await loader.loadMore(section: currentSection) }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 6)
        }
    }

    // MARK: States

    private var shimmerGrid: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
            ForEach(0..<12, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 7) {
                    HomeShimmer(corner: Radius.artwork)
                        .frame(width: cardWidth, height: cardWidth / settings.posters.shape.aspect)
                        .clipShape(settings.posters.shape == .circle
                                   ? AnyShape(Circle())
                                   : AnyShape(RoundedRectangle(cornerRadius: Radius.artwork)))
                    if settings.posters.artSource != .pictorium, settings.posters.labels == .always {
                        HomeShimmer(corner: 6).frame(width: cardWidth * 0.73, height: 12)
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading catalog")
    }

    private var emptyState: some View {
        EmptyStateView(symbol: "film.stack", title: "No titles found.",
                       message: loader.items.isEmpty ? "This catalog returned no titles."
                           : "No titles match your Home filters.")
            .padding(.vertical, 40)
    }

    private var errorState: some View {
        DiscoverEmptyCard(title: "Couldn't load this catalog.",
                          message: "Try again to load titles from \(section.addon.name).",
                          actionLabel: "Retry",
                          onAction: { Task { if let currentSection { await loader.retry(section: currentSection) } } })
    }
}
