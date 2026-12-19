import Foundation

// The Settings tab itself is `SettingsScreen` in SettingsLedgerScreen.swift
// (areas, chapters, ledger rows). The route and category models below are kept
// unchanged so existing deep links, agent pages and tests keep their meaning.

enum SettingsCategory: String, CaseIterable, Identifiable {
    case playback, sources, subtitles, appearance, profiles, notifications, integrations, privacy, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .playback: "Playback"
        case .sources: "Sources & debrid"
        case .subtitles: "Subtitles"
        case .appearance: "Appearance"
        case .profiles: "Profiles"
        case .notifications: "Notifications"
        case .integrations: "Integrations"
        case .privacy: "Privacy"
        case .about: "About"
        }
    }
    var icon: String {
        switch self {
        case .playback: "play"
        case .sources: "link"
        case .subtitles: "captions.bubble"
        case .appearance: "paintbrush"
        case .profiles: "person"
        case .notifications: "bell"
        case .integrations: "square.grid.2x2"
        case .privacy: "hand.raised"
        case .about: "info.circle"
        }
    }
    var route: SettingsRoute {
        switch self {
        case .playback: .playback
        case .sources: .sources
        case .subtitles: .subtitles
        case .appearance: .appearance
        case .profiles: .profiles
        case .notifications: .notifications
        case .integrations: .integrations
        case .privacy: .privacy
        case .about: .about
        }
    }
}

struct SettingsNavItem: Hashable, Identifiable {
    let category: SettingsCategory
    let child: SettingsRoute?
    var id: SettingsNavItem { self }
}

extension SettingsCategory {
    /// Pages inside the category, in the order its own page lists them.
    var children: [SettingsRoute] {
        switch self {
        case .playback: [.downloads]
        case .sources: [.debrid, .addons, .streams, .mediaServers, .plugins, .skipSources]
        case .appearance: [.home, .continueWatching, .posters, .meta, .contentDiscovery]
        case .integrations: [.tracking]
        case .about: [.backup, .licenses, .advanced]
        case .subtitles, .profiles, .notifications, .privacy: []
        }
    }
}

extension SettingsRoute {
    var title: String {
        switch self {
        case .root, .about: "About"
        case .appearance: "Appearance"
        case .playback: "Playback"
        case .downloads: "Downloads"
        case .integrations: "Integrations"
        case .debrid: "Connected services"
        case .notifications: "Notifications"
        case .contentDiscovery: "Content & discovery"
        case .addons: "Addons"
        case .profiles: "Profiles"
        case .advanced: "Advanced"
        case .backup: "Backup & restore"
        case .tracking: "Tracking"
        case .licenses: "Licenses"
        case .sources: "Sources & debrid"
        case .subtitles: "Subtitles"
        case .privacy: "Privacy"
        case .home: "Homescreen"
        case .continueWatching: "Continue watching"
        case .posters: "Posters"
        case .meta: "Title page"
        case .streams: "Streams"
        case .mediaServers: "Media servers"
        case .plugins: "Plugins"
        case .skipSources: "Skip sources"
        }
    }
}

enum SettingsRoute: Hashable {
    case root, appearance, playback, downloads, integrations, debrid, notifications
    case contentDiscovery, addons, profiles, advanced, backup, tracking, licenses
    case sources, subtitles, privacy, about, home, continueWatching, posters, meta, streams, mediaServers, plugins, skipSources

    var category: SettingsCategory {
        switch self {
        case .playback, .downloads: .playback
        case .sources, .debrid, .addons, .streams, .mediaServers, .plugins, .skipSources: .sources
        case .subtitles: .subtitles
        case .appearance, .contentDiscovery, .home, .continueWatching, .posters, .meta: .appearance
        case .profiles: .profiles
        case .notifications: .notifications
        case .integrations, .tracking: .integrations
        case .privacy: .privacy
        case .root, .about, .advanced, .backup, .licenses: .about
        }
    }
}

enum AppVersion {
    static var display: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1"
    }
    static var build: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
    }
}
