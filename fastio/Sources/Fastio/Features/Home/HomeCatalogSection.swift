import FastioRecsBridge
import SwiftUI
import Combine

// MARK: - Home catalog section model
//
// Port of the `HomeCatalogSection` model (HomeCatalogSection.kt) plus
// `homeSectionHorizontalPaddingForWidth` (HomeSectionLayout.kt). One section
// per enabled movie/series catalog across the installed addons.

/// Home v2 §"one voice": a shelf title is the catalog name plus its type,
/// sentence case with a full stop — "Popular movies.", "Featured series.".
func homeShelfTitle(name: String, type: String) -> String {
    let kind = type == "movie" ? "movies" : "series"
    var base = name.trimmingCharacters(in: .whitespacesAndNewlines)
    while base.hasSuffix(".") { base.removeLast() }
    let sentence = base.isEmpty ? kind : base.prefix(1).uppercased() + base.dropFirst()
    if sentence.lowercased().hasSuffix(kind) { return sentence + "." }
    return "\(sentence) \(kind)."
}

struct HomeCatalogSection: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let addon: InstalledAddon
    let catalog: AddonCatalog

    static func sections(from settings: Settings) -> [HomeCatalogSection] {
        sections(addons: settings.addons.filter { $0.enabled })
    }

    /// One section per enabled movie/series catalog. Catalogs that require an
    /// extra we cannot satisfy (Cinemeta "Last videos"/"Calendar videos") are
    /// filtered out exactly as Discover does.
    static func sections(addons: [InstalledAddon]) -> [HomeCatalogSection] {
        addons.flatMap { addon in
            (addon.manifest?.catalogs ?? [])
                .filter { catalog in
                    (catalog.type == "movie" || catalog.type == "series")
                        && addon.isCatalogEnabled(catalog)
                        && catalog.canDiscover
                }
                .map { catalog in
                    HomeCatalogSection(
                        id: "\(addon.id.uuidString)/\(catalog.type)/\(catalog.id)",
                        title: homeShelfTitle(name: catalog.name ?? catalog.id,
                                             type: catalog.type),
                        addon: addon,
                        catalog: catalog
                    )
                }
        }
    }

    /// Manifest advertises the `skip` extra -> grid pagination is offered.
    var supportsSkip: Bool {
        catalog.extra?.contains { $0.name.lowercased() == "skip" } ?? false
    }

    /// A catalog that calls itself trending (an explicit Top 10 source).
    var isTrending: Bool {
        "\(catalog.id) \(catalog.name ?? "")".lowercased().contains("trending")
    }

    /// Exactly one shelf is the ranked Top 10: the trending catalog if any,
    /// otherwise Cinemeta's movie catalog with id "top". That shelf then
    /// renders as "Top 10 this week.", never as both it and a plain row.
    static func top10ID(among sections: [HomeCatalogSection]) -> String? {
        if let trending = sections.first(where: \.isTrending) { return trending.id }
        return sections.first {
            $0.catalog.type == "movie" && $0.catalog.id.lowercased() == "top"
        }?.id
    }
}

func homeSectionHorizontalPadding(_ width: CGFloat) -> CGFloat {
    24
}

