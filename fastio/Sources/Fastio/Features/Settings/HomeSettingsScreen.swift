import SwiftUI

struct HomeSettingsScreen: View {
    var onBack: () -> Void
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var collections = CollectionStore.shared

    private func binding<Value>(_ key: WritableKeyPath<HomePreferences, Value>) -> Binding<Value> {
        Binding(get: { settings.home[keyPath: key] }, set: {
            var next = settings.home
            next[keyPath: key] = $0
            settings.home = next
        })
    }

    var body: some View {
        SettingsPageChrome(title: "Homescreen", onBack: onBack) {
            VStack(alignment: .leading, spacing: 24) {
                SettingsControlSection(title: "Hero and catalogs") {
                    SettingsPreferenceToggle("Show hero", isOn: binding(\.showHero))
                    // Per profile. Classic is the banner; Gallery is the poster
                    // track. Both keep the same selected title.
                    SettingsPreferencePicker("Hero style", selection: binding(\.heroStyle)) {
                        ForEach(HomeHeroStyle.allCases) { Text($0.title).tag($0) }
                    }
                    .disabled(!settings.home.showHero)
                    SettingsPreferenceToggle("Autoplay muted banner trailers", isOn: binding(\.playsBannerTrailers))
                        .disabled(!settings.home.showHero || settings.home.heroStyle == .gallery)
                    SettingsPreferenceToggle("Keep Home focused on return", isOn: Binding(
                        get: { settings.home.preservesHomeFocus },
                        set: { value in
                            var next = settings.home
                            next.keepHomeFocused = value
                            settings.home = next
                        }
                    ))
                    SettingsPreferenceToggle("Show catalog type", isOn: binding(\.showTypeCaption))
                    SettingsPreferenceToggle("Hide unreleased titles", isOn: binding(\.hideUnreleased))
                    Text("Choose any hero sources. The hero shows up to six titles and follows your saved source order.")
                        .font(FFont.caption).foregroundStyle(Theme.ink2)
                }
                SettingsControlSection(title: "Shelves", caption: "Top to bottom, as Home shows them") {
                    ForEach(settings.home.shelves) { shelf in
                        ShelfRow(name: shelfName(shelf.id), enabled: shelfBinding(shelf.id, \.enabled),
                                 title: shelfBinding(shelf.id, \.title),
                                 hero: shelf.id.hasPrefix("collection/") ? nil : heroBinding(shelf.id),
                                 canMoveUp: settings.home.shelves.first?.id != shelf.id,
                                 canMoveDown: settings.home.shelves.last?.id != shelf.id) { move(shelf.id, offset: $0) }
                    }
                }
                PillButton(title: "Reset Home preferences", height: 32) {
                    settings.home = HomePreferences()
                    registerShelves()
                }
            }
        }
        .task { registerShelves() }
        .onChange(of: settings.addons) { _, _ in registerShelves() }
        .onChange(of: collections.collections) { _, _ in registerShelves() }
    }

    private func shelfName(_ id: String) -> String {
        if let section = HomeCatalogSection.sections(from: settings).first(where: { $0.id == id }) {
            return "\(section.title.asTitle) — \(section.addon.name)"
        }
        return collections.collections.first(where: { "collection/\($0.id)" == id })?.title ?? "Unavailable shelf"
    }

    private func shelfBinding<Value>(_ id: String, _ key: WritableKeyPath<HomeShelfPreference, Value>) -> Binding<Value> {
        Binding(get: { (settings.home.shelves.first(where: { $0.id == id }) ?? HomeShelfPreference(id: id))[keyPath: key] }, set: { value in
            var next = settings.home
            guard let index = next.shelves.firstIndex(where: { $0.id == id }) else { return }
            next.shelves[index][keyPath: key] = value
            settings.home = next
        })
    }

    private func registerShelves() {
        guard !SnapshotHarness.isActive else { return }
        let ids = HomeCatalogSection.sections(from: settings).map(\.id)
            + collections.ordered.filter(\.pinToTop).map { "collection/\($0.id)" }
        let next = settings.home.registeringShelves(ids: ids)
        if next != settings.home { settings.home = next }
    }

