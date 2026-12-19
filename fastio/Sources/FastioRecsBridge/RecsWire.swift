import CryptoKit
import Foundation
import FastioRecs

public typealias RecsSpotlightMetadata = SpotlightMetadata

public enum RecsSpotlightStyle: String, Sendable {
    case animeBreakout = "A"
    case animeTypeTitle = "B"
    case filmTitleArt = "C"
    case newEpisode = "D"
}

public struct RecsMedia: Codable, Hashable, Sendable {
    public let id: String
    public let kind: TitleID.Kind

    public init(id: String, kind: TitleID.Kind) {
        self.id = id
        self.kind = kind
    }

    public var directID: Int? {
        guard id.hasPrefix("tmdb:"), let value = Int(id.dropFirst(5)), value > 0 else { return nil }
        return value
    }

    public var imdb: String? {
        let value = id.hasPrefix("imdb:") ? String(id.dropFirst(5)) : id
        guard value.hasPrefix("tt"), value.count > 2,
              value.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return value
    }

    public var key: String { "\(kind.rawValue):\(imdb ?? id)" }
}

public struct RecsRecord: Codable, Sendable {
    public var media: RecsMedia
    public var event: Event
    public var feedback: Feedback?

    public init(media: RecsMedia, event: Event, feedback: Feedback? = nil) {
        self.media = media
        self.event = event
        self.feedback = feedback
    }

    /// The host supplies an existing observation for one identified title.
    /// Premium means the *same* playable copy is verified as IMAX or REMUX.
    public static func availability(media: RecsMedia, profile: String, cached: Bool, premium: Bool,
                                    at date: Date) -> Self {
        let key = "availability:\(media.key):\(date.timeIntervalSince1970):\(cached):\(premium)"
        var event = Event(key: key, profile: profile, title: TitleID(media.kind, media.directID ?? 0),
                          date: date, source: .app, signal: .availability)
        event.cached = cached
        event.premium = premium
        return Self(media: media, event: event)
    }

    public func resolved(to id: Int) -> Event {
        var result = Event(key: event.key, profile: event.profile, title: TitleID(media.kind, id),
                           date: event.date, source: event.source, signal: event.signal, value: event.value)
        result.season = event.season
        result.episode = event.episode
        result.session = event.session
        result.playbackSession = event.playbackSession
        result.impression = event.impression
        result.row = event.row
        result.slot = event.slot
        result.visibleSeconds = event.visibleSeconds
        result.cached = event.cached
        result.premium = event.premium
        result.timezoneOffsetMinutes = event.timezoneOffsetMinutes
        result.durationSeconds = event.durationSeconds
        result.propensity = event.propensity
        result.lane = event.lane
        result.telemetry = event.telemetry
        return result
    }
}

public struct RecsPage: Codable, Equatable, Sendable {
    public static let currentVersion = 2

    public static func artworkCacheKey(_ url: String) -> String {
        SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public struct Card: Codable, Equatable, Sendable {
        public let id: TitleID
        public let name: String
        public let poster: String?
        public let backdrop: String?
        public let lane: Lane?
        public let propensity: Double?
        public let template: String?
        public let logo: String?
        public let cutout: String?
        public let season: Int?
        public let episode: Int?
        public let episodeID: String?
        public let episodeRelease: Date?
        public let era: TastePeriod?
        public let premiumUntil: Date?

        public init(id: TitleID, name: String, poster: String?, backdrop: String?,
                    lane: Lane? = nil, propensity: Double? = nil, template: String? = nil,
                    logo: String? = nil, cutout: String? = nil, season: Int? = nil, episode: Int? = nil,
                    episodeID: String? = nil, episodeRelease: Date? = nil, era: TastePeriod? = nil,
                    premiumUntil: Date? = nil) {
            self.id = id
            self.name = name
            self.poster = poster
            self.backdrop = backdrop
            self.lane = lane
            self.propensity = propensity
            self.template = template
            self.logo = logo
            self.cutout = cutout
            self.season = season
            self.episode = episode
            self.episodeID = episodeID
            self.episodeRelease = episodeRelease
            self.era = era
            self.premiumUntil = premiumUntil
        }

        /// Only use on prepared cards. Artwork and episode age are revalidated
        /// off the main thread by RecsPage.cached(in:now:) before publication.
        public var spotlightStyle: RecsSpotlightStyle? {
            guard let backdrop, !backdrop.isEmpty, id.tmdb > 0, !name.isEmpty else { return nil }
            switch template {
            case "new-episode":
                guard id.kind == .tv, (season ?? 0) > 0, (episode ?? 0) > 0, episodeRelease != nil else { return nil }
                return .newEpisode
            case "anime-of-the-week":
                return cutout?.isEmpty == false ? .animeBreakout : .animeTypeTitle
            case "film-title-art", "big-screen-night", "new-in-language", "coming-soon":
                guard id.kind == .movie, let logo, !logo.isEmpty, logo != backdrop, logo != poster else { return nil }
                return .filmTitleArt
            default: return nil
            }
        }
    }

    public struct Row: Codable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let cards: [Card]

        public init(id: String, label: String, cards: [Card]) {
            self.id = id
            self.label = label
            self.cards = cards
        }
    }

