import FastioRecs
import FastioRecsBridge
import AppKit
import SwiftUI

/// Opt-in capture process. Read this predicate before constructing any service.
/// It deliberately touches neither Settings nor authentication credentials.
enum SnapshotHarness {
    nonisolated static var isActive: Bool {
        ProcessInfo.processInfo.arguments.contains("--fastio-snapshots")
    }

    @MainActor private static var configuration: Configuration?
    @MainActor private static var requestedDirectory: URL?
    @MainActor private static var startupFailure: String?
    @MainActor private static var started = false

    struct Configuration {
        let directory: URL
        let names: [String]
        let size: CGSize

        init(arguments: [String]) throws {
            guard let index = arguments.firstIndex(of: "--fastio-snapshots"),
                  arguments.indices.contains(index + 1),
                  !arguments[index + 1].isEmpty,
                  !arguments[index + 1].hasPrefix("--") else {
                throw Failure(message: "Missing snapshot output directory.")
            }
            if let sizeIndex = arguments.firstIndex(of: "--fastio-snapshot-size") {
                guard arguments.indices.contains(sizeIndex + 1) else {
                    throw Failure(message: "Missing snapshot size.")
                }
                let parts = arguments[sizeIndex + 1].split(separator: "x", omittingEmptySubsequences: false)
                guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]),
                      (1024...1920).contains(width), (680...1200).contains(height) else {
                    throw Failure(message: "Snapshot size must be WIDTHxHEIGHT within 1024x680 and 1920x1200.")
                }
                size = CGSize(width: width, height: height)
            } else {
                size = CGSize(width: 1440, height: 900)
            }
            directory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
                .standardizedFileURL
            if let only = arguments.firstIndex(of: "--fastio-snapshot-only") {
                guard arguments.indices.contains(only + 1),
                      !arguments[only + 1].hasPrefix("--") else {
                    throw Failure(message: "Missing snapshot selection.")
                }
                let requested = arguments[only + 1].split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                // Keep the private Spotlight comparisons and packaged player
                // resource checks out of the default capture batch.
                guard !requested.isEmpty, requested.allSatisfy({
                    Self.allowed.contains($0) || SnapshotSpotlightFixture(rawValue: $0) != nil
                        || SnapshotPlayerControls(rawValue: $0) != nil
                }) else {
                    throw Failure(message: "Unknown or empty snapshot name; see the handoff report.")
                }
                var seen = Set<String>()
                names = requested.filter { seen.insert($0).inserted }
            } else {
                names = Self.allowed
            }
        }

        static let sections = [
            "playback", "sources", "subtitles", "appearance", "profiles", "notifications",
            "integrations", "privacy", "about", "debrid", "addons", "streams", "media-servers",
            "plugins", "skip-sources", "content-discovery", "home", "continue-watching",
            "posters", "meta", "downloads", "advanced", "backup", "tracking", "licenses"
        ]
        static let allowed = [
            "home", "home-for-you", "home-for-you-rows", "home-for-you-spotlight", "search", "search-query", "movies", "series", "library", "release-calendar", "downloads", "collections", "collection-editor"
        ] + sections.map { "settings-\($0)" } + [
            "window-resize", "account", "profiles", "profile-switcher", "app-gate", "person", "catalog-grid", "details-movie",
            "details-movie-scrolled", "details-movie-cast", "details-movie-info", "details-series", "details-sources", "details-sources-empty", "entity-catalog",
            "home-scrolled", "party", "party-entry", "party-chat", "stats", "stats-year", "stats-empty", "home-rail-raised", "home-flight", "art-states", "poster-depth", "poster-hover-preview", "addon-activity-review", "language-picker", "trakt-auth", "pin-entry", "profile-editor",
            "stream-info", "home-shuffle", "player-subtitles", "player-audio", "player-speed",
            "settings-overview", "home-gallery", "home-gallery-scrolled", "settings-home-gallery",
            "profiles-pin", "profiles-compact", "profiles-short", "profiles-six",
            "settings-connection", "settings-connection-empty", "settings-connection-measuring", "settings-connection-offline",
            "settings-integrations-letterboxd", "settings-integrations-moctale",
            "onboard-1", "onboard-2", "onboard-3", "onboard-4",
            "stats-taste", "stats-wrapped", "stats-taste-empty",
            "cloud", "cloud-active", "cloud-doctor", "cloud-send", "cloud-tidy", "cloud-empty",
            "cloud-pixeldrain", "music-export"
        ] + liveTVRoutes

        /// Guide A fixture states (`LiveTVPreviewFixture`) plus two failure
        /// states driven through the real store load with no network.
        static let liveTVRoutes = LiveTVPreviewFixture.State.allCases.map(\.rawValue)
            + ["live-tv-error", "live-tv-guide-error"]

        /// Window size for one capture. `live-tv-narrow` is a layout stress
        /// below the app's 1024 pt minimum window: at 1024 the Live TV page is
        /// 876 pt wide, so neither its stacked (< 860) nor narrow-column
        /// (< 760) layout appears. Capture `live-tv` at 1024x680 for the
        /// smallest real window.
        static func captureSize(for name: String, requested: CGSize) -> CGSize {
            switch name {
            case "live-tv-narrow": CGSize(width: 760, height: requested.height)
            case "profiles-compact": CGSize(width: 390, height: 844)
            case "profiles-short": CGSize(width: 1024, height: 540)
            default: requested
            }
        }
    }

    struct Failure: Error { let message: String }

    /// Must run synchronously in App.init, before any singleton or live view.
    @MainActor static func prepare() {
        guard isActive, configuration == nil, startupFailure == nil else { return }
        do {
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "--fastio-snapshots"),
               arguments.indices.contains(index + 1), !arguments[index + 1].isEmpty,
               !arguments[index + 1].hasPrefix("--") {
                requestedDirectory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
                    .standardizedFileURL
            }
            let parsed = try Configuration(arguments: arguments)
            configuration = parsed
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("fastio-snap-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            StoreLocation.overrideDirectory = directory
            let environment = ProcessInfo.processInfo.environment
            if parsed.names.contains(where: { SnapshotSpotlightFixture(rawValue: $0) != nil }) {
                guard parsed.names.allSatisfy({ SnapshotSpotlightFixture(rawValue: $0) != nil }) else {
                    throw Failure(message: "Capture the private Spotlight comparisons separately from other screens.")
                }
                guard parsed.names.allSatisfy({ SnapshotSpotlightFixture(rawValue: $0)?.usesFullCatalog ==
                    SnapshotSpotlightFixture.fullCatalogRequested }) else {
                    throw Failure(message: "Run the full and sparse catalogue captures in separate processes.")
                }
                guard let path = environment["FASTIO_SNAPSHOT_SPOTLIGHT_ART"], path.hasPrefix("/") else {
                    throw Failure(message: "Set FASTIO_SNAPSHOT_SPOTLIGHT_ART to the isolated Spotlight cache.")
                }
                ImagePipeline.diskDirectoryOverride = URL(fileURLWithPath: path, isDirectory: true)
            } else {
                ImagePipeline.diskDirectoryOverride = environment["FASTIO_SNAPSHOT_ART"]
                    .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? directory.appendingPathComponent("images")
            }

            try installFixtures(in: directory)
        } catch {
            startupFailure = (error as? Failure)?.message ?? "Snapshot fixture setup failed."
        }
    }
}

/// A bootstrap window with no authentication, player or subtitle host.
struct SnapshotLaunchView: View {
    var body: some View {
        Theme.canvas
            .task { await SnapshotHarness.run() }
    }
}