    private func heroBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { settings.home.shelves.first { $0.id == id }?.hero ?? false }, set: { value in
            var next = settings.home
            guard let index = next.shelves.firstIndex(where: { $0.id == id }) else { return }
            next.shelves[index].hero = value
            settings.home = next
        })
    }

    private func move(_ id: String, offset: Int) {
        var next = settings.home
        guard let index = next.shelves.firstIndex(where: { $0.id == id }),
              next.shelves.indices.contains(index + offset) else { return }
        next.shelves.swapAt(index, index + offset)
        settings.home = next
    }
}

struct ContinueWatchingSettingsScreen: View {
    var onBack: () -> Void
    @ObservedObject private var settings = Settings.shared

    private func binding<Value>(_ key: WritableKeyPath<HomePreferences, Value>) -> Binding<Value> {
        Binding(get: { settings.home[keyPath: key] }, set: {
            var next = settings.home
            next[keyPath: key] = $0
            settings.home = next
        })
    }

    var body: some View {
        SettingsPageChrome(title: "Continue Watching", onBack: onBack) {
            SettingsControlSection(title: "Row") {
                SettingsPreferenceToggle("Show Continue Watching", isOn: binding(\.showContinueWatching))
                SettingsPreferencePicker("Card style", selection: binding(\.continueWatchingStyle)) {
                    ForEach(ContinueWatchingStyle.allCases) { Text($0.rawValue).tag($0) }
                }
                SettingsPreferencePicker("Sort", selection: binding(\.continueWatchingSort)) {
                    ForEach(ContinueWatchingSort.allCases) { Text($0.rawValue).tag($0) }
                }
                SettingsPreferenceToggle("Ask Resume or Start over", isOn: binding(\.resumePrompt))
            }
            SettingsControlSection(title: "Next up") {
                SettingsPreferenceToggle("Next up from furthest watched episode", isOn: binding(\.upNextFromFurthest))
                SettingsPreferenceToggle("Use episode thumbnails", isOn: binding(\.useEpisodeThumbnails))
                SettingsPreferenceToggle("Show unaired next-up episodes", isOn: binding(\.showUnairedNextUp))
                SettingsPreferenceToggle("Blur next-up thumbnails", isOn: binding(\.blurNextUp))
            }
            SettingsControlSection(title: "Hidden titles") {
                SettingsStaticRow(title: "Hide everything in the row now", subtitle: "Your watch history stays. Playing a title brings it back.") {
                    PillButton(title: "Hide all", height: 32) {
                        var next = settings.home
                        let now = Date()
                        for entry in WatchHistory.shared.continueWatching { next.dismissedEntries[entry.id] = now }
                        settings.home = next
                    }
                }
                SettingsStaticRow(title: "Hidden titles", subtitle: "\(settings.home.dismissedEntries.count) hidden") {
                    PillButton(title: "Restore all", height: 32) { settings.home.dismissedEntries = [:] }
                        .disabled(settings.home.dismissedEntries.isEmpty)
                }
            }
        }
    }
}

/// One shelf: on or off and its place, with its own title and hero use folded.
private struct ShelfRow: View {
    let name: String
    let enabled: Binding<Bool>
    let title: Binding<String>
    let hero: Binding<Bool>?
    let canMoveUp: Bool
    let canMoveDown: Bool
    let move: (Int) -> Void
    @State private var open = false
    @Environment(\.settingsRowTarget) private var rowTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button { open.toggle() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.ink2).rotationEffect(.degrees(open ? 90 : 0))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title.wrappedValue.isEmpty ? name : title.wrappedValue).jbs(14, .semibold)
                                .foregroundStyle(enabled.wrappedValue ? Theme.ink : Theme.ink2).lineLimit(1)
                            if hero?.wrappedValue == true { Text("Feeds the hero").jbs(12).foregroundStyle(Theme.ink2) }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(name) options")
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                SettingsOrderButtons(name: name, canMoveUp: canMoveUp, canMoveDown: canMoveDown, move: move)
                Toggle(name, isOn: enabled).labelsHidden().toggleStyle(SettingsToggleStyle(showsLabel: false))
            }
            if open {
                SettingsPreferenceField("Custom title", text: title)
                if let hero { SettingsPreferenceToggle("Use as hero source", isOn: hero) }
            }
        }
        .fMotion(Motion.sheet, value: open)
        .modifier(SettingsRowHighlight(title: name))
        .onChange(of: rowTarget, initial: true) { _, target in
            // A search result for something folded inside opens it.
            if target == "Custom title" || target == "Use as hero source" { open = true }
        }
    }
}
