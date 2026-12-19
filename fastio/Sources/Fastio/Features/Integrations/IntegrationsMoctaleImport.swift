import FastioRecs
import Foundation
import Observation

/// Match against the local catalogue only. A title collision is a reason to
/// skip the row, never to silently give its rating to a different film.
struct IntegrationsMoctalePlan: Sendable {
    struct Match: Identifiable, Sendable {
        let event: FastioRecs.Event
        let title: String
        let year: Int
        let verdict: String
        let replacesRating: Bool
        var id: String { event.key }
    }

    private struct Film: Hashable {
        let name: String
        let year: Int
        let language: String

        init(_ title: String, _ year: Int, _ language: String) {
            name = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            self.year = year
            self.language = language.lowercased()
        }
    }

    let profile: UUID
    let matches: [Match]
    let unmatched: Int
    let duplicates: Int
    let unchanged: Int
    let updates: Int
    let reviews: Int

    init(profile: UUID, ratings: [VisibleMoctaleImport.Rating], snapshot: FastioRecs.Snapshot,
         now: Date = .now) throws {
        self.profile = profile
        let wanted = Set(ratings.map { Film($0.title, $0.year, $0.language) })
        var catalogue = [Film: Set<TitleID>]()
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = .gmt
        for title in snapshot.titles.values {
            try Task.checkCancellation()
            guard title.id.kind == .movie, title.id.tmdb > 0, let date = title.release else { continue }
            let key = Film(title.name, gregorian.component(.year, from: date), title.language)
            if wanted.contains(key) { catalogue[key, default: []].insert(title.id) }
        }
        let owner = profile.uuidString.lowercased()
        var existing = [String: FastioRecs.Event]()
        for event in snapshot.events where event.profile == owner && event.source == .moctale && event.signal == .rating {
            existing[event.key] = event
        }
        let source = VisibleMoctaleImport()
        var rows = [Match]()
        var seen = [String: FastioRecs.Event]()
        var skipped = 0
        var repeated = 0
        var same = 0
        for rating in ratings {
            try Task.checkCancellation()
            let film = Film(rating.title, rating.year, rating.language)
            guard let ids = catalogue[film], ids.count == 1, let id = ids.first,
                  let value = source.rating(for: rating.verdict) else { skipped += 1; continue }
            // Use the same event identity as DataPipeline.ingestMoctale.
            let key = "moctale:\(id):\(rating.date?.formatted(.iso8601) ?? "current")"
            let old = existing[key]
            var event = FastioRecs.Event(key: key, profile: owner, title: id, date: rating.date ?? now,
                                         source: .moctale, signal: .rating, value: value)
            event.text = rating.review ?? old?.text
            if let previous = seen[key] {
                guard previous.value == event.value, previous.text == event.text else {
                    throw IntegrationsMoctaleFile.Issue.conflictingRows
                }
                repeated += 1
                continue
            }
            seen[key] = event
            if let old, old.value == event.value, old.text == event.text {
                same += 1
                continue
            }
            rows.append(Match(event: event, title: rating.title, year: rating.year,
                              verdict: rating.verdict, replacesRating: old != nil))
        }
        matches = rows
        unmatched = skipped
        duplicates = repeated
        unchanged = same
        updates = rows.count { $0.replacesRating }
        reviews = rows.count { $0.event.text != nil }
    }
}

/// The store is held only for the lifetime of an explicit import. File I/O,
/// catalogue loading and name matching stay off the SwiftUI actor.
struct IntegrationsMoctaleImport: Sendable {
    let plan: IntegrationsMoctalePlan
    let store: RecsStore

    @concurrent static func prepare(file: URL, profile: UUID, root: URL) async throws -> Self {
        try Task.checkCancellation()
        let ratings = try IntegrationsMoctaleFile.read(file)
        try Task.checkCancellation()
        let database = root.appendingPathComponent("recs.sqlite")
        guard FileManager.default.fileExists(atPath: database.path) else {
            throw IntegrationsMoctaleFile.Issue.noCatalogue
        }
        let store = try RecsStore(at: database)
        let snapshot = try await store.snapshot(profile: profile.uuidString.lowercased())
        try Task.checkCancellation()
        guard !snapshot.titles.isEmpty else { throw IntegrationsMoctaleFile.Issue.noCatalogue }
        let plan = try IntegrationsMoctalePlan(profile: profile, ratings: ratings, snapshot: snapshot)
        return Self(plan: plan, store: store)
    }

    @concurrent func save(activeProfile: @MainActor @Sendable () -> UUID?) async throws {
        try Task.checkCancellation()
        let events = plan.matches.map(\.event)
        guard !events.isEmpty else { throw IntegrationsMoctaleFile.Issue.noRatings }
        guard await activeProfile() == plan.profile else { throw IntegrationsMoctaleFile.Issue.changedProfile }
        try Task.checkCancellation()
        // RecsStore commits the batch in one transaction. Every event carries
        // the profile captured at file selection, even if navigation changes.
        try await store.record(events)
    }
}

@MainActor @Observable
final class IntegrationsMoctaleReceipts {
    struct Receipt: Equatable, Sendable {
        let count: Int
        let reviews: Int
        var summary: String {
            let ratings = count == 1 ? "1 rating" : "\(count) ratings"
            let review = reviews == 1 ? "1 review" : "\(reviews) reviews"
            return ratings + (reviews > 0 ? " · " + review : "")
        }
    }

    static let shared = IntegrationsMoctaleReceipts()
    private var receipts = [UUID: Receipt]()

    func receipt(for profile: UUID?) -> Receipt? { profile.flatMap { receipts[$0] } }

    func record(_ plan: IntegrationsMoctalePlan) {
        guard !plan.matches.isEmpty else { return }
        let receipt = Receipt(count: plan.matches.count, reviews: plan.reviews)
        if receipts[plan.profile] != receipt { receipts[plan.profile] = receipt }
    }

    func clear(profile: UUID) {
        if receipts[profile] != nil { receipts.removeValue(forKey: profile) }
    }
}