extension SnapshotHarness {
    static let movie = MediaItem(
        id: "tmdb:693134", type: .movie, name: "Dune: Part Two", year: 2024,
        poster: "https://image.tmdb.org/t/p/w500/6izwz7rsy95ARzTR3poZ8H6c5pp.jpg",
        background: "https://image.tmdb.org/t/p/w1280/eZ239CUp1d6OryZEBPnO2n87gMG.jpg",
        logo: "https://image.tmdb.org/t/p/w500/eYvF1LhPKuoBxOAmWjFTAK7EPWl.png",
        description: "Paul Atreides unites with Chani and the Fremen while seeking revenge for his family.",
        rating: 8.1, genres: ["Science Fiction", "Adventure"], runtime: "167"
    )
    static let series = MediaItem(
        id: "tmdb:1396", type: .series, name: "Breaking Bad", year: 2008,
        poster: "https://images.metahub.space/poster/small/tt0903747/img",
        background: "https://images.metahub.space/background/medium/tt0903747/img",
        logo: "https://images.metahub.space/logo/medium/tt0903747/img",
        description: "A chemistry teacher enters a dangerous new world in the New Mexico desert.",
        rating: 8.9, genres: ["Drama", "Crime"], runtime: "47",
        videos: [
            ("Pilot", "2008-01-20", "Diagnosed with terminal cancer, a chemistry teacher teams with a former student."),
            ("Cat's in the Bag...", "2008-01-27", "Walt and Jesse try to dispose of two bodies."),
            ("...And the Bag's in the River", "2008-02-10", "Walt is forced to decide what to do with Krazy-8."),
            ("Cancer Man", "2008-02-17", "Walt tells the family about his diagnosis."),
            ("Gray Matter", "2008-02-24", "Skyler organizes an intervention for Walt.")
        ].enumerated().map { index, row in
            Video(id: "tmdb:1396:1:\(index + 1)", title: row.0, season: 1, episode: index + 1, released: row.1,
                  thumbnail: "https://episodes.metahub.space/tt0903747/1/\(index + 1)/w780.jpg", overview: row.2)
        }
    )
    static let profile = Profile(
        id: UUID(uuidString: "FA571000-0000-4000-8000-000000000001")!,
        name: "Alex", avatarEmoji: "🎬", avatarColorHex: "#6D4C41"
    )
    static let catalog = AddonCatalog(type: "movie", id: "snapshot", name: "Featured",
                                     extra: [CatalogExtra(name: "search"), CatalogExtra(name: "skip")])
    private static let scrollSample = ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_SCROLL_PROBE"]
    private static let sampleCatalogs: [AddonCatalog] = {
        var list = [catalog, AddonCatalog(type: "series", id: "snapshot", name: "Featured")]
        if scrollSample == "deep", SnapshotSpotlightFixture.fullCatalogRequested {
            for index in 1...SnapshotSpotlightFixture.extraShelves {
                list.append(AddonCatalog(type: index.isMultiple(of: 2) ? "series" : "movie",
                                         id: "scroll-\(index)", name: "Shelf \(index)"))
            }
        }
        return list
    }()
    static let addon = InstalledAddon(
        id: UUID(uuidString: "FA571000-0000-4000-8000-000000000010")!, name: "Snapshot catalog",
        manifestURL: "https://fastio-snapshot.invalid/manifest.json",
        manifest: AddonManifest(
            id: "fastio.snapshot", name: "Snapshot catalog", version: "1.0.0",
            types: ["movie", "series"],
            resources: [AddonResource(name: "catalog"), AddonResource(name: "meta")],
            catalogs: sampleCatalogs
        )
    )
    static var stream: ScoredStream {
        var hints = BehaviorHints()
        hints.cached = true
        hints.filename = "Dune.Part.Two.2024.2160p.DV.Atmos.mkv"
        hints.videoSize = 24_800_000_000
        return ScoredStream(
            stream: Stream(name: "4K · Dolby Vision", title: "Dune: Part Two · 24.8 GB",
                           behaviorHints: hints),
            addonName: "Snapshot catalog", addonLogo: nil
        )
    }

    private static var sourceChoices: [ScoredStream] {
        let copies: [(String, String, String, Int64)] = [
            ("Orion", "2160p", "BluRay REMUX · Dolby Vision · TrueHD Atmos", 91_668_692_116),
            ("Orion", "2160p", "BluRay · HDR10 · English 7.1", 38_041_920_000),
            ("Nebula", "2160p", "WEB-DL · Dolby Vision · Atmos", 24_800_000_000),
            ("Nebula", "1080p", "BluRay · DTS-HD MA · English", 14_300_000_000),
            ("Orion", "1080p", "WEB-DL · EAC3 5.1", 8_200_000_000),
            ("Nebula", "720p", "WEB-DL · AAC stereo", 3_700_000_000)
        ]
        return copies.enumerated().map { index, copy in
            let (provider, quality, format, bytes) = copy
            var hints = BehaviorHints()
            hints.cached = index < 4
            hints.filename = "Dune.Part.Two.2024.\(quality).\(provider).mkv"
            hints.videoSize = bytes
            let title = String(format: "Dune: Part Two (2024) · %.1f GB\n%@", Double(bytes) / 1e9, format)
            let source = Stream(url: "https://media.example.invalid/\(index)", name: quality, title: title,
                                behaviorHints: hints)
            return ScoredStream(stream: source, addonName: provider, addonLogo: nil, sourceOrder: index)
        }
    }