struct HomeRowItemsKey: PreferenceKey {
    static var defaultValue: [String: [String]] = [:]
    static func reduce(value: inout [String: [String]], nextValue: () -> [String: [String]]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

extension MediaItem {
    /// A provider can return a film and a series with the same numeric ID.
    var homeShelfID: String { "\(type.rawValue):\(id)" }
}

/// Scroll targets report actual cards, including the variable-width Top 10.
/// Keep the visible IDs out of Observation so panning never rebuilds a shelf.
@MainActor
final class HomeRowCursor {
    private(set) var visible: Set<String> = []

    func received(_ ids: [String]) {
        visible = Set(ids)
    }

    func page(in items: [String], from fallback: Int, direction: Int) -> Int? {
        guard !items.isEmpty else { return nil }
        let indices = items.indices.filter { visible.contains(items[$0]) }
        let origin = indices.first ?? min(max(0, fallback), items.count - 1)
        let step = indices.isEmpty ? 3 : max(1, indices.count - 1)
        return min(max(origin + (direction < 0 ? -step : step), 0), items.count - 1)
    }

    func neighbor(in items: [String], from index: Int, direction: Int) -> Int? {
        guard items.indices.contains(index) else { return nil }
        if !visible.isEmpty, !visible.contains(items[index]) {
            let target = direction > 0 ? items.firstIndex(where: visible.contains) : items.lastIndex(where: visible.contains)
            if let target { return target }
        }
        return BrowseRowItems.target(from: index, by: direction, count: items.count)
    }
}

struct HomeCardFocus: ViewModifier {
    var rowFocus: FocusState<String?>.Binding?
    var localFocus: FocusState<Bool>.Binding
    let id: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if let rowFocus { content.focused(rowFocus, equals: id) }
        else { content.focused(localFocus) }
    }
}

/// Scroll deltas within a shelf produce the same value until an edge or
/// the responsive padding threshold changes.
struct BrowseRowViewport: Equatable {
    let leading: Bool
    let trailing: Bool
    let trailingPadding: CGFloat

    init(offset: CGFloat, width: CGFloat, contentWidth: CGFloat) {
        leading = offset > 1
        trailing = offset + width < contentWidth - 1
        trailingPadding = width + 76 < 1280 ? 32 : 48
    }
}

/// Retained tabs must not start a replacement fetch or clear a grid
/// merely because its selected source is temporarily not being resolved.
enum BrowseRowRequest: Equatable {
    case hidden
    case removed
    case catalog(HomeCatalogRequestIdentity)

    init(visible: Bool, section: HomeCatalogSection?) {
        guard visible else { self = .hidden; return }
        guard let section else { self = .removed; return }
        self = .catalog(section.requestIdentity)
    }
}

enum BrowseRowItems {
    /// A provider may return hundreds of titles even on its first page.
    /// Only the first visible shelf is needed here. Shuffle keeps the full page.
    static func preview(_ items: [MediaItem], limit: Int,
                        permits: (MediaItem) -> Bool) -> [MediaItem] {
        guard limit > 0 else { return [] }
        var result: [MediaItem] = []
        result.reserveCapacity(min(limit, items.count))
        for item in items where permits(item) {
            result.append(item)
            if result.count == limit { break }
        }
        return result
    }

    static func target(from index: Int, by step: Int, count: Int) -> Int? {
        guard index >= 0, index < count, step >= -index, step < count - index else { return nil }
        return index + step
    }
}

struct HomeHorizontalRow<Content: View>: View {
    let id: String
    let itemIDs: [String]
    let releasesPosters: Bool
    var sectionPadding: CGFloat = 24
    var spacing: CGFloat = 18
    var rowFocus: FocusState<String?>.Binding? = nil
    let trailingPadding: CGFloat?
    @ViewBuilder var content: (FocusState<String?>.Binding) -> Content
    @FocusState private var localFocus: String?
    @State private var hovering = false
    @State private var scrollIndex = 0
    @State private var cursor: HomeRowCursor
    private struct Start: Hashable { let row: String }
    @State private var edges = BrowseRowViewport(offset: 0, width: 1280, contentWidth: 0)
    @Environment(\.horizontalBrowseMemory) private var horizontalMemory
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.screenIsActive) private var screenActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var focus: FocusState<String?>.Binding { rowFocus ?? $localFocus }

