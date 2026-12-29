// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. HomescreenSettingsPage.kt.
import SwiftUI

/// Only catalogs available to the active profile can be selected. Old entries
/// from removed addons and pinned collections must not inflate either count.
struct NuvioHeroCatalogs: Equatable {
    let eligible: [String]
    let selected: [String]
    let names: [String]

    init(ids: [String], shelves: [HomeShelfPreference], titles: [String: String]) {
        let rows = Dictionary(shelves.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let available = ids.filter {
            !$0.hasPrefix("collection/") && seen.insert($0).inserted && rows[$0]?.enabled != false
        }
        eligible = available
        let chosen = available.filter { rows[$0]?.hero == true }
        selected = chosen
        names = chosen.map { id in
            let custom = rows[id]?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return custom.isEmpty ? titles[id] ?? id : custom
        }
    }
}

struct NuvioHomeSettings: View {
    let onBack: () -> Void
    var catalogsOnly = false
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var collections = CollectionStore.shared
    @State private var names: [String: String] = [:]
    @State private var heroTitles: [String: String] = [:]
    @State private var addonIDs: [String] = []
    @State private var collectionIDs: [String] = []
    @State private var expanded = false
    @Environment(\.settingsRowTarget) private var target
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var visibleIDs: [String] {
        let home = settings.home
        var known = Set<String>()
        let saved = home.shelves.map(\.id).filter { names[$0] != nil && known.insert($0).inserted }
        let order = saved + (addonIDs + collectionIDs).filter { known.insert($0).inserted }
        guard home.followAddonsOrder else { return order }
        return NuvioCatalogOrder.follow(addons: addonIDs, collections: collectionIDs, reference: order)
    }

    private func binding<T>(_ key: WritableKeyPath<HomePreferences, T>) -> Binding<T> {
        Binding(get: { settings.home[keyPath: key] }, set: { value in
            var home = settings.home
            home[keyPath: key] = value
            if home != settings.home { settings.home = home }
        })
    }

    private func shelf<T>(_ id: String, index: Int?, _ key: WritableKeyPath<HomeShelfPreference, T>, fallback: T) -> Binding<T> {
        Binding(get: {
            let rows = settings.home.shelves
            guard let index, rows.indices.contains(index), rows[index].id == id else { return fallback }
            return rows[index][keyPath: key]
        }, set: { value in
            var home = settings.home
            guard let index = home.shelves.firstIndex(where: { $0.id == id }) else { return }
            home.shelves[index][keyPath: key] = value
            if home != settings.home { settings.home = home }
        })
    }