    @MainActor private static func installFixtures(in directory: URL) throws {
        // The shared HTTP transport is intercepted; only fixture responses
        // are returned. Artwork continues through the existing image pipeline.
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [SnapshotProtocol.self]
        transport.urlCache = nil
        HTTP.sessionOverride = URLSession(configuration: transport)
        ResponseCache.diskDirectoryOverride = directory.appendingPathComponent("responses", isDirectory: true)
        // A controls-only run needs the network isolation but no profile,
        // library, artwork or watch history fixtures.
        if configuration?.names.allSatisfy({ SnapshotPlayerControls(rawValue: $0) != nil }) == true { return }
        // This sentinel enables the real TMDB decoder against our intercepted
        // responses. It is not a credential and never leaves this process.
        try JSONEncoder().encode(EnrichmentSettings(tmdbAPIKey: "snapshot-fixture-no-credential"))
            .write(to: directory.appendingPathComponent("enrichment.json"), options: .atomic)
        var data = ProfileData(addons: [addon])
        let oldInterface = ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_INTERFACE"] == "fastio"
        var home = oldInterface ? HomePreferences() : HomePreferences.nuvioDefaults
        home.shelves = HomeCatalogSection.sections(addons: [addon]).map {
            HomeShelfPreference(id: $0.id, hero: true)
        }
        // Opt-in per run (FASTIO_SNAPSHOT_HOME_HERO=gallery): every Home route
        // in that run shows the Gallery hero. Use a separate output folder.
        if let name = ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_HOME_HERO"] {
            guard let style = HomeHeroStyle(rawValue: name) else {
                throw Failure(message: "FASTIO_SNAPSHOT_HOME_HERO must be one of: "
                    + HomeHeroStyle.allCases.map(\.rawValue).joined(separator: ", ") + ".")
            }
            home.heroStyle = style
        }
        let env = ProcessInfo.processInfo.environment
        var appearance = AppearanceSettings()
        appearance.appearanceProfileID = profile.id
        if let raw = env["FASTIO_SNAPSHOT_INTERFACE"] {
            guard let theme = InterfaceTheme(rawValue: raw) else {
                throw Failure(message: "FASTIO_SNAPSHOT_INTERFACE must be nuvio or fastio.")
            }
            appearance.interfaceTheme = theme
        }
        if let raw = env["FASTIO_SNAPSHOT_LANGUAGE"] {
            guard NuvioLanguage.supported.contains(raw) else { throw Failure(message: "Unknown snapshot language.") }
            appearance.appLanguage = raw
        }
        if let raw = env["FASTIO_SNAPSHOT_ACCENT"] {
            guard ThemePreset(rawValue: raw) != nil else { throw Failure(message: "Unknown snapshot accent.") }
            appearance.activeThemePreset = raw
        }
        if let raw = env["FASTIO_SNAPSHOT_AMOLED"] {
            guard raw == "0" || raw == "1" else { throw Failure(message: "Snapshot AMOLED must be 0 or 1.") }
            appearance.activeAMOLED = raw == "1"
        }
        if let raw = env["FASTIO_SNAPSHOT_NAVIGATION"] {
            guard let style = NavBarStyle(rawValue: raw) else { throw Failure(message: "Unknown snapshot navigation style.") }
            appearance.activeNavBarStyle = style
        }
        if let raw = env["FASTIO_SNAPSHOT_BACKGROUND"] {
            guard let mode = MetaBackgroundMode(rawValue: raw) else { throw Failure(message: "Unknown snapshot background mode.") }
            home.desktopBackground = mode
        }
        if let raw = env["FASTIO_SNAPSHOT_CONTINUE_STYLE"] {
            guard let value = ContinueWatchingStyle.allCases.first(where: { $0.rawValue.lowercased() == raw.lowercased() }) else {
                throw Failure(message: "Unknown snapshot continue watching style.")
            }
            home.continueWatchingStyle = value
        }
        var poster = PosterCustomization()
        if let raw = env["FASTIO_SNAPSHOT_POSTER_WIDTH"] {
            guard let width = Double(raw), (90...180).contains(width) else { throw Failure(message: "Invalid snapshot poster width.") }
            poster.cardWidth = width
        }
        if let raw = env["FASTIO_SNAPSHOT_POSTER_RADIUS"] {
            guard let radius = Double(raw), (0...16).contains(radius) else { throw Failure(message: "Invalid snapshot poster radius.") }
            poster.desktopCornerRadius = radius
        }
        if let raw = env["FASTIO_SNAPSHOT_POSTER_SHAPE"] {
            guard let shape = PosterShape.allCases.first(where: { $0.rawValue.lowercased() == raw.lowercased() }) else {
                throw Failure(message: "Unknown snapshot poster shape.")
            }
            poster.shape = shape
        }
        data.posters = poster
        data.home = home
        let profiles = [profile, Profile(name: "Mira", avatarEmoji: "🌙", avatarColorHex: "#D81B60",
                                         pin: String(repeating: "1", count: 4)),
                        Profile(name: "Nani", avatarEmoji: "🚀", avatarColorHex: "#43A047"),
                        Profile(name: "Guest", avatarEmoji: "🎧", avatarColorHex: "#3949AB")]
        let document = AppData(profiles: profiles, activeProfileID: profile.id,
                               perProfile: [profile.id.uuidString: data], appearance: appearance)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(document).write(to: directory.appendingPathComponent("settings.json"), options: .atomic)
        // Prevent legacy migration without ever opening a production document.
        try JSONEncoder().encode(profile.id).write(
            to: directory.appendingPathComponent("legacy-library-owner.json"), options: .atomic)
        let libraryDirectory = directory.appendingPathComponent("profiles/\(profile.id.uuidString.lowercased())")
        try FileManager.default.createDirectory(at: libraryDirectory, withIntermediateDirectories: true)
        let library = titles.map { item in
            LibraryItem(id: item.id, type: item.type.rawValue, name: item.name,
                        poster: item.poster, banner: item.background, logo: item.logo,
                        releaseInfo: item.year.map(String.init), rating: item.rating)
        }
        try encoder.encode(library).write(to: libraryDirectory.appendingPathComponent("library.json"), options: .atomic)
        // Keep watching covers each kind of art a row can have: a poster whose
        // backdrop is known to Metahub, a poster with no backdrop anywhere, an
        // episode still, and a saved backdrop.
        func row(_ id: String, _ type: String, _ title: String, poster: String? = nil, background: String? = nil,
                 still: String? = nil, at position: Double, of duration: Double,
                 season: Int? = nil, episode: Int? = nil, age: Double) -> WatchHistoryEntry {
            WatchHistoryEntry(id: WatchHistory.key(itemID: id, season: season, episode: episode), itemID: id,
                              mediaType: type, title: title, poster: poster, background: background, still: still,
                              positionSeconds: position, durationSeconds: duration,
                              updatedAt: Date().addingTimeInterval(-age), season: season, episode: episode)
        }
        var history = [
            row("tt45368240", "movie", "You Can See Everything",
                poster: "https://images.metahub.space/poster/small/tt45368240/img", at: 3780, of: 10500, age: 60),
            row("tmdb:438631", "movie", "Dune",
                poster: "https://image.tmdb.org/t/p/w500/v1tRXZ4JtD2Iv6fjkPvT4GiwslV.jpg", at: 5100, of: 9300, age: 120),
            row("tmdb:1396", "series", "Breaking Bad",
                poster: "https://images.metahub.space/poster/small/tt0903747/img",
                still: "https://episodes.metahub.space/tt0903747/1/4/w780.jpg",
                at: 1500, of: 2880, season: 1, episode: 4, age: 180),
            row("tmdb:569094", "movie", "Spider-Man: Across the Spider-Verse",
                background: "https://images.metahub.space/background/medium/tt9362722/img", at: 7300, of: 8400, age: 240),
            row("fixture:bare", "movie", "The Assassination of Jesse James by the Coward Robert Ford",
                at: 900, of: 9600, age: 300)
        ]
        if configuration?.names.contains(SnapshotSpotlightFixture.episode.rawValue) == true
            || SnapshotSpotlightFixture.fullCatalogRequested {
            history.append(SnapshotSpotlightFixture.previousEpisode)
        }
        if configuration?.names.contains("details-sources") == true {
            history.append(row(movie.id, "movie", movie.name, poster: movie.poster,
                               background: movie.background, at: 3700, of: 10020, age: 540))
        }
        let historyDirectory = directory.appendingPathComponent("history", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        try encoder.encode(history).write(
            to: historyDirectory.appendingPathComponent("\(profile.id.uuidString.lowercased()).json"), options: .atomic)
        // No auth.json, tracker grants, source memory or queue entries: gate
        // stays signed out; downloads and prefetch stay idle.
    }

    /// Deterministic viewing on real titles; evenings and weekends.
    static func viewingFixture() -> ViewingDocument {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start = calendar.date(from: DateComponents(year: 2026, month: 9, day: 12, hour: 9))!
        var document = ViewingDocument(since: start)
        let posters = titles.map { ($0.id, $0.type.rawValue, $0.name, $0.poster) }
        for offset in 0..<80 {
            guard let date = calendar.date(byAdding: .day, value: offset, to: start), offset % 5 != 2 else { continue }
            let parts = calendar.dateComponents([.year, .month, .day, .weekday], from: date)
            let weekend = parts.weekday == 1 || parts.weekday == 7
            for slot in 0..<(weekend ? 3 : 1 + offset % 2) {
                let pick = posters[(offset * 3 + slot * 2) % posters.count]
                let series = pick.1 == MediaType.series.rawValue
                let minutes = series ? 47 + (offset % 3) * 22 : 38 + (offset * 7 + slot * 13) % 96
                document.slices.append(ViewingSlice(day: ViewingStats.dayKey(parts), hour: 19 + slot, itemID: pick.0,
                    mediaType: pick.1, title: pick.2, poster: pick.3, season: series ? 1 : nil,
                    episode: series ? 1 + offset % 5 : nil, seconds: Double(minutes * 60)))
                if minutes > 100 {
                    document.finishes.append(ViewingFinish(day: ViewingStats.dayKey(parts), mediaKey: pick.0, itemID: pick.0,
                                                           title: pick.2, isEpisode: false))
                }
            }
        }
        return document
    }

    @MainActor private static var forYouFixture: RecsPage {
        func card(_ item: MediaItem) -> RecsPage.Card? {
            guard let id = item.tmdbID else { return nil }
            return RecsPage.Card(id: TitleID(item.type == .movie ? .movie : .tv, id),
                                 name: item.name, poster: item.poster, backdrop: item.background)
        }
        return RecsPage(hero: card(movie), rows: [
            RecsPage.Row(id: "top", label: "Top picks.", cards: titles.compactMap(card)),
            RecsPage.Row(id: "animation", label: "More animation.", cards: [titles[2], titles[3], titles[5]].compactMap(card))
        ], spotlight: card(titles[1]))
    }

    static let titles: [MediaItem] = [
        movie,
        MediaItem(id: "tmdb:438631", type: .movie, name: "Dune", year: 2021,
                  poster: "https://image.tmdb.org/t/p/w500/v1tRXZ4JtD2Iv6fjkPvT4GiwslV.jpg",
                  background: "https://image.tmdb.org/t/p/w1280/qVgZu5BTx6pu4owCvVOm4zjTfOi.jpg", rating: 7.8),
        MediaItem(id: "tmdb:569094", type: .movie, name: "Spider-Man: Across the Spider-Verse", year: 2023,
                  poster: "https://image.tmdb.org/t/p/w500/8Vt6mWEReuy4Of61Lnj5Xj704m8.jpg",
                  background: "https://images.metahub.space/background/medium/tt9362722/img",
                  description: "Miles Morales catapults across the multiverse, where he meets a team of Spider-People charged with protecting its very existence.", rating: 8.3, genres: ["Animation", "Action"], runtime: "140"),
        MediaItem(id: "tmdb:324857", type: .movie, name: "Spider-Man: Into the Spider-Verse", year: 2018,
                  poster: "https://image.tmdb.org/t/p/w500/iiZZdoQBEYBv6id8su7ImL0oCbD.jpg",
                  background: "https://images.metahub.space/background/medium/tt4633694/img", rating: 8.4),
        series,
        MediaItem(id: "tmdb:105248", type: .series, name: "Cyberpunk: Edgerunners", year: 2022,
                  poster: "https://image.tmdb.org/t/p/w500/v3JuB15WybKmxDeT1hWdK3j6eSJ.jpg", rating: 8.5)
    ]
}

