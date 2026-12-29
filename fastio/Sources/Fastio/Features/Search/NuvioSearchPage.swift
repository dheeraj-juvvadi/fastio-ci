// Nuvio Desktop 0.1.44-beta, GPL-3.0. SwiftUI adaptation by Fastio, 2026-12-21.
// SearchScreen.kt, SearchDiscoverContent.kt, Components.kt and PosterGridSizing.kt.
// See fastio/Notices/NuvioDesktop.
import SwiftUI

struct NuvioSearchGrid: Equatable {
    let columns: Int
    let width: CGFloat
    let spacing: CGFloat
    let inset: CGFloat

    init(viewport: CGFloat, poster: CGFloat, scale: CGFloat) {
        let density = scale.isFinite && scale > 0 ? min(scale, 3) : 1
        let base = poster.isFinite ? min(196, max(72, poster)) : 126
        inset = 16 * density
        spacing = 12 * density
        let available = max(0, (viewport.isFinite ? min(16_384, viewport) : 0) - 2 * inset)
        columns = max(3, Int((available + spacing) / ((base * 1.4).rounded() * density + spacing)))
        width = max(1, (available - CGFloat(columns - 1) * spacing) / CGFloat(columns))
    }
}

/// Native controls use the desktop layout while sharing the same incremental
/// title index, history, provider pages and playback actions as Fastio Search.
struct NuvioSearchPage: View {
    let scale: CGFloat
    @Binding var query: String
    @FocusState.Binding var focused: Bool
    @ObservedObject var store: DiscoverSearchStore
    let hideUnreleased: Bool
    var highlighted: String?
    let onMoveRecent: (Int) -> Bool
    let onRecentSubmit: () -> Void
    let onOpen: (MediaItem) -> Void
    let onAll: (DiscoverSearchSection) -> Void
    let onRetry: () -> Void

