import SwiftUI

enum SettingsArea: String, CaseIterable, Identifiable {
    case overview, sources, playback, subtitles, appearance, accounts, system

    var id: Self { self }
    var title: String { rawValue.capitalized }
    var shortcut: KeyEquivalent { KeyEquivalent(Character(String(Self.allCases.firstIndex(of: self)! + 1))) }

    var chapters: [SettingsChapter] {
        switch self {
        case .overview: []
        case .sources: [.route(.debrid), .route(.addons), .route(.streams), .route(.mediaServers),
                        .route(.plugins), .route(.skipSources), .connection, .liveTV]
        case .playback: [.start, .quality, .buffer, .skip, .nextEpisode, .torrents, .keyboard, .route(.downloads)]
        case .subtitles: [.style, .languages, .audio]
        case .appearance: [.route(.appearance), .route(.home), .route(.continueWatching), .route(.posters), .route(.meta)]
        case .accounts: [.account, .route(.profiles), .route(.integrations), .route(.tracking), .leave]
        case .system: [.route(.notifications), .route(.privacy), .route(.contentDiscovery),
                       .route(.backup), .route(.advanced), .route(.about), .route(.licenses)]
        }
    }

    static func destination(for route: SettingsRoute) -> (Self, SettingsChapter?) {
        switch route {
        case .root: return (.overview, nil)
        case .sources: return (.sources, .route(.debrid))
        case .playback: return (.playback, .start)
        case .subtitles: return (.subtitles, .style)
        default:
            let chapter = SettingsChapter.route(route)
            return (chapter.area, chapter)
        }
    }
}

enum SettingsChapter: Hashable, Identifiable {
    case route(SettingsRoute)
    case start, quality, buffer, skip, nextEpisode, torrents, keyboard
    case style, languages, audio
    case account, leave, connection, liveTV

    var id: Self { self }
    var area: SettingsArea {
        SettingsArea.allCases.first { $0.chapters.contains(self) } ?? .overview
    }
    var title: String {
        switch self {
        case .route(.debrid): "Accounts"
        case .route(.appearance): "Theme"
        case .route(.home): "Home"
        case .route(.backup): "Backup"
        case .route(.contentDiscovery): "Search & discovery"
        case .route(let route): route.title
        case .start: "Start"
        case .quality: "Quality"
        case .buffer: "Buffer"
        case .skip: "Skip"
        case .nextEpisode: "Next episode"
        case .torrents: "Torrents"
        case .keyboard: "Keyboard"
        case .style: "Style"
        case .languages: "Languages"
        case .audio: "Audio"
        case .account: "Nuvio account"
        case .leave: "Leave"
        case .connection: "Connection"
        case .liveTV: "Live TV"
        }
    }
}

extension EnvironmentValues {
    @Entry var settingsLedger: SettingsLedgerHistory? = nil
    @Entry var settingsEditChapter: SettingsChapter? = nil
}

enum SettingsLedgerStyle {
    static let canvas = Color(white: 10.0 / 255)
    static let ink = Color(white: 237.0 / 255)
    static let secondary = Color(white: 161.0 / 255)
    static let muted = Color(white: 138.0 / 255)
    static let line = Color.white.opacity(0.07)
}