    var body: some View {
        let indices = Dictionary(settings.home.shelves.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return SettingsPageChrome(title: catalogsOnly ? "Catalogs" : "Home Layout", onBack: onBack) {
            if catalogsOnly {
                catalogs(indices)
            } else {
                layout
                if settings.home.showHero && !addonIDs.isEmpty { heroCatalogs(indices) }
                SettingsControlSection(title: "Fastio") {
                    SettingsSwitchRow(title: "Keep Home focused on return", isOn: Binding(
                        get: { settings.home.preservesHomeFocus },
                        set: { binding(\.keepHomeFocused).wrappedValue = $0 }))
                }
            }
        }
        .task(id: settings.activeProfileID) { register() }
        .onChange(of: settings.addons) { _, _ in register() }
        .onChange(of: collections.collections) { _, _ in register() }
        .onChange(of: target, initial: true) { _, value in
            if value == "Hero Catalogs", !expanded { expanded = true }
        }
    }

    private var layout: some View {
        SettingsControlSection(title: "Home Layout") {
            SettingsSwitchRow(title: "Show Hero Section", subtitle: "Display hero carousel at top of home.",
                              isOn: binding(\.showHero))
            if settings.home.showHero {
                NuvioBackgroundChoice(description: "Choose how the hero artwork blends into the Home background.",
                                      value: binding(\.homeBackgroundMode))
            }
            SettingsSwitchRow(title: "Show Catalog Type", subtitle: "Show type suffix next to catalog name (Movie/Series).",
                              isOn: binding(\.showTypeCaption))
            SettingsSwitchRow(title: "Hide Unreleased Content", subtitle: "Hide movies and shows that haven't been released yet.",
                              isOn: binding(\.hideUnreleased))
        }
    }

    private func heroCatalogs(_ indices: [String: Int]) -> some View {
        let summary = NuvioHeroCatalogs(ids: addonIDs, shelves: settings.home.shelves, titles: heroTitles)
        let count = "\(summary.selected.count) of \(summary.eligible.count) selected"
        let labels = summary.names.isEmpty ? NuvioText.string("Use the default hero catalogs.") : summary.names.joined(separator: ", ")
        return SettingsControlSection(title: "Hero Catalogs") {
            Button {
                withAnimation(NuvioDesktop.tween(200, reduced: reduced)) { expanded.toggle() }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(count).font(NuvioDesktop.font(15).weight(.medium))
                        Text(labels).font(NuvioDesktop.font(12))
                            .tracking(0.48).lineSpacing(3).foregroundStyle(Theme.ink3)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.ink3).rotationEffect(.degrees(expanded ? 180 : 0))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(Theme.ink).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(NuvioText.string("Hero Catalogs"))
            .accessibilityValue("\(count). \(labels). \(expanded ? "Expanded" : "Collapsed")")
            if expanded {
                ForEach(addonIDs, id: \.self) { id in
                    SettingsSwitchRow(title: names[id] ?? id, isOn: shelf(id, index: indices[id], \.hero, fallback: false),
                                      enabled: shelf(id, index: indices[id], \.enabled, fallback: true).wrappedValue)
                }
            }
        }
    }

    private func catalogs(_ indices: [String: Int]) -> some View {
        let order = visibleIDs
        let grouped = settings.home.followAddonsOrder
        return SettingsControlSection(title: collectionIDs.isEmpty ? "Catalogs" : "Catalogs & Collections") {
            SettingsSwitchRow(title: "Follow addons order",
                subtitle: "Catalogs follow the addon order and each addon's manifest. Collections can still be moved between addons.",
                isOn: binding(\.followAddonsOrder))
            if order.isEmpty {
                Text("No catalogs available. Enable an addon to add a catalog.")
                    .jbs(14).foregroundStyle(Theme.ink2).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(order, id: \.self) { id in
                    let up = grouped ? NuvioCatalogOrder.moving(id, in: order, direction: -1) != nil : order.first != id
                    let down = grouped ? NuvioCatalogOrder.moving(id, in: order, direction: 1) != nil : order.last != id
                    ShelfRow(name: names[id] ?? id, enabled: shelf(id, index: indices[id], \.enabled, fallback: true),
                             title: shelf(id, index: indices[id], \.title, fallback: ""),
                             hero: id.hasPrefix("collection/") ? nil : shelf(id, index: indices[id], \.hero, fallback: false),
                             canMoveUp: up, canMoveDown: down) {
                        move(id, by: $0, in: order)
                    }
                    .id("home-shelf-\(id)")
                }
            }
            Button("Reset") {
                var home = settings.home
                home.followAddonsOrder = false
                home.shelves.removeAll()
                settings.home = home.registeringShelves(ids: addonIDs + collectionIDs)
            }
            .buttonStyle(.plain).font(NuvioDesktop.font(14, .semibold)).foregroundStyle(Theme.accentFill)
        }
    }

    private func register() {
        let catalogs = HomeCatalogSection.sections(from: settings)
        let pinned = collections.ordered.filter(\.pinToTop)
        var seen = Set<String>()
        let addon = catalogs.map(\.id).filter { seen.insert($0).inserted }
        let displayNames = Dictionary(catalogs.map { ($0.id, $0.desktopTitle(showType: true)) },
                                      uniquingKeysWith: { first, _ in first })
        if heroTitles != displayNames { heroTitles = displayNames }
        let list = pinned.map { "collection/\($0.id)" }
        var titles = Dictionary(catalogs.map { ($0.id, $0.desktopTitle(showType: true) + " · " + $0.addon.name) },
                                uniquingKeysWith: { first, _ in first })
        for entry in pinned { titles["collection/\(entry.id)"] = entry.title }
        if names != titles { names = titles }
        if addonIDs != addon { addonIDs = addon }
        if collectionIDs != list { collectionIDs = list }
        let home = settings.home.registeringShelves(ids: addon + list)
        if home != settings.home && !SnapshotHarness.isActive { settings.home = home }
    }

    private func move(_ key: String, by direction: Int, in order: [String]) {
        var home = settings.home
        var arranged = order
        if home.followAddonsOrder {
            guard let moved = NuvioCatalogOrder.moving(key, in: order, direction: direction) else { return }
            arranged = moved
        } else {
            guard let old = order.firstIndex(of: key), order.indices.contains(old + direction) else { return }
            arranged.swapAt(old, old + direction)
        }
        let byID = Dictionary(home.shelves.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let available = Set(arranged)
        home.shelves = arranged.compactMap { byID[$0] } + home.shelves.filter { !available.contains($0.id) }
        if home != settings.home { settings.home = home }
    }
}

struct NuvioContinueSettings: View {
    let onBack: () -> Void
    @ObservedObject private var settings = Settings.shared

    private func binding<T>(_ key: WritableKeyPath<HomePreferences, T>) -> Binding<T> {
        Binding(get: { settings.home[keyPath: key] }, set: { value in
            var home = settings.home
            home[keyPath: key] = value
            if home != settings.home { settings.home = home }
        })
    }

    @Environment(\.settingsContentWidth) private var width

    var body: some View {
        SettingsPageChrome(title: "Continue Watching", onBack: onBack) {
            VStack(alignment: .leading, spacing: 18) {
                SettingsControlSection(title: "Visibility") {
                    SettingsSwitchRow(title: "Show Continue Watching", subtitle: "Display the Continue Watching shelf on the Home screen.",
                                      isOn: binding(\.showContinueWatching))
                }
                SettingsSection(title: "Poster Card Style") {
                    let layout = width >= 528 ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                                             : AnyLayout(VStackLayout(spacing: 12))
                    layout {
                        ForEach(ContinueWatchingStyle.allCases) { style in
                            NuvioContinueChoice(style: style, selection: binding(\.continueWatchingStyle), compact: width < 528)
                        }
                    }
                }
                next
                SettingsControlSection(title: "On Launch") {
                    SettingsSwitchRow(title: "Resume prompt on launch",
                        subtitle: "Show a popup to continue where you left off when opening the app after leaving from the player.",
                        isOn: binding(\.showResumePromptOnLaunch))
                }
                SettingsControlSection(title: "Sort Order") {
                    NuvioPreferenceChoice(title: "Sort Order", selection: binding(\.continueWatchingSort),
                        options: ContinueWatchingSort.allCases, label: { sort in
                            switch sort {
                            case .recent: "Default"
                            case .streaming: "Streaming Style"
                            case .upcoming: "Separate Upcoming Row"
                            }
                        }, detail: { sort in
                            switch sort {
                            case .recent: "Show the most recently watched titles first."
                            case .streaming: "Show released episodes before upcoming releases."
                            case .upcoming: "Give unaired episodes their own row."
                            }
                        })
                }
                SettingsControlSection(title: "Hidden titles") {
                    SettingsStaticRow(title: "Hidden titles", subtitle: "\(settings.home.dismissedEntries.count) hidden") {
                        Button("Restore all") { settings.home.dismissedEntries = [:] }
                            .disabled(settings.home.dismissedEntries.isEmpty)
                    }
                    SettingsSwitchRow(title: "Ask Resume or Start over", isOn: binding(\.resumePrompt))
                }
            }
        }
    }

    private var next: some View {
        let calendarOnly = settings.home.continueWatchingStyle == .poster
        let explanation = "Poster cards do not show episode thumbnails, so this applies only to the episode calendar."
        return SettingsControlSection(title: "Next Up Behavior") {
            SettingsSwitchRow(title: calendarOnly ? "Prefer Episode Thumbnails in Calendar" : "Prefer Episode Thumbnails in Continue Watching",
                              subtitle: calendarOnly ? explanation : "Prefer episode thumbnails when available.", isOn: binding(\.useEpisodeThumbnails))
            SettingsSwitchRow(title: "Next Up From Furthest Episode",
                              subtitle: "Show next episode based on the furthest watched episode. Disable for rewatches to use the most recently watched episode instead.",
                              isOn: binding(\.upNextFromFurthest))
            SettingsSwitchRow(title: "Show Unaired Next Up Episodes",
                              subtitle: "Include upcoming episodes in Continue Watching before they air.", isOn: binding(\.showUnairedNextUp))
            SettingsSwitchRow(title: "Show Premieres in Continue Watching",
                              subtitle: "Show the first episode of new series from your library in Continue Watching.", isOn: binding(\.showPremieres))
            if settings.home.useEpisodeThumbnails {
                SettingsSwitchRow(title: calendarOnly ? "Blur Unwatched in Calendar" : "Blur Unwatched in Continue Watching",
                                subtitle: calendarOnly ? explanation : "Blur unwatched episode thumbnails in Continue Watching to avoid spoilers.",
                                isOn: binding(\.blurNextUp))
            }
            NuvioPreferenceChoice(title: "On Select", selection: binding(\.continueWatchingAction),
                options: ContinueWatchingAction.allCases, label: { $0.label }, detail: { action in
                    switch action {
                    case .stream: "Pick a source or resume playback."
                    case .details: "Open the details page of the title."
                    case .detailsForUpcoming: "Open details for unaired episodes and streams for the rest."
                    }
                })
        }
    }
}

private struct NuvioContinueChoice: View {
    let style: ContinueWatchingStyle
    @Binding var selection: ContinueWatchingStyle
    let compact: Bool
    @FocusState private var focused: Bool
    @State private var hovering = false
    private var selected: Bool { selection == style }
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var description: String {
        switch style {
        case .card: "TV-style landscape card"
        case .wide: "Info-dense horizontal card"
        case .poster: "Artwork-first poster card"
        }
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .circular)
        Button {
            if !selected { selection = style }
        } label: {
            Group {
                if compact {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) {
                            diagram
                            caption.frame(minWidth: 100, maxWidth: .infinity)
                        }
                        VStack(spacing: 10) { diagram; caption }
                    }.padding(.trailing, 26)
                } else {
                    VStack(spacing: 10) {
                        diagram
                        caption
                    }
                    .padding(.top, 40)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: compact ? 116 : 212, alignment: .center)
            .background(selected ? Theme.accent.opacity(0.08) : Theme.surface, in: shape)
            .overlay { if hovering { shape.fill(Theme.ink.opacity(0.04)).allowsHitTesting(false) } }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 23, weight: .medium))
                        .foregroundStyle(Theme.focusRing).padding(12).accessibilityHidden(true)
                }
            }
            .contentShape(shape)
            .animation(NuvioDesktop.tween(180, reduced: reduced), value: selected)
        }
        .buttonStyle(.plain).focusEffectDisabled().focused($focused)
        .fFocusRing(shape, isFocused: focused).onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var caption: some View {
        VStack(spacing: 6) {
            Text(NuvioText.string(style.rawValue)).font(NuvioDesktop.font(14, .semibold))
                .foregroundStyle(selected ? Theme.focusRing : Theme.ink)
            Text(NuvioText.string(description)).font(NuvioDesktop.font(12))
                .tracking(0.48).lineSpacing(3).foregroundStyle(Theme.ink3)
        }
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }

    private var diagram: some View {
        let plate = Color(hex: "39363C")
        return Group {
            switch style {
            case .card:
                LinearGradient(colors: [plate, .black], startPoint: .top, endPoint: .bottom)
                    .frame(width: 100, height: 56)
                    .overlay(alignment: .topTrailing) {
                        RoundedRectangle(cornerRadius: 2).fill(.black.opacity(0.76))
                            .frame(width: 26, height: 9).padding(5)
                    }
                    .overlay(alignment: .bottomLeading) {
                        VStack(alignment: .leading, spacing: 3) {
                            bar(28, 5, 0.56)
                            bar(58, 7, 0.76)
                            progress(width: 88, fraction: 0.56)
                        }.padding(.horizontal, 6).padding(.bottom, 3)
                    }
                    .clipShape(.rect(cornerRadius: 6))
            case .wide:
                HStack(spacing: 4) {
                    plate.frame(width: 40)
                    VStack(alignment: .leading, spacing: 10) {
                        bar(36, 8, 0.18)
                        bar(26, 6, 0.12)
                        Spacer(minLength: 0)
                        progress(width: 52, fraction: 0.60)
                    }
                    .padding(.vertical, 4).padding(.trailing, 4)
                }
                .frame(width: 100, height: 60).background(Theme.raised)
                .clipShape(.rect(cornerRadius: 6))
            case .poster:
                RoundedRectangle(cornerRadius: 8).fill(plate)
                    .frame(width: 60, height: 64)
                    .overlay(alignment: .bottom) {
                        progress(width: 40, fraction: 0.46).padding(4)
                            .background(.black.opacity(0.60), in: Capsule()).padding(.bottom, 6)
                    }
            }
        }
        .frame(width: 124, height: 88)
        .background(selected ? Theme.ink.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityHidden(true)
    }

    private func bar(_ width: CGFloat, _ height: CGFloat, _ opacity: Double) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(Theme.ink.opacity(opacity)).frame(width: width, height: height)
    }

    private func progress(width: CGFloat, fraction: CGFloat) -> some View {
        Capsule().fill(Theme.ink.opacity(0.18)).frame(width: width, height: 4)
            .overlay(alignment: .leading) { Capsule().fill(Theme.accentFill).frame(width: width * fraction) }
    }
}
