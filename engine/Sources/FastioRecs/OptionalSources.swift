import AppKit
import Foundation
import SoundAnalysis
import Synchronization

public struct TrackerActivity: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case supabase, trakt, simkl }
    public var id: String
    public var title: TitleID
    public var date: Date
    public var signal: Signal
    public var value: Double
    public var season: Int?
    public var episode: Int?

    public init(id: String, title: TitleID, date: Date, signal: Signal, value: Double = 1,
                season: Int? = nil, episode: Int? = nil) {
        self.id = id
        self.title = title
        self.date = date
        self.signal = signal
        self.value = value
        self.season = season
        self.episode = episode
    }
}

public protocol LinkedTrackerSource: Sendable {
    var kind: TrackerActivity.Kind { get }
    func activity(since: Date?) async throws -> [TrackerActivity]
    func trends(at: Date) async throws -> [Trend]
}

public extension LinkedTrackerSource {
    func trends(at: Date) async throws -> [Trend] { [] }
}

extension DataPipeline {
    public func ingestTracker(_ source: any LinkedTrackerSource, profile: String, since: Date? = nil, now: Date = .now) async throws {
        let kind: Event.Source = switch source.kind {
        case .supabase: .supabase
        case .trakt: .trakt
        case .simkl: .simkl
        }
        let events = try await source.activity(since: since).map { entry in
            var event = Event(key: "\(kind.rawValue):\(entry.id)", profile: profile, title: entry.title, date: entry.date,
                              source: kind, signal: entry.signal, value: entry.value)
            event.season = entry.season
            event.episode = entry.episode
            return event
        }
        try await store.record(events)
        let signals = try await source.trends(at: now).map { Trend(title: $0.title, source: $0.source, date: $0.date,
            strength: $0.strength, profile: profile) }
        try await store.save(titles: [], trends: signals)
    }
}

public struct VisibleMoctaleImport {
    public struct Rating: Codable, Sendable {
        public let title: String
        public let year: Int
        public let language: String
        public let verdict: String
        public let date: Date?
        public let review: String?

        public init(title: String, year: Int, language: String, verdict: String, date: Date? = nil, review: String? = nil) {
            self.title = title
            self.year = year
            self.language = language
            self.verdict = verdict
            self.date = date
            self.review = review
        }
    }

    public init() {}

    /// The host must obtain permission while the user is present before calling.
    /// Opens the ordinary default browser and leaves login and any browser check to the user.
    @MainActor public func openOwnRatingsWithPresentUser(confirmed: Bool) throws {
        guard confirmed else { throw RecsError.input("Moctale needs confirmation from the present user before opening") }
        guard let url = URL(string: "https://moctale.in/"), NSWorkspace.shared.open(url) else {
            throw RecsError.input("Could not open Moctale in the regular browser")
        }
    }

    public func rating(for verdict: String) -> Double? {
        switch TMDB.normalized(verdict) {
        case "skip": 1
        case "timepass", "time pass": 2.5
        case "go for it": 4
        case "perfection": 5
        default: nil
        }
    }

