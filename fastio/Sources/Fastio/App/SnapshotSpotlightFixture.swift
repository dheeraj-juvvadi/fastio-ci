import FastioRecs
import FastioRecsBridge
import Foundation

/// Opt-in snapshot inputs. The private seed contains only encoded artwork
/// keyed by the URLs below. Nothing is bundled or requested from a provider.
enum SnapshotSpotlightFixture: String, Sendable {
    case breakout = "home-spotlight-a"
    case typeTitle = "home-spotlight-b"
    case film = "home-spotlight-c"
    case episode = "home-spotlight-d"
    case shelf = "home-spotlight-shelf"
    case posters = "home-spotlight-posters"

    var usesFullCatalog: Bool { self == .shelf || self == .posters }

    static let fullCatalogRequested: Bool = {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--fastio-snapshots"), let index = args.firstIndex(of: "--fastio-snapshot-only"),
              args.indices.contains(index + 1) else { return false }
        return args[index + 1].split(separator: ",").contains {
            Self(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines))?.usesFullCatalog == true
        }
    }()

    /// These modes are only reachable with a private, seeded snapshot.
    /// Distinct identities ensure adjacent rows never share a decoded request.
    private static let scrollFeed: String? = {
        let environment = ProcessInfo.processInfo.environment
        guard fullCatalogRequested, environment["FASTIO_SNAPSHOT_SCROLL_PROBE"] == "deep" else { return nil }
        return environment["FASTIO_SNAPSHOT_SCROLL_FEED"]
    }()
    static var extraShelves: Int { scrollFeed == "long" || scrollFeed == "mixed" ? 46 : 14 }

    /// A separate, deterministic provider response for populated shelf screenshots.
    /// All IDs, dates, and artwork keys belong exclusively to the offline fixture.
    static func catalog(series: Bool, path: String = "") -> [MediaItem] {
        let names = series
            ? ["Severance", "One Piece", "Tulsa King", "Arcane", "The Terminal List", "Panchayat",
               "Crystal Lake", "MobLand", "VisionQuest", "Carrie", "Where the Mask Ends"]
            : ["Spider-Man: Across the Spider-Verse", "Inception", "The Grand Budapest Hotel",
               "Interstellar", "Her", "The Matrix", "Chhichhore", "Star Wars: Episode III - Revenge of the Sith",
               "Back to the Future", "35 - Chinna Katha Kaadu", "The Prestige", "Gravity",
               "Guardians of the Galaxy", "Sammohanam", "Whalefall", "Eternal Sunshine of the Spotless Mind",
               "Street Fighter", "Arrival"]
        let type: MediaType = series ? .series : .movie
        let shelf = path.split(separator: "/").first(where: { $0.hasPrefix("scroll-") })
        let row = shelf.flatMap { Int($0.dropFirst(7).prefix(while: \.isNumber)) } ?? 0
        let distinct = ["mixed", "long", "unique"].contains(scrollFeed) && (1...46).contains(row)
        let prefix = distinct ? "row-\(row)/" : ""
        let firstID = (series ? 94_000_100 : 94_000_000) + (distinct ? 200 * row : 0)
        return names.enumerated().map { index, name in
            MediaItem(id: "tmdb:\(firstID + index)", type: type, name: name,
                      poster: "https://art.fastio-snapshot.invalid/home-spotlight-shelf/\(prefix)\(type.rawValue)-\(index)/poster")
        }
    }

    private var sample: (id: TitleID, name: String, template: String, expected: HomeSpotlightTreatment) {
        switch self {
        case .breakout: (TitleID(.tv, 93_000_001), "The Apothecary Diaries", "anime-of-the-week", .animeBreakout)
        case .typeTitle: (TitleID(.tv, 93_000_002), "Cyberpunk: Edgerunners", "anime-of-the-week", .animeTypeTitle)
        case .film: (TitleID(.movie, 93_000_003), "The Odyssey", "film-title-art", .filmTitleArt)
        case .episode, .shelf, .posters: (TitleID(.tv, 93_000_004), "LINK CLICK", "new-episode", .newEpisode)
        }
    }

    // The prior completion, episode number and release time belong to the
    // synthetic profile. They make no claim about a real release schedule.
    static var previousEpisode: WatchHistoryEntry {
        let show = Self.episode.sample
        let itemID = "tmdb:\(show.id.tmdb)"
        return WatchHistoryEntry(id: "\(itemID):3:3", itemID: itemID, mediaType: "series", title: show.name,
                                 positionSeconds: 1440, durationSeconds: 1440, updatedAt: Date().addingTimeInterval(-172_800),
                                 season: 3, episode: 3, watched: true)
    }

    @MainActor func page() async throws -> RecsPage {
        guard SnapshotHarness.isActive, Settings.shared.activeProfileID == SnapshotHarness.profile.id,
              let directory = ImagePipeline.diskDirectoryOverride else {
            throw SnapshotHarness.Failure(message: "Spotlight requires an isolated artwork directory.")
        }
        // Settings publishes its profile history on the main queue after a
        // serial read. The episode comparison can also be the very first shot.
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            PersistenceWriter.shared.enqueue { DispatchQueue.main.async { ready.resume() } }
        }
        let history = WatchHistory.shared.entries
        if self == .episode || usesFullCatalog {
            let previous = Self.previousEpisode
            guard history.contains(where: { $0.id == previous.id && $0.watched }) else {
                throw SnapshotHarness.Failure(message: "The previous synthetic episode is missing.")
            }
        }
        let now = Date()
        let prepared = await Task.detached(priority: .userInitiated) {
            self.prepare(in: directory, now: now)
        }.value
        guard let prepared, let card = prepared.spotlight else {
            throw SnapshotHarness.Failure(message: "The Spotlight artwork cache rejected this fixture.")
        }
        let identities = ForYouHost.shared.identities
        let known = identities.series(for: card, in: Settings.shared.home.seriesMetadata).map { [$0] } ?? []
        let facts = HomeSpotlightFacts.from(card: card, known: known, history: history, identities: identities)
        guard facts.treatment == sample.expected, self == .typeTitle || facts.logo != nil else {
            throw SnapshotHarness.Failure(message: "The requested Spotlight treatment or its title art is unavailable.")
        }
        return prepared
    }

    private func prepare(in directory: URL, now: Date) -> RecsPage? {
        if usesFullCatalog {
            return Self.fullPage(in: directory, now: now)
        }
        let record = sample
        var title = Title(id: record.id, name: record.name)
        title.anime = self == .breakout || self == .typeTitle
        let base = "https://art.fastio-snapshot.invalid/\(rawValue)/"
        let next = self == .episode ? SpotlightEpisode(season: 3, episode: 4,
            released: now.addingTimeInterval(-86_400), id: "tmdb:\(record.id.tmdb):3:4", still: base + "still") : nil
        let metadata = RecsSpotlightMetadata(id: record.id, poster: base + "poster",
            backdrop: next == nil ? base + "backdrop" : nil, logo: self == .typeTitle ? nil : base + "logo",
            cutout: self == .breakout ? base + "cutout" : nil, episodes: next.map { [$0] } ?? [])
        let candidate = Page.Spotlight(template: record.template, title: title.id, subject: title.name, episode: next)
        let cache = RecsArtworkCache(directory: directory)
        guard let card = cache.spotlight(candidate, title: title, metadata: metadata, now: now) else { return nil }
        return RecsPage(hero: nil, rows: [], spotlight: card).cached(in: directory, now: now)
    }

    private static func fullPage(in directory: URL, now: Date) -> RecsPage? {
        let cache = RecsArtworkCache(directory: directory)
        let films = ["Dune: Part Two", "Project Hail Mary", "Clayface"]
        var cards = [RecsPage.Card]()
        for variant in [Self.breakout, .typeTitle, .film, .episode] {
            guard let card = variant.prepare(in: directory, now: now)?.spotlight else { return nil }
            cards.append(card)
        }
        for (index, name) in films.enumerated() {
            let title = Title(id: TitleID(.movie, 93_000_005 + index), name: name)
            let base = "https://art.fastio-snapshot.invalid/home-spotlight-shelf/film-\(index)/"
            let metadata = RecsSpotlightMetadata(id: title.id, poster: base + "poster",
                backdrop: base + "backdrop", logo: base + "logo")
            let subject = Page.Spotlight(template: "film-title-art", title: title.id, subject: name)
            guard let card = cache.spotlight(subject, title: title, metadata: metadata, now: now) else { return nil }
            cards.append(card)
        }
        let page = RecsPage(hero: nil, rows: [], spotlights: [3, 4, 0, 5, 1, 2, 6].map { cards[$0] })
        guard let result = page.cached(in: directory, now: now), result.spotlights.count == cards.count else { return nil }
        guard scrollFeed == "mixed" || scrollFeed == "picks" else { return result }
        let sample = catalog(series: false)
        let rows = (1...9).map { row in
            let picks = sample.enumerated().map { index, item in
                RecsPage.Card(id: TitleID(.movie, 95_000_000 + row * 100 + index), name: item.name,
                    poster: "https://art.fastio-snapshot.invalid/home-spotlight-shelf/pick-\(row)/movie-\(index)/poster",
                    backdrop: nil)
            }
            return RecsPage.Row(id: "test-\(row)", label: "Recommended \(row)", cards: picks)
        }
        return RecsPage(hero: nil, rows: rows, spotlights: result.spotlights)
    }
}
