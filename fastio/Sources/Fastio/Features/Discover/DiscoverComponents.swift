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
struct DiscoverChip: View, Equatable {
    enum Kind { case catalog, genre }

    let kind: Kind
    let owner: DiscoverStore
    let label: String
    let selectedKey: String?
    let options: [DiscoverChipOption]
    let enabled: Bool
    let isOn: Bool
    @FocusState private var focused: Bool
    @State private var hovering = false

    init(kind: Kind, owner: DiscoverStore) {
        self.kind = kind
        self.owner = owner
        let catalog = owner.selectedCatalog
        switch kind {
        case .catalog:
            label = catalog?.catalogName ?? DiscoverText.catalogLabel
            selectedKey = owner.selectedCatalogKey
            options = owner.catalogOptions.map { DiscoverChipOption(key: $0.key, label: $0.catalogName) }
            enabled = !owner.catalogOptions.isEmpty
            isOn = false
        case .genre:
            let required = catalog?.genreRequired == true
            var choices = required ? [] : [DiscoverChipOption(key: "", label: DiscoverText.allGenres)]
            for value in catalog?.genreOptions ?? [] {
                choices.append(DiscoverChipOption(key: value, label: value))
            }
            label = owner.selectedGenre ?? DiscoverText.allGenres
            selectedKey = owner.selectedGenre ?? ""
            options = choices
            enabled = choices.count > 1 || required
            isOn = owner.selectedGenre != nil
        }
    }

