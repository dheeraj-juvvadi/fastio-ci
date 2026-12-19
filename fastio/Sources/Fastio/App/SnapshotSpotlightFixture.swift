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

    private var sample: (id: TitleID, name: String, template: String, expected: HomeSpotlightTreatment) {
        switch self {
        case .breakout: (TitleID(.tv, 93_000_001), "The Apothecary Diaries", "anime-of-the-week", .animeBreakout)
        case .typeTitle: (TitleID(.tv, 93_000_002), "Cyberpunk: Edgerunners", "anime-of-the-week", .animeTypeTitle)
        case .film: (TitleID(.movie, 93_000_003), "The Odyssey", "film-title-art", .filmTitleArt)
        case .episode: (TitleID(.tv, 93_000_004), "LINK CLICK", "new-episode", .newEpisode)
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
        if self == .episode {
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
}