    init(id: String, itemIDs: [String], sectionPadding: CGFloat = 24, spacing: CGFloat = 18,
         rowFocus: FocusState<String?>.Binding? = nil,
         releasesPosters: Bool = false, trailingPadding: CGFloat? = nil,
         cursor: HomeRowCursor? = nil,
         @ViewBuilder content: @escaping (FocusState<String?>.Binding) -> Content) {
        _cursor = State(initialValue: cursor ?? HomeRowCursor())
        self.id = id
        self.itemIDs = itemIDs
        self.releasesPosters = releasesPosters
        self.trailingPadding = trailingPadding
        self.sectionPadding = sectionPadding
        self.spacing = spacing
        self.rowFocus = rowFocus
        self.content = content
    }

    var body: some View {
        let visible = tabVisible ?? screenActive
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                if releasesPosters {
                    cards.modifier(HomeCardLifetime(axis: .horizontal,
                        focused: focus.wrappedValue.map(itemIDs.contains) == true))
                } else {
                    // Continue Watching owns dialogs and its artwork fallback
                    // history. Preserve both, including on a covered window.
                    cards
                }
            }
            .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.6) { ids in
                if visible { cursor.received(ids) }
            }
            .restoreHorizontalBrowseScroll(horizontalMemory, pageIndex: $scrollIndex, pageCount: itemIDs.count)
            .padding(.vertical, -8)
            .onScrollGeometryChange(for: BrowseRowViewport?.self) { geometry in
                guard visible else { return nil }
                return BrowseRowViewport(offset: geometry.contentOffset.x, width: geometry.containerSize.width,
                                         contentWidth: geometry.contentSize.width)
            } action: { _, updated in
                if let updated, edges != updated { edges = updated }
            }
            .mask {
                HStack(spacing: 0) {
                    if edges.leading {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 20)
                    }
                    Color.black
                    if edges.trailing {
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 40)
                    }
                }
            }
            .overlay(alignment: .leading) {
                if hovering && edges.leading && !itemIDs.isEmpty {
                    Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Previous titles") {
                        page(-1, proxy: proxy)
                    }.padding(.leading, 4)
                }
            }
            .overlay(alignment: .trailing) {
                if hovering && edges.trailing && itemIDs.count > 1 {
                    Droplet(icon: "chevron.right", size: 32, accessibilityTitle: "Next titles") {
                        page(1, proxy: proxy)
                    }.padding(.trailing, 8)
                }
            }
            .onHover { if hovering != $0 { hovering = $0 } }
            .onKeyPress(.leftArrow) { move(-1, proxy: proxy) }
            .onKeyPress(.rightArrow) { move(1, proxy: proxy) }
            .onChange(of: focus.wrappedValue) { previous, value in
                guard screenActive, let value, value.hasPrefix(id + "/"),
                      let index = itemIDs.firstIndex(of: value) else { return }
                if index == scrollIndex, previous?.hasPrefix(id + "/") == true { return }
                if index != scrollIndex { scrollIndex = index }
                scroll(to: value, proxy: proxy)
            }
            .onChange(of: itemIDs) { _, ids in
                if scrollIndex >= ids.count && scrollIndex > 0 { scrollIndex = max(0, ids.count - 1) }
            }
        }
        .preference(key: HomeRowItemsKey.self, value: [id: itemIDs])
        .environment(\.artContext, false)
    }

    private var cards: some View {
        LazyHStack(alignment: .top, spacing: spacing) { content(focus) }
            .scrollTargetLayout()
            .padding(.leading, sectionPadding)
            .padding(.trailing, trailingPadding ?? edges.trailingPadding)
            .padding(.vertical, 20)
            .id(Start(row: id))
    }

    private func page(_ step: Int, proxy: ScrollViewProxy) {
        guard tabVisible ?? screenActive,
              let next = cursor.page(in: itemIDs, from: scrollIndex, direction: step) else { return }
        if scrollIndex != next { scrollIndex = next }
        scroll(to: itemIDs[next], proxy: proxy)
    }

    private func move(_ direction: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        guard screenActive, let current = focus.wrappedValue,
              let index = itemIDs.firstIndex(of: current) else { return .ignored }
        guard let next = cursor.neighbor(in: itemIDs, from: index, direction: direction) else { return .handled }
        // Scroll even when the destination is still outside the lazy stack.
        // The ensuing focus change must not start a second animation.
        if scrollIndex != next { scrollIndex = next }
        focus.wrappedValue = itemIDs[next]
        scroll(to: itemIDs[next], proxy: proxy)
        return .handled
    }

    private func scroll(to id: String, proxy: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : Motion.sheet) {
            if itemIDs.first == id { proxy.scrollTo(Start(row: self.id), anchor: .leading) }
            else { proxy.scrollTo(id, anchor: .leading) }
        }
    }
}

