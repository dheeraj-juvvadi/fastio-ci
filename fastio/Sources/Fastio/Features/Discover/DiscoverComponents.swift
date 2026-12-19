import SwiftUI

// MARK: - Discover shared components
//
// Shared Search, Discover and known-for grids on the plain browse canvas.


/// Strings ported verbatim from `composeResources/values/strings.xml`.
enum DiscoverText {
    static let discoverTitle = "Discover"
    static let searchTitle = "Search"
    static let placeholder = "Movies and series"
    static let recentSearches = "Recent Searches"
    static let clearSearch = "Clear search"
    static let removeRecent = "Remove recent search"

    static let selectType = "Select Type"
    static let selectCatalog = "Select Catalog"
    static let selectGenre = "Select Genre"
    static let typeLabel = "Type"
    static let catalogLabel = "Catalog"
    static let allGenres = "All Genres"

    static let noSourcesTitle = "No sources yet"
    static let noSourcesMessage = "Enable an addon in Settings to search and discover titles."

    static let discoverNoCatalogsTitle = "No discover catalogs"
    static let discoverNoCatalogsMessage = "Your enabled addons do not provide catalogs that can be shown in Discover."
    static let discoverFailedTitle = "Could not load discover"
    static let discoverFailedMessage = "The selected catalog failed to return discover items."
    static let discoverNoResultsTitle = "No titles found"
    static let discoverNoResultsMessage = "The selected catalog and filters did not return any items."

    static let searchNoCatalogsTitle = "No searchable catalogs"
    static let searchNoCatalogsMessage = "Your enabled addons do not support catalog search."
    static let searchFailedTitle = "Search failed"
    static let searchFailedMessage = "Installed addons failed to return valid search results."
    static let searchNoResultsTitle = "No results found"
    static let searchNoResultsMessage = "Installed searchable catalogs did not return any matches for this query."

    static let retry = "Retry"
}

// MARK: - Section header

struct DiscoverSectionHeader: View {
    let title: String

    var body: some View {
        ScreenHeader(title: title)
    }
}

// MARK: - Dropdown chip

struct DiscoverChipOption: Identifiable, Hashable {
    let key: String
    let label: String
    var id: String { key }
}

/// Port of `NuvioDropdownChip`: pill label + chevron that opens the option list.
struct DiscoverChip: View {
    let label: String
    let selectedKey: String?
    let options: [DiscoverChipOption]
    var enabled: Bool = true
    var isOn: Bool = false
    let onSelect: (DiscoverChipOption) -> Void
    @FocusState private var focused: Bool
    @State private var hovering = false

