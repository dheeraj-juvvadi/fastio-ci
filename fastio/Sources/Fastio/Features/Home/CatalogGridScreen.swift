import SwiftUI

/// Keep the last offset for interrupted gestures as well as normal stops,
/// without publishing frames to SwiftUI.
@MainActor
final class BrowseRowScrollMemory {
    private var latest: CGFloat?
    private var restored = false

    nonisolated static func offset(_ y: CGFloat, top: CGFloat, bottom: CGFloat,
                                   height: CGFloat, viewport: CGFloat) -> CGFloat {
        max(0, min(y + top, height + top + bottom - viewport))
    }

    func observe(_ offset: CGFloat) {
        guard offset.isFinite else { return }
        latest = max(0, offset)
    }

    func save(to loader: CatalogGridLoader) {
        if let latest { loader.scrollOffset = latest }
        latest = nil
        restored = false
    }

    func restore(from loader: CatalogGridLoader) -> CGFloat? {
        guard !restored else { return nil }
        restored = true
        guard loader.scrollOffset > 0 else { return nil }
        latest = loader.scrollOffset
        return latest
    }
}

extension HomeCatalogSection {
    /// Resolve the current manifest for this exact grid, including transport
    /// and required-extra changes. Avoid building every other shelf and title.
    func current(in addons: [InstalledAddon]) -> HomeCatalogSection? {
        guard let source = addons.first(where: { $0.enabled && $0.id == addon.id }),
              id == "\(source.id.uuidString)/\(catalog.type)/\(catalog.id)",
              catalog.type == "movie" || catalog.type == "series",
              let updated = source.manifest?.catalogs.first(where: {
                  $0.type == catalog.type && $0.id == catalog.id && source.isCatalogEnabled($0) && $0.canDiscover
              }) else { return nil }
        return HomeCatalogSection(id: id, title: title, addon: source, catalog: updated)
    }
}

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
    @State private var scrollMemory = BrowseRowScrollMemory()
    @ObservedObject private var settings = Settings.shared
    @FocusState private var focusedCard: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.screenIsActive) private var screenActive
    @State private var compact = true
    @State private var gridWidth: CGFloat = 0

    private var posterWidth: CGFloat { settings.posters.width }
    private var columnCount: Int { max(1, Int((gridWidth + 18) / (posterWidth + 18))) }
    private var cardWidth: CGFloat {
        guard gridWidth > 0 else { return posterWidth }
        return min(posterWidth + 40, max(1, (gridWidth - CGFloat(columnCount - 1) * 18) / CGFloat(columnCount)))
    }
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: posterWidth, maximum: posterWidth + 40), spacing: 18)]
    }

    var body: some View {
        let visible = tabVisible ?? screenActive
        let currentSection = visible ? section.current(in: settings.addons) : nil
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                header
                if loader.failed && loader.items.isEmpty {
                    errorState(currentSection)
                } else if loader.items.isEmpty {
                    if loader.loading { shimmerGrid } else { emptyState }
                } else {
                    let home = settings.home
                    let now = Date()
                    let items = home.hideUnreleased ? loader.items.filter { home.permits($0, now: now) } : loader.items
                    if items.isEmpty { emptyState } else { grid(items) }
                    // Keep the same scroll extent at the bottom during a tab switch.
                    footer(visible ? currentSection : section)
                        .disabled(!visible)
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, compact ? 32 : 48)
            .padding(.top, 36)
            .padding(.bottom, 44)
        }
        .onGeometryChange(for: Bool.self) { $0.size.width + 76 < 1280 } action: { if compact != $0 { compact = $0 } }
        .scrollPosition($scroll)
        .onScrollGeometryChange(for: CGFloat?.self) { geometry in
            guard visible else { return nil }
            return BrowseRowScrollMemory.offset(geometry.contentOffset.y, top: geometry.contentInsets.top,
                                                bottom: geometry.contentInsets.bottom, height: geometry.contentSize.height,
                                                viewport: geometry.containerSize.height)
        } action: { _, offset in
            if let offset { scrollMemory.observe(offset) }
        }
        .onDisappear { scrollMemory.save(to: loader) }
        .background(Theme.canvas)
        .artContext(false)
        .pushedScreenChrome()
        .onExitCommand { dismiss() }
        .task(id: BrowseRowRequest(visible: visible, section: currentSection)) {
            guard visible, !Task.isCancelled else { return }
            if let currentSection {
                await loader.loadFirst(section: currentSection)
                if !Task.isCancelled, let offset = scrollMemory.restore(from: loader) {
                    scroll.scrollTo(y: offset)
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

    private func grid(_ items: [MediaItem]) -> some View {
        let width = cardWidth
        let columnsPerRow = columnCount
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
            ForEach(items.enumerated(), id: \.element.id) { index, item in
                HomePosterCard(
                    item: item, width: width,
                    detailLine: homeFormatRelease(item.releaseInfo, year: item.year),
                    onOpenDetails: onOpenDetails, onPlay: onPlay,
                    rowFocus: $focusedCard, focusID: item.id
                )
                .onMoveCommand { direction in
                    moveFocus(from: index, direction: direction, columns: columnsPerRow, items: items)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if gridWidth != $0 { gridWidth = $0 } }
        .modifier(HomeCardLifetime(axis: .vertical, focused: focusedCard != nil))
    }

    private func moveFocus(from index: Int, direction: MoveCommandDirection, columns: Int, items: [MediaItem]) {
        guard screenActive else { return }
        let step: Int
        switch direction {
        case .left: step = -1
        case .right: step = 1
        case .up: step = -columns
        case .down: step = columns
        @unknown default: return
        }
        guard let next = BrowseRowItems.target(from: index, by: step, count: items.count) else { return }
        focusedCard = items[next].id
    }

    @ViewBuilder
    private func footer(_ currentSection: HomeCatalogSection?) -> some View {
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
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if gridWidth != $0 { gridWidth = $0 } }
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

    private func errorState(_ currentSection: HomeCatalogSection?) -> some View {
        DiscoverEmptyCard(title: "Couldn't load this catalog.",
                          message: "Try again to load titles from \(section.addon.name).",
                          actionLabel: "Retry",
                          onAction: { Task { if let currentSection { await loader.retry(section: currentSection) } } })
    }
}
