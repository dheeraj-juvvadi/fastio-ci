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

private struct HomeRowEdges: Equatable {
    let leading: Bool
    let trailing: Bool
}

struct HomeHorizontalRow<Content: View>: View {
    let id: String
    let itemIDs: [String]
    var sectionPadding: CGFloat = 24
    var spacing: CGFloat = 18
    var rowFocus: FocusState<String?>.Binding? = nil
    @ViewBuilder var content: (FocusState<String?>.Binding) -> Content
    @FocusState private var localFocus: String?
    @State private var hovering = false
    @State private var scrollIndex = 0
    @State private var edges = HomeRowEdges(leading: false, trailing: false)
    @State private var trailingPadding: CGFloat = 48
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var focus: FocusState<String?>.Binding { rowFocus ?? $localFocus }

    init(id: String, itemIDs: [String], sectionPadding: CGFloat = 24, spacing: CGFloat = 18,
         rowFocus: FocusState<String?>.Binding? = nil,
         @ViewBuilder content: @escaping (FocusState<String?>.Binding) -> Content) {
        self.id = id
        self.itemIDs = itemIDs
        self.sectionPadding = sectionPadding
        self.spacing = spacing
        self.rowFocus = rowFocus
        self.content = content
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: spacing) { content(focus) }
                    .padding(.leading, sectionPadding)
                    .padding(.trailing, trailingPadding)
                    .padding(.vertical, 20)
            }
            .padding(.vertical, -8)
            .onScrollGeometryChange(for: HomeRowEdges.self) { geometry in
                HomeRowEdges(leading: geometry.contentOffset.x > 1,
                             trailing: geometry.contentOffset.x + geometry.containerSize.width
                                < geometry.contentSize.width - 1)
            } action: { _, updated in edges = updated }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.containerSize.width + 76 < 1280 ? 32 : 48
            } action: { _, padding in trailingPadding = padding }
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
                        scrollIndex = max(0, scrollIndex - 3)
                        scroll(to: itemIDs[scrollIndex], proxy: proxy)
                    }.padding(.leading, 4)
                }
            }
            .overlay(alignment: .trailing) {
                if hovering && edges.trailing && itemIDs.count > 1 {
                    Droplet(icon: "chevron.right", size: 32, accessibilityTitle: "Next titles") {
                        scrollIndex = min(itemIDs.count - 1, scrollIndex + 3)
                        scroll(to: itemIDs[scrollIndex], proxy: proxy)
                    }.padding(.trailing, 8)
                }
            }
            .onHover { hovering = $0 }
            .onKeyPress(.leftArrow) { move(-1, proxy: proxy) }
            .onKeyPress(.rightArrow) { move(1, proxy: proxy) }
            .onChange(of: focus.wrappedValue) { _, value in
                if let value, let index = itemIDs.firstIndex(of: value) {
                    scrollIndex = index
                    scroll(to: value, proxy: proxy)
                }
            }
            .onChange(of: itemIDs) { _, ids in scrollIndex = min(scrollIndex, max(0, ids.count - 1)) }
        }
        .preference(key: HomeRowItemsKey.self, value: [id: itemIDs])
        .environment(\.artContext, false)
    }

    private func move(_ direction: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        guard let current = focus.wrappedValue, let index = itemIDs.firstIndex(of: current) else { return .ignored }
        let next = min(max(index + direction, 0), itemIDs.count - 1)
        focus.wrappedValue = itemIDs[next]
        scroll(to: itemIDs[next], proxy: proxy)
        return .handled
    }

    private func scroll(to id: String, proxy: ScrollViewProxy) {
        if reduceMotion { proxy.scrollTo(id, anchor: .leading) }
        else { withAnimation(Motion.sheet) { proxy.scrollTo(id, anchor: .leading) } }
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
            HomeHorizontalRow(id: identity, itemIDs: items.map { "\(identity)/\($0.id)" },
                              sectionPadding: sectionPadding, rowFocus: rowFocus) { focus in
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        HomePosterCard(
                            item: item,
                            width: 168,
                            onOpenDetails: onOpenDetails,
                            onPlay: onPlay, rowFocus: focus, focusID: "\(identity)/\(item.id)",
                            recommendation: recommendations.indices.contains(index) ? recommendations[index] : nil,
                            recommendationRow: identity, recommendationSlot: index
                        )
                        .id("\(identity)/\(item.id)")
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
    @ObservedObject private var settings = Settings.shared

    /// The catalog name already carries its type ("Popular movies."); a
    /// user-renamed shelf title is shown exactly as typed. The Top 10 shelf
    /// uses the spec §6 title in place of its plain one.
    private var displayTitle: String { isTop10 ? "Top 10 this week." : section.title }

    var body: some View {
        Group {
            if let loaded = loader.items {
                let items = Array(loaded.filter { settings.home.permits($0) }.prefix(18))
                if items.isEmpty {
                    emptyRow
                } else if isTop10 {
                    HomeTop10RowSection(
                        title: displayTitle,
                        items: Array(items.prefix(10)),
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
                            { if let item = loaded.filter({ settings.home.permits($0) }).randomElement() { action(item) } }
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
        .task(id: section.requestIdentity) { await loader.load(section) }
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
                    Task { await loader.retry(section) }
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

    private var emptyRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(displayTitle)
                .jbs(20, .bold)
                .foregroundStyle(Theme.textPrimary)
            Text("This catalog returned no titles.")
                .jbs(13, .regular)
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(.horizontal, sectionPadding)
    }
}
