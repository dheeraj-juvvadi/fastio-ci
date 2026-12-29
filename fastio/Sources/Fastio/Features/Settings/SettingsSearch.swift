import SwiftUI

// MARK: - Settings search
//
// Port of `settings/SettingsSearch.kt`: a flat, searchable index of the root
// rows and the pages behind them. The source reveals the field on scroll and
// matches on title + description + page + section; here the field is always
// present at the top of the root and matches the same fields.

struct SettingsSearchEntry: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let context: String
    let systemImage: String
    let route: SettingsRoute
    /// Account rows open the account sheet rather than pushing a route.
    var presentsAccount: Bool = false

    var targetTitle: String {
        switch id {
        case "layout", "theme": return "Theme"
        case "buffering": return "Custom buffering"
        case "v3-playback-Decoder": return "Buffer"
        case "v3-playback-Starting playback": return "Start"
        case "v3-playback-Skip segments": return "Skip"
        case "v3-subtitles-Subtitle rendering": return "Style"
        case "v3-subtitles-Subtitle and audio": return "Languages"
        case "home-layout", "collections": return "Homescreen"
        case "poster-card-style": return "Poster shape"
        case "subtitles": return "Preferred subtitle language"
        case "tracking": return "Trakt"
        case "account-status": return "Status"
        case "account": return "Account"
        case "v3-subtitles-Hide other subtitle tracks in the picker.": return "Show preferred subtitles only"
        case "v3-appearance-Keep the last": return "Recent searches"
        // Profiles resolve by UUID, so two profiles with the same name stay distinct.
        case _ where id.hasPrefix("profile-") && !id.hasPrefix("profile-option-"): return id
        default: return title
        }
    }

    var area: SettingsArea {
        presentsAccount ? .accounts : SettingsArea.destination(for: route).0
    }
}