private final class SnapshotProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        do {
            let data: Data
            let encoder = JSONEncoder()
            if url.host == "fastio-snapshot.invalid", request.httpMethod == "GET" {
                let series = url.path.contains("/series/")
                if url.path.contains("/catalog/") {
                    var titles = SnapshotSpotlightFixture.fullCatalogRequested
                        ? SnapshotSpotlightFixture.catalog(series: series, path: url.path)
                        : SnapshotHarness.titles.filter { ($0.type == .series) == series }
                    if url.path.contains("search=") { titles = titles.filter { $0.name.lowercased().contains("dune") } }
                    if url.path.contains("skip=") { titles = [] }
                    data = try encoder.encode(CatalogResponse(metas: titles))
                } else if url.path.contains("/meta/") {
                    let item = SnapshotHarness.titles.first { url.path.contains("/\($0.id).json") }
                    data = try encoder.encode(MetaResponse(meta: item ?? (series ? SnapshotHarness.series : SnapshotHarness.movie)))
                } else {
                    data = Data("{}".utf8)
                }
            } else if url.host == "api.themoviedb.org", request.httpMethod == "GET" {
                data = try Self.tmdbResponse(path: url.path)
            } else {
                // Deliberately do not forward authentication, sync or playback.
                client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
                return
            }
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeContentData))
        }
    }
    override func stopLoading() {}

    private static let cast: [(Int, String, String, String?)] = [
        (1190668, "Timothée Chalamet", "Paul Atreides", "/dFxpwRpmzpVfP1zjluH68DeQhyj.jpg"),
        (505710, "Zendaya", "Chani", "/1qup8tSt95HLbcy2c2xrx4iJNxv.jpg"),
        (0, "Jóhannes Haukur Jóhannesson-Guðmundsdóttir", "Reverend Mother of the Southern Fedaykin", nil),
        (933238, "Rebecca Ferguson", "Jessica", "/lJloTOheuQSirSLXNA3JHsrMNfH.jpg"),
        (3810, "Javier Bardem", "Stilgar", "/zfRID0jx8DKBluPGU9xtk9sZWUt.jpg"),
        (16851, "Josh Brolin", "Gurney Halleck", "/7QpneI3HoZCCDVPyWx3p3t7yeo7.jpg"),
        (86654, "Austin Butler", "Feyd-Rautha", "/atdAs4pFGjUQ4m2W8kJYly7N6cC.jpg"),
        (1373737, "Florence Pugh", "Princess Irulan", "/qqDsryavx9rwSMhDAxW6OC7oNQg.jpg"),
        (543530, "Dave Bautista", "Beast Rabban", "/snk6JiXOOoRjPtHU5VMoy6qbd32.jpg"),
        (4690, "Christopher Walken", "Emperor", "/ApgDL7nudR9T2GpjCG4vESgymO2.jpg"),
        (121529, "Léa Seydoux", "Lady Margot Fenring", "/4q6xqqWLLleQrFjeqeYYV8B0fwE.jpg"),
        (1640, "Stellan Skarsgård", "Baron Harkonnen", "/mW7xmtGV4y79kQGn0zkKVGDMAmw.jpg"),
        (44079, "Charlotte Rampling", "Reverend Mother Mohiam", "/7fhg5FCcl0VfYERP5D0unpybqgx.jpg"),
        (2037046, "Souheila Yacoub", "Shishakli", "/A233BHgXw0dzbeOpvHfJwL9gLy1.jpg"),
        (2974, "Roger Yuan", "Lanville", "/jHdxbT6n3ToYKw0DVFIUkva86SO.jpg"),
        (205923, "Babs Olusanmokun", "Jamis", "/bqycmpUrpISeLzQniiYwAZ5X1RN.jpg"),
        (4033288, "Alison Halstead", "Maker Keeper", "/zeMEPKMCDyVXvxGr6LeBLeZ9PdZ.jpg"),
    ]

    private static let videos: [(String, String, String, Bool)] = [
        ("Featurette", "Behind the Frame with Denis Villeneuve and Greig Fraser", "U2Qp5pL3ovA", true),
        ("Clip", "Paul Rides the Sandworm for the First Time", "_YUzQa_1RCE", true),
        ("Trailer", "Official Trailer 3", "Way9Dexny3w", true),
        ("Teaser", "Long Live the Fighters", "U2Qp5pL3ovA", true),
        ("Trailer", "Official Trailer 2", "_YUzQa_1RCE", true)
    ]

    private static func tmdbResponse(path: String) throws -> Data {
        let related: [[String: Any]] = SnapshotHarness.titles.compactMap { item in
            guard let id = item.tmdbID else { return nil }
            var result: [String: Any] = ["id": id, "title": item.name, "name": item.name,
                "media_type": item.type == .series ? "tv" : "movie", "vote_average": item.rating ?? 0]
            if let poster = item.poster { result["poster_path"] = "/" + (poster as NSString).lastPathComponent }
            if let year = item.year { result["release_date"] = "\(year)-01-01" }
            return result
        }
        let response: [String: Any]
        if path == "/3/discover/movie" {
            response = ["results": Array(related.prefix(2)), "total_pages": 1]
        } else if path == "/3/company/923" {
            response = ["name": "Legendary Pictures", "origin_country": "US", "headquarters": "Burbank, California"]
        } else if path == "/3/person/1190668" {
            response = ["id": 1190668, "name": "Timothée Chalamet",
                "biography": "Actor known for Dune, Dune: Part Two and other film roles.",
                "profile_path": "/dFxpwRpmzpVfP1zjluH68DeQhyj.jpg",
                "combined_credits": ["cast": Array(related.prefix(2))]]
        } else if path.contains("/reviews") {
            response = ["results": []]
        } else if let id = Int(path.split(separator: "/").last ?? ""),
                  let item = SnapshotHarness.titles.first(where: { $0.tmdbID == id }) {
            response = ["id": id, "title": item.name, "name": item.name,
                "overview": item.description ?? "", "runtime": Int(item.runtime ?? "") ?? 0,
                "vote_average": item.rating ?? 0, "status": "Released",
                "genres": (item.genres ?? []).map { ["name": $0] },
                "production_companies": [["id": 923, "name": "Legendary Pictures", "origin_country": "US"]],
                "production_countries": [["iso_3166_1": "US", "name": "United States of America"]],
                "budget": 190_000_000, "revenue": 714_844_358, "release_date": "2024-02-27",
                "videos": ["results": id == 693134 ? videos.enumerated().map { index, row in
                    ["id": "v\(index)", "key": row.2, "name": row.1, "site": "YouTube", "type": row.0, "official": row.3]
                } : []],
                "credits": ["cast": id == 693134 ? cast.map { row -> [String: Any] in
                    var value: [String: Any] = ["id": row.0, "name": row.1, "character": row.2]
                    if let path = row.3 { value["profile_path"] = path }
                    return value
                } : [], "crew": id == 693134 ? [
                    ["id": 137427, "name": "Denis Villeneuve", "job": "Director"],
                    ["id": 137427, "name": "Denis Villeneuve", "job": "Screenplay"],
                    ["id": 473, "name": "Jon Spaihts", "job": "Screenplay"]
                ] : []],
                "recommendations": ["results": related.filter { ($0["id"] as? Int) != id }]]
        } else {
            response = ["results": []]
        }
        return try JSONSerialization.data(withJSONObject: response)
    }
}