    var body: some View {
        Menu {
            ForEach(options) { option in
                Button {
                    onSelect(option)
                } label: {
                    if option.key == selectedKey {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(label)
                    .font(FFont.body.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(FFont.caption.weight(.semibold))
            }
            .foregroundStyle(!enabled ? Theme.ink3 : (isOn ? Theme.canvas : Theme.ink2))
            .padding(.horizontal, 14)
            .frame(height: 32)
            .fGlass(Capsule(), style: isOn ? .bright : .flat, interactive: enabled)
            .overlay(Capsule().fill(Theme.ink.opacity(hovering && enabled ? 0.04 : 0)))
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!enabled)
        .focused($focused)
        .focusEffectDisabled()
        .fFocusRing(Capsule(), isFocused: focused)
        .onHover { hovering = $0 }
        .fMotion(Motion.snap, value: hovering)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - Poster grid

private struct SearchGridWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private func searchGridColumns(width: CGFloat) -> [GridItem] {
    let count = max(1, ceil((width + 18) / 198))
    let minimum = width > 0 ? max(132, min(180, (width - (count - 1) * 18) / count - 0.5)) : 168
    return [GridItem(.adaptive(minimum: minimum, maximum: 180), spacing: 18)]
}

struct DiscoverPosterGrid: View {
    let items: [MediaItem]
    var highlightedID: String? = nil
    var onOpenDetails: ((MediaItem) -> Void)?
    var focusGeneration: Int = 0
    var onPlay: ((MediaItem) -> Void)? = nil
    var isWatched: ((MediaItem) -> Bool)? = nil
    var onToggleWatched: ((MediaItem) -> Void)? = nil

    @FocusState private var focusedID: String?
    @State private var gridWidth: CGFloat = 0
    @State private var playbackItem: MediaItem?

    private var columns: [GridItem] {
        searchGridColumns(width: gridWidth)
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
            ForEach(items, id: \.catalogIdentity) { item in
                SearchPosterTile(
                    item: item,
                    highlighted: highlightedID == "\(item.type.rawValue)/\(item.id)" || focusedID == "\(item.type.rawValue)/\(item.id)",
                    onOpenDetails: onOpenDetails,
                    onPlay: play,
                    isWatched: isWatched,
                    onToggleWatched: onToggleWatched
                )
                .focusable()
                .focusEffectDisabled()
                .focused($focusedID, equals: "\(item.type.rawValue)/\(item.id)")
                .onKeyPress(.return) {
                    onOpenDetails?(item)
                    return .handled
                }
                .onKeyPress(.space) { play(item); return .handled }
                .onMoveCommand { direction in moveFocus(from: item, direction: direction) }
            }
        }
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: SearchGridWidthKey.self, value: geometry.size.width)
            }
        }
        .onPreferenceChange(SearchGridWidthKey.self) { gridWidth = $0 }
        .onChange(of: focusGeneration) { _, _ in
            if let item = items.first { focusedID = "\(item.type.rawValue)/\(item.id)" }
        }
        .sheet(item: $playbackItem) { item in
            DetailSheetPage { NavigationStack { DetailScreen(item: item, autoPlay: true) } }
        }
    }

    private func play(_ item: MediaItem) {
        if let onPlay { onPlay(item) } else { playbackItem = item }
    }

    private func moveFocus(from item: MediaItem, direction: MoveCommandDirection) {
        guard let index = items.firstIndex(where: { $0.id == item.id && $0.type == item.type }) else { return }
        let columnCount = max(1, Int(ceil((gridWidth + 18) / 198)))
        let nextIndex: Int
        switch direction {
        case .left: nextIndex = index - 1
        case .right: nextIndex = index + 1
        case .up: nextIndex = index - columnCount
        case .down: nextIndex = index + columnCount
        @unknown default: return
        }
        guard items.indices.contains(nextIndex) else { return }
        focusedID = "\(items[nextIndex].type.rawValue)/\(items[nextIndex].id)"
    }
}

struct DiscoverSkeletonGrid: View {
    var count: Int = 14
    @State private var gridWidth: CGFloat = 0
    @ObservedObject private var settings = Settings.shared

    private var columns: [GridItem] {
        searchGridColumns(width: gridWidth)
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 7) {
                    HomeShimmer(corner: 6)
                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    if settings.posters.artSource != .pictorium, settings.posters.labels == .always {
                        HomeShimmer(corner: 6)
                            .frame(height: 12)
                            .padding(.trailing, 36)
                    }
                }
            }
        }
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: SearchGridWidthKey.self, value: geometry.size.width)
            }
        }
        .onPreferenceChange(SearchGridWidthKey.self) { gridWidth = $0 }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading titles")
    }
}

private struct SearchPosterTile: View {
    let item: MediaItem
    var highlighted: Bool
    var onOpenDetails: ((MediaItem) -> Void)?
    var onPlay: ((MediaItem) -> Void)? = nil
    var isWatched: ((MediaItem) -> Bool)? = nil
    var onToggleWatched: ((MediaItem) -> Void)? = nil
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var watched = WatchedStore.shared
    @State private var hovering = false