enum SettingsSearchIndex {
    static let entries: [SettingsSearchEntry] = [
        .init(id: "live-tv", title: "Live TV", subtitle: "IPTV, M3U playlists, Xtream providers and XMLTV guides.",
              context: "Sources", systemImage: "antenna.radiowaves.left.and.right", route: .sources),
        .init(id: "controller-input", title: "Controller Input",
              subtitle: "Use a gamepad to navigate and control playback.",
              context: "Advanced", systemImage: "gamecontroller", route: .advanced),
        .init(id: "controller-sounds", title: "Controller & Keyboard Sounds",
              subtitle: "Play audio feedback during keyboard and controller navigation.",
              context: "Advanced", systemImage: "speaker.wave.2", route: .advanced),
        .init(id: "interface-theme", title: "Interface",
              subtitle: "Switch between the Nuvio and Fastio interfaces.",
              context: "Appearance", systemImage: "rectangle.3.group", route: .appearance),
        .init(id: "agent-control", title: "Control from other apps",
              subtitle: "Let scripts, assistants and the command line control this profile.",
              context: "Advanced", systemImage: "terminal", route: .advanced),
        .init(id: "profiles", title: "Profiles",
              subtitle: "Create, edit and delete profiles.",
              context: "Account", systemImage: "person.crop.circle", route: .profiles),
        .init(id: "switch-profile", title: "Switch Profile",
              subtitle: "Change to a different profile.",
              context: "Account", systemImage: "person.2.fill", route: .profiles),
        .init(id: "tracking", title: "Tracking",
              subtitle: "Connect tracking providers and choose which one powers your Library and Continue Watching.",
              context: "Account", systemImage: "arrow.triangle.2.circlepath", route: .tracking),
        .init(id: "account", title: "Account",
              subtitle: "Nuvio account status and sign out.",
              context: "Account", systemImage: "person.crop.circle", route: .root,
              presentsAccount: true),
        .init(id: "fastio-privacy", title: "How Fastio uses data",
              subtitle: "Local viewing history, addon requests, tracking, sync and app control.",
              context: "Privacy", systemImage: "hand.raised", route: .privacy),
        .init(id: "account-status", title: "Status",
              subtitle: "Signed-in account and plan.",
              context: "Account", systemImage: "person.crop.circle", route: .root,
              presentsAccount: true),
        .init(id: "account-sign-out", title: "Sign Out",
              subtitle: "Sign out of the current Nuvio account.",
              context: "Account", systemImage: "person.crop.circle", route: .root,
              presentsAccount: true),
        .init(id: "trakt-authentication", title: "Trakt",
              subtitle: "Connect Trakt for scrobbling and sync.",
              context: "Tracking", systemImage: "arrow.triangle.2.circlepath", route: .tracking),
        .init(id: "simkl-authentication", title: "Simkl",
              subtitle: "Connect Simkl for scrobbling and sync.",
              context: "Tracking", systemImage: "arrow.triangle.2.circlepath", route: .tracking),
        .init(id: "mdblist-authentication", title: "MDBList",
              subtitle: "Connect MDBList for ratings and lists.",
              context: "Tracking", systemImage: "arrow.triangle.2.circlepath", route: .tracking),
        .init(id: "layout", title: "Layout",
              subtitle: "Theme, display, language and nav bar style.",
              context: "General", systemImage: "paintpalette.fill", route: .appearance),
        .init(id: "theme", title: "Theme",
              subtitle: "Accent preset used across the app.",
              context: "Layout", systemImage: "circle.lefthalf.filled", route: .appearance),
        .init(id: "amoled", title: "AMOLED black",
              subtitle: "Use pure black for OLED displays.",
              context: "Layout", systemImage: "moon.fill", route: .appearance),
        .init(id: "app-language", title: "App language",
              subtitle: "Language used by the interface.",
              context: "Layout", systemImage: "globe", route: .appearance),
        .init(id: "custom-accent", title: "Custom accent",
              subtitle: "Choose a single color or edit a three-color gradient.",
              context: "Appearance", systemImage: "paintpalette", route: .appearance),
        .init(id: "dock-icon", title: "Dock icon",
              subtitle: "Choose the Fastio icon shown in the macOS Dock.",
              context: "Appearance", systemImage: "app", route: .appearance),
        .init(id: "supporter-membership", title: "Nuvio supporter membership",
              subtitle: "Check the current account’s supporter tier and subscription status.",
              context: "Licenses & Attribution", systemImage: "heart", route: .licenses),
        .init(id: "upstream-contributors", title: "Nuvio Desktop contributors",
              subtitle: "Browse upstream contributor profiles.",
              context: "Licenses & Attribution", systemImage: "person.2", route: .licenses),
        .init(id: "nav-bar", title: "Nav bar style",
              subtitle: "Choose sidebar navigation or a horizontal top bar.",
              context: "Layout", systemImage: "rectangle.bottomthird.inset.filled", route: .appearance),
        .init(id: "home-layout", title: "Homescreen",
              subtitle: "Home layout, rows, hero and catalog ordering.",
              context: "Layout", systemImage: "house.fill", route: .home),
        .init(id: "collections", title: "Collections",
              subtitle: "How collections appear on Home and in the Library.",
              context: "Layout", systemImage: "rectangle.stack.fill", route: .appearance),
        .init(id: "continue-watching", title: "Continue Watching",
              subtitle: "Progress row behaviour and thresholds.",
              context: "Layout", systemImage: "play.rectangle.fill", route: .continueWatching),
        .init(id: "poster-card-style", title: "Posters",
              subtitle: "Poster shape, badges and titles.",
              context: "Layout", systemImage: "photo.artframe", route: .posters),
        .init(id: "streams", title: "Streams",
              subtitle: "Stream badges, addon logos and display rules.",
              context: "Layout", systemImage: "list.bullet.rectangle", route: .streams),
        .init(id: "detail-page", title: "Title page",
              subtitle: "Detail page hero, metadata and episode layout.",
              context: "Layout", systemImage: "rectangle.on.rectangle", route: .meta),
        .init(id: "stream-addon-logo", title: "Addon logo",
              subtitle: "Show the addon logo on each stream.",
              context: "Streams", systemImage: "list.bullet.rectangle", route: .streams),
        .init(id: "stream-size-badges", title: "Size badges",
              subtitle: "Show the file size for each stream.",
              context: "Streams", systemImage: "list.bullet.rectangle", route: .streams),
        .init(id: "stream-badge-position", title: "Badge position",
              subtitle: "Where badges sit on the stream row.",
              context: "Streams", systemImage: "list.bullet.rectangle", route: .streams),
        .init(id: "stream-badge-urls", title: "Fusion badge URLs",
              subtitle: "Badge URL rules for streams.",
              context: "Streams", systemImage: "list.bullet.rectangle", route: .streams),
        .init(id: "media-servers", title: "Media Servers",
              subtitle: "Plex, Jellyfin, Emby and Silo libraries.",
              context: "Content & Discovery", systemImage: "server.rack", route: .mediaServers),
        .init(id: "plugins", title: "Plugins",
              subtitle: "Extend Nuvio with plugins.",
              context: "Content & Discovery", systemImage: "puzzlepiece.fill", route: .plugins),
        .init(id: "recent-searches", title: "Recent searches",
              subtitle: "Keep a searchable history of recent queries.",
              context: "Content & Discovery", systemImage: "magnifyingglass", route: .contentDiscovery),
        .init(id: "content-discovery", title: "Content & Discovery",
              subtitle: "Manage addons, recent searches and discovery sources.",
              context: "General", systemImage: "puzzlepiece.extension.fill", route: .contentDiscovery),
        .init(id: "addons", title: "Addons",
              subtitle: "Install, reorder and remove stream and catalog addons.",
              context: "Content & Discovery", systemImage: "puzzlepiece.extension.fill", route: .addons),
        .init(id: "player-shortcuts", title: "Player shortcuts", subtitle: "Keyboard bindings for playback and seeking",
              context: "Playback", systemImage: "keyboard", route: .playback),
        TheaterSetting.searchEntry,
        .init(id: "phone-remote", title: "Phone remote", subtitle: "Pair with a QR code on your local network.",
              context: "Playback", systemImage: "iphone", route: .playback),
        .init(id: "pause-on-lock", title: "Pause on lock or display sleep", subtitle: "Pause playback when you lock the screen or the display sleeps.",
              context: "Playback", systemImage: "lock.display", route: .playback),
        .init(id: "connection", title: "Connection", subtitle: "Speed history, servers, stalls and buffering doctor",
              context: "Sources", systemImage: "speedometer", route: .sources),
        .init(id: "playback", title: "Playback",
              subtitle: "Player, buffering, subtitles and skip segments.",
              context: "General", systemImage: "play.fill", route: .playback),
        .init(id: "buffering", title: "Buffering and cache",
              subtitle: "Cache seconds, read-ahead, connections and decode threads.",
              context: "Playback", systemImage: "internaldrive.fill", route: .playback),
        .init(id: "subtitles", title: "Subtitles",
              subtitle: "Subtitle language, size, background and outline.",
              context: "Playback", systemImage: "captions.bubble.fill", route: .subtitles),
        .init(id: "integrations", title: "Integrations",
              subtitle: "Debrid and connected services.",
              context: "General", systemImage: "link", route: .integrations),
        .init(id: "letterboxd-username", title: "Letterboxd username", subtitle: "Connect a public diary.",
              context: "Integrations", systemImage: "film", route: .integrations),
        .init(id: "moctale", title: "Moctale", subtitle: "Review and import a ratings export.",
              context: "Integrations", systemImage: "square.and.arrow.down", route: .integrations),
        .init(id: "apple-music", title: "Apple Music", subtitle: "Manage local music recommendations.",
              context: "Integrations", systemImage: "music.note", route: .integrations),
        .init(id: "notifications", title: "Notifications",
              subtitle: "Master switch, episode release alerts and permission state.",
              context: "General", systemImage: "bell.fill", route: .notifications),
        .init(id: "debrid", title: "Connected Services",
              subtitle: "Debrid providers and API keys.",
              context: "Integrations", systemImage: "cloud.fill", route: .debrid),
        .init(id: "backup", title: "Backup & Restore",
              subtitle: "Export or restore profiles, addons and settings.",
              context: "About", systemImage: "externaldrive.fill", route: .backup),
        .init(id: "licenses", title: "Licenses & Attribution",
              subtitle: "Open-source licenses and credits.",
              context: "About", systemImage: "doc.text.fill", route: .licenses),
        .init(id: "advanced", title: "Advanced",
              subtitle: "Startup, diagnostics and cache.",
              context: "Advanced", systemImage: "slider.horizontal.3", route: .advanced),
        .init(id: "remember-last-profile", title: "Remember last profile",
              subtitle: "Reopen on the profile you used last.",
              context: "Advanced", systemImage: "slider.horizontal.3", route: .advanced),
        .init(id: "discord-presence", title: "Discord Rich Presence",
              subtitle: "Share this profile’s playback with the Discord desktop app.",
              context: "Integrations", systemImage: "person.2.wave.2", route: .integrations),
        .init(id: "software-updates", title: "Software Updates",
              subtitle: "Installed build, Fastio release channels and update availability.",
              context: "Advanced", systemImage: "arrow.down.circle", route: .advanced),
        .init(id: "export-diagnostics", title: "Export diagnostics",
              subtitle: "Version, cache sizes and previous launch summary.",
              context: "Advanced", systemImage: "stethoscope", route: .advanced),
        .init(id: "include-player-log", title: "Include player log in export",
              subtitle: "Add the recent player log to a local diagnostics file.",
              context: "Advanced", systemImage: "doc.text", route: .advanced),
        .init(id: "prune-responses", title: "Remove expired responses",
              subtitle: "Remove outdated cache files while keeping usable metadata.",
              context: "Advanced", systemImage: "internaldrive", route: .advanced),
        .init(id: "clear-cw-cache", title: "Refresh continue watching",
              subtitle: "Reload this profile's saved continue-watching rows.",
              context: "Advanced", systemImage: "internaldrive.fill", route: .advanced),
        .init(id: "clear-network-cache", title: "Clear network cache",
              subtitle: "Drop cached HTTP responses and artwork.",
              context: "Advanced", systemImage: "network.slash", route: .advanced),
        .init(id: "nuvio-license", title: "Nuvio",
              subtitle: "License and attribution.",
              context: "Licenses & Attribution", systemImage: "doc.text.fill", route: .licenses),
        .init(id: "tmdb-attribution", title: "TMDB",
              subtitle: "Attribution and licence terms.",
              context: "Licenses & Attribution", systemImage: "doc.text.fill", route: .licenses),
        .init(id: "trakt-attribution", title: "Trakt",
              subtitle: "Attribution and licence terms.",
              context: "Licenses & Attribution", systemImage: "doc.text.fill", route: .licenses),
        .init(id: "simkl-attribution", title: "Simkl",
              subtitle: "Attribution and licence terms.",
              context: "Licenses & Attribution", systemImage: "doc.text.fill", route: .licenses),
        .init(id: "torbox-attribution", title: "TorBox",
              subtitle: "Attribution and licence terms.",
              context: "Licenses & Attribution", systemImage: "doc.text.fill", route: .licenses),
        .init(id: "mdblist-attribution", title: "MDBList",
              subtitle: "Attribution and licence terms.",
              context: "Licenses & Attribution", systemImage: "doc.text.fill", route: .licenses),
        .init(id: "imdb-datasets", title: "IMDb datasets",
              subtitle: "Attribution and licence terms.",
              context: "Licenses & Attribution", systemImage: "doc.text.fill", route: .licenses),
        .init(id: "mpv-license", title: "mpv / libmpv",
              subtitle: "Attribution and licence terms.",
              context: "Licenses & Attribution", systemImage: "doc.text.fill", route: .licenses),
    ]

