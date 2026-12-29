import SwiftUI

// MARK: - Detail page (Meta Screen) settings
//
// Per-profile port of `MetaScreenSettingsScreen`: section order/visibility,
// hero treatment, episode presentation and ratings switches. ACTIONS and
// OVERVIEW are pinned, matching upstream.

struct MetaScreenSettingsScreen: View {
    var onBack: (() -> Void)? = nil
    var openRatingsKey: (() -> Void)? = nil
    @ObservedObject private var settings = Settings.shared

    private var meta: MetaScreenSettings { settings.metaScreen }

    private func update(_ mutate: (inout MetaScreenSettings) -> Void) {
        var next = settings.metaScreen
        mutate(&next)
        if settings.metaScreen != next { settings.metaScreen = next }
    }

    var body: some View {
        if let openRatingsKey {
            VStack(alignment: .leading, spacing: 18) {
                SettingsGroup {
                    SettingsSwitchRow(title: "Use Ratings on Hero", isOn: $settings.metaScreen.showOverallRatings)
                    SettingsNavigationRow(title: "API Key", subtitle: "Manage MDBList in Tracking", action: openRatingsKey)
                }
                externalRatings
            }
        } else {
            detailSettings
        }
    }

    private var detailSettings: some View {
        SettingsPageChrome(title: Theme.isNuvio ? "Detail Page" : "Title page",
                           subtitle: Theme.isNuvio ? nil : "Arrange detail pages, artwork and episode cards.", onBack: onBack) {
            VStack(alignment: .leading, spacing: 24) {
                if Theme.isNuvio {
                    NuvioMetaSettings()
                    externalRatings
                } else {
                    legacy
                }
            }
        }
    }

    private var externalRatings: some View {
        SettingsControlSection(title: openRatingsKey == nil ? "External ratings" : "External Ratings Providers") {
            SettingsPreferenceToggle(openRatingsKey == nil ? "Show MDBList ratings" : "Enable MDBList Ratings", isOn: Binding(
                get: { meta.usesExternalRatings(EnrichmentStore.shared.settings) },
                set: { value in update { $0.externalRatingsEnabled = value } }
            ))
            if meta.usesExternalRatings(EnrichmentStore.shared.settings) {
                ForEach(RatingProvider.allCases, id: \.self) { provider in
                    SettingsPreferenceToggle(provider.name, isOn: Binding(
                        get: { meta.ratingProviders(EnrichmentStore.shared.settings).contains(provider) },
                        set: { value in update { prefs in
                            var enabled = prefs.ratingProviders(EnrichmentStore.shared.settings)
                            if value { enabled.insert(provider) } else { enabled.remove(provider) }
                            prefs.externalRatingSources = enabled
                        } }
                    ))
                }
                if !MdbListClient.shared.isAuthenticated, !MdbListClient.shared.isConnectedWithAPIKey,
                   EnrichmentStore.shared.settings.mdblistAPIKey.isEmpty {
                    Text("Connect MDBList in Tracking to load ratings.").font(FFont.caption).foregroundStyle(Theme.ink2)
                }
            }
        }
    }

    @ViewBuilder private var legacy: some View {
        SettingsControlSection(title: "Layout") {
            SettingsPreferenceToggle("Use tabs for sections", isOn: Binding(
                get: { meta.usesTabs },
                set: { value in update { $0.usesTabs = value } }
            ))
            SettingsPreferencePicker("Background", selection: Binding(
                get: { meta.backgroundMode },
                set: { value in update { $0.backgroundMode = value } }
            )) {
                ForEach(MetaBackgroundMode.allCases) { Text($0.label).tag($0) }
            }
            SettingsPreferenceToggle("Show overall ratings", isOn: Binding(
                get: { meta.showOverallRatings },
                set: { value in update { $0.showOverallRatings = value } }
            ))
            SettingsPreferenceToggle("Show episode ratings", isOn: Binding(
                get: { meta.episodeRatingsVisible },
                set: { value in update { $0.episodeRatingsVisible = value } }
            ))
            SettingsPreferenceToggle("Hero trailer", isOn: Binding(
                get: { meta.heroTrailer },
                set: { value in update { $0.heroTrailer = value } }
            ))
            SettingsPreferenceToggle("Poster transition", isOn: Binding(
                get: { meta.posterTransition },
                set: { value in update { $0.posterTransition = value } }
            ))
        }

        externalRatings
        SettingsControlSection(title: "Episodes") {
            SettingsPreferencePicker("Episode cards", selection: Binding(
                get: { meta.episodeStyle },
                set: { value in update { $0.episodeStyle = value } }
            )) {
                ForEach(EpisodeCardStyle.allCases) { Text($0.label).tag($0) }
            }
            SettingsPreferenceToggle("Blur unwatched episode stills", isOn: Binding(
                get: { meta.blurUnwatched },
                set: { value in update { $0.blurUnwatched = value } }
            ))
        }

        SettingsControlSection(title: "Sections") {
            ForEach(meta.sections) { section in
                sectionRow(section)
            }
            Text("Sections load only when a TMDB key is configured in Integrations; empty sections are hidden.")
                .font(FFont.caption)
        }
        PillButton(title: "Reset title page", height: 32) { settings.metaScreen = MetaScreenSettings() }
    }

    @ViewBuilder
    private func sectionRow(_ section: MetaSectionSetting) -> some View {
        HStack(spacing: 10) {
            SettingsPreferenceToggle(section.key.title, isOn: Binding(
                get: { meta.isEnabled(section.key) },
                set: { value in update { $0.setEnabled(value, for: section.key) } }
            ))
            .disabled(section.key.isPinned)

            if !section.key.isPinned {
                SettingsOrderButtons(name: section.key.title, canMoveUp: firstMovableKey != section.key,
                                     canMoveDown: lastMovableKey != section.key) { move(section.key, offset: $0) }
            }
        }
    }

    private var movableKeys: [MetaSectionKey] {
        meta.sections.filter { !$0.key.isPinned }.map(\.key)
    }

    private var firstMovableKey: MetaSectionKey? { movableKeys.first }
    private var lastMovableKey: MetaSectionKey? { movableKeys.last }

    private func move(_ key: MetaSectionKey, offset: Int) {
        update { next in
            let movable = next.sections.filter { !$0.key.isPinned }
            guard let current = movable.firstIndex(where: { $0.key == key }) else { return }
            let target = current + offset
            guard movable.indices.contains(target) else { return }
            var reordered = movable
            let item = reordered.remove(at: current)
            reordered.insert(item, at: target)
            next.sections = next.sections.filter { $0.key.isPinned } + reordered
        }
    }
}
