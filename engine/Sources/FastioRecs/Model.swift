import Foundation

public struct TitleID: Hashable, Codable, Comparable, Sendable, CustomStringConvertible {
    public enum Kind: String, Codable, Sendable { case movie, tv }
    public let kind: Kind
    public let tmdb: Int

    public init(_ kind: Kind, _ tmdb: Int) {
        self.kind = kind
        self.tmdb = tmdb
    }

    public var description: String { "\(kind.rawValue):\(tmdb)" }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.description < rhs.description }
}

public enum Signal: String, CaseIterable, Codable, Sendable {
    case impression, details, hover, preview, search, start, progress, finish, rating, like
    case abandon, notInterested, rewatch, intent, ignored, sessionOpened
    case watchTime, seek, stall, trackSwitch, sessionEnd, moreLikeThis, notNow, alreadySeen, availability
}

public struct Event: Codable, Sendable {
    public enum Source: String, Codable, Sendable {
        case history, stats, supabase, torbox, letterboxd, moctale, trakt, simkl, app
    }

    public let key: String
    public let profile: String
    public let title: TitleID
    public let date: Date
    public let source: Source
    public let signal: Signal
    /// Completion fractions are 0...1, ratings are 0.5...5 and dwell is in seconds.
    public var value: Double
    public var season: Int?
    public var episode: Int?
    public var session: String?
    public var playbackSession: String?
    public var impression: String?
    public var row: String?
    public var slot: Int?
    public var visibleSeconds: Double?
    public var premium: Bool?
    public var cached: Bool?
    public var text: String?
    public var tags: [String]?
    public var timezoneOffsetMinutes: Int?
    public var durationSeconds: Double?
    public var propensity: Double?
    public var lane: Lane?
    public var telemetry: PlayerTelemetry?
    public var expectedRating: Double?

    public init(key: String, profile: String, title: TitleID, date: Date, source: Source, signal: Signal, value: Double = 1) {
        self.key = key
        self.profile = profile
        self.title = title
        self.date = date
        self.source = source
        self.signal = signal
        self.value = value
    }
}

public enum Role: String, Codable, Sendable, CaseIterable {
    case director, writer, composer, cinematographer, editor, cast, banner
    var prior: Double {
        switch self {
        case .composer, .director: 1.2
        case .writer, .cinematographer: 0.95
        case .editor, .banner: 0.75
        case .cast: 0.85
        }
    }
}

public struct Credit: Codable, Hashable, Sendable {
    public var id: Int
    public var name: String
    public var role: Role
    public var billing: Int
    public init(id: Int, name: String, role: Role, billing: Int = 0) {
        self.id = id
        self.name = name
        self.role = role
        self.billing = billing
    }
    var key: String { "\(role == .banner ? "company" : "person"):\(id)" }
    var affinityKey: String { "\(key):\(role.rawValue)" }
    var weight: Double { role == .cast ? 1 / sqrt(1 + Double(max(0, billing))) : 1 }
}

public struct Title: Codable, Sendable {
    public let id: TitleID
    public var name: String
    public var language: String
    public var origin: [String] = []
    public var genres: [String] = []
    public var keywords: [String] = []
    public var overview: String = ""
    public var release: Date?
    /// A year from an old diary import is not evidence of an opening date.
    public var releaseIsYearOnly: Bool?
    public var digitalRelease: Date?
    public var theatricalIndia: Date?
    public var nextEpisode: Date?
    public var nextSeason: Int?
    public var lastAiredEpisode: SpotlightEpisode?
    public var runtime: Int?
    public var certification: String?
    public var vote: Double = 0
    public var votes: Int = 0
    public var popularity: Double = 0
    public var marketObservedAt: Date?
    public var credits: [Credit] = []
    public var franchise: Int?
    public var predecessor: TitleID?
    public var collectionPosition: Int?
    public var craftRetrieved: Bool?
    public var embeddingVersion: Int?
    public var poster: String?
    public var backdrop: String?
    public var logo: String?
    public var anime: Bool = false
    public var detailed: Bool = false
    public var segmentMix: [SegmentKind: Double]?
    public var lastSeason: Int?
    public var totalSeasons: Int?
    public var letterboxdVote: Double?
    public var letterboxdVotes: Int?
    public var embedding: [Float] = []

    public init(id: TitleID, name: String, language: String = "") {
        self.id = id
        self.name = name
        self.language = language
    }

