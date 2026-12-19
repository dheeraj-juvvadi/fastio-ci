import SwiftUI

/// Search A's one row of scopes: All, Movies, Series, People, then languages.
/// Project the visible titles locally so type and language counts stay stable.
enum SearchScope: Hashable, Sendable {
    case all
    case type(String)
    case people
    case language(String)
}

/// Counts beside each chip. A count is shown when it is above zero or its chip
/// is on, so "Telugu 0" only appears once Telugu is chosen.
struct SearchChipCounts: Equatable {
    var all = 0
    var movies = 0
    var series = 0
    var people = 0
    var languages: [String: Int] = [:]
}

struct SearchFilterRow: View {
    @ObservedObject var store: DiscoverSearchStore
    @Binding var scope: SearchScope
    var counts = SearchChipCounts()
    var languages: [String] = []
    var showsPeople = false
    var showsCounts = true
    var scrollMemory: BrowseHorizontalScrollMemory? = nil

    /// The chips in order, for ⇥ / ⇧⇥ from the results list.
    static func order(languages: [String], showsPeople: Bool) -> [SearchScope] {
        [.all, .type("movie"), .type("series")] + (showsPeople ? [.people] : []) + languages.map { .language($0) }
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Self.order(languages: languages, showsPeople: showsPeople), id: \.self) { option in
                        let entry = label(for: option)
                        SearchScopeChip(title: entry.title, count: showsCounts ? entry.count : nil, isOn: option == scope) {
                            scope = option
                        }
                    }
                    if !store.addonFilters.isEmpty {
                        Rectangle().fill(Theme.fill2).frame(width: 1, height: 18).padding(.horizontal, 4)
                            .accessibilityHidden(true)
                        addonMenu
                        FilterPill(title: "Combined", icon: "square.stack", isOn: store.combined) {
                            store.combined.toggle()
                        }
                        .help("Rank titles across all addons")
                    }
                }
                .padding(.vertical, 4)
            }
            .restoreHorizontalBrowseScroll(scrollMemory)
            .onChange(of: scope) { _, value in reader.scrollTo(value) }
        }
    }

    private func label(for option: SearchScope) -> (title: String, count: Int) {
        switch option {
        case .all: ("All", counts.all)
        case .type("movie"): ("Movies", counts.movies)
        case .type: ("Series", counts.series)
        case .people: ("People", counts.people)
        case .language(let code): (SearchFactsLogic.languageName(code), counts.languages[code] ?? 0)
        }
    }

    private var addonMenu: some View {
        Menu {
            Button("All addons") { store.selectedAddon = nil }
            ForEach(store.addonFilters) { addon in
                Button { store.selectedAddon = addon.id } label: {
                    if store.selectedAddon == addon.id {
                        Label(addon.name, systemImage: "checkmark")
                    } else {
                        Text(addon.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(addonTitle).jbs(13, .semibold).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(store.selectedAddon == nil ? Theme.ink2 : Theme.ink)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .fGlass(Capsule(), style: .flat, interactive: true)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Addon filter, \(addonTitle)")
    }

    private var addonTitle: String {
        store.addonFilters.first { $0.id == store.selectedAddon }?.name ?? "All addons"
    }
}

struct SearchScopeChip: View {
    let title: String
    let count: Int?
    let isOn: Bool
    let action: () -> Void
    @FocusState private var focused: Bool

    @State private var hovered = false

    private var accessibilityTitle: String {
        guard let count, count > 0 || isOn else { return title }
        return "\(title), \(count) \(count == 1 ? "result" : "results")"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text(title).jbs(13, isOn ? .semibold : .regular)
                if let count, count > 0 || isOn {
                    Text("\(count)").jbs(12, .regular).monospacedDigit()
                        .foregroundStyle(isOn ? Theme.canvas.opacity(0.70) : Theme.ink2)
                        .contentTransition(.numericText())
                }
            }
            .lineLimit(1)
            .foregroundStyle(isOn ? Theme.canvas : hovered ? Theme.ink : Theme.ink2)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background(isOn ? Theme.ink : hovered ? Theme.fill2 : Color.clear, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.fill2, lineWidth: 1))
        .onHover { hovered = $0 }
        .focused($focused)
        .focusEffectDisabled()
        .fFocusRing(Capsule(), isFocused: focused)
        .fMotion(Motion.snap, value: count)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
