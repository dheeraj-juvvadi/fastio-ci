import Foundation

/// A cache-only eligibility check for the worker's additional surfaces. The
/// ranker never sees URLs, image pixels or cache contents as taste signals.
public protocol RecommendationArtwork: Sendable {
    func hasPoster(for title: Title, metadata: SpotlightMetadata?) -> Bool
    func hasSpotlight(_ subject: Page.Spotlight, for title: Title, metadata: SpotlightMetadata?, now: Date) -> Bool
}

/// Public title metadata supplied for this refresh only. Local cache keys and
/// per-profile episode lists must never enter the shared title catalogue.
public struct SpotlightMetadata: Codable, Sendable {
    public let id: TitleID
    public let poster: String?
    public let backdrop: String?
    public let logo: String?
    public let cutout: String?
    public let episodes: [SpotlightEpisode]

    public init(id: TitleID, poster: String? = nil, backdrop: String? = nil, logo: String? = nil,
                cutout: String? = nil, episodes: [SpotlightEpisode] = []) {
        self.id = id
        self.poster = poster
        self.backdrop = backdrop
        self.logo = logo
        self.cutout = cutout
        self.episodes = episodes
    }
}

public struct SpotlightEpisode: Codable, Equatable, Sendable {
    public let season: Int
    public let episode: Int
    public let released: Date
    public let id: String?
    public let still: String?
    public let previousSeasonCount: Int?

    public init(season: Int, episode: Int, released: Date, id: String? = nil,
                still: String? = nil, previousSeasonCount: Int? = nil) {
        self.season = season
        self.episode = episode
        self.released = released
        self.id = id
        self.still = still
        self.previousSeasonCount = previousSeasonCount
    }

    public func isRecent(at now: Date) -> Bool {
        season > 0 && episode > 0 && (0...14).contains(days(now, since: released))
    }

    /// Only a verified immediate successor is safe. A scheduled episode, an
    /// unexplained gap or any playback of the candidate belongs elsewhere.
    static func next(in candidates: [Self], after history: [Event], now: Date) -> Self? {
        let plays = history.filter {
            $0.date <= now && [.start, .progress, .finish, .rewatch, .watchTime].contains($0.signal)
                && ($0.season ?? 0) > 0 && ($0.episode ?? 0) > 0
        }
        let furthest = plays.max {
            ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0)
        }
        guard let season = furthest?.season, let number = furthest?.episode,
              plays.contains(where: {
                  $0.season == season && $0.episode == number &&
                      ($0.signal == .finish || $0.signal == .rewatch || $0.signal == .progress && $0.value >= 0.9)
              }) else { return nil }
        let successors = candidates.filter {
            guard $0.season > 0, $0.episode > 0 else { return false }
            return $0.season == season && $0.episode - 1 == number ||
                $0.season - 1 == season && $0.episode == 1 && $0.previousSeasonCount == number
        }
        // A later season must not skip a known episode of the current one.
        guard let next = successors.min(by: { ($0.season, $0.episode) < ($1.season, $1.episode) }) else { return nil }
        let matching = successors.filter { $0.season == next.season && $0.episode == next.episode }
        guard matching.allSatisfy({ $0.isRecent(at: now) }) else { return nil }
        // Existing sources can describe the same episode at different levels
        // of detail. Prefer the host's playback ID and fill missing facts only
        // from that exact season and episode. Never extend the age window.
        return Self(season: next.season, episode: next.episode,
                    released: matching.map(\.released).min() ?? next.released,
                    id: matching.compactMap(\.id).first { !$0.isEmpty },
                    still: matching.compactMap(\.still).first { !$0.isEmpty },
                    previousSeasonCount: next.previousSeasonCount)
    }
}

extension Recommender {
    func episodeSpotlight(in index: FeatureIndex, metadata: [TitleID: SpotlightMetadata],
                          canDisplay: (Title) -> Bool,
                          canFeature: (Page.Spotlight, Title) -> Bool) -> Page.Spotlight? {
        var candidates = [(title: Title, episode: SpotlightEpisode)]()
        for item in index.taste.items.values where item.title.id.kind == .tv {
            let title = item.title
            let history = index.taste.grouped[title.id] ?? []
            var episodes = metadata[title.id]?.episodes ?? []
            if let last = title.lastAiredEpisode { episodes.append(last) }
            guard item.finished, item.score > 0, !item.eventOnly, !episodes.isEmpty, canDisplay(title),
                  title.release.map({ $0 <= index.now }) != false,
                  !history.contains(where: { $0.signal == .alreadySeen }),
                  let episode = SpotlightEpisode.next(in: episodes, after: history, now: index.now),
                  index.supportsFormat(title), index.aversion(title) < FeatureIndex.aversionLimit,
                  index.passed(title, index.features(title)) else { continue }
            candidates.append((title, episode))
        }
        candidates.sort {
            $0.episode.released == $1.episode.released ? $0.title.id < $1.title.id : $0.episode.released > $1.episode.released
        }
        for (title, episode) in candidates {
            let subject = Page.Spotlight(template: "new-episode", title: title.id, subject: title.name, episode: episode)
            if canFeature(subject, title) { return subject }
        }
        return nil
    }
}