    public var quality: Double {
        let movieVotes = Double(max(0, votes))
        let diaryVotes = Double(max(0, letterboxdVotes ?? 0))
        return (vote * movieVotes + (letterboxdVote ?? 0) * diaryVotes + 6.5 * 45) / (movieVotes + diaryVotes + 45)
    }
    func combining(_ previous: Title) -> Title {
        let useCurrent = detailed || !previous.detailed && (votes > previous.votes || !language.isEmpty && previous.language.isEmpty)
        var result = useCurrent ? self : previous
        let fallback = useCurrent ? previous : self
        if result.language.isEmpty { result.language = fallback.language }
        if result.origin.isEmpty { result.origin = fallback.origin }
        if result.genres.isEmpty { result.genres = fallback.genres }
        if result.overview.isEmpty { result.overview = fallback.overview }
        if result.release == nil || result.releaseIsYearOnly == true &&
            fallback.release != nil && fallback.releaseIsYearOnly != true {
            result.release = fallback.release
            result.releaseIsYearOnly = fallback.releaseIsYearOnly
        }
        result.digitalRelease = result.digitalRelease ?? fallback.digitalRelease
        result.theatricalIndia = result.theatricalIndia ?? fallback.theatricalIndia
        result.certification = result.certification ?? fallback.certification
        result.poster = result.poster ?? fallback.poster
        result.backdrop = result.backdrop ?? fallback.backdrop
        result.logo = result.logo ?? fallback.logo
        if let episode = fallback.lastAiredEpisode,
           episode.released > (result.lastAiredEpisode?.released ?? .distantPast) {
            result.lastAiredEpisode = episode
        }
        result.franchise = result.franchise ?? fallback.franchise
        result.predecessor = result.predecessor ?? fallback.predecessor
        result.collectionPosition = result.collectionPosition ?? fallback.collectionPosition
        result.craftRetrieved = result.craftRetrieved == true || fallback.craftRetrieved == true ? true : nil
        if result.embeddingVersion == nil, fallback.embeddingVersion != nil {
            result.embedding = fallback.embedding
            result.embeddingVersion = fallback.embeddingVersion
        }
        let creditKeys = Set(result.credits.map(\.affinityKey))
        result.credits += fallback.credits.filter { !creditKeys.contains($0.affinityKey) }
        if let observed = fallback.marketObservedAt, observed > (result.marketObservedAt ?? .distantPast) {
            result.marketObservedAt = observed
            result.popularity = fallback.popularity
            result.vote = fallback.vote
            result.votes = fallback.votes
        }
        result.letterboxdVote = result.letterboxdVote ?? fallback.letterboxdVote
        result.letterboxdVotes = result.letterboxdVotes ?? fallback.letterboxdVotes
        result.segmentMix = result.segmentMix ?? fallback.segmentMix
        if result.embedding.isEmpty { result.embedding = fallback.embedding }
        result.keywords = Array(Set(result.keywords + fallback.keywords)).sorted()
        result.anime = result.anime || fallback.anime
        return result
    }
    var genre: String { genres.first ?? "" }
}

public enum CommunitySource: String, Codable, Sendable {
    case letterboxdList, twinDiary, followedDiary, tmdbSimilar, tmdbRecommendation, anilist, moctale
    var weight: Double {
        switch self {
        case .letterboxdList: 1.65
        case .twinDiary: 1.8
        case .followedDiary: 2.25
        case .moctale: 1.5
        case .anilist: 0.65
        case .tmdbSimilar: 0.32
        case .tmdbRecommendation: 0.55
        }
    }
    var human: Bool { self == .letterboxdList || self == .twinDiary || self == .followedDiary || self == .moctale }
}

public struct Community: Codable, Sendable {
    public var id: String
    public var source: CommunitySource
    public var anchor: TitleID?
    public var titles: [TitleID]
    public var observed: Date?
    public var profile: String?
    public init(id: String, source: CommunitySource, anchor: TitleID? = nil, titles: [TitleID], observed: Date? = nil, profile: String? = nil) {
        self.id = id
        self.source = source
        self.anchor = anchor
        self.titles = titles
        self.observed = observed
        self.profile = profile
    }
}

public struct Trend: Codable, Sendable {
    public var title: TitleID
    public var source: String
    public var date: Date
    public var strength: Double
    public var profile: String?
    public init(title: TitleID, source: String, date: Date, strength: Double, profile: String? = nil) {
        self.title = title
        self.source = source
        self.date = date
        self.strength = strength
        self.profile = profile
    }
}

public enum Lane: String, CaseIterable, Codable, Sendable { case love, event, comfort, discovery }
public enum TastePeriod: String, Codable, Sendable { case current, nostalgia }
public enum Outcome: String, CaseIterable, Codable, Sendable {
    case details, start, finish, highRating, rewatch, abandon, notInterested
}

public struct Recommendation: Codable, Sendable {
    public let title: Title
    public let lane: Lane
    public let score: Double
    public let probabilities: [Outcome: Double]
    public let cluster: String
    public let thread: String?
    public let known: Bool
    public let propensity: Double
    public internal(set) var era: TastePeriod? = nil
}

public struct Page: Codable, Sendable {
    public struct Row: Codable, Sendable {
        public let template: String
        public let label: String
        public let titles: [TitleID]
    }
    public struct Spotlight: Codable, Sendable {
        public let template: String
        public let title: TitleID
        public let subject: String
        public let personID: Int?
        public let episode: SpotlightEpisode?

        public init(template: String, title: TitleID, subject: String, personID: Int? = nil,
                    episode: SpotlightEpisode? = nil) {
            self.template = template
            self.title = title
            self.subject = subject
            self.personID = personID
            self.episode = episode
        }
    }
    public struct PremiumPick: Codable, Sendable {
        public let title: TitleID
        public let until: Date
    }
    public let hero: TitleID?
    public let rows: [Row]
    public let spotlights: [Spotlight]
    public internal(set) var premium: PremiumPick? = nil
    public internal(set) var periods: [TitleID: TastePeriod]? = nil
}

enum RecsError: Error, CustomStringConvertible {
    case store(String), input(String), provider(String, Int), budget(String)
    var description: String {
        switch self {
        case .store(let message), .input(let message): message
        case .provider(let name, let status): "\(name) returned status \(status)"
        case .budget(let name): "\(name) request budget reached"
        }
    }
}

func bounded(_ value: Double, _ upper: Double = 1) -> Double { max(0, min(upper, value)) }
func mean(_ values: [Double]) -> Double { values.reduce(0, +) / Double(max(1, values.count)) }
func days(_ date: Date, since other: Date) -> Double { date.timeIntervalSince(other) / 86_400 }
func parseDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    if value.count == 10 { return try? Date(value + "T00:00:00Z", strategy: .iso8601) }
    return (try? Date(value, strategy: .iso8601))
        ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
}