    private static let additionalEntries: [SettingsSearchEntry] = {
        var result: [SettingsSearchEntry] = []
        for title in ["Starting playback", "Video sizing", "Show loading overlay", "Display the loading state while the stream starts.", "Play inside Fastio", "Use the app's built-in libmpv window instead of a separate player process.", "Use external player", "Open the resolved link in the default system player.", "Always resume", "Continue from the last saved position.", "Prefer cached streams", "Prefer instantly playable debrid results.", "Preferred audio language", "Secondary audio language", "Downmix audio", "Output channels", "Maintain original volume", "Remember audio delay per output", "Current output delay", "Strip hearing-impaired captions", "Forced subtitles for matching audio", "Background", "Background opacity", "Stream selection", "Reuse last link", "Re-open the last working link for the same episode (capped at 2 h 15 m for TorBox).", "Last link cache duration", "Preferred quality", "Preferred resolution when links offer several.", "Stream auto-play", "Stream selection and autoplay", "Manual, first-stream or regex selection; cancellable 3-second countdown.", "Decoder", "Custom buffering", "Use the tiered stream cache with the budget below.", "VOD cache", "Keep watched video on disk for rewind and re-watch.", "Cache profile", "Ceiling for the RAM cache window.", "Cache seconds", "Seconds of video kept ahead of the playhead.", "Read-ahead window", "Parallel connections", "Origin sockets the cache may use.", "Connection ceiling", "Hard cap across every stream the cache fetches.", "Fetch chunk size", "Larger chunks use fewer requests but burst harder.", "Cache on disk", "Spill the hot cache to disk instead of RAM.", "VOD cache size", "Decode threads", "0 keeps the player default; 1 is lean software decode.", "Skip segments", "Skip intro, outro and recap", "Show skip controls during marked segments.", "Auto-skip intros", "Auto-skip recaps", "Auto-skip outros", "Next episode", "Auto-play next episode", "Start the next episode when the current one ends.", "Preload next episode sources", "Resolve the next episode's links in the background."] {
            result.append(.init(id: "v3-playback-" + title, title: title,
                                subtitle: "Open this preference.", context: "playback",
                                systemImage: "slider.horizontal.3", route: .playback, presentsAccount: false))
        }
        for title in ["Subtitle and audio", "Preferred subtitle language", "Secondary subtitle language", "Show preferred subtitles only", "Hide other subtitle tracks in the picker.", "Subtitle rendering", "Subtitle size", "Vertical offset", "Draw a box behind subtitle text.", "Outline", "Outline subtitle text for contrast.", "Outline width", "Subtitle delay", "Other languages", "Remember track changes per show", "Forget remembered tracks"] {
            result.append(.init(id: "v3-subtitles-" + title, title: title,
                                subtitle: "Open this preference.", context: "subtitles",
                                systemImage: "slider.horizontal.3", route: .subtitles, presentsAccount: false))
        }
        for title in ["Appearance", "Display", "Home", "Hero, catalogs and pinned collection ordering.", "Card styles, next-up and resume preferences.", "Poster shape, labels, badges and card chrome.", "Sources, sorting, filters and autoplay.", "Detail page", "Detail page hero, sections and episode layout.", "Search", "Keep the last", "Clear recent searches", "Sources", "Connect Plex, Jellyfin, Emby or Silo and sync selected libraries.", "Install, enable and order trusted stream repositories."] {
            result.append(.init(id: "v3-appearance-" + title, title: title,
                                subtitle: "Open this preference.", context: "appearance",
                                systemImage: "slider.horizontal.3", route: .appearance, presentsAccount: false))
        }
        result.append(.init(id: "v3-home-Hero style", title: "Hero style",
                            subtitle: "Choose the Classic banner or Gallery posters.", context: "Home",
                            systemImage: "rectangle.stack", route: .home))
        for title in ["Show hero", "Autoplay muted banner trailers", "Keep Home focused on return", "Show catalog type", "Hide unreleased titles", "Custom title", "Use as hero source", "Move up", "Move down", "Reset Home preferences", "Show Continue Watching", "Card style", "Sort", "Next up from furthest watched episode", "Use episode thumbnails", "Show unaired next-up episodes", "Blur next-up thumbnails", "Ask Resume or Start over", "Hide everything in the row now", "Hidden titles"] {
            result.append(.init(id: "v3-home-" + title, title: title,
                                subtitle: "Open this preference.", context: "home",
                                systemImage: "slider.horizontal.3", route: .home, presentsAccount: false))
        }
        for title in ["Poster shape", "Title label", "Rating badge", "Border", "Shadow", "Scale on hover", "Poster art", "Instance URL", "Reset poster customization"] {
            result.append(.init(id: "v3-posters-" + title, title: title,
                                subtitle: "Open this preference.", context: "posters",
                                systemImage: "slider.horizontal.3", route: .posters, presentsAccount: false))
        }
        for title in ["Use tabs for sections", "Show MDBList ratings", "Show overall ratings", "Show episode ratings", "Hero trailer", "Poster transition", "Episode cards", "Blur unwatched episode stills"] {
            result.append(.init(id: "v3-meta-" + title, title: title,
                                subtitle: "Open this preference.", context: "meta",
                                systemImage: "slider.horizontal.3", route: .meta, presentsAccount: false))
        }
        for title in ["Autoplay", "Name / provider regex", "Maximum results per addon", "Cached / instant only", "Hide resolutions", "Hide tags, separated by commas", "Required language tag", "Clear filters", "Opens in"] {
            result.append(.init(id: "v3-streams-" + title, title: title,
                                subtitle: "Open this preference.", context: "streams",
                                systemImage: "slider.horizontal.3", route: .streams, presentsAccount: false))
        }
        for title in ["Accounts", "Cloud library", "Browse torrents already in your provider account.", "Browse TorBox cloud", "Resolve playable links", "Use the connected provider to turn torrents into direct links.", "Resolve with", "Preferred provider when several are connected.", "Show instantly playable results first.", "Native integration. Add your API key to connect.", "Link preparation", "Prepare instant playback", "Prepares the hovered stream's link once per title. Respects TorBox limits.", "Result management", "Max results", "API key"] {
            result.append(.init(id: "v3-debrid-" + title, title: title,
                                subtitle: "Open this preference.", context: "debrid",
                                systemImage: "slider.horizontal.3", route: .debrid, presentsAccount: false))
        }
        for title in ["Profile", "Overview", "Add addon", "https://example.com/manifest.json", "Installed"] {
            result.append(.init(id: "v3-addons-" + title, title: title,
                                subtitle: "Open this preference.", context: "addons",
                                systemImage: "slider.horizontal.3", route: .addons, presentsAccount: false))
        }
        for title in ["Connect a server", "Provider", "Server address", "Username", "Test connection", "Sync now"] {
            result.append(.init(id: "v3-mediaServers-" + title, title: title,
                                subtitle: "Open this preference.", context: "mediaServers",
                                systemImage: "slider.horizontal.3", route: .mediaServers, presentsAccount: false))
        }
        for title in ["Install repository", "Repository manifest address", "I trust this repository", "Update"] {
            result.append(.init(id: "v3-plugins-" + title, title: title,
                                subtitle: "Open this preference.", context: "plugins",
                                systemImage: "slider.horizontal.3", route: .plugins, presentsAccount: false))
        }
        for title in ["Permission", "System permission", "Permission needed", "Open System Settings", "Notifications → fastio → Allow Notifications.", "Re-check permission", "Refresh this screen after changing the macOS setting.", "Alerts", "Enable notifications", "Master switch for every fastio alert.", "Episode release alerts", "Tell me when a show I'm watching has a new episode.", "Schedule", "Alerts booked", "Refresh release reminders", "Check TMDB for the next episode of every show in progress.", "Send test notification", "Posts one alert a second from now.", "Cancel scheduled alerts", "Removes every pending release reminder.", "Platform"] {
            result.append(.init(id: "v3-notifications-" + title, title: title,
                                subtitle: "Open this preference.", context: "notifications",
                                systemImage: "slider.horizontal.3", route: .notifications, presentsAccount: false))
        }
        for title in ["Startup", "Reopen on the profile that was active when you quit.", "Diagnostics", "Share crash reports", "Reveal player log", "Show the log file in Finder.", "Cache", "Images", "Metadata & streams", "Network responses"] {
            result.append(.init(id: "v3-advanced-" + title, title: title,
                                subtitle: "Open this preference.", context: "advanced",
                                systemImage: "slider.horizontal.3", route: .advanced, presentsAccount: false))
        }
        for title in ["Backup", "Export settings", "Write profiles, addons, debrid keys and playback settings to a JSON file.", "Restore settings", "Replace the current configuration from a previously exported file.", "Result", "Data"] {
            result.append(.init(id: "v3-backup-" + title, title: title,
                                subtitle: "Open this preference.", context: "backup",
                                systemImage: "slider.horizontal.3", route: .backup, presentsAccount: false))
        }
        for title in ["Skip sources", "IntroDB server address", "Use AnimeSkip", "AnimeSkip client ID", "Clear timing cache"] {
            result.append(.init(id: "v3-skipSources-" + title, title: title,
                                subtitle: "Open this preference.", context: "skipSources",
                                systemImage: "slider.horizontal.3", route: .skipSources, presentsAccount: false))
        }
        for title in ["Trakt client ID", "Trakt client secret", "Simkl client ID", "MDBList client ID", "MDBList API key (optional)", "Conflicting changes", "Tracking providers", "Client credentials", "Save credentials", "Account sync"] {
            result.append(.init(id: "v3-tracking-" + title, title: title,
                                subtitle: "Open this preference.", context: "tracking",
                                systemImage: "slider.horizontal.3", route: .tracking, presentsAccount: false))
        }
        for title in ["Sign In", "Create Account", "Continue as Guest", "Restore profiles from account", "Push profiles to account", "Link this Mac", "https://my-nuvio.example"] {
            result.append(.init(id: "v3-privacy-" + title, title: title,
                                subtitle: "Open this preference.", context: "privacy",
                                systemImage: "slider.horizontal.3", route: .root, presentsAccount: true))
        }
        let resumeTitles: Set<String> = ["Show Continue Watching", "Card style", "Sort", "Next up from furthest watched episode", "Use episode thumbnails", "Show unaired next-up episodes", "Blur next-up thumbnails", "Ask Resume or Start over", "Hide everything in the row now", "Hidden titles"]
        result = result.map { entry in
            var route = entry.route
            if route == .home && resumeTitles.contains(entry.title) { route = .continueWatching }
            if route == .appearance && ["Search", "Recent searches", "Keep the last", "Clear recent searches"].contains(entry.title) { route = .contentDiscovery }
            if route == .playback && ["Background", "Background opacity"].contains(entry.title) { route = .subtitles }
            return SettingsSearchEntry(id: entry.id, title: entry.title, subtitle: entry.subtitle,
                                       context: entry.context, systemImage: entry.systemImage,
                                       route: route, presentsAccount: entry.presentsAccount)
        }
        result.append(.init(id: "appearance-title-display", title: "Title display", subtitle: "Logo artwork or plain text for film and series titles.", context: "Display", systemImage: "textformat", route: .appearance))
        result.append(.init(id: "custom-poster-template", title: "Custom poster URLs", subtitle: "Image service URL template and which screens use custom posters.", context: "Posters", systemImage: "photo", route: .posters))
        for title in ["Animated artwork", "Card depth", "Edge glow", "Sheen", "Edge coverage"] {
            result.append(.init(id: "poster-depth-" + title, title: title, subtitle: "Poster animation and depth effects", context: "Posters", systemImage: "photo", route: .posters))
        }
        for title in ["Show poster preview", "Preview delay", "Play preview trailers", "Trailer sound", "Trailer start time"] {
            result.append(.init(id: "poster-hover-" + title, title: title, subtitle: "Poster hover previews and trailer playback.", context: "Posters", systemImage: "film", route: .posters))
        }
        for title in ["Nav bar glow"] {
            result.append(.init(id: "v3-navigation-" + title, title: title, subtitle: "Appearance and navigation.", context: "Display", systemImage: "sidebar.left", route: .appearance))
        }
        for title in ["TMDB Enrichment", "API key or read token", "Language (for example en-US)", "Enable TMDB enrichment"] {
            result.append(.init(id: "v3-tmdb-" + title, title: title, subtitle: "Metadata enrichment preferences.", context: "Integrations", systemImage: "film", route: .integrations))
        }
        for title in ["Email", "Password", "Server address", "Delete account", "Plan & subscription", "Open account portal"] {
            result.append(.init(id: "v3-account-" + title, title: title, subtitle: "Account and local server preferences.", context: "Privacy", systemImage: "person.crop.circle", route: .root, presentsAccount: true))
        }
        for title in ["Background", "Actions", "Overview", "Episodes", "Cast", "Trailers", "Comments", "Production", "Details", "Collection", "More like this", "Reset title page"] {
            result.append(.init(id: "v3-meta-section-" + title, title: title, subtitle: "Detail page section visibility and order.", context: "Title page", systemImage: "rectangle.on.rectangle", route: .meta))
        }
        for title in ["Sort", "Reset streams"] {
            result.append(.init(id: "v3-stream-option-" + title, title: title, subtitle: "Stream selection and filters.", context: "Streams", systemImage: "list.bullet", route: .streams))
        }
        result.append(.init(id: "v3-poster-width", title: "Card width", subtitle: "Poster size in points.", context: "Posters", systemImage: "photo", route: .posters))
        result.append(.init(id: "v3-poster-tmdb", title: "TMDB API key", subtitle: "Pictorium artwork authentication.", context: "Posters", systemImage: "key", route: .posters))
        for title in ["Plex access token", "Password", "Connect and test", "Libraries", "Remove"] {
            result.append(.init(id: "v3-server-option-" + title, title: title, subtitle: "Media-server connection and selected libraries.", context: "Media Servers", systemImage: "server.rack", route: .mediaServers))
        }
        for title in ["Enabled", "Scrapers", "Remove", "Move up", "Move down"] {
            result.append(.init(id: "v3-plugin-option-" + title, title: title, subtitle: "Repository and scraper preferences.", context: "Plugins", systemImage: "puzzlepiece", route: .plugins))
        }
        for title in ["Configure", "Remove", "Install", "Enable addons", "Move up", "Move down"] {
            result.append(.init(id: "v3-addon-option-" + title, title: title, subtitle: "Installed addons and source ordering.", context: "Addons", systemImage: "puzzlepiece.extension", route: .addons))
        }
        return result
    }()

