import CryptoKit
import Foundation
import FastioRecs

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

        public init(id: TitleID, name: String, poster: String?, backdrop: String?,
                    lane: Lane? = nil, propensity: Double? = nil) {
            self.id = id
            self.name = name
            self.poster = poster
            self.backdrop = backdrop
            self.lane = lane
            self.propensity = propensity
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
    public let spotlight: Card?

    public init(hero: Card?, rows: [Row], spotlight: Card?) {
        version = Self.currentVersion
        self.hero = hero
        self.rows = rows
        self.spotlight = spotlight
    }

    public var isEmpty: Bool { hero == nil && rows.isEmpty && spotlight == nil }
}

public struct RecsWork: Codable, Sendable {
    public let root: URL
    public let imageDirectory: URL
    public let profile: String
    public let history: URL
    public let letterboxd: String?
    public let credential: String
    public let nightly: Bool

    public init(root: URL, imageDirectory: URL, profile: String, history: URL, letterboxd: String?,
                credential: String, nightly: Bool) {
        self.root = root
        self.imageDirectory = imageDirectory
        self.profile = profile
        self.history = history
        self.letterboxd = letterboxd
        self.credential = credential
        self.nightly = nightly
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