    // Keep native popup menus stable across geometry, loading and page
    // updates. The action is bound to this store, even with identical labels.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.owner === rhs.owner && lhs.kind == rhs.kind &&
            lhs.label == rhs.label && lhs.selectedKey == rhs.selectedKey &&
            lhs.enabled == rhs.enabled && lhs.isOn == rhs.isOn && lhs.options == rhs.options
    }

    var body: some View {
        Menu {
            ForEach(options) { option in
                Button {
                    switch kind {
                    case .catalog: owner.selectCatalog(option.key)
                    case .genre: owner.selectGenre(option.key.isEmpty ? nil : option.key)
                    }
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

/// Saved titles use an exact id and case-insensitive type. A display key
/// would also trim ids and could point a menu at a different saved item.
struct BrowseTitleKey: Hashable {
    let id: String
    let type: String

    init(id: String, type: String) {
        self.id = id
        self.type = type.lowercased()
    }

    init(_ item: LibraryItem) { self.init(id: item.id, type: item.type) }
    init(_ item: MediaItem) { self.init(id: item.id, type: item.type.rawValue) }
}

/// Mirror WatchedStore.isPosterWatched once for a grid. Tile hover, focus,
/// menu labels and VoiceOver actions can then share the computed answers.
struct DiscoverPosterMarks {
    private var keys = Set<String>()
    private var episodes = Set<BrowseTitleKey>()
    private var completed = Set<String>()

    init(watched: [WatchedItem], history: [WatchHistoryEntry]) {
        for mark in watched {
            keys.insert(mark.id)
            if mark.isEpisode { episodes.insert(BrowseTitleKey(id: mark.itemID, type: mark.type)) }
        }
        for entry in history where entry.isEffectivelyCompleted {
            completed.insert(entry.itemID)
            keys.insert(watchedKey(type: entry.mediaType, id: entry.itemID,
                                   season: entry.season, episode: entry.episode))
        }
    }

    func contains(_ item: MediaItem) -> Bool {
        if completed.contains(item.id) { return true }
        guard !keys.isEmpty else { return false }
        return watchedTypeAliases(item.type.rawValue).contains { type in
            keys.contains(watchedKey(type: type, id: item.id)) ||
                episodes.contains(BrowseTitleKey(id: item.id, type: type))
        }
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
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var watched = WatchedStore.shared
    @ObservedObject private var history = WatchHistory.shared

    var body: some View {
        let marks = isWatched == nil ? DiscoverPosterMarks(watched: watched.items, history: history.entries) : nil
        DiscoverPosterRows(items: items, highlightedID: highlightedID, onOpenDetails: onOpenDetails,
                           focusGeneration: focusGeneration, onPlay: onPlay, isWatched: isWatched,
                           onToggleWatched: onToggleWatched, posters: settings.posters,
                           profile: settings.activeProfileID, saved: Set(library.items.lazy.map(BrowseTitleKey.init)),
                           marks: marks)
    }
}

private struct DiscoverPosterRows: View {
    let items: [MediaItem]
    let highlightedID: String?
    let onOpenDetails: ((MediaItem) -> Void)?
    let focusGeneration: Int
    let onPlay: ((MediaItem) -> Void)?
    let isWatched: ((MediaItem) -> Bool)?
    let onToggleWatched: ((MediaItem) -> Void)?
    let posters: PosterCustomization
    let profile: UUID?
    let saved: Set<BrowseTitleKey>
    let marks: DiscoverPosterMarks?
    @FocusState private var focusedID: String?
    @State private var gridWidth: CGFloat = 0
    @State private var playbackItem: MediaItem?

    private var columns: [GridItem] {
        searchGridColumns(width: gridWidth)
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
            ForEach(items.enumerated(), id: \.element.catalogIdentity) { index, item in
                SearchPosterTile(
                    item: item,
                    highlighted: highlightedID == item.catalogIdentity || focusedID == item.catalogIdentity,
                    onOpenDetails: onOpenDetails,
                    onPlay: play,
                    isWatched: isWatched?(item) ?? marks?.contains(item) ?? false,
                    onToggleWatched: onToggleWatched,
                    posters: posters, profile: profile, saved: saved.contains(BrowseTitleKey(item))
                )
                .focusable()
                .focusEffectDisabled()
                .focused($focusedID, equals: item.catalogIdentity)
                .onKeyPress(.return) {
                    onOpenDetails?(item)
                    return .handled
                }
                .onKeyPress(.space) { play(item); return .handled }
                .onMoveCommand { direction in moveFocus(from: index, direction: direction) }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
            if $0 > 0, gridWidth != $0 { gridWidth = $0 }
        }
        .onChange(of: focusGeneration) { _, _ in
            if let item = items.first { focusedID = item.catalogIdentity }
        }
        .sheet(item: $playbackItem) { item in
            DetailSheetPage { NavigationStack { DetailScreen(item: item, autoPlay: true) } }
        }
    }

    private func play(_ item: MediaItem) {
        if let onPlay { onPlay(item) } else { playbackItem = item }
    }

    private func moveFocus(from index: Int, direction: MoveCommandDirection) {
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
        focusedID = items[nextIndex].catalogIdentity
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
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
            if $0 > 0, gridWidth != $0 { gridWidth = $0 }
        }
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
    let isWatched: Bool
    var onToggleWatched: ((MediaItem) -> Void)? = nil
    let posters: PosterCustomization
    let profile: UUID?
    let saved: Bool
    @State private var hovering = false

    private var showsCaption: Bool {
        posters.artSource != .pictorium &&
            (posters.labels == .always || (posters.labels == .hover && hovering))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                poster(size: geometry.size)
                    .customPoster(for: item, size: geometry.size)
            }
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .posterPreview(item: item, hovered: hovering, preferences: posters.previews, profile: profile,
                           onOpen: { onOpenDetails?(item) })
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
                Button(saved ? "Remove from library" : "Add to library", systemImage: "plus") {
                    LibraryStore.shared.toggle(item)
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
        .accessibilityAction(named: saved ? "Remove from library" : "Add to library") { LibraryStore.shared.toggle(item) }
        .accessibilityAction(named: "Info") { onOpenDetails?(item) }
    }

    private var watchedTitle: String {
        isWatched ? "Mark unwatched" : "Mark watched"
    }

    private func toggleWatched() {
        if let onToggleWatched { onToggleWatched(item) } else { WatchedStore.shared.toggle(item) }
    }

    private func play() {
        (onPlay ?? onOpenDetails)?(item)
    }

    @ViewBuilder private func poster(size: CGSize) -> some View {
        let fallback = (item.poster ?? item.background).flatMap(URL.init(string:))
        if posters.artSource == .pictorium {
            PictoriumPosterArt(item: item, fallbackURL: fallback, targetSize: size,
                               instance: posters.pictoriumInstance,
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
        switch posters.badgeSource {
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
