import Foundation

extension TmdbModule {
    /// SettingsRowHighlight uses the visible row title as the scroll target.
    var desktopTitle: String {
        switch self {
        case .trailers, .seasonPosters: title
        case .artwork: "Artwork"
        case .basicInfo: "Basic Info"
        case .details: "Details"
        case .credits: "Credits"
        case .productions: "Productions"
        case .networks: "Networks"
        case .episodes: "Episodes"
        case .recommendations: "More Like This"
        case .collections: "Collections"
        }
    }
}

/// Desktop-only destinations. Legacy routes remain intact for the Fastio ledger,
/// command-line links and saved deep links.
enum ServiceSettingsSearch {
    private struct Group {
        let page: NuvioSettingsPage
        let tag: String
        let route: SettingsRoute
        let icon: String
        let titles: [String]
    }

    private static let groups = [
        Group(page: .catalogs, tag: "catalogs", route: .home, icon: "rectangle.grid.3x2",
              titles: ["Catalogs", "Follow addons order", "Custom title", "Use as hero source"]),
        Group(page: .collections, tag: "collections", route: .appearance, icon: "folder",
              titles: ["Collections", "New Collection", "Import collections", "Copy JSON"]),
        Group(page: .tmdb, tag: "tmdb", route: .integrations, icon: "film",
              titles: ["TMDB Enrichment", "Personal API key", "Language code", "Enable TMDB Enrichment"]
                  + TmdbModule.allCases.map(\.desktopTitle)),
        Group(page: .ratings, tag: "ratings", route: .integrations, icon: "star",
              titles: ["MDBList Ratings", "Use Ratings on Hero", "Enable MDBList Ratings",
                       "MDBList API Key", "External Ratings Providers"]),
        Group(page: .usenet, tag: "usenet", route: .integrations, icon: "cloud",
              titles: ["Usenet", "NZB files"]),
        Group(page: .route(.debrid), tag: "debrid", route: .debrid, icon: "cloud",
              titles: ["TorBox", "Premiumize", "Name template", "Description template",
                       "Detailed preset", "Use for media servers", "Reset formatting"]),
        Group(page: .route(.plugins), tag: "plugins", route: .plugins, icon: "puzzlepiece",
              titles: ["Enable plugin providers globally", "Group plugin providers by repository",
                       "Add Repository", "Installed Repositories", "Providers"]),
        Group(page: .route(.mediaServers), tag: "servers", route: .mediaServers, icon: "server.rack",
              titles: ["Jellyfin", "Emby", "Plex", "Silo"]),
        Group(page: .route(.addons), tag: "addons", route: .addons, icon: "puzzlepiece.extension",
              titles: ["Add Addon", "Installed Addons"]),
        Group(page: .route(.tracking), tag: "tracking", route: .tracking, icon: "arrow.triangle.2.circlepath",
              titles: ["Library Source", "Watch Progress"]),
        Group(page: .trackingTools, tag: "tracking-tools", route: .tracking, icon: "key",
              titles: ["App keys", "Tracking settings", "Sync now"]),
        Group(page: .contributors, tag: "credits", route: .licenses, icon: "heart",
              titles: ["Supporters & Contributors", "Supporters", "Contributors"]),
        Group(page: .updates, tag: "updates", route: .about, icon: "icloud.and.arrow.down",
              titles: ["Check for updates"]),
        Group(page: .connections, tag: "connections", route: .integrations, icon: "link",
              titles: ["Fastio integrations", "Import from Stremio"]),
        Group(page: .maintenance, tag: "maintenance", route: .advanced, icon: "wrench",
              titles: ["Local controls and diagnostics", "Discord application ID"]),
        Group(page: .route(.privacy), tag: "privacy", route: .privacy, icon: "hand.raised",
              titles: ["Privacy Policy"])
    ]

    static let entries: [SettingsSearchEntry] = groups.flatMap { group in
        group.titles.map { title in
            SettingsSearchEntry(id: "services/\(group.tag)/\(title)", title: title,
                                subtitle: group.page.title, context: group.page.title,
                                systemImage: group.icon, route: group.route)
        }
    }