    @ObservedObject private var history = SearchHistoryStore.shared
    @ObservedObject private var addons = AddonStore.shared
    @StateObject private var discover = DiscoverStore()
    @Environment(\.screenIsActive) private var active
    @Environment(\.artworkIsVisible) private var selected
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.nuvioTopNavigation) private var topNavigation
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.catalogCardStyle) private var style
    @State private var scrolled = false
    @State private var playItem: MediaItem?
    @State private var scroll = BrowseScrollMemory()
    @FocusState private var rowFocus: String?

    private var blank: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var phase: ArtworkPhase { ArtworkVisibility.shared.phase.forPane(selected: selected, active: active) }
    private var mayLoad: Bool { phase == .active && mounted && blank }
    private var inset: CGFloat { scale * 16 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if mounted || phase == .covered {
                GeometryReader { geometry in
                    lists(width: geometry.size.width)
                }
                .environment(\.artworkPhase, phase)
                .environment(\.artworkIsVisible, phase != .released)
                .environment(\.mountsBrowseContent, phase != .released)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
        .nuvioControllerContext(active && focused ? .editing : [])
        .onChange(of: mayLoad, initial: true) { _, ready in
            if ready {
                discover.refresh(addons: addons.addons, hideUnreleased: hideUnreleased)
                discover.resumeInterruptedPage()
            } else { discover.suspendPage() }
        }
        .onChange(of: addons.addons) { _, list in
            if mayLoad { discover.refresh(addons: list, hideUnreleased: hideUnreleased) }
        }
        .onChange(of: hideUnreleased) { _, hide in
            if mayLoad { discover.refresh(addons: addons.addons, hideUnreleased: hide) }
        }
        .onChange(of: active, initial: true) { _, enabled in
            if enabled && !SnapshotHarness.isActive && rowFocus == nil { focused = true }
        }
        .onDisappear { discover.suspendPage() }
        .sheet(item: $playItem) { item in
            DetailSheetPage { NavigationStack { DetailScreen(item: item, autoPlay: true) } }
        }
    }

    private var header: some View {
        let title = blank && scrolled ? "Discover" : "Search"
        return VStack(alignment: .leading, spacing: 10 * scale) {
            NuvioBrowseHeader(title: title, scale: scale, topBar: topNavigation) { EmptyView() }
                .contentTransition(.opacity)
                .animation(reduced ? nil : NuvioDesktop.tween(220), value: title)
            HStack(spacing: 8 * scale) {
                TextField("", text: $query, prompt: Text(NuvioText.string("Search movies, shows...")).foregroundColor(Theme.ink3))
                    .textFieldStyle(.plain).font(NuvioDesktop.font(15 * scale))
                    .foregroundStyle(Theme.ink).tint(Theme.lamp)
                    .focused($focused)
                    .accessibilityLabel("Search movies and shows")
                    .onSubmit {
                        if highlighted != nil { onRecentSubmit() }
                        else if let item = firstHit { onOpen(item) }
                        else if !blank && !store.isLoading { onRetry() }
                    }
                    .onKeyPress(.upArrow) { onMoveRecent(-1) ? .handled : .ignored }
                    .onKeyPress(.downArrow) {
                        if blank, onMoveRecent(1) { return .handled }
                        guard let firstHit else { return .ignored }
                        let name = blank ? "discover" : store.desktopSections.first?.id ?? "local"
                        rowFocus = "\(name)/\(firstHit.homeShelfID)"
                        return .handled
                    }
                if !blank {
                    Button { query = ""; focused = true } label: {
                        Image(systemName: "xmark").font(.system(size: 17 * scale))
                            .frame(width: 44 * scale, height: 44 * scale)
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.ink2).accessibilityLabel(NuvioText.string("Clear search"))
                }
            }
            .padding(.leading, inset).padding(.trailing, 6 * scale)
            .frame(height: 56 * scale)
            .background(Theme.raised2, in: RoundedRectangle(cornerRadius: inset))
            .overlay(RoundedRectangle(cornerRadius: inset)
                .strokeBorder(focused ? Theme.lamp : Theme.fill2, lineWidth: (focused ? 2 : 1) * scale))
            .contentShape(Rectangle()).onTapGesture { focused = true }
            .padding(.horizontal, inset)
        }
        .padding(.bottom, 14 * scale)
        .background(Theme.canvas)
    }

    private var firstHit: MediaItem? {
        blank ? discover.items.first : store.desktopSections.first?.items.first ?? store.best.first
    }

    private struct Position: Equatable {
        let scrolled: Bool
        let nearEnd: Bool
    }

    private func lists(width: CGFloat) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12 * scale) {
                    Color.clear.frame(height: 0).padding(.bottom, -12 * scale).id("top")
                    if blank {
                        if focused && !history.visible.isEmpty { recent }
                        discoverPage(width: width)
                    } else {
                        providerRows(width: width)
                    }
                }
                .padding(.bottom, 48 * scale)
                .nuvioStickScrollTarget()
            }
            .restoreBrowseScroll(scroll)
            .onScrollGeometryChange(for: Position.self) { geometry in
                Position(scrolled: geometry.contentOffset.y > 5,
                         nearEnd: geometry.containerSize.height > 0 &&
                         geometry.contentOffset.y > 0 &&
                         geometry.contentOffset.y + geometry.containerSize.height + 600 > geometry.contentSize.height)
            } action: { old, new in
                if new.scrolled != scrolled { scrolled = new.scrolled }
                if new.nearEnd && !old.nearEnd && mayLoad { discover.loadMore() }
            }
            .onChange(of: query) { _, _ in
                if scrolled { reader.scrollTo("top", anchor: .top) }
            }
            .onChange(of: discover.selectedCatalogKey) { _, _ in
                if blank && scrolled { reader.scrollTo("top", anchor: .top) }
            }
        }
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 4 * scale) {
            Text(NuvioText.string("Recent Searches")).font(NuvioDesktop.font(16 * scale, .semibold)).padding(.bottom, 4 * scale)
            ForEach(history.visible, id: \.self) { text in
                HStack(spacing: 8 * scale) {
                    Button { query = text; focused = true } label: {
                        Text(text).font(NuvioDesktop.font(15 * scale)).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    Button { history.remove(text) } label: {
                        Image(systemName: "xmark").foregroundStyle(Theme.ink2)
                            .frame(width: 44 * scale, height: 44 * scale)
                    }.accessibilityLabel(NuvioText.string("Remove recent search") + " " + text)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 4 * scale).padding(.vertical, 6 * scale)
                .background(text == highlighted ? Theme.raised : Theme.canvas, in: RoundedRectangle(cornerRadius: inset))
            }
        }
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, inset).padding(.vertical, 4 * scale)
    }

    @ViewBuilder private func providerRows(width: CGFloat) -> some View {
        let groups = store.desktopSections
        let margin = NuvioHeroLayout.inset(width / scale) * scale
        if groups.isEmpty && !store.best.isEmpty {
            HomeCatalogRowSection(title: NuvioText.string("Top results"), items: store.best, sectionPadding: margin,
                onOpenDetails: onOpen, onPlay: { playItem = $0 }, rowFocus: $rowFocus, rowID: "local")
        }
        ForEach(groups) { section in
            HomeCatalogRowSection(title: localizedTitle(section), items: section.items, sectionPadding: margin,
                onOpenDetails: onOpen, onPlay: { playItem = $0 },
                rowFocus: $rowFocus, rowID: section.id)
                .contextMenu { Button("View all") { onAll(section) } }
                .accessibilityAction(named: Text("View all")) { onAll(section) }
                .padding(.bottom, 12 * scale)
        }
        if store.isLoading || store.isPending {
            skeletons(width: width, count: groups.isEmpty && store.best.isEmpty ? 2 : 1)
        } else if groups.isEmpty && store.best.isEmpty {
            let error = store.emptyReason == .requestFailed
            NuvioBrowseCard(title: NuvioText.string(error ? DiscoverText.searchFailedTitle : DiscoverText.searchNoResultsTitle),
                message: NuvioText.string(store.errorMessage ?? (error ? DiscoverText.searchFailedMessage : DiscoverText.searchNoResultsMessage)),
                scale: scale, actionLabel: error ? DiscoverText.retry : nil, action: onRetry).padding(.horizontal, margin)
        }
    }

    /// Keep addon-supplied names verbatim. Only the app's media suffix is localized.
    private func localizedTitle(_ section: DiscoverSearchSection) -> String {
        let kind = discoverTypeLabel(section.type)
        guard section.title.hasSuffix(" • " + kind) else { return section.title }
        return String(section.title.dropLast(kind.count)) + NuvioText.string(kind)
    }

    @ViewBuilder private func discoverPage(width: CGFloat) -> some View {
        let grid = NuvioSearchGrid(viewport: width, poster: style.width, scale: scale)
        Text(NuvioText.string(DiscoverText.discoverTitle)).font(NuvioDesktop.font(36 * scale))
            .foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader).padding(.horizontal, inset)
        filters
        if let catalog = discover.selectedCatalog {
            Text("\(catalog.addonName) • \(NuvioText.string(discoverTypeLabel(catalog.type)))")
                .font(NuvioDesktop.font(14 * scale))
                .lineLimit(1).foregroundStyle(Theme.ink3).padding(.horizontal, inset)
        }
        let items = discover.items
        if items.isEmpty {
            if discover.isLoading { skeletons(width: width, count: 2) }
            else if let reason = discover.emptyReason { emptyCard(reason) }
        } else {
            ForEach(0..<((items.count + grid.columns - 1) / grid.columns), id: \.self) { row in
                let start = row * grid.columns
                let end = min(start + grid.columns, items.count)
                HStack(alignment: .top, spacing: grid.spacing) {
                    ForEach(items[start..<end], id: \.homeShelfID) { item in
                        HomePosterCard(item: item, width: grid.width, onOpenDetails: onOpen,
                            onPlay: { playItem = $0 }, rowFocus: $rowFocus, focusID: "discover/\(item.homeShelfID)")
                    }
                }
                .environment(\.nuvioBrowseGrid, true)
                .padding(.horizontal, grid.inset)
            }
            if discover.isLoading && mayLoad {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 8 * scale)
            } else if discover.emptyReason == .requestFailed { emptyCard(.requestFailed) }
        }
    }

    private func emptyCard(_ reason: DiscoverEmptyReason) -> some View {
        let copy: (String, String) = switch reason {
        case .noActiveAddons: (DiscoverText.noSourcesTitle, DiscoverText.noSourcesMessage)
        case .noDiscoverCatalogs: (DiscoverText.discoverNoCatalogsTitle, DiscoverText.discoverNoCatalogsMessage)
        case .noResults: (DiscoverText.discoverNoResultsTitle, DiscoverText.discoverNoResultsMessage)
        case .requestFailed: (DiscoverText.discoverFailedTitle, discover.errorMessage ?? DiscoverText.discoverFailedMessage)
        }
        return NuvioBrowseCard(title: NuvioText.string(copy.0), message: NuvioText.string(copy.1), scale: scale,
            actionLabel: reason == .requestFailed ? DiscoverText.retry : nil,
            action: discover.retryPage).padding(.horizontal, inset)
    }

    private var filters: some View {
        let catalog = DiscoverChip(kind: .catalog, owner: discover)
        let genre = DiscoverChip(kind: .genre, owner: discover)
        return ScrollView(.horizontal) {
            HStack(spacing: 8 * scale) {
                chip(label: NuvioText.string(discover.selectedType.map { discoverTypeLabel($0) } ?? DiscoverText.typeLabel),
                     selected: discover.selectedType, options: discover.typeOptions.map {
                    DiscoverChipOption(key: $0, label: NuvioText.string(discoverTypeLabel($0)))
                }, enabled: !discover.typeOptions.isEmpty, select: discover.selectType)
                chip(label: catalog.label, selected: catalog.selectedKey, options: catalog.options,
                     enabled: catalog.enabled, select: discover.selectCatalog)
                chip(label: genre.selectedKey == "" ? NuvioText.string(genre.label) : genre.label, selected: genre.selectedKey, options: genre.options,
                     enabled: genre.enabled) { discover.selectGenre($0.isEmpty ? nil : $0) }
            }
        }.scrollIndicators(.hidden).padding(.horizontal, inset)
    }

    private func chip(label: String, selected: String?, options: [DiscoverChipOption],
                      enabled: Bool, select: @escaping (String) -> Void) -> some View {
        NuvioBrowseChoice(title: label, label: label, selected: selected, options: options,
                          scale: scale, enabled: enabled, select: select)
    }

    private func skeletons(width: CGFloat, count: Int) -> some View {
        let grid = NuvioSearchGrid(viewport: width, poster: style.width, scale: scale)
        let metrics = NuvioPosterMetrics(style: style, scale: scale)
        // A LazyVStack reuses the numeric ID of row 0 when the two
        // placeholders and the first page are sibling ForEach views.
        // Keep this bounded placeholder group one distinct structural
        // child, so real poster rows always mount on the first response.
        return VStack(spacing: 12 * scale) {
            ForEach(0..<count, id: \.self) { _ in
                HStack(spacing: grid.spacing) {
                    ForEach(0..<grid.columns, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: metrics.radius)
                            .fill(Theme.raised2)
                            .frame(width: grid.width, height: grid.width * metrics.size.height / metrics.size.width)
                    }
                }
            }
        }
        .padding(.horizontal, grid.inset)
        .accessibilityHidden(true)
    }
}