/// `formatReleaseDateForDisplay` (ReleaseDateDisplay.kt) with a year fallback:
/// "2017-05-01" -> "2017", "2017" -> "2017", ranges pass through unchanged.
func homeFormatRelease(_ releaseInfo: String?, year: Int?) -> String? {
    if let raw = releaseInfo?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
        if raw.count == 4, raw.allSatisfy(\.isNumber) { return raw }
        if raw.count >= 5, raw.prefix(4).allSatisfy(\.isNumber), raw.dropFirst(4).first == "-" {
            return String(raw.prefix(4))
        }
        return raw
    }
    return year.map(String.init)
}

// MARK: - Row loader
//
// Per-section lazily-loaded page of 30 metas (mirrors the old CatalogLoader,
// kept so LazyVStack rows only fetch once scrolled into view).

// MARK: - One poster row (header + horizontal shelf)

struct HomeCatalogRowSection: View {
    let title: String
    let items: [MediaItem]
    var sectionPadding: CGFloat = 28
    var onSeeAll: (() -> Void)? = nil
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onShuffle: (() -> Void)? = nil
    var onPlay: ((MediaItem) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding? = nil
    var rowID: String? = nil
    var recommendations: [RecsPage.Card] = []

    private var identity: String { rowID ?? title }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            HomeHorizontalRow(id: identity, itemIDs: items.map { "\(identity)/\($0.homeShelfID)" },
                              sectionPadding: sectionPadding, rowFocus: rowFocus, releasesPosters: true) { focus in
                    ForEach(items.enumerated(), id: \.element.homeShelfID) { index, item in
                        HomePosterCard(
                            item: item,
                            width: 168,
                            onOpenDetails: onOpenDetails,
                            onPlay: onPlay, rowFocus: focus, focusID: "\(identity)/\(item.homeShelfID)",
                            recommendation: recommendations.indices.contains(index) ? recommendations[index] : nil,
                            recommendationRow: identity, recommendationSlot: index
                        )
                        .id("\(identity)/\(item.homeShelfID)")
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.artContext, false)
    }

    private var header: some View {
        RowHeader(title: title, action: onSeeAll) {
            if let onShuffle {
                Droplet(icon: "shuffle", size: 32, accessibilityTitle: "Shuffle \(title)", action: onShuffle)
                    .help("Play a random title").disabled(items.isEmpty)
            }
        }
        .padding(.horizontal, sectionPadding)
    }
}

// MARK: - Lazy container (row / skeleton / error / empty)

struct HomeCatalogSectionView: View {
    let section: HomeCatalogSection
    var sectionPadding: CGFloat = 28
    /// True when this section is the single ranked Top 10 shelf.
    var isTop10: Bool = false
    var onSeeAll: ((HomeCatalogSection) -> Void)? = nil
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onShuffle: ((MediaItem) -> Void)? = nil
    var onPlay: ((MediaItem) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding? = nil

    @StateObject private var loader = HomeCatalogLoader()
    @State private var retryID = 0
    @Environment(\.mountsBrowseContent) private var mounted
    @ObservedObject private var settings = Settings.shared
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.screenIsActive) private var screenActive

    /// The catalog name already carries its type ("Popular movies."); a
    /// user-renamed shelf title is shown exactly as typed. The Top 10 shelf
    /// uses the spec §6 title in place of its plain one.
    private var displayTitle: String { isTop10 ? "Top 10 this week." : section.title }

