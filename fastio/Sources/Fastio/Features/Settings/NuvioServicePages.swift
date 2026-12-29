import SwiftUI

/// Desktop destinations share the same account, provider and cloud editors
/// as the settings ledger, including their profile and sign-in lifetimes.
struct ServiceAccountPage: View {
    let openProfiles: () -> Void
    let openSupporters: () -> Void
    @ObservedObject private var auth = AuthStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            AccountScreen(ledgerPart: .account)
            SettingsGroup {
                SettingsNavigationRow(title: "Profiles", systemImage: "person.2", action: openProfiles)
                SettingsNavigationRow(title: "Supporters & Contributors", systemImage: "heart", action: openSupporters)
            }
            if auth.state.isLoggedIn { AccountScreen(ledgerPart: .leave) }
        }
    }
}

struct ServiceTMDBPage: View {
    @ObservedObject private var store = EnrichmentStore.shared
    @Environment(\.settingsRowTarget) private var target
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup {
                SettingsNavigationRow(title: "Personal API key",
                                      subtitle: store.settings.trimmedTMDBKey.isEmpty ? "Not configured" : "Configured") {
                    editing = true
                }
                SettingsNavigationRow(title: "Language code", subtitle: store.settings.tmdbLanguage) { editing = true }
                SettingsSwitchRow(title: "Enable TMDB Enrichment", isOn: Binding(
                    get: { store.settings.tmdbEnabled },
                    set: { enabled in store.update { $0.tmdbEnabled = enabled } }
                ))
            }
            if store.settings.tmdbEnabled {
                SettingsControlSection(title: "TMDB Enrichment") {
                    ForEach(TmdbModule.allCases, id: \.self) { module in
                        SettingsPreferenceToggle(module.desktopTitle, isOn: Binding(
                            get: { store.settings.tmdbModules.contains(module) },
                            set: { enabled in
                                store.update { settings in
                                    if enabled { settings.tmdbModules.insert(module) }
                                    else { settings.tmdbModules.remove(module) }
                                }
                            }
                        ))
                    }
                }
            }
        }
        .sheet(isPresented: $editing) { TMDBKeySheet() }
        .onChange(of: target, initial: true) { _, value in
            if value == "Personal API key" || value == "Language code" { editing = true }
        }
    }
}

struct ServiceUsenetPage: View {
    let openAccounts: () -> Void
    @State private var showsCloud = false

    var body: some View {
        SettingsGroup {
            SettingsNavigationRow(title: "TorBox", subtitle: "Manage your cloud account", action: openAccounts)
            SettingsNavigationRow(title: "NZB files", subtitle: "Open the cloud library to add or manage downloads") {
                showsCloud = true
            }
        }
        .sheet(isPresented: $showsCloud) { DebridCloudScreen() }
    }
}

struct ServiceTrackingPage: View {
    let openTools: (String) -> Void
    @Environment(\.selectAppTab) private var selectTab
    @ObservedObject private var settings = Settings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup {
                if let selectTab {
                    SettingsNavigationRow(title: "Library Source", subtitle: "Choose a provider or list in Library") {
                        selectTab(.library)
                    }
                }
                SettingsNavigationRow(title: "Watch Progress", subtitle: "Sync watched titles and playback positions") {
                    openTools("Watch-state sync")
                }
                SettingsNavigationRow(title: "Tracking settings", subtitle: "Provider accounts and app keys") {
                    openTools("Providers")
                }
            }
            IntegrationsTrackingSection(profile: settings.activeProfileID, configure: openTools,
                                        openNextEpisode: nil, scrobbleControls: true)
        }
    }
}

struct ServiceContributorsPage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SupporterMembershipSection().id("Supporters")
            UpstreamContributors().id("Contributors")
        }
    }
}
