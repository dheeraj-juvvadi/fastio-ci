import SwiftUI

// MARK: - Content & Discovery (source settings/ContentDiscoverySettingsPage.kt)
//
struct ContentDiscoverySettingsScreen: View {
    let onBack: () -> Void
    let onOpenAddons: () -> Void
    var sourcesOnly = false
    var searchOnly = false
    @ObservedObject private var addonStore = AddonStore.shared
    @ObservedObject private var searchHistory = SearchHistoryStore.shared
    @State private var showingServers = false
    @State private var showingPlugins = false

    var body: some View {
        SettingsPageChrome(title: "Content & Discovery", onBack: onBack) {
            if !sourcesOnly { searchSection }
            if !searchOnly { sourcesSection }
        }
        .sheet(isPresented: $showingServers) {
            MediaServersSettingsScreen(onBack: { showingServers = false })
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsInlinePage, false)
        }
        .sheet(isPresented: $showingPlugins) {
            PluginsSettingsScreen(onBack: { showingPlugins = false })
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsInlinePage, false)
        }
    }

    private var searchSection: some View {
        SettingsSection(title: Theme.isNuvio ? "SEARCH" : "Search") {
            SettingsGroup {
                SettingsSwitchRow(
                    title: Theme.isNuvio ? "Recent Searches" : "Recent searches",
                    subtitle: Theme.isNuvio ? "Save recent searches and show them when the search bar is focused." : "Keep the last \(SearchHistoryStore.maxRecentSearches) searches on this device.",
                    isOn: Binding(
                        get: { searchHistory.enabled },
                        set: { searchHistory.enabled = $0 }
                    )
                )
                if searchHistory.enabled && !searchHistory.recent.isEmpty {
                    SettingsNavigationRow(
                        title: "Clear recent searches",
                        subtitle: "\(searchHistory.recent.count) saved",
                        systemImage: "clock.arrow.circlepath",
                        showsChevron: false
                    ) {
                        searchHistory.clear()
                    }
                }
            }
        }
    }

    private var sourcesSection: some View {
        SettingsSection(title: "Sources") {
            SettingsGroup {
                SettingsNavigationRow(
                    title: "Addons",
                    subtitle: "\(addonStore.addons.count) installed · \(addonStore.addons.filter(\.enabled).count) enabled",
                    systemImage: "puzzlepiece.extension.fill"
                ) {
                    onOpenAddons()
                }
                SettingsNavigationRow(
                    title: "Media Servers",
                    subtitle: "Connect Plex, Jellyfin, Emby or Silo and sync selected libraries.",
                    systemImage: "externaldrive.connected.to.line.below"
                ) { showingServers = true }
                SettingsNavigationRow(
                    title: "Plugins",
                    subtitle: "Install, enable and order trusted stream repositories.",
                    systemImage: "bolt.fill"
                ) { showingPlugins = true }
            }
        }
    }
}
