import FastioRecsBridge
import Foundation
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
    private var posterRange: Range<Int>?

    func received(_ ids: [String]) {
        posterRange = nil
        visible = Set(ids)
    }

    func received(_ range: Range<Int>, in items: [String]) {
        posterRange = range
        refresh(items)
    }

    func refresh(_ items: [String]) {
        guard let posterRange else { return }
        visible = Set(items[posterRange.clamped(to: items.indices)])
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

/// A uniform shelf can derive the 60% threshold directly from its clip.
/// Variable-width rows (including Top 10) keep SwiftUI's target tracking.
struct HomeRowMeasurement: Equatable {
    let edges: BrowseRowViewport
    let posters: Range<Int>?

    static func visiblePosters(left: CGFloat, right: CGFloat, count: Int) -> Range<Int> {
        visibleRange(left: left, right: right, count: count, metrics: .legacy)
    }

    static func visibleRange(left: CGFloat, right: CGFloat, count: Int,
                             metrics: NuvioPosterMetrics) -> Range<Int> {
        guard left.isFinite, right.isFinite, right > left, count > 0 else { return 0..<0 }
        let width = metrics.size.width
        let step = metrics.step
        guard right - left >= width * 0.6 else { return 0..<0 }
        let first = ceil((left - width * 0.4) / step)
        let end = floor((right - width * 0.6) / step) + 1
        let lower = min(CGFloat(count), max(0, first))
        return Int(lower)..<Int(min(CGFloat(count), max(lower, end)))
    }
}

private struct HomeVariableTargets: ViewModifier {
    let enabled: Bool
    let visible: Bool
    let cursor: HomeRowCursor

    func body(content: Content) -> some View {
        if enabled {
            content.onScrollTargetVisibilityChange(idType: String.self, threshold: 0.6) { ids in
                if visible { cursor.received(ids) }
            }
        } else {
            content
        }
    }
}


private struct HomeRowEdgeMask: ViewModifier {
    let enabled: Bool
    let edges: BrowseRowViewport

    func body(content: Content) -> some View {
        if enabled {
            content.mask {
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
        } else {
            content
        }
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
    let desktopOverdraw: CGFloat?
    let backing: HomeShelfArtwork?
    @ViewBuilder var content: (FocusState<String?>.Binding) -> Content
    @FocusState private var localFocus: String?
    @State private var hovering = false
    @State private var scrollIndex = 0
    @State private var cursor: HomeRowCursor
    @State private var desktopPan: NuvioShelfPan?
    @Environment(\.nuvioDesktopScale) private var desktopScale
    private struct Start: Hashable { let row: String }
    @State private var edges = BrowseRowViewport(offset: 0, width: 1280, contentWidth: 0)
    @Environment(\.horizontalBrowseMemory) private var horizontalMemory
    @Environment(\.homeScrollActivity) private var homeScroll
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.screenIsActive) private var screenActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var focus: FocusState<String?>.Binding { rowFocus ?? $localFocus }

    init(id: String, itemIDs: [String], sectionPadding: CGFloat = 24, spacing: CGFloat = 18,
         rowFocus: FocusState<String?>.Binding? = nil,
         releasesPosters: Bool = false, trailingPadding: CGFloat? = nil,
         desktopOverdraw: CGFloat? = nil, cursor: HomeRowCursor? = nil, backing: HomeShelfArtwork? = nil,
         @ViewBuilder content: @escaping (FocusState<String?>.Binding) -> Content) {
        _cursor = State(initialValue: cursor ?? HomeRowCursor())
        self.id = id
        self.itemIDs = itemIDs
        self.releasesPosters = releasesPosters
        self.trailingPadding = trailingPadding
        self.desktopOverdraw = desktopOverdraw
        self.backing = backing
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
            .modifier(HomeVariableTargets(enabled: backing == nil, visible: visible, cursor: cursor))
            .onScrollPhaseChange { _, phase in homeScroll?.update(phase, source: cursor) }
            .onDisappear { homeScroll?.update(.idle, source: cursor) }
            .restoreHorizontalBrowseScroll(horizontalMemory, pageIndex: $scrollIndex, pageCount: itemIDs.count)
            .padding(.vertical, desktopOverdraw == nil ? -8 : 0)
            .onScrollGeometryChange(for: HomeRowMeasurement?.self) { geometry in
                guard visible else { return nil }
                let x = geometry.contentOffset.x
                let width = geometry.containerSize.width
                let viewport = BrowseRowViewport(offset: x, width: width, contentWidth: geometry.contentSize.width)
                let range = backing == nil ? nil : HomeRowMeasurement.visibleRange(
                    left: x + geometry.contentInsets.leading - sectionPadding,
                    right: x + width - geometry.contentInsets.trailing - sectionPadding,
                    count: itemIDs.count, metrics: backing?.metrics ?? .legacy)
                return HomeRowMeasurement(edges: viewport, posters: range)
            } action: { _, updated in
                guard let updated else { return }
                if edges != updated.edges { edges = updated.edges }
                if let range = updated.posters {
                    cursor.received(range, in: itemIDs)
                }
            }
            .modifier(HomeRowEdgeMask(enabled: desktopScale == nil, edges: edges))
            .onChange(of: desktopScale != nil && screenActive && visible, initial: true) { _, install in
                if install && desktopPan == nil { desktopPan = NuvioShelfPan() }
                else if !install, let desktopPan {
                    desktopPan.install(nil)
                    self.desktopPan = nil
                }
            }
            // Crop the horizontal edges before undoing the hover inset.
            // Otherwise the shelf mask clips the last line of the release year.
            .padding(.vertical, -(desktopOverdraw ?? 0))
            .overlay(alignment: .leading) {
                if hovering && edges.leading && !itemIDs.isEmpty {
                    if let desktopScale { NuvioShelfArrow(next: false, scale: desktopScale) { page(-1, proxy: proxy) } }
                    else {
                        Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Previous titles") {
                            page(-1, proxy: proxy)
                        }.padding(.leading, 4)
                    }
                }
            }
            .overlay(alignment: .trailing) {
                if hovering && edges.trailing && itemIDs.count > 1 {
                    if let desktopScale { NuvioShelfArrow(next: true, scale: desktopScale) { page(1, proxy: proxy) } }
                    else {
                        Droplet(icon: "chevron.right", size: 32, accessibilityTitle: "Next titles") {
                            page(1, proxy: proxy)
                        }.padding(.trailing, 8)
                    }
                }
            }
            .onHomeHover { if hovering != $0 { hovering = $0 } }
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
                if backing != nil { cursor.refresh(ids) }
                if scrollIndex >= ids.count && scrollIndex > 0 { scrollIndex = max(0, ids.count - 1) }
            }
        }
        .preference(key: HomeRowItemsKey.self, value: [id: itemIDs])
        .environment(\.artContext, false)
    }

    private var cards: some View {
        LazyHStack(alignment: .top, spacing: spacing) { content(focus) }
            .scrollTargetLayout(isEnabled: backing == nil)
            .background {
                if let backing { backing.allowsHitTesting(false).accessibilityHidden(true) }
                if let desktopPan, let desktopScale {
                    NuvioShelfPanAnchor(pan: desktopPan, scale: desktopScale, reduced: reduceMotion)
                        .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .padding(.leading, sectionPadding)
            .padding(.trailing, trailingPadding ?? edges.trailingPadding)
            .padding(.vertical, desktopOverdraw ?? 20)
            .id(Start(row: id))
    }

    private func page(_ step: Int, proxy: ScrollViewProxy) {
        guard tabVisible ?? screenActive else { return }
        if let desktopPan, desktopPan.page(step, leading: sectionPadding, trailing: trailingPadding ?? sectionPadding) { return }
        guard let next = cursor.page(in: itemIDs, from: scrollIndex, direction: step) else { return }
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
        // SwiftUI's proxy has no cancellation handle for a wheel event on
        // another row. Only the native, interruptible reveals animate on Home.
        withAnimation(reduceMotion || homeScroll != nil ? nil : Motion.sheet) {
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

struct HomeShelfGeometry: Equatable {
    static let posterWidth: CGFloat = 168
    let width: CGFloat
    let artHeight: CGFloat
    let reservesLabel: Bool
    let corner: CGFloat
    let height: CGFloat
    let step: CGFloat
    let artOrigin: CGFloat

    init(style: PosterCustomization, ranked: Bool = false, scale: CGFloat? = nil) {
        let metrics = NuvioPosterMetrics(style: style, scale: scale)
        width = ranked ? 150 : metrics.size.width
        artHeight = ranked ? 225 : metrics.size.height
        reservesLabel = !ranked && metrics.labels
        corner = ranked ? Radius.artwork : metrics.radius
        height = ranked ? 293 : metrics.height
        step = ranked ? 168 : metrics.step
        artOrigin = ranked ? 56 : metrics.header + metrics.headerGap + (metrics.top - metrics.overlap)
    }
}

/// Probe one extra *permitted* title without scanning the entire catalogue
/// when its page is long. Grid access through the header stays available.
struct HomeShelfPreview {
    let items: [MediaItem]
    let hasOverflow: Bool

    init<Items: Sequence>(_ source: Items, limit: Int, permits: (MediaItem) -> Bool) where Items.Element == MediaItem {
        var preview = [MediaItem]()
        preview.reserveCapacity(max(0, min(limit, source.underestimatedCount)))
        var overflow = false
        for item in source where permits(item) {
            guard preview.count < limit else { overflow = true; break }
            preview.append(item)
        }
        items = preview
        hasOverflow = overflow
    }
}

/// A visibility crossing only changes the priority sampled by outstanding
/// image work. The row, gesture handlers and painted tiles stay mounted.
struct HomeShelfDemand: ViewModifier {
    let id: String
    let first: Bool
    @Environment(\.homeScrollActivity) private var page
    @State private var demand = ArtworkDemand()

    func body(content: Content) -> some View {
        let track = !first && page != nil
        content
            .environment(\.artworkDemand, track ? demand : nil)
            .background {
                if track {
                    HomeShelfMarker(id: id) { [demand] in demand.setVisible($0) }
                }
            }
    }
}

struct HomeCatalogRowSection: View {
    let title: String
    let items: [MediaItem]
    var sectionPadding: CGFloat = 28
    var onSeeAll: (() -> Void)? = nil
    var showSeeAll = true
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onShuffle: (() -> Void)? = nil
    var onPlay: ((MediaItem) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding? = nil
    var rowID: String? = nil
    var recommendations: [RecsPage.Card] = []
    @Environment(\.catalogCardStyle) private var style
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @Environment(\.artworkPhase) private var artworkPhase
    @Environment(\.artworkDemand) private var demand
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.screenIsActive) private var active
    @VisibleArtworkRevision private var revision
    @State private var effects = HomeShelfArtwork.Effects()
    @State private var needsAnimationPlayer = false

    private var identity: String { rowID ?? title }
    @State private var lane = HomePosterLane.Controller()
    @State private var retained = false
    @State private var paging = BrowseHorizontalScrollMemory()
    @Environment(\.horizontalBrowseMemory) private var memory
    @Environment(\.homeScrollActivity) private var page
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        if page == nil || voiceOver {
            row
        } else if style.artSource == .pictorium || style.templateRevision != nil {
            row.modifier(HomeProviderArtworkWindow(id: identity))
        } else if HomeShelfArtwork.supports(style) && !needsAnimationPlayer && direction == .leftToRight {
            row.environment(\.horizontalBrowseMemory, memory ?? paging)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if retained || rowFocus?.wrappedValue?.hasPrefix(identity + "/") == true {
                    row.environment(\.horizontalBrowseMemory, memory ?? paging)
                } else {
                    Color.clear.frame(height: HomeShelfGeometry(style: style, scale: desktopScale).height)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .background(HomeShelfMarker(id: identity, window: .custom) { if retained != $0 { retained = $0 } })
        }
    }

    private var row: some View {
        let fast = !needsAnimationPlayer && direction == .leftToRight &&
            HomeShelfArtwork.supports(style) && (recommendations.isEmpty || recommendations.count == items.count)
        let metrics = NuvioPosterMetrics(style: style, scale: desktopScale)
        let covered = artworkPhase?.forPane(selected: tabVisible, active: active) == .covered
        let drawing = fast ? HomeShelfArtwork(
            items: items, revision: covered ? ArtworkVisibility.shared.profileRevision : revision,
            scale: scale, reduceMotion: reduceMotion,
            diskOnly: !recommendations.isEmpty, effects: effects,
            onAnimated: { if !needsAnimationPlayer { needsAnimationPlayer = true } },
            metrics: metrics, covered: covered
        ) : nil
        return VStack(alignment: .leading, spacing: metrics.headerGap) {
            header
            if let drawing, page != nil, !voiceOver {
                HomePosterLane(artwork: drawing, id: identity, padding: sectionPadding,
                               recommendations: recommendations, open: onOpenDetails, play: onPlay, controller: lane,
                               membership: desktopScale != nil && drawing.revision != nil ? NuvioPosterMembership.shared.index : nil,
                               showLibrary: style.showLibraryBadge)
                    .frame(height: metrics.laneHeight)
                    .background(HomeShelfMarker(id: identity, window: .row) { [lane, demand] near in
                        ArtworkDemand.$current.withValue(demand) { lane.setVisible(near) }
                    })
                    .background(HomeShelfMarker(id: identity, window: .artwork) { [lane, demand] near in
                        ArtworkDemand.$current.withValue(demand) { lane.prepareArtwork(near) }
                    })
                    .background {
                        if !recommendations.isEmpty {
                            HomeShelfMarker(id: identity, threshold: 0.5) { [lane] in lane.seen($0) }
                        }
                    }
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point): lane.track(point)
                        case .ended: lane.track(nil)
                        }
                    }
                    .overlay {
                        HomePosterOverlay(controller: lane, items: items,
                            previews: recommendations.isEmpty && (onOpenDetails != nil || onPlay != nil) ? style.previews : nil,
                            scale: reduceMotion ? 1 : metrics.hoverScale, metrics: metrics)
                    }
                    .padding(.vertical, -metrics.overlap)
                    .preference(key: HomeRowItemsKey.self, value: [identity: items.map { "\(identity)/\($0.homeShelfID)" }])
            } else {
                HomeHorizontalRow(id: identity, itemIDs: items.map { "\(identity)/\($0.homeShelfID)" },
                                  sectionPadding: sectionPadding, spacing: metrics.spacing,
                                  rowFocus: rowFocus, releasesPosters: true, trailingPadding: desktopScale == nil ? nil : sectionPadding,
                                  desktopOverdraw: desktopScale == nil ? nil : metrics.top, backing: drawing) { focus in
                        ForEach(items.enumerated(), id: \.element.homeShelfID) { index, item in
                            let key = "\(identity)/\(item.homeShelfID)"
                            HomePosterCard(
                                item: item, width: metrics.size.width,
                                onOpenDetails: onOpenDetails, onPlay: onPlay, rowFocus: focus, focusID: key,
                                recommendation: recommendations.indices.contains(index) ? recommendations[index] : nil,
                                recommendationRow: identity, recommendationSlot: index,
                                shelfEffects: fast ? effects : nil
                            )
                            .id(key)
                        }
                }
                .frame(height: metrics.rowHeight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.artContext, false)
    }

    @ViewBuilder private var header: some View {
        if let desktopScale {
            NuvioShelfHeader(title: title, scale: desktopScale, onSeeAll: showSeeAll ? onSeeAll : nil,
                             onTitleClick: onSeeAll,
                             onShuffle: items.isEmpty ? nil : onShuffle)
                .padding(.horizontal, sectionPadding)
        } else {
            RowHeader(title: title, action: onSeeAll) {
                if let onShuffle {
                    HomeShelfShuffle(title: title, action: onShuffle)
                        .help("Play a random title").disabled(items.isEmpty)
                }
            }
            .padding(.horizontal, sectionPadding)
        }
    }
}

// MARK: - Lazy container (row / skeleton / error / empty)

struct HomeCatalogSectionView: View {
    let section: HomeCatalogSection
    var pages: HomeCatalogPages? = nil
    var firstShelf = true
    var sectionPadding: CGFloat = 28
    var previewLimit = 18
    /// True when this section is the single ranked Top 10 shelf.
    var isTop10: Bool = false
    var onSeeAll: ((HomeCatalogSection) -> Void)? = nil
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onShuffle: ((MediaItem) -> Void)? = nil
    var onPlay: ((MediaItem) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding? = nil

    @Environment(\.nuvioDesktopScale) private var desktopScale
    @StateObject private var loader = HomeCatalogLoader()
    @State private var retryID = 0
    @Environment(\.mountsBrowseContent) private var mounted
    @ObservedObject private var settings = Settings.shared
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.screenIsActive) private var screenActive

    /// The catalog name already carries its type ("Popular movies."); a
    /// user-renamed shelf title is shown exactly as typed. The Top 10 shelf
    /// uses the spec §6 title in place of its plain one.
    private var displayTitle: String {
        if isTop10 { return "Top 10 this week." }
        return desktopScale == nil ? section.title : section.desktopTitle(showType: settings.home.showTypeCaption) {
            NuvioText.string($0)
        }
    }

    var body: some View {
        let visible = tabVisible ?? screenActive
        VStack(alignment: .leading, spacing: 0) {
            if let loaded = loader.items {
                let home = settings.home
                let now = Date()
                let preview = HomeShelfPreview(loaded, limit: isTop10 ? 10 : previewLimit) { home.permits($0, now: now) }
                let items = preview.items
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
                    .modifier(HomeShelfDemand(id: section.id, first: firstShelf))
                } else {
                    HomeCatalogRowSection(
                        title: displayTitle,
                        items: items,
                        sectionPadding: sectionPadding,
                        onSeeAll: onSeeAll.map { callback in { callback(section) } },
                        showSeeAll: desktopScale == nil || preview.hasOverflow || loader.hasMore,
                        onOpenDetails: onOpenDetails,
                        onShuffle: onShuffle.map { action in
                            {
                                let preferences = settings.home
                                if let item = loaded.filter({ preferences.permits($0) }).randomElement() { action(item) }
                            }
                        },
                        onPlay: onPlay, rowFocus: rowFocus, rowID: section.id
                    )
                    .modifier(HomeShelfDemand(id: section.id, first: firstShelf))
                }
            } else if loader.failure != nil {
                errorRow
            } else {
                placeholderRow
            }
        }
        .background {
            HomeProviderGate(section: section, pages: pages, profile: settings.activeProfileID, top10: isTop10,
                             hideUnreleased: settings.home.hideUnreleased, retryID: retryID, previewLimit: previewLimit,
                             enabled: visible && mounted, loader: loader)
        }
        .environment(\.artContext, false)
    }

    private var placeholderRow: some View {
        let layout = HomeShelfGeometry(style: settings.posters, ranked: isTop10, scale: desktopScale)
        let inset = sectionPadding
        // No nested scroll view, focus tracking or image tasks while waiting
        // on the provider. Reserve exactly the loaded shelf's vertical space.
        return Canvas { context, size in
            let fill = GraphicsContext.Shading.color(Theme.backgroundElevated)
            context.fill(Path(roundedRect: CGRect(x: inset, y: 8, width: 128, height: 16),
                              cornerRadius: 4), with: fill)
            for x in stride(from: inset, to: size.width, by: layout.step) {
                let art = CGRect(x: x, y: layout.artOrigin, width: layout.width, height: layout.artHeight)
                context.fill(Path(roundedRect: art, cornerRadius: layout.corner), with: fill)
                if layout.reservesLabel {
                    let text = CGRect(x: x, y: art.maxY + 10, width: 120, height: 12)
                    context.fill(Path(roundedRect: text, cornerRadius: 4), with: fill)
                }
            }
        }
        .frame(height: layout.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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

/// Pictorium and private templates own their completed requests inside the
/// card. Their covered phase pauses reads without reconstructing the row.
private struct HomeProviderArtworkWindow: ViewModifier {
    let id: String
    @State private var near = false
    @Environment(\.artworkPhase) private var phase
    @Environment(\.artworkIsVisible) private var selected
    @Environment(\.screenIsActive) private var active
    @Environment(\.mountsBrowseContent) private var mounted

    func body(content: Content) -> some View {
        let visible = mounted && phase != .released && (selected ?? active)
        content
            .environment(\.artworkPhase, visible && near ? phase : .covered)
            .environment(\.artworkIsVisible, visible)
            .background(HomeShelfMarker(id: id, window: .artwork) { if near != $0 { near = $0 } })
    }
}

/// Starting or cancelling a provider request must not reconstruct an
/// already loaded shelf and its keyboard/hover handlers.
private struct HomeProviderGate: View {
    let section: HomeCatalogSection
    let pages: HomeCatalogPages?
    let profile: UUID?
    let top10: Bool
    let hideUnreleased: Bool
    let retryID: Int
    let previewLimit: Int
    let enabled: Bool
    let loader: HomeCatalogLoader
    @State private var nearby = false

    var body: some View {
        let request = HomeCatalogShelfRequest(visible: enabled && nearby, section: section, profile: profile,
                                              isTop10: top10, hideUnreleased: hideUnreleased, retryID: retryID,
                                              previewLimit: previewLimit, pages: pages)
        HomeShelfMarker(id: section.id, window: .row) { if nearby != $0 { nearby = $0 } }
            .task(id: request) {
                await loader.load(section, shelf: request)
                guard !Task.isCancelled, request.visible, section.catalog.type == "movie",
                      let owner = request.profile, let movies = loader.items else { return }
                ForYouHost.shared.rememberShelfArtwork(movies, profile: owner)
            }
    }
}