extension SnapshotHarness {
    @MainActor static func run() async {
        guard isActive, !started else { return }
        started = true
        guard let directory = requestedDirectory else {
            print("[fastio snapshots] Missing output directory; normal startup was suppressed.")
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let done = directory.appendingPathComponent("done.txt")
            if FileManager.default.fileExists(atPath: done.path) { try FileManager.default.removeItem(at: done) }
            if let startupFailure { throw Failure(message: startupFailure) }
            guard let configuration else { throw Failure(message: "Snapshot configuration is unavailable.") }
            // Never take focus from whatever the person is doing.
            NSApplication.shared.setActivationPolicy(.prohibited)
            // Keep the bootstrap alive but invisible: closing it cancels its task.
            for window in NSApplication.shared.windows { window.orderOut(nil) }
            let inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [
                .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp,
                .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                .scrollWheel, .mouseMoved, .leftMouseDragged, .rightMouseDragged
            ]) { _ in nil }
            defer { if let inputMonitor { NSEvent.removeMonitor(inputMonitor) } }
            var results: [String] = []
            for name in configuration.names {
                do {
                    try Task.checkCancellation()
                    try clearPrevious(name, directory: directory)
                    let size = Configuration.captureSize(for: name, requested: configuration.size)
                    if let missing = try await capture(name, directory: directory, size: size),
                       missing > Coverage.tolerance {
                        // Never report a partly drawn frame as a clean capture.
                        results.append("\(name): incomplete — \(Coverage.percent(missing)) of the frame was not drawn by the capture; see \(name).coverage.txt")
                    } else {
                        results.append("\(name): ok")
                    }
                } catch {
                    let reason = (error as? Failure)?.message ?? "Capture failed."
                    try reason.write(to: directory.appendingPathComponent("\(name).error.txt"),
                                     atomically: true, encoding: .utf8)
                    results.append("\(name): failed — \(reason)")
                }
            }
            try (results.joined(separator: "\n") + "\n").write(to: done, atomically: true, encoding: .utf8)
        } catch {
            let reason = (error as? Failure)?.message ?? "Snapshot output could not be written."
            try? ("failed — \(reason)\n").write(to: directory.appendingPathComponent("done.txt"),
                                              atomically: true, encoding: .utf8)
        }
        if ProcessInfo.processInfo.arguments.contains("--fastio-snapshots-exit") { exit(0) }
        // Do not terminate NSApplication: Settings's termination observer flushes
        // preferences/player progress. The coordinator can stop this idle process.
    }

    @MainActor private static func clearPrevious(_ name: String, directory: URL) throws {
        for suffix in ["png", "windowid", "error.txt", "coverage.txt", "layers.txt"] {
            let file = directory.appendingPathComponent("\(name).\(suffix)")
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }

    /// Returns the fraction of the frame left fully transparent, or nil when
    /// the route writes no single frame.
    @MainActor private static func capture(_ name: String, directory: URL, size: CGSize) async throws -> Double? {
        let controls = SnapshotPlayerControls(rawValue: name)?.makeModel()
        defer { controls?.timer.cancel(); controls?.teardown() }
        let originalProfiles = controls == nil ? Settings.shared.profiles : []
        if name == "profiles-six" {
            Settings.shared.profiles += [Profile(name: "Alexandra Fernandes", avatarEmoji: "🎯"),
                                         Profile(name: "Satya Prakash", avatarEmoji: "⭐️")]
        }
        defer { if name == "profiles-six" { Settings.shared.profiles = originalProfiles } }
        if name == "window-resize" {
            try await measureWindowResize(in: directory)
            return nil
        }
        let defaults = snapshotDefaults(for: name)
        // Compare both styles in one run without changing other snapshots.
        let showGallery = ["home-gallery", "home-gallery-scrolled", "settings-home-gallery"].contains(name)
        let priorStyle = showGallery ? Settings.shared.home.heroStyle : nil
        if showGallery { Settings.shared.home.heroStyle = .gallery }
        defer { if let priorStyle { Settings.shared.home.heroStyle = priorStyle } }
        // A/B diagnostic only (FASTIO_SNAPSHOT_FLAT_CONTROLS=1): Fastio glass
        // controls take their existing flat surface. Not production-faithful.
        let flatControls = ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_FLAT_CONTROLS"] == "1"
        let spotlight = SnapshotSpotlightFixture(rawValue: name)
        let content: AnyView
        if let controls {
            content = AnyView(NuvioPlayerControls(model: controls))
        } else if let spotlight {
            let page = try await spotlight.page()
            content = AnyView(AppShell(snapshotRecommendations: page))
        } else {
            content = try makeRoot(name)
        }
        let root = content
            .environment(\.flatControls, flatControls)
            .defaultAppStorage(defaults)
            .environment(\.colorScheme, .dark)
            .environment(\.displayScale, 2)
            .environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.screenIsActive, true)
            .environment(\.catalogCardStyle, controls == nil ? Settings.shared.posters : PosterCustomization())
            .modifier(NuvioLanguageHost())
            .allowsHitTesting(false)
            .frame(width: size.width, height: size.height)
            .background(Theme.canvas)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = SnapshotWindow(contentRect: hosting.frame,
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = name
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(Theme.canvas)
        window.contentView = hosting
        window.setContentSize(size)
        // Far outside every display, below everything, deaf to the pointer, and
        // left out of Mission Control and window cycling.
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try String(window.windowNumber).write(to: directory.appendingPathComponent("\(name).windowid"),
                                              atomically: true, encoding: .utf8)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        // Bound the image grace period; a stalled image never blocks the batch.
        if ["home", "search", "search-query", "movies", "series", "library", "person", "catalog-grid",
            "details-movie", "details-movie-scrolled", "details-movie-cast", "details-movie-info",
            "details-series", "home-scrolled", "home-gallery", "home-gallery-scrolled",
            "stats", "stats-year", "stats-empty", "home-rail-raised", "home-flight", "art-states"].contains(name) {
            try await Task.sleep(nanoseconds: 6_000_000_000)
        }
        if name == "home-flight" {
            // Out and back, slowly enough for an outside capture to sample.
            let source = ArtFlight.Source(itemID: movie.id, url: movie.poster.flatMap(URL.init(string:)), radius: 14,
                                          landing: movie.background.flatMap(URL.init(string:)))
            ArtFlight.shared.report(source, rect: CGRect(x: 448, y: 717, width: 328, height: 185))
            // Sampled in-process: macOS stops drawing windows nobody can see.
            for (stage, go) in [("out", { ArtFlight.shared.open(movie.id, reduceMotion: false) }),
                                ("back", { ArtFlight.shared.close(movie.id, reduceMotion: false) })] {
                go()
                for frame in 0..<8 {
                    try await Task.sleep(nanoseconds: 60_000_000)
                    hosting.layoutSubtreeIfNeeded()
                    try png(hosting).write(to: directory.appendingPathComponent("flight-\(stage)-\(frame).png"))
                }
                try await Task.sleep(nanoseconds: 900_000_000)
            }
        }
        if let spotlight {
            if name == "home-spotlight-shelf", scrollSample == "1" || scrollSample == "deep" {
                try await measureScrolling(in: hosting, directory: directory, deep: scrollSample == "deep")
            }
            // Keep the comparison captures aligned. The lower capture starts
            // at the wide cards. A further 110 pt used to hit the end stop
            // on tall windows and clip that whole row on smaller displays.
            hosting.layoutSubtreeIfNeeded()
            let offset: CGFloat = spotlight == .posters ? 380 : 180
            scroll(hosting, by: HeroMetrics.height(viewport: size.height) + offset)
            try await Task.sleep(for: .seconds(2))
        }
        if name == "home-for-you" || name == "home-for-you-rows" || name == "home-for-you-spotlight" {
            let offset = switch name {
            case "home-for-you": 690.0
            case "home-for-you-rows":
                ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_RECS_PAGE"] == nil ? 1_130.0 : 1_550.0
            default: 1_830.0
            }
            scroll(hosting, by: offset * size.height / 900)
            try await Task.sleep(for: .seconds(2))
        }
        if name.hasSuffix("-scrolled") || name == "details-movie-cast" || name == "details-movie-info" {
            let fraction: CGFloat = switch name {
            case let route where route.hasPrefix("home"): 0.5
            case "details-movie-info": 1.08
            default: 0.72
            }
            scroll(hosting, by: size.height * fraction)
            try await Task.sleep(nanoseconds: 2_500_000_000)
        }
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        guard hosting.bounds.size == size else {
            throw Failure(message: "Capture size was \(hosting.bounds.width)x\(hosting.bounds.height); expected \(size.width)x\(size.height).")
        }
        var frame = try bitmap(hosting)
        var captureMethod = "AppKit"
        if Coverage.transparentFraction(frame) > Coverage.tolerance,
           let layerFrame = try layerBitmap(hosting),
           Coverage.transparentFraction(layerFrame) < Coverage.transparentFraction(frame) {
            frame = layerFrame
            captureMethod = "Core Animation"
        }
        guard let data = frame.representation(using: .png, properties: [:]) else {
            throw Failure(message: "Could not encode the PNG.")
        }
        try data.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
        let missing = Coverage.transparentFraction(frame)
        var report = "transparent \(Coverage.percent(missing)) of sampled pixels (tolerance \(Coverage.percent(Coverage.tolerance)))\n"
            + "size \(Int(size.width))x\(Int(size.height)) pt @2x\n"
        report += "renderer \(captureMethod)\n"
        if let controls {
            // Read the production image cache only after the actual button
            // row has mounted and the hosting view has drawn the frame.
            guard controls.hitAreas[.playPause]?.isEmpty == false else {
                throw Failure(message: "The player transport did not mount.")
            }
            let glyphs = "controller-glyphs=\(NuvioPlayerGlyph.images.count)"
            report += glyphs + "\n"
            print("[fastio snapshots] \(name) \(glyphs)")
        }
        if let spotlight {
            report += "Spotlight \(spotlight.rawValue), isolated synthetic profile and offline artwork\n"
            if spotlight == .episode || spotlight.usesFullCatalog {
                report += "Episode number, release time and preceding completion are synthetic.\n"
            }
        }
        if flatControls { report += "FASTIO_SNAPSHOT_FLAT_CONTROLS=1: glass controls drawn flat (diagnostic, not production)\n" }
        report += "views: " + Coverage.viewClasses(hosting) + "\n"
        try report.write(to: directory.appendingPathComponent("\(name).coverage.txt"), atomically: true, encoding: .utf8)
        if ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_LAYERS"] == "1" {
            try Coverage.layerReport(hosting).write(to: directory.appendingPathComponent("\(name).layers.txt"),
                                                    atomically: true, encoding: .utf8)
        }
        if ["settings-overview", "settings-home", "settings-home-gallery", "settings-integrations",
            "settings-connection", "settings-subtitles"].contains(name), !Coverage.containsSettingsBody(frame) {
            throw Failure(message: "Settings body is missing between the header and footer.")
        }
        if spotlight?.usesFullCatalog == true {
            let empty = Coverage.missingShelfArt(in: hosting, bitmap: frame)
            if !empty.isEmpty {
                throw Failure(message: "Missing shelf artwork: " + empty.joined(separator: ", "))
            }
        }
        // A timing run has already settled and recorded its final frame.
        // Keep the final dwell only for separate external capture clients.
        if name != "home-spotlight-shelf" || (scrollSample != "deep" && scrollSample != "1") {
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
        return missing
    }

    /// Scrolls the page's own vertical scroll view, as a wheel would.
    @MainActor private static func scroll(_ root: NSView, by distance: CGFloat) {
        var queue: [NSView] = [root]
        var best: NSScrollView?
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let candidate = view as? NSScrollView, let document = candidate.documentView,
               document.frame.height > candidate.contentSize.height + 1,
               candidate.frame.height > (best?.frame.height ?? 0) { best = candidate }
            queue += view.subviews
        }
        guard let best else { return }
        best.contentView.scroll(to: NSPoint(x: best.contentView.bounds.minX, y: best.contentView.bounds.minY + distance))
        best.reflectScrolledClipView(best.contentView)
    }

    @MainActor private static func png(_ view: NSView) throws -> Data {
        guard let data = try bitmap(view).representation(using: .png, properties: [:]) else {
            throw Failure(message: "Could not encode the PNG.")
        }
        return data
    }

    /// cacheDisplay can omit composited SwiftUI scroll layers, including the
    /// canvas. Try the same window's real layer tree without filling holes or
    /// changing the coverage threshold. Never capture a display or another app.
    @MainActor private static func layerBitmap(_ view: NSView) throws -> NSBitmapImageRep? {
        guard let layer = view.layer else { return nil }
        layer.layoutIfNeeded()
        layer.displayIfNeeded()
        let frame = try allocateBitmap(view)
        guard let graphics = NSGraphicsContext(bitmapImageRep: frame) else { return nil }
        let context = graphics.cgContext
        context.clear(view.bounds)
        // NSHostingView's origin is at the top. A bitmap context starts at
        // the bottom, unlike cacheDisplay which handles the flip itself.
        if view.isFlipped {
            context.translateBy(x: 0, y: view.bounds.height)
            context.scaleBy(x: 1, y: -1)
        }
        layer.render(in: context)
        graphics.flushGraphics()
        return frame
    }

    @MainActor private static func allocateBitmap(_ view: NSView) throws -> NSBitmapImageRep {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw Failure(message: "Could not allocate the 2x bitmap.")
        }
        bitmap.size = view.bounds.size
        return bitmap
    }

    @MainActor private static func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try allocateBitmap(view)
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }
}