    var body: some View {
        let visible = tabVisible ?? screenActive
        let request = HomeCatalogShelfRequest(visible: visible && mounted, section: section,
            profile: settings.activeProfileID, isTop10: isTop10,
            hideUnreleased: settings.home.hideUnreleased, retryID: retryID)
        Group {
            if let loaded = loader.items {
                let home = settings.home
                let now = Date()
                let items = BrowseRowItems.preview(loaded, limit: isTop10 ? 10 : 18) { home.permits($0, now: now) }
                if items.isEmpty {
                    if loader.isFilling { placeholderRow }
                    else { emptyRow(filtered: !loaded.isEmpty) }
                } else if isTop10 {
                    HomeTop10RowSection(
                        title: displayTitle,
                        items: items,
                        sectionPadding: sectionPadding,
                        onSeeAll: onSeeAll.map { callback in { callback(section) } },
                        onOpenDetails: onOpenDetails,
                        onPlay: onPlay, rowFocus: rowFocus, rowID: section.id
                    )
                } else {
                    HomeCatalogRowSection(
                        title: displayTitle,
                        items: items,
                        sectionPadding: sectionPadding,
                        onSeeAll: onSeeAll.map { callback in { callback(section) } },
                        onOpenDetails: onOpenDetails,
                        onShuffle: onShuffle.map { action in
                            {
                                let preferences = settings.home
                                if let item = loaded.filter({ preferences.permits($0) }).randomElement() { action(item) }
                            }
                        },
                        onPlay: onPlay, rowFocus: rowFocus, rowID: section.id
                    )
                }
            } else if loader.failure != nil {
                errorRow
            } else {
                placeholderRow
            }
        }
        .task(id: request) {
            await loader.load(section, shelf: request)
            guard !Task.isCancelled, request.visible, section.catalog.type == "movie",
                  let owner = request.profile, let movies = loader.items else { return }
            ForYouHost.shared.rememberShelfArtwork(movies, profile: owner)
        }
        .environment(\.artContext, false)
    }

    private var placeholderRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            HomeShimmer(corner: 4)
                .frame(width: 128, height: 16)
                .padding(.horizontal, sectionPadding)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(0..<7, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 8) {
                            HomeShimmer(corner: Radius.artwork).frame(width: 168, height: 252)
                            HomeShimmer(corner: 4).frame(width: 120, height: 12)
                        }
                    }
                }
                .padding(.horizontal, sectionPadding)
                .padding(.vertical, 6)
            }
        }
        .allowsHitTesting(false)
    }

    private var errorRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(displayTitle)
                .jbs(20, .bold)
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, sectionPadding)
            HStack(spacing: 14) {
                Image(systemName: loader.failure == .offline ? "wifi.slash" : "exclamationmark.triangle")
                    .foregroundStyle(Theme.textTertiary)
                Text(failureText)
                    .jbs(13, .regular)
                    .foregroundStyle(Theme.textSecondary)
                PillButton(title: "Retry", icon: "arrow.clockwise", height: 32) {
                    retryID += 1
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, sectionPadding)
        }
    }

    private var failureText: String {
        switch loader.failure {
        case .offline:
            return "You're offline. Check your connection, then retry."
        case .http(let status) where status == 404:
            return "\(section.addon.name) no longer serves this catalog."
        case .http(let status):
            return "\(section.addon.name) returned HTTP \(status)."
        case .addonUnavailable:
            return "This addon isn't available. Reinstall it in Settings → Addons."
        default:
            return "Couldn't load this catalog from \(section.addon.name)."
        }
    }

    private func emptyRow(filtered: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(displayTitle)
                .jbs(20, .bold)
                .foregroundStyle(Theme.textPrimary)
            Text(filtered ? "No released titles on this shelf yet." : "This catalog returned no titles.")
                .jbs(13, .regular)
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(.horizontal, sectionPadding)
    }
}
