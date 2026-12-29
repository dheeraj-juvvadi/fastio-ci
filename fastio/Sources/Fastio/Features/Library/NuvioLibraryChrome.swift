// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. LibraryScreen.kt and LibrarySavedContent.kt.
import SwiftUI

/// Only changes to the library or remote collection rebuild these options.
/// The grid's hover and keyboard focus use the previous immutable result.
struct NuvioLibraryInput: Equatable, Sendable {
    let local: [LibraryItem]
    let remote: [LibraryItem]
    let source: LibrarySource
}

struct NuvioLibraryFacets: Equatable, Sendable {
    var saved: Set<BrowseTitleKey> = []
    var types: [String] = []
    var genres: [String] = []
    var years: [String] = []

    init() {}

    init(input: NuvioLibraryInput) {
        var types = Set<String>(), genres = Set<String>(), years = Set<String>()
        for item in input.local {
            guard !Task.isCancelled else { return }
            saved.insert(BrowseTitleKey(item))
        }
        for item in input.source == .local ? input.local : input.remote {
            guard !Task.isCancelled else { return }
            types.insert(item.type)
            genres.formUnion(item.genres)
            if let year = item.releaseInfo?.prefix(4), year.count == 4, year.allSatisfy(\.isNumber) {
                years.insert(String(year))
            }
        }
        self.types = types.sorted()
        self.genres = genres.sorted()
        self.years = years.sorted(by: >)
    }
}

struct NuvioLibraryHeader: View {
    let scale: CGFloat
    let source: LibrarySource
    let saved: Bool
    let shelves: Bool
    let hasServers: Bool
    let lists: () -> Void
    let layout: () -> Void
    let calendar: (() -> Void)?
    let downloads: () -> Void
    let showSaved: () -> Void
    let showCloud: () -> Void
    let showServers: () -> Void
    @Environment(\.nuvioTopNavigation) private var top
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var title: String {
        guard saved, source.provider != nil else { return "Library" }
        return "\(source.rawValue) Library"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10 * scale) {
            HStack(spacing: 2 * scale) {
                Text(NuvioText.string(title)).font(NuvioDesktop.font(38 * scale, .bold)).tracking(-1.2 * scale)
                    .foregroundStyle(Theme.ink).lineLimit(1).minimumScaleFactor(0.75).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if saved && !source.isMediaServer {
                    icon("list.bullet.rectangle", title: "Manage lists", perform: lists)
                    icon(shelves ? "square.grid.2x2" : "rectangle.grid.1x2",
                         title: shelves ? "Show poster grid" : "Show horizontal shelves", perform: layout)
                        .contentTransition(.opacity).animation(NuvioDesktop.tween(140, reduced: reduced), value: shelves)
                }
                if let calendar { icon("calendar", title: "Release calendar", perform: calendar) }
                icon("arrow.down.to.line", title: "Downloads", perform: downloads)
            }
            .frame(height: 42 * scale * 1.08)
            HStack(spacing: 8 * scale) {
                chip("Saved", selected: saved && !source.isMediaServer, perform: showSaved)
                chip("Cloud", selected: false, perform: showCloud)
                if hasServers { chip("Servers", selected: source.isMediaServer, perform: showServers) }
            }
        }
        .padding(.horizontal, 16 * scale)
        .padding(.top, (top ? 92 : 36) * scale)
        .padding(.bottom, 6 * scale)
        .background(Theme.canvas)
    }

    private func chip(_ label: String, selected: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(NuvioText.string(label)).font(NuvioDesktop.font(13 * scale, selected ? .semibold : .regular))
                .foregroundStyle(selected ? Theme.ink : Theme.ink2)
                .padding(.horizontal, 14 * scale).padding(.vertical, 8 * scale)
                .background(selected ? Theme.focusBackground : Theme.surface, in: Capsule())
                .overlay { if selected { Capsule().strokeBorder(Theme.accent.opacity(0.45), lineWidth: scale) } }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func icon(_ name: String, title: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: name).font(.system(size: 19 * scale, weight: .medium))
                .foregroundStyle(Theme.ink2).frame(width: 44 * scale, height: 44 * scale)
                .contentShape(Circle())
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title)
    }
}

struct NuvioLibraryFilters<Sort: View, Sources: View>: View {
    @Environment(\.horizontalBrowseMemory) private var filterOffset
    let scale: CGFloat
    let vertical: Bool
    let facets: NuvioLibraryFacets
    @Binding var type: String?
    @Binding var filters: LibraryFilters
    @ViewBuilder var sort: () -> Sort
    @ViewBuilder var sources: () -> Sources

    var body: some View {
        VStack(alignment: .leading, spacing: 8 * scale) {
            HStack(spacing: 8 * scale) {
                if vertical {
                    LibraryFilterChip(title: "Type", label: type.map(libraryDisplayTitle) ?? "All Types",
                                      enabled: !facets.types.isEmpty) {
                        Button("All Types") { type = nil }
                        ForEach(facets.types, id: \.self) { value in
                            Button(libraryDisplayTitle(value)) { type = value }
                        }
                    }
                }
                sort()
                Spacer(minLength: 0)
                sources()
            }
            if vertical {
                ScrollView(.horizontal) {
                    HStack(spacing: 8 * scale) {
                        if !facets.genres.isEmpty {
                            LibraryFilterChip(title: "Genre", label: "Genre: \(filters.genre ?? "All")") {
                                Button("All") { filters.genre = nil }
                                ForEach(facets.genres, id: \.self) { value in Button(value) { filters.genre = value } }
                            }
                        }
                        if !facets.years.isEmpty {
                            LibraryFilterChip(title: "Year", label: "Year: \(filters.year ?? "All")") {
                                Button("All") { filters.year = nil }
                                ForEach(facets.years, id: \.self) { value in Button(value) { filters.year = value } }
                            }
                        }
                        LibraryFilterChip(title: "Watched", label: "Watched: \(filters.watched.map { $0 ? "Watched" : "Unwatched" } ?? "All")") {
                            Button("All") { filters.watched = nil }
                            Button("Watched") { filters.watched = true }
                            Button("Unwatched") { filters.watched = false }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .restoreHorizontalBrowseScroll(filterOffset)
            }
        }
        .padding(.horizontal, 16 * scale)
    }
}