final class SnapshotWindow: NSWindow, OffscreenPlaybackDestination {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    private func pinned(_ frame: NSRect) -> NSRect { NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: frame.size) }
    override func setFrame(_ frameRect: NSRect, display flag: Bool) { super.setFrame(pinned(frameRect), display: flag) }
    override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(NSPoint(x: -30_000, y: -30_000)) }
    override func sendEvent(_ event: NSEvent) {} // No user action may mutate fixtures.
}

extension SnapshotHarness {
    @MainActor private static func snapshotDefaults(for name: String) -> UserDefaults {
        let defaults = UserDefaults(suiteName: "fastio.snapshot.\(UUID().uuidString)")!
        if SnapshotPlayerControls(rawValue: name) != nil { return defaults }
        let suffix = String(name.dropFirst("settings-".count))
        let section: String
        switch suffix {
        case "debrid", "addons", "streams", "media-servers", "plugins", "skip-sources": section = "sources"
        case "home", "continue-watching", "posters", "meta", "content-discovery": section = "appearance"
        case "downloads": section = "playback"
        case "tracking": section = "integrations"
        case "advanced", "backup", "licenses": section = "about"
        default: section = suffix
        }
        // Exercise the real HUD without registering pointer monitors, reading
        // a live profile or changing the user's diagnostic preference.
        let showPreheat = ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_PREHEAT"] == "1"
        defaults.setVolatileDomain(["fastio.v3.settings.section": section,
                                    PreheatPreferences.debugKey: showPreheat],
                                   forName: UserDefaults.argumentDomain)
        // Selecting an already-selected Discover type avoids its preference write.
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["fastio.discover.catalogKey.\(profile.id.uuidString)"] =
            "fastio.snapshot:\(name == "series" ? "series" : "movie"):snapshot"
        arguments["fastio.search.combined.\(profile.id.uuidString)"] = false
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        return defaults
    }

    @MainActor private static func makeRoot(_ name: String) throws -> AnyView {
        let content = try builtInRoot(name)
        if ["home", "home-scrolled", "home-gallery", "home-gallery-scrolled",
            "home-rail-raised", "home-flight"].contains(name) { return content } // AppShell owns this rail.
        guard let tab = tab(for: name) else { return content }
        return AnyView(SnapshotRailRoot(tab: tab, content: content))
    }

    private static func tab(for name: String) -> AppTab? {
        if name.hasPrefix("settings-") { return .settings }
        switch name {
        case "home", "catalog-grid", "details-movie", "details-movie-scrolled", "details-movie-cast",
             "details-movie-info", "details-series", "details-sources", "details-sources-empty", "person": return .home
        case "search", "search-query": return .search
        case "movies": return .movies
        case "series": return .series
        case "library", "cloud", "cloud-active", "cloud-doctor", "cloud-send", "cloud-tidy", "cloud-empty": return .library
        case "downloads": return .downloads
        case "stats", "stats-year", "stats-empty", "stats-taste", "stats-wrapped", "stats-taste-empty": return .stats
        case "party", "party-entry": return .party
        case "stream-list": return .home
        case "account": return .settings
        case let route where Configuration.liveTVRoutes.contains(route): return .liveTV
        default: return nil
        }
    }