    /// Parse only entries marked as the user's own in the HTML the user saves from their ratings page.
    public func ratings(in ownPage: String) -> [Rating] {
        var rows = [Rating]()
        ownPage.enumerateMatches(pattern: #"(?is)<(?:article|div|li)\b[^>]*data-own-rating="true"[^>]*>"#) { tag in
            guard let title = tag.firstCapture(#"data-title="([^"]+)""#),
                  let year = tag.firstCapture(#"data-year="(\d{4})""#).flatMap(Int.init),
                  let language = tag.firstCapture(#"data-language="([^"]+)""#),
                  let verdict = tag.firstCapture(#"data-verdict="([^"]+)""#), rating(for: verdict) != nil else { return }
            rows.append(Rating(title: entities(title), year: year, language: language,
                               verdict: entities(verdict), date: parseDate(tag.firstCapture(#"data-date="([^"]+)""#)),
                               review: tag.firstCapture(#"data-review="([^"]+)""#).map(entities)))
        }
        return rows
    }
}

extension DataPipeline {
    public func ingestMoctale(_ ratings: [VisibleMoctaleImport.Rating], profile: String, now: Date = .now) async throws -> Int {
        let importSource = VisibleMoctaleImport()
        let service = TMDB(http: http)
        var result = [Event]()
        var titles = [Title]()
        for entry in ratings {
            guard let rating = importSource.rating(for: entry.verdict),
                  let title = try await service.search(entry.title, year: entry.year, kind: .movie, language: entry.language),
                  title.language == entry.language else { continue }
            titles.append(title)
            let at = entry.date ?? now
            var event = Event(key: "moctale:\(title.id):\(entry.date?.formatted(.iso8601) ?? "current")",
                              profile: profile, title: title.id, date: at, source: .moctale, signal: .rating, value: rating)
            event.text = entry.review
            result.append(event)
        }
        try await store.save(titles: titles)
        try await store.record(result)
        return result.count
    }
}

public struct SegmentClassification: Codable, Sendable {
    public let kind: SegmentKind
    public let confidence: Double

    /// An exact tie is ambiguous. Dictionary iteration order must never
    /// decide whether a skip teaches dislike of dialogue or of music.
    static func strongest(_ scores: [Self]) -> Self? {
        let valid = scores.filter { $0.confidence.isFinite && (0.6...1).contains($0.confidence) }
        guard let best = valid.max(by: { $0.confidence < $1.confidence }),
              !valid.contains(where: { $0.kind != best.kind && $0.confidence == best.confidence }) else { return nil }
        return best
    }
}

public struct AudioSegmentClassifier: Sendable {
    public init() {}

    /// Takes a locally prepared, short seek segment. Caller owns extraction and deletion.
    @concurrent public func classify(file: URL) async throws -> SegmentClassification? {
        let observer = SoundObserver()
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        let analyzer = try SNAudioFileAnalyzer(url: file)
        try analyzer.add(request, withObserver: observer)
        await analyzer.analyze()
        return try observer.best()
    }
}

private final class SoundObserver: NSObject, SNResultsObserving, Sendable {
    private struct State {
        var results: [SegmentKind: (Double, Int)] = [:]
        var windows = 0
        var error: (any Error)?
    }

    private let state = Mutex(State())

    func request(_ request: any SNRequest, didProduce result: any SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        var highest = [SegmentKind: Double]()
        for prediction in result.classifications.prefix(6) {
            let id = prediction.identifier.lowercased()
            let kind: SegmentKind?
            if ["singing", "music", "musical_instrument", "song"].contains(where: id.contains) { kind = .song }
            else if ["explosion", "gunshot", "battle", "screaming", "smash"].contains(where: id.contains) { kind = .action }
            else if ["speech", "conversation", "narration"].contains(where: id.contains) { kind = .dialogue }
            else { kind = nil }
            if let kind { highest[kind] = max(highest[kind, default: 0], prediction.confidence) }
        }
        state.withLock {
            $0.windows += 1
            for (kind, confidence) in highest {
                $0.results[kind, default: (0, 0)].0 += confidence
                $0.results[kind, default: (0, 0)].1 += 1
            }
        }
    }

    func request(_ request: any SNRequest, didFailWithError error: any Error) { state.withLock { $0.error = error } }

    func best() throws -> SegmentClassification? {
        try state.withLock { value in
            if let error = value.error { throw error }
            let scores = value.results.map { (kind, sample) in
                SegmentClassification(kind: kind, confidence: sample.0 / Double(max(1, value.windows)))
            }
            return SegmentClassification.strongest(scores)
        }
    }
}

public struct AvailabilityObservation: Codable, Sendable {
    public let title: TitleID
    public let cached: Bool
    public let premium: Bool

    public init(title: TitleID, cached: Bool, premium: Bool) {
        self.title = title
        self.cached = cached
        self.premium = premium
    }
}

public protocol AvailabilitySource: Sendable {
    /// The host resolves provider identifiers and makes its authorized batch check.
    func checkCached(_ titles: [TitleID]) async throws -> [AvailabilityObservation]
}

extension RecsStore {
    public func checkAvailability(_ source: any AvailabilitySource, titles: [TitleID], profile: String,
                                  at date: Date = .now) async throws {
        let requested = Set(titles)
        var events = [Event]()
        for row in try await source.checkCached(requested.sorted()) where requested.contains(row.title) {
            // Preserve conflicting observations so a denial at the same
            // timestamp wins independently of the batch's iteration order.
            let key = "availability:\(row.title):\(date.timeIntervalSince1970):\(row.cached):\(row.premium)"
            var event = Event(key: key, profile: profile,
                              title: row.title, date: date, source: .app, signal: .availability)
            event.cached = row.cached
            event.premium = row.premium
            events.append(event)
        }
        try record(events)
    }
}