    private var showsCaption: Bool {
        settings.posters.artSource != .pictorium &&
            (settings.posters.labels == .always || (settings.posters.labels == .hover && hovering))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                poster(size: geometry.size)
                    .customPoster(for: item, size: geometry.size)
            }
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .posterPreview(item: item, hovered: hovering, preferences: settings.posters.previews, profile: settings.activeProfileID)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topTrailing) {
                if let badgeText {
                    FTag(badgeText).padding(6)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .catalogArtwork(RoundedRectangle(cornerRadius: 6), surface: .posters, highlighted: hovering || highlighted)
            .posterTilt(RoundedRectangle(cornerRadius: 6))
            .posterHover(isFocused: highlighted)
            .onTapGesture { onOpenDetails?(item) }
            .contextMenu {
                Button("Play", systemImage: "play.fill", action: play)
                Button(library.isSaved(id: item.id, type: item.type.rawValue)
                       ? "Remove from library" : "Add to library", systemImage: "plus") {
                    library.toggle(item)
                }
                Button(watchedTitle, systemImage: "checkmark", action: toggleWatched)
                Button("Info", systemImage: "info.circle") { onOpenDetails?(item) }
            }
            if showsCaption {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(FFont.body.weight(.semibold)).foregroundStyle(Theme.ink)
                    if let year = item.year {
                        Text(String(year)).font(FFont.caption).foregroundStyle(Theme.ink3)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onHover { hovering = $0 }
        .help(item.name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([item.name, item.year.map(String.init)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpenDetails?(item) }
        .accessibilityAction(named: Text("Play"), play)
        .accessibilityAction(named: Text(watchedTitle), toggleWatched)
        .accessibilityAction(named: library.isSaved(id: item.id, type: item.type.rawValue)
                             ? "Remove from library" : "Add to library") { library.toggle(item) }
        .accessibilityAction(named: "Info") { onOpenDetails?(item) }
    }

    private var watchedTitle: String {
        let marked = isWatched?(item) ?? watched.isPosterWatched(id: item.id, type: item.type.rawValue)
        return marked ? "Mark unwatched" : "Mark watched"
    }

    private func toggleWatched() {
        if let onToggleWatched { onToggleWatched(item) } else { watched.toggle(item) }
    }

    private func play() {
        (onPlay ?? onOpenDetails)?(item)
    }

    @ViewBuilder private func poster(size: CGSize) -> some View {
        let fallback = (item.poster ?? item.background).flatMap(URL.init(string:))
        if settings.posters.artSource == .pictorium {
            PictoriumPosterArt(item: item, fallbackURL: fallback, targetSize: size,
                               instance: settings.posters.pictoriumInstance,
                               language: EnrichmentStore.shared.settings.tmdbLanguage)
        } else {
            CachedImage(url: fallback, contentMode: .fill, targetSize: size,
                        placeholder: { HomeShimmer(corner: 6) },
                        failure: {
                            ZStack {
                                Theme.raised
                                Text(item.name).font(FFont.body).foregroundStyle(Theme.ink3)
                                    .multilineTextAlignment(.center).lineLimit(3).padding(12)
                            }
                        })
        }
    }

    private var badgeText: String? {
        switch settings.posters.badgeSource {
        case .none: return nil
        case .rating: return item.rating.map { String(format: "%.1f", $0) }
        case .year: return item.year.map(String.init)
        case .ratingAndYear:
            let parts = [item.rating.map { String(format: "%.1f", $0) }, item.year.map(String.init)]
                .compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }
}

// MARK: - Empty / error state

struct DiscoverEmptyCard: View {
    let title: String
    let message: String
    var actionLabel: String?
    var onAction: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title)
            Text(message)
                .font(FFont.body)
                .foregroundStyle(Theme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            if let actionLabel, let onAction {
                PillButton(title: actionLabel, icon: "arrow.clockwise", action: onAction)
                .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 32)
    }
}

// MARK: - Addon-scoped search result section
//
// One shelf per search-supporting catalog. Header shows the catalog context
// title + addon subtitle (matching `SearchRepository.toSection`) with a
// "See all" pill that opens the full grid page.

struct DiscoverResultSectionView: View {
    let section: DiscoverSearchSection
    var highlightedID: String? = nil
    var onSeeAll: ((DiscoverSearchSection) -> Void)?
    var onOpenDetails: ((MediaItem) -> Void)?
    var focusGeneration: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(section.title.asTitle)
                        .font(FFont.section)
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text(section.addonName)
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink3)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let onSeeAll {
                    PillButton(title: "See all", icon: "arrow.up.right", height: 32) {
                        onSeeAll(section)
                    }
                    .help("See all")
                }
            }
            DiscoverPosterGrid(items: section.items, highlightedID: highlightedID,
                               onOpenDetails: onOpenDetails, focusGeneration: focusGeneration)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension MediaItem {
    var catalogIdentity: String { type.rawValue + "/" + id }
}