    @MainActor private static func builtInRoot(_ name: String) throws -> AnyView {
        switch name {
        case "home", "home-scrolled", "home-gallery", "home-gallery-scrolled": return AnyView(AppShell())
        // Keep the legacy flight reproducible only in its explicit comparison fixture.
        case "home-flight": return AnyView(AppShell().overlay { ArtFlightLayer() })
        case "home-for-you", "home-for-you-rows", "home-for-you-spotlight":
            let page = try ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_RECS_PAGE"].map {
                try JSONDecoder().decode(RecsPage.self, from: Data(contentsOf: URL(fileURLWithPath: $0)))
            }
            return AnyView(AppShell(snapshotRecommendations: page ?? forYouFixture))
        case "home-rail-raised": return AnyView(AppShell().environment(\.railForcedTab, .party))
        case "stats-taste", "stats-wrapped", "stats-taste-empty":
            return AnyView(SnapshotTaste(route: name))
        case "stats", "stats-year":
            ViewingLedger.shared.adopt(viewingFixture())
            return AnyView(StatsScreen(period: name == "stats" ? .month(year: 2026, month: 11) : .year(2026), selected: name == "stats" ? "2026-11-21" : nil))
        case "stats-empty":
            ViewingLedger.shared.adopt(ViewingDocument(since: Date()))
            return AnyView(StatsScreen())
        case "art-states": return AnyView(SnapshotArtStates())
        case "poster-depth": return AnyView(SnapshotPosterDepth())
        case "poster-hover-preview": return AnyView(SnapshotPosterPreview())
        case "search": return AnyView(SearchScreen())
        case "search-query": return AnyView(SearchScreen(initialQuery: "dune"))
        case "movies": return AnyView(DiscoverScreen(initialType: "movie"))
        case "series": return AnyView(DiscoverScreen(initialType: "series"))
        case "party": return AnyView(PartyScreen())
        case "party-chat": return AnyView(SnapshotRoomChat())
        case "party-entry": return AnyView(PartyScreen(previewsSignedIn: true))
        case "release-calendar":
            return AnyView(LibraryReleaseCalendar(initialDate: Date(timeIntervalSince1970: 1_200_825_000)))
        case "collections": return AnyView(NuvioCollectionsPage(scale: 1.1, onBack: {}))
        case "collection-editor":
            return AnyView(NuvioCollectionEditor(draft: UserCollection(title: ""), creating: true,
                storageFile: CollectionStore.fileURL, scale: 1.1, onBack: {}))
        case "library": return AnyView(LibraryScreen())
        case "downloads": return AnyView(DownloadsScreen())
        case "account": return AnyView(AccountScreen())
        case "entity-catalog":
            return AnyView(TMDBEntityCatalogScreen(catalog: TMDBEntityCatalog(entity: MetaCompany(id: 923,
                name: "Legendary Pictures", logoPath: nil, country: "US"), kind: .company),
                initialMedia: .movie, onClose: {}))
        case "onboard-1": return AnyView(OnboardingSnapshot(step: .account))
        case "onboard-2": return AnyView(OnboardingSnapshot(step: .profile))
        case "onboard-3": return AnyView(OnboardingSnapshot(step: .sources))
        case "onboard-4": return AnyView(OnboardingSnapshot(step: .tracking))
        case "music-export":
            let tracks: [String: [String: Any]] = [
                "1": ["Artist": "Ensemble", "Play Count": 10],
                "2": ["Composer": "Quartet", "Play Count": 5]
            ]
            let xml = try PropertyListSerialization.data(fromPropertyList: ["Tracks": tracks], format: .xml, options: 0)
            let preview = try MusicExportXML.decode(xml)
            return AnyView(MusicExportReviewPanel(preview: preview, replacing: true, cancel: {}, confirm: {})
                .frame(width: 412).padding(24).background(Theme.surface, in: RoundedRectangle(cornerRadius: 16)))
        case "cloud", "cloud-active", "cloud-doctor", "cloud-send", "cloud-tidy", "cloud-empty", "cloud-pixeldrain":
            return SnapshotCloud.root(name)
        case "profiles", "profiles-compact", "profiles-short", "profiles-six":
            return AnyView(ProfilesScreen(onSelect: {}))
        case "profiles-pin":
            var picker = ProfilePickerState()
            let profiles = Settings.shared.profiles
            guard let protected = profiles.first(where: \.isLocked) else {
                throw Failure(message: "Missing protected profile fixture.")
            }
            _ = picker.choose(.profile(protected.id), in: profiles)
            return AnyView(ProfilePickerView(state: .constant(picker), perform: { _ in }))
        case "profile-switcher": return AnyView(ProfileSwitcherSheet(onManage: {}, onOpenAccount: {}))
        case "app-gate": return AnyView(AppGateView())
        case "person": return AnyView(PersonDetailScreen(personID: 1190668))
        case "catalog-grid":
            guard let section = HomeCatalogSection.sections(addons: [addon]).first(where: { $0.catalog.type == "movie" }) else {
                throw Failure(message: "Missing catalog fixture.")
            }
            return AnyView(CatalogGridScreen(section: section))
        case "addon-activity-review":
            let tracker = InstalledAddon(name: "Activity tracker", manifestURL: "https://tracker.example.invalid/manifest.json",
                manifest: AddonManifest(id: "fixture.tracker", name: "Activity tracker", types: ["movie", "series"],
                    resources: [AddonResource(name: "player"), AddonResource(name: "library")]))
            return AnyView(AddonActivityReviewSheet(review: .init(addon: tracker, profile: profile.id,
                kinds: [], installing: true), onCancel: {}, onSave: { _ in }))
        case "language-picker":
            return AnyView(LanguagePickerSheet(title: "Audio language", options:
                LanguageCatalog.audioSentinels + LanguageCatalog.languages, selected: "en", onSelect: { _ in }))
        case "trakt-auth": return AnyView(TraktAuthSheet())
        case "pin-entry":
            return AnyView(PINEntrySheet(title: "Alex", prompt: "Enter your profile PIN.",
                                        onSubmit: { _ in false }, onCancel: {}))
        case "player-subtitles": return AnyView(SnapshotPlayerMenuRoot(kind: "sub"))
        case "player-audio": return AnyView(SnapshotPlayerMenuRoot(kind: "audio"))
        case "player-speed": return AnyView(SnapshotPlayerMenuRoot(kind: "speed"))
        case "stream-info": return AnyView(StreamInfoSheet(scored: stream))
        case "details-movie", "details-movie-scrolled", "details-movie-cast", "details-movie-info":
            return AnyView(DetailScreen(item: movie))
        case "details-series": return AnyView(DetailScreen(item: series))
        case "details-sources", "details-sources-empty":
            let request = DetailSourceRequest(video: nil, startOver: false)
            return AnyView(DetailScreen(item: movie, sources: request,
                snapshotStreams: name == "details-sources" ? sourceChoices : []))
        case "profile-editor": return AnyView(ProfileEditorSnapshotView())
        case "home-shuffle":
            return AnyView(HomeShuffleSheet(target: HomeShuffleTarget(item: movie), snapshotStreams: [stream]))
        case let route where LiveTVPreviewFixture.State(route: route) != nil:
            // Fixed 21:12 clock, in-memory lineup, empty AVPlayer: no network or playback.
            return AnyView(LiveTVPreviewFixture.screen(LiveTVPreviewFixture.State(route: route)!))
        case "live-tv-error": return try SnapshotLiveTVFailure.root(.lineup)
        case "live-tv-guide-error": return try SnapshotLiveTVFailure.root(.guide)
        default: return try settingsRoot(name)
        }
    }

    @MainActor private static func settingsRoot(_ name: String) throws -> AnyView {
        if name.hasPrefix("settings-connection") { return SnapshotConnection.root(name) }
        let route: SettingsRoute
        switch name {
        case "settings-playback": route = .playback
        case "settings-sources": route = .sources
        case "settings-subtitles": route = .subtitles
        case "settings-appearance": route = .appearance
        case "settings-profiles": route = .profiles
        case "settings-notifications": route = .notifications
        case "settings-integrations": route = .integrations
        case "settings-integrations-letterboxd":
            return AnyView(SettingsScreen(initialRoute: .integrations)
                .environment(\.integrationsInitialPanel, .letterboxd))
        case "settings-integrations-moctale":
            return AnyView(SettingsScreen(initialRoute: .integrations)
                .environment(\.integrationsInitialPanel, .moctale))
        case "settings-privacy": route = .privacy
        case "settings-about": route = .about
        case "settings-debrid": route = .debrid
        case "settings-addons": route = .addons
        case "settings-streams": route = .streams
        case "settings-media-servers": route = .mediaServers
        case "settings-plugins": route = .plugins
        case "settings-skip-sources": route = .skipSources
        case "settings-content-discovery": route = .contentDiscovery
        case "settings-home", "settings-home-gallery": route = .home
        case "settings-continue-watching": route = .continueWatching
        case "settings-posters": route = .posters
        case "settings-meta": route = .meta
        case "settings-downloads": route = .downloads
        case "settings-advanced": route = .advanced
        case "settings-backup": route = .backup
        case "settings-tracking": route = .tracking
        case "settings-licenses": route = .licenses
        case "settings-overview": route = .root
        default: throw Failure(message: "Unknown snapshot root.")
        }
        // Integration seam requested from Settings owner; no AppStorage writes.
        return AnyView(SettingsScreen(initialRoute: route))
    }
}

private struct SnapshotRailRoot: View {
    let tab: AppTab
    let content: AnyView
    @State private var overArt = false
    @State private var expanded = false
    var body: some View {
        if Theme.isNuvio {
            GeometryReader { geometry in
                let appearance = AppearanceStore.shared.settings
                let metrics = NuvioNavigationMetrics(size: geometry.size, layout: appearance.desktopNavigationLayout,
                                                     style: appearance.activeNavBarStyle)
                let hidden = expanded || tab.isNuvioUtility
                ZStack(alignment: .leading) {
                    content.shellViewport()
                        .onPreferenceChange(NuvioDestinationKey.self) { value in
                            if expanded != value { expanded = value }
                        }
                        .safeAreaPadding(.leading, hidden ? 0 : metrics.leading)
                        .environment(\.railWidth, hidden ? 0 : metrics.leading)
                        .environment(\.nuvioTopNavigation, !hidden && metrics.top)
                        .environment(\.nuvioDesktopScale, metrics.scale)
                        .environment(\.selectAppTab, SelectAppTabAction { _ in })
                    if !hidden {
                        NuvioNavigation(tab: tab, metrics: metrics, profile: Settings.shared.activeProfile,
                            glow: appearance.activeNavBarGlow, select: { _ in }, manage: {}, account: {})
                    }
                }
                .background(Theme.canvas)
                .background { NuvioMembershipHost(enabled: tab != .settings) }
                .modifier(NuvioOptionsHost(enabled: true, profile: Settings.shared.activeProfileID,
                                           tab: tab, scale: metrics.scale))
            }
            .ignoresSafeArea(edges: .top)
        } else {
            legacyRail
        }
    }