    public let version: Int?
    public let hero: Card?
    public let rows: [Row]
    public let premium: Card?
    private let picks: [Card]
    private static let spotlightLimit = 12

    public var spotlight: Card? { picks.first }
    public var spotlights: [Card] { picks }

    public init(hero: Card?, rows: [Row], spotlight: Card?, premium: Card? = nil) {
        self.init(hero: hero, rows: rows, spotlights: spotlight.map { [$0] } ?? [], premium: premium)
    }

    public init(hero: Card?, rows: [Row], spotlights: [Card], premium: Card? = nil) {
        version = Self.currentVersion
        self.hero = hero
        self.rows = rows
        self.premium = premium
        var ordered: [Card] = []
        for card in spotlights {
            if !ordered.contains(where: { $0.id == card.id }) { ordered.append(card) }
            if ordered.count == Self.spotlightLimit { break }
        }
        picks = ordered
    }

    // Older v2 readers still see the first pick. Single-pick pages keep
    // their original shape and the optional tail never repeats the primary.
    private enum CodingKeys: String, CodingKey {
        case version, hero, rows, spotlight, moreSpotlights, premium
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version)
        hero = try values.decodeIfPresent(Card.self, forKey: .hero)
        rows = try values.decode([Row].self, forKey: .rows)
        premium = try values.decodeIfPresent(Card.self, forKey: .premium)
        var ordered: [Card] = []
        if let first = try values.decodeIfPresent(Card.self, forKey: .spotlight) { ordered.append(first) }
        if values.contains(.moreSpotlights), try !values.decodeNil(forKey: .moreSpotlights) {
            var tail = try values.nestedUnkeyedContainer(forKey: .moreSpotlights)
            while !tail.isAtEnd, ordered.count < Self.spotlightLimit {
                let card = try tail.decode(Card.self)
                if !ordered.contains(where: { $0.id == card.id }) { ordered.append(card) }
            }
        }
        picks = ordered
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(version, forKey: .version)
        try values.encodeIfPresent(hero, forKey: .hero)
        try values.encode(rows, forKey: .rows)
        try values.encodeIfPresent(spotlight, forKey: .spotlight)
        if picks.count > 1 { try values.encode(Array(picks.dropFirst()), forKey: .moreSpotlights) }
        try values.encodeIfPresent(premium, forKey: .premium)
    }

    public var isEmpty: Bool { hero == nil && rows.isEmpty && spotlight == nil && premium == nil }
}

public struct RecsWork: Codable, Sendable {
    public let root: URL
    public let imageDirectory: URL
    public let profile: String
    public let history: URL
    public let letterboxd: String?
    public let credential: String
    public let nightly: Bool
    public let spotlightMetadata: [RecsSpotlightMetadata]?

    public init(root: URL, imageDirectory: URL, profile: String, history: URL, letterboxd: String?,
                credential: String, nightly: Bool, spotlightMetadata: [RecsSpotlightMetadata]? = nil) {
        self.root = root
        self.imageDirectory = imageDirectory
        self.profile = profile
        self.history = history
        self.letterboxd = letterboxd
        self.credential = credential
        self.nightly = nightly
        self.spotlightMetadata = spotlightMetadata
    }

    public static func nightKey(now: Date = .now, calendar: Calendar = .current, rolloverHour: Int = 3) -> String {
        let today = calendar.startOfDay(for: now)
        let night = calendar.component(.hour, from: now) < rolloverHour
            ? calendar.date(byAdding: .day, value: -1, to: today) ?? today
            : today
        let day = calendar.dateComponents([.year, .month, .day], from: night)
        return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    public var profileDirectory: URL { root.appendingPathComponent(profile, isDirectory: true) }
    public var pageFile: URL { profileDirectory.appendingPathComponent("page.json") }
}
