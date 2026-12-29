// Desktop SettingsModels.kt and SettingsRootPage.kt, GPL-3.0. Fastio adaptation,
// 2026-12-21. See fastio/Notices/NuvioDesktop.
import SwiftUI

enum NuvioSettingsCategory: String, CaseIterable, Identifiable {
    case you = "You"
    case look = "Look"
    case media = "Media"
    case services = "Services"
    case system = "System"
    var id: Self { self }
    var icon: String {
        switch self {
        case .you: "person.fill"
        case .look: "paintpalette.fill"
        case .media: "play.fill"
        case .services: "link"
        case .system: "gearshape.fill"
        }
    }
}

enum NuvioSettingsPage: Hashable {
    case root(NuvioSettingsCategory)
    case account, layout, hover, connection, extras
    case catalogs, collections, tmdb, ratings, usenet, connections, trackingTools
    case contributors, updates, maintenance
    case playback(NuvioPlaybackSection)
    case route(SettingsRoute)

    init(route: SettingsRoute?, chapter: SettingsChapter? = nil) {
        if let chapter {
            switch chapter {
            case .route(let route): self.init(route: route)
            case .start: self = .playback(.player)
            case .quality: self = .playback(.streamSelection)
            case .buffer: self = .playback(.buffer)
            case .skip: self = .playback(.skipSegments)
            case .nextEpisode: self = .playback(.upNext)
            case .torrents: self = .playback(.p2p)
            case .keyboard: self = .playback(.interface)
            case .audio: self = .playback(.audio)
            case .style, .languages: self = .playback(.subtitles)
            case .connection: self = .connection
            case .liveTV: self = .extras
            case .account, .leave: self = .account
            }
        } else if let route {
            switch route {
            case .root: self = .root(.look)
            case .subtitles: self = .playback(.subtitles)
            case .sources: self = .route(.contentDiscovery)
            default: self = .route(route)
            }
        } else { self = .root(.look) }
    }

    @MainActor init(search entry: SettingsSearchEntry) {
        if let page = ServiceSettingsSearch.page(for: entry) { self = page }
        else if entry.presentsAccount { self = .account }
        else if entry.id == "layout" || entry.id == "nav-bar" || entry.id.hasPrefix("v3-navigation-") { self = .layout }
        else if entry.id.hasPrefix("poster-hover-") { self = .hover }
        else if entry.id == "live-tv" { self = .extras }
        else if entry.id == "connection" { self = .connection }
        else if entry.route == .playback || entry.route == .subtitles {
            let entryTitle = entry.targetTitle
            let chapter = SettingsLedgerFields.all.first { field in
                field.title == entryTitle && (field.chapter.area == .playback || field.chapter.area == .subtitles)
            }?.chapter
            if let chapter { self.init(route: entry.route, chapter: chapter) }
            else {
                switch entryTitle {
                case "Buffer", "Custom buffering", "Decoder": self = .playback(.buffer)
                case "Skip", "Skip segments": self = .playback(.skipSegments)
                case "Next episode", "Up next": self = .playback(.upNext)
                case "Stream selection", "Stream auto-play": self = .playback(.streamSelection)
                case "Keyboard": self = .playback(.interface)
                case "Audio": self = .playback(.audio)
                case "Torrents", "Peer-to-peer playback": self = .playback(.p2p)
                case "Style", "Languages": self = .playback(.subtitles)
                default: self = .playback(entry.route == .subtitles ? .subtitles : .player)
                }
            }
        } else { self.init(route: entry.route) }
    }

    var category: NuvioSettingsCategory {
        switch self {
        case .root(let category): category
        case .account, .route(.profiles): .you
        case .layout, .hover, .route(.appearance), .route(.home), .route(.continueWatching),
             .route(.posters), .route(.meta), .route(.streams), .route(.root): .look
        case .catalogs, .collections, .connection, .playback, .route(.playback), .route(.contentDiscovery), .route(.addons),
             .route(.plugins), .route(.sources), .route(.mediaServers), .route(.downloads),
             .route(.subtitles), .route(.skipSources): .media
        case .tmdb, .ratings, .usenet, .trackingTools,
             .route(.tracking), .route(.integrations), .route(.debrid): .services
        case .contributors, .updates, .maintenance, .connections, .route(.advanced), .route(.backup), .route(.notifications), .route(.about),
             .route(.licenses), .route(.privacy), .extras: .system
        }
    }

    var parent: Self? {
        switch self {
        case .root: nil
        case .route(.home), .route(.continueWatching), .route(.posters), .route(.meta), .route(.streams), .hover: .layout
        case .playback: .route(.playback)
        case .route(.skipSources): .playback(.skipSegments)
        case .catalogs, .collections, .route(.addons), .route(.plugins), .route(.mediaServers): .route(.contentDiscovery)
        case .tmdb, .ratings, .usenet, .route(.debrid): .route(.integrations)
        case .trackingTools: .route(.tracking)
        case .connections, .maintenance: .extras
        case .contributors, .updates, .route(.licenses), .route(.privacy): .route(.about)
        case .route(.backup), .route(.notifications), .connection, .route(.downloads): .extras
        case .route(.profiles): .account
        default: .root(category)
        }
    }

    var title: String {
        switch self {
        case .root(let category): category.rawValue
        case .layout: "Layout"
        case .account: "Account"
        case .catalogs: "Catalogs"
        case .collections: "Collections"
        case .tmdb: "TMDB Enrichment"
        case .ratings: "MDBList Ratings"
        case .usenet: "Usenet"
        case .connections: "Fastio integrations"
        case .trackingTools: "Tracking settings"
        case .contributors: "Supporters & Contributors"
        case .updates: "Software Updates"
        case .maintenance: "Local controls and diagnostics"
        case .route(.privacy): "Privacy Policy"
        case .route(.debrid): "Connected Services"
        case .hover: "Hover Preview"
        case .connection: "Connection"
        case .extras: "Fastio"
        case .playback(let section): section.title
        case .route(.home): "Home Layout"
        case .route(.posters): "Poster Card Style"
        case .route(.continueWatching): "Continue Watching"
        case .route(.meta): "Detail Page"
        case .route(.contentDiscovery): "Content & Discovery"
        case .route(.licenses): "Licenses & Attribution"
        case .route(let route): route.title
        }
    }
}