    private var legacyRail: some View {
        ZStack(alignment: .leading) {
            content.shellViewport()
                .safeAreaPadding(.leading, RailMetrics.width)
                .environment(\.railWidth, RailMetrics.width)
                .environment(\.selectAppTab, SelectAppTabAction { _ in })
                .onPreferenceChange(ArtContextPreferenceKey.self) { overArt = $0 }
            Rail(selection: .constant(tab)) {
                Droplet(icon: "person.crop.circle", accessibilityTitle: "Switch profile") {}
            }
            .environment(\.artContext, overArt)
        }
        .background(Theme.canvas)
        .ignoresSafeArea(edges: .top)
    }
}

/// The shared artwork language at rest, under the pointer and focused.
private struct SnapshotArtStates: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 44) {
            ForEach([("Rest", false, false), ("Pointer", true, false), ("Keyboard focus", false, true)], id: \.0) { label, hover, focus in
                HStack(spacing: 48) {
                    Text(label).jbs(14, .semibold).foregroundStyle(Theme.ink).frame(width: 130, alignment: .leading)
                    CachedImage(url: SnapshotHarness.movie.background.flatMap(URL.init(string:)), contentMode: .fill,
                                targetSize: CGSize(width: 328, height: 185), placeholder: { Theme.raised }, failure: { Theme.raised })
                        .frame(width: 328, height: 185)
                        .overlay { if hover || focus { ArtPlayMark() } }
                        .artCard(14, hovering: hover, focused: focus)
                    CachedImage(url: SnapshotHarness.movie.poster.flatMap(URL.init(string:)), contentMode: .fill,
                                targetSize: CGSize(width: 124, height: 186), placeholder: { Theme.raised }, failure: { Theme.raised })
                        .frame(width: 124, height: 186)
                        .artCard(hovering: hover, focused: focus)
                    PosterSpread(url: URL(string: SnapshotHarness.movie.poster ?? "") ?? URL(fileURLWithPath: "/"), width: 328, height: 185)
                        .artCard(14, hovering: hover, focused: focus)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SnapshotPosterDepth: View {
    private let item = SnapshotHarness.movie
    private let labels = ["Original", "Subtle", "Balanced", "Bold"]

    var body: some View {
        HStack(spacing: 24) {
            ForEach(labels.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 10) {
                    sample(index)
                    Text(labels[index]).font(FFont.body)
                }
            }
        }
    }

    private func sample(_ index: Int) -> some View {
        var style = PosterCustomization()
        style.cardDepth = CardDepthStyle(enabled: index > 0, edge: [0,28,42,56][index],
            sheen: [0,0,10,16][index], coverage: [0,0,50,100][index])
        let size = CGSize(width: 168, height: 252)
        return CachedImage(url: item.poster.flatMap { URL(string: $0) }, contentMode: .fill,
                           targetSize: size, placeholder: { Theme.raised }, failure: { Theme.raised })
            .frame(width: size.width, height: size.height)
            .artCard(10, hovering: index == 1, focused: index == 3, surface: .posters)
            .environment(\.catalogCardStyle, style)
    }
}

private struct SnapshotPosterPreview: View {
    private let items = Array(SnapshotHarness.titles.prefix(4))
    private let size = CGSize(width: 168, height: 252)

    var body: some View {
        HStack(spacing: 20) {
            ForEach(items) { item in
                card(item).frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.artwork))
            }
        }
    }

    private func card(_ item: MediaItem) -> some View {
        let url: URL? = item.poster.flatMap { URL(string: $0) }
        return CachedImage(url: url, contentMode: .fill, targetSize: size,
                           placeholder: { Theme.raised }, failure: { Theme.raised })
            .overlay {
                if item.id == items.first?.id {
                    PosterPreviewPanel(item: item, videoID: nil, preferences: PosterHoverPreferences())
                }
            }
    }
}

/// A numbered episode exposes Sources and Episodes in the real transport.
/// The two snapshots exercise both sides of the play/pause button.
private enum SnapshotPlayerControls: String {
    case playing = "player-controls"
    case paused = "player-controls-paused"

    @MainActor func makeModel() -> NuvioPlaybackModel {
        var prefs = PlayerInterfacePreferences()
        prefs.pauseOverlayEnabled = false
        prefs.showParentalGuide = false
        let identity = PlaybackIdentity(itemID: "snapshot-series", mediaType: .series,
                                        title: "North Coast", season: 1, episode: 2, resumeSeconds: 0)
        let model = NuvioPlaybackModel(identity: identity, session: UUID(), prefs: prefs,
                                       timer: PlayerSleepTimer(), sizing: .fit, player: nil)
        model.receive(.init(name: "user-data/fastio-rail", value: "1412|3200|0|0|0|0|0|1"))
        model.receive(.init(name: "playback-restart", value: nil))
        model.receive(.init(name: "pause", value: self == .paused))
        model.receive(.init(name: "mute", value: true))
        return model
    }
}

/// Real native player menus with inert property callbacks and no player session.
private struct SnapshotPlayerMenuRoot: View {
    let kind: String
    @StateObject private var model = PlayerMenuModel()

    var body: some View {
        PlayerMenuView(model: model, opaqueBackground: true)
            .background(Theme.canvas)
            .task(id: kind) {
                let payload: [String: Any] = [
                    "session": 1, "kind": kind, "origin": [0.70, 0.85, 0.06, 0.05],
                    "right": 0.78, "bottom": 0.82,
                    "subs": [
                        ["id": "no", "name": "Off", "meta": "", "selected": false],
                        ["id": "1", "name": "English", "meta": "SDH · external", "selected": false],
                        ["id": "2", "name": "English commentary and descriptive captions", "meta": "ASS", "selected": false],
                        ["id": "3", "name": "Español", "meta": "SRT", "selected": false],
                        ["id": "4", "name": "Français", "meta": "SRT", "selected": false],
                        ["id": "5", "name": "Deutsch", "meta": "SRT", "selected": false],
                        ["id": "6", "name": "Português", "meta": "SRT", "selected": false],
                        ["id": "7", "name": "日本語", "meta": "ASS", "selected": false],
                        ["id": "8", "name": "العربية", "meta": "SRT", "selected": true]
                    ],
                    "audio": [
                        ["id": "1", "name": "English", "meta": "5.1 · Original", "selected": true],
                        ["id": "2", "name": "English audio description", "meta": "Stereo", "selected": false]
                    ],
                    "speeds": [
                        ["id": "0.25", "name": "0.25×", "meta": "", "selected": false],
                        ["id": "0.5", "name": "0.5×", "meta": "", "selected": false],
                        ["id": "0.75", "name": "0.75×", "meta": "", "selected": false],
                        ["id": "1", "name": "1× · Normal", "meta": "", "selected": true],
                        ["id": "1.25", "name": "1.25×", "meta": "", "selected": false],
                        ["id": "1.5", "name": "1.5×", "meta": "", "selected": false],
                        ["id": "1.75", "name": "1.75×", "meta": "", "selected": false],
                        ["id": "2", "name": "2×", "meta": "", "selected": false]
                    ],
                    "scale": 1, "boxed": false, "delay": 0.2
                ]
                if let data = try? JSONSerialization.data(withJSONObject: payload),
                   let text = String(data: data, encoding: .utf8) { model.receive(text) }
            }
    }
}

private struct SnapshotRoomChat: View {
    @StateObject private var chat = PartyChatStore()

    var body: some View {
        PartyChatPanel(chat: chat, connected: true, liveConnected: true)
            .padding(28)
            .frame(maxWidth: 690)
            .task {
                chat.attach(room: "fixture-screening", member: "sam", device: "fixture-device", name: "Sam",
                    rpc: { _, _ in
                        Data(#"{"messages":[{"id":1,"member_id":"alex","name":"Alex","body":"Everyone ready for the opening scene?","sent_at":1796120400000},{"id":2,"member_id":"sam","name":"Sam","body":"Ready here.","sent_at":1796120407000}]}"#.utf8)
                    }, roomEnded: { _ in })
                chat.setOpen(true)
            }
    }
}