    static let desktopEntries: [SettingsSearchEntry] = {
        var rows: [SettingsSearchEntry] = []
        func group(_ route: SettingsRoute, _ id: String, _ context: String, _ symbol: String, _ titles: [String]) {
            for title in titles {
                rows.append(.init(id: id + title, title: title, subtitle: context, context: context,
                                  systemImage: symbol, route: route))
            }
        }
        group(.home, "nuvio-home-", "Home Layout", "house", [
            "Show Hero Section", "Background Mode", "Show Catalog Type", "Hide Unreleased Content", "Hero Catalogs",
            "Follow addons order", "Keep Home focused on return"
        ])
        group(.continueWatching, "nuvio-continue-", "Continue Watching", "play.circle", [
            "Show Continue Watching", "Poster Card Style", "Prefer Episode Thumbnails in Continue Watching",
            "Next Up From Furthest Episode", "Show Unaired Next Up Episodes", "Show Premieres in Continue Watching",
            "Prefer Episode Thumbnails in Calendar", "Blur Unwatched in Calendar",
            "Blur Unwatched in Continue Watching", "Sort Order", "On Select", "Resume prompt on launch"
        ])
        group(.meta, "nuvio-meta-", "Detail Page", "rectangle.on.rectangle", [
            "Detail Page", "Background Mode", "Hero Trailer Playback", "Tab Layout", "Overall Ratings",
            "Episode Ratings", "Shuffle", "Episode Cards", "Blur Unwatched Episodes", "Show MDBList ratings",
            "Episodes", "Production", "Cast", "Comments", "Trailers", "Details", "Collection", "More like this", "Reset"
        ])
        group(.posters, "nuvio-posters-", "Poster Card Style", "photo", [
            "Width", "Corner Radius", "Landscape Posters", "Hide labels", "Always backdrop with logo for landscape posters",
            "Animated artwork", "Show \"In library\" badge", "Card Depth", "Enable depth effect",
            "Fine-tune", "Top sheen", "Edge coverage", "Edge glow"
        ])
        group(.posters, "poster-hover-nuvio-", "Hover Preview", "film", [
            "Enable Hover Preview", "Open Delay", "Preview Trailers", "Play with Sound", "Trailer Start Time",
            "Home banner trailers"
        ])
        group(.appearance, "v3-navigation-desktop-", "Layout", "sidebar.left", [
            "Desktop Navigation", "Sidebar Style", "Top Bar Style", "Glass glow"
        ])
        group(.appearance, "nuvio-appearance-", "Appearance", "paintpalette", [
            "AMOLED Black", "App Language", "App Icon", "Custom", "Show additional palettes"
        ])
        group(.streams, "nuvio-stream-display-", "Streams", "list.bullet.rectangle", ["Show in player"])
        group(.playback, "nuvio-selection-", "Stream selection", "line.3.horizontal.decrease", [
            "Filters", "Automatic source scope", "Time per source", "Maximum startup attempts"
        ])
        rows.append(.init(id: "nuvio-selection-wait", title: "Wait for sources",
                          subtitle: "Wait time before autoplay chooses a stream.", context: "Stream selection",
                          systemImage: "timer", route: .playback))
        group(.playback, "nuvio-video-", "Video", "film", ["Decoder priority", "Decode threads"])
        return rows
    }()