    static func page(for entry: SettingsSearchEntry) -> NuvioSettingsPage? {
        let id = entry.id
        if id.hasPrefix("services/") {
            let tag = id.dropFirst("services/".count).prefix { $0 != "/" }
            return groups.first(where: { $0.tag == tag })?.page
        }
        if id.hasPrefix("home-shelf-") || ["v3-home-Custom title", "v3-home-Use as hero source",
                                          "v3-home-Move up", "v3-home-Move down"].contains(id) { return .catalogs }
        // Desktop sections differ from the classic ledger. Keep its saved
        // IDs and routes intact, and resolve the destination before consulting it.
        if id.hasPrefix("v3-streams-") || id.hasPrefix("v3-stream-option-") || id.hasPrefix("nuvio-selection-")
            || id == "v3-appearance-Sources, sorting, filters and autoplay." {
            return .playback(.streamSelection)
        }
        if entry.route == .playback {
            switch target(for: entry) {
            case "Stream selection", "Autoplay", "Preferred quality", "Prefer cached streams", "Reuse last link",
                 "Last link cache duration":
                return .playback(.streamSelection)
            case "Show loading overlay", "Player shortcuts":
                return .playback(.interface)
            case "Decoder priority", "Decode threads", "Video sizing":
                return .playback(.video)
            default: break
            }
        }
        if id == "collections" || id.hasPrefix("collection-") { return .collections }
        if id.hasPrefix("v3-tmdb-") { return .tmdb }
        if id.hasPrefix("v3-tracking-") && entry.title != "Tracking providers" { return .trackingTools }
        if entry.route == .meta && entry.title == "Show MDBList ratings" { return .ratings }
        if entry.route == .advanced && ["Diagnostics", "Share crash reports", "Cache", "Reveal player log", "Show the log file in Finder.", "Images",
                                       "Metadata & streams", "Network responses"].contains(entry.title) {
            return .maintenance
        }
        switch id {
        case "supporter-membership", "upstream-contributors": return .contributors
        case "software-updates": return .updates
        case "agent-control", "export-diagnostics", "previous-launch", "include-player-log", "clear-network-cache", "clear-cw-cache",
             "prune-responses": return .maintenance
        case "discord-presence": return .route(.advanced)
        case "letterboxd-username", "moctale", "apple-music": return .connections
        default: return nil
        }
    }

    static func target(for entry: SettingsSearchEntry) -> String {
        if entry.id.hasPrefix("home-shelf-") { return entry.id }
        return switch entry.id {
        case "v3-tmdb-API key or read token": "Personal API key"
        case "v3-tmdb-Language (for example en-US)": "Language code"
        case "v3-tmdb-Enable TMDB enrichment": "Enable TMDB Enrichment"
        case "v3-appearance-Keep the last": "Recent Searches"
        case "remember-last-profile": "Remember last profile"
        case "clear-cw-cache": "Refresh continue watching"
        case "clear-network-cache": "Network responses"
        case "v3-appearance-Sources, sorting, filters and autoplay.": "Selection"
        case "v3-playback-Re-open the last working link for the same episode (capped at 2 h 15 m for TorBox).": "Reuse last link"
        case "v3-playback-Display the loading state while the stream starts.": "Show loading overlay"
        case "v3-playback-Preferred resolution when links offer several.": "Preferred quality"
        case "v3-playback-Prefer instantly playable debrid results.": "Prefer cached streams"
        case "v3-playback-0 keeps the player default; 1 is lean software decode.": "Decode threads"
        case "v3-playback-Stream auto-play", "v3-playback-Stream selection and autoplay",
             "v3-playback-Manual, first-stream or regex selection; cancellable 3-second countdown.": "Autoplay"
        case "services/ratings/MDBList API Key": "API Key"
        case "v3-meta-Show MDBList ratings", "nuvio-meta-Show MDBList ratings": "Enable MDBList Ratings"
        case "services/credits/Supporters", "supporter-membership": "Supporters"
        case "services/credits/Contributors", "upstream-contributors": "Contributors"
        default: entry.targetTitle
        }
    }
}