    // Keep the legacy Home deep link intact, but offer only the Catalogs
    // destination for this control in desktop search, regardless of query.
    static let desktopIndex: [SettingsSearchEntry] = ServiceSettingsSearch.entries
        + desktopEntries.filter { $0.id != "nuvio-home-Follow addons order" }
        + entries + additionalEntries

    @MainActor static func results(for query: String) -> [SettingsSearchEntry] {
        results(for: query, desktop: false)
    }

    @MainActor static func results(for query: String, desktop: Bool) -> [SettingsSearchEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var seen: Set<String> = []
        var dynamicEntries = Settings.shared.addons.map { addon in
            SettingsSearchEntry(id: "addon-\(addon.id)", title: addon.name,
                                subtitle: "Enable, configure or reorder this addon.", context: "Addons",
                                systemImage: "puzzlepiece.extension", route: .addons)
        }
        if CrashReporting.shared.previousRun != nil {
            dynamicEntries.append(.init(id: "previous-launch", title: "Previous launch",
                                        subtitle: "Review the local crash or interrupted shutdown summary.",
                                        context: "Diagnostics", systemImage: "stethoscope", route: .advanced))
        }
        dynamicEntries += Settings.shared.profiles.map { profile in
            SettingsSearchEntry(id: "profile-\(profile.id)", title: profile.name,
                                subtitle: "Profile name, avatar and PIN preferences.", context: "Profiles",
                                systemImage: "person.crop.circle", route: .profiles)
        }
        for section in HomeCatalogSection.sections(from: Settings.shared) {
            dynamicEntries.append(.init(id: "home-shelf-\(section.id)", title: "\(section.title.asTitle) — \(section.addon.name)",
                                        subtitle: "Shelf visibility, custom title and hero source.", context: "Home",
                                        systemImage: "house", route: .home))
        }
        for collection in CollectionStore.shared.collections {
            dynamicEntries.append(.init(id: "collection-\(collection.id)", title: collection.title,
                                        subtitle: "Collection shelf visibility and order.", context: "Home",
                                        systemImage: "rectangle.stack", route: .home))
        }
        dynamicEntries += ["Profile name", "Avatar", "Avatar color", "New PIN (4 digits)", "Confirm PIN", "Edit"].map { title in
            SettingsSearchEntry(id: "profile-option-" + title, title: title,
                                subtitle: "Manage profiles and PIN protection.", context: "Profiles",
                                systemImage: "person.crop.circle", route: .profiles)
        }
        for connection in MediaServerStore.shared.connections {
            dynamicEntries.append(.init(id: "server-\(connection.id)", title: connection.name,
                                        subtitle: "Test or sync the connected media server.", context: "Media Servers",
                                        systemImage: "server.rack", route: .mediaServers))
            for library in connection.libraries {
                dynamicEntries.append(.init(id: "server-\(connection.id)-\(library.id)", title: library.name,
                                            subtitle: "Select a library from \(connection.name).", context: "Media Servers",
                                            systemImage: "rectangle.stack", route: .mediaServers))
            }
        }
        for repository in PluginStore.shared.repositories {
            dynamicEntries.append(.init(id: "plugin-\(repository.id)", title: repository.manifest.name,
                                        subtitle: "Enable, update or reorder this repository.", context: "Plugins",
                                        systemImage: "puzzlepiece", route: .plugins))
            for scraper in repository.manifest.scrapers {
                dynamicEntries.append(.init(id: "plugin-\(repository.id)-\(scraper.id)", title: scraper.name,
                                            subtitle: "Enable this scraper in \(repository.manifest.name).", context: "Plugins",
                                            systemImage: "puzzlepiece", route: .plugins))
            }
        }
        let combined = (desktop ? desktopIndex : entries + additionalEntries) + dynamicEntries
        let categories = SettingsArea.allCases
        var buckets = Array(repeating: [SettingsSearchEntry](), count: categories.count)
        for entry in combined {
            if desktop && entry.id == "v3-home-Hero style" { continue }
            if desktop && entry.route == .meta && !entry.id.hasPrefix("nuvio-meta-") { continue }
            let area = entry.area
            let matched = entry.title.localizedCaseInsensitiveContains(trimmed)
                || entry.subtitle.localizedCaseInsensitiveContains(trimmed)
                || entry.context.localizedCaseInsensitiveContains(trimmed)
                || area.title.localizedCaseInsensitiveContains(trimmed)
            if !matched {
                guard desktop && (NuvioText.string(entry.title).localizedCaseInsensitiveContains(trimmed)
                               || NuvioText.string(entry.context).localizedCaseInsensitiveContains(trimmed)) else { continue }
            }
            let key = "\(entry.route)-\(entry.title)"
            guard seen.insert(desktop ? key.lowercased() : key).inserted else { continue }
            buckets[categories.firstIndex(of: area) ?? 0].append(entry)
        }
        return buckets.flatMap { $0 }
    }
}
