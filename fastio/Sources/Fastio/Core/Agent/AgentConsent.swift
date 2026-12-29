import Foundation

// MARK: - Consent, reviews and listed choices
//
// Pure value types. They hold no timers: every expiry is a comparison against
// the continuous clock at the moment a command arrives, so an idle grant costs
// nothing and the state is dropped with the router when the grant ends.

/// One saved per-profile permission from before grants became ephemeral. It is
/// read once and removed. Costly consent never comes from disk: only an
/// isolated test store may seed it, so a real profile always asks the person.
struct AgentLegacyRecord: Codable, Equatable, Sendable {
    var access: AgentAccess
    var costly = false

    init(access: AgentAccess, costly: Bool = false) {
        self.access = access
        self.costly = costly
    }

    private enum Keys: String, CodingKey { case access, costly }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let value = try? single.decode(AgentAccess.self) {
            access = value
            return
        }
        let c = try decoder.container(keyedBy: Keys.self)
        access = try c.decode(AgentAccess.self, forKey: .access)
        costly = (try? c.decodeIfPresent(Bool.self, forKey: .costly)) ?? false
    }

    func encode(to encoder: Encoder) throws {
        if !costly {
            var single = encoder.singleValueContainer()
            try single.encode(access)
            return
        }
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(access, forKey: .access)
        try c.encode(costly, forKey: .costly)
    }

    /// Unknown or malformed entries are dropped one by one, not the whole file.
    static func decodeAll(_ data: Data) -> [String: AgentLegacyRecord] {
        guard data.count <= 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var out: [String: AgentLegacyRecord] = [:]
        for (key, value) in object.prefix(64) where UUID(uuidString: key) != nil {
            guard JSONSerialization.isValidJSONObject([value]),
                  let raw = try? JSONSerialization.data(withJSONObject: [value]),
                  let record = try? JSONDecoder().decode([AgentLegacyRecord].self, from: raw).first else { continue }
            out[key] = record
        }
        return out
    }

    /// What a migrated record may grant. Expanded rights need fresh consent.
    func migrated(isolatedStore: Bool) -> AgentLegacyRecord {
        AgentLegacyRecord(access: access, costly: isolatedStore && access == .control && costly)
    }
}

/// Single-use review tokens. A costly command first returns a review of the
/// exact choice and a token bound to that choice and the profile; the token
/// expires after two minutes and is spent by the first attempt to use it.
struct AgentReviewLedger {
    static let lifetime: Duration = .seconds(120)
    static let capacity = 8

    private struct Review {
        let token: String
        let fingerprint: String
        let profile: UUID
        let expires: ContinuousClock.Instant
    }
    private var reviews: [Review] = []

    var count: Int { reviews.count }

    mutating func issue(fingerprint: String, profile: UUID, now: ContinuousClock.Instant = .now) -> String {
        reviews.removeAll { $0.expires <= now || $0.fingerprint == fingerprint }
        if reviews.count >= Self.capacity { reviews.removeFirst(reviews.count - Self.capacity + 1) }
        let token = "r" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20).lowercased()
        reviews.append(Review(token: token, fingerprint: fingerprint, profile: profile, expires: now + Self.lifetime))
        return token
    }

    /// Spends the token whatever the outcome, so a wrong guess cannot be retried.
    mutating func redeem(_ token: String, fingerprint: String, profile: UUID?,
                         now: ContinuousClock.Instant = .now) throws {
        let again = "Review the choice again without confirm."
        guard let index = reviews.firstIndex(where: { $0.token == token }) else {
            throw AgentError(code: .stale, message: "That confirm token is unknown, used or expired. " + again)
        }
        let review = reviews.remove(at: index)
        guard review.expires > now else {
            throw AgentError(code: .stale, message: "The review expired after two minutes. " + again)
        }
        guard review.profile == profile else {
            throw AgentError(code: .denied, message: "The review belongs to another profile.")
        }
        guard review.fingerprint == fingerprint else {
            throw AgentError(code: .invalidArgument, message: "The confirm token belongs to a different choice. " + again)
        }
    }

    mutating func removeAll() { reviews.removeAll() }
}

/// Listed choices addressed by short tokens such as `s3.7`, so no link, hash
/// or file name ever crosses IPC. Each listing belongs to one profile and lives
/// for ten minutes; at most three are kept.
struct AgentChoiceBook<Context, Row> {
    static var lifetime: Duration { .seconds(600) }
    static var capacity: Int { 3 }
    static var rowLimit: Int { 200 }

    private struct Listing {
        let number: Int
        let profile: UUID
        let created: ContinuousClock.Instant
        let context: Context
        let rows: [Row]
    }
    private var listings: [Listing] = []
    private var next = 1

    var isEmpty: Bool { listings.isEmpty }

    /// Returns the listing number; rows beyond `rowLimit` are not kept.
    mutating func store(_ rows: [Row], context: Context, profile: UUID, now: ContinuousClock.Instant = .now) -> Int {
        listings.removeAll { now - $0.created >= Self.lifetime }
        if listings.count >= Self.capacity { listings.removeFirst(listings.count - Self.capacity + 1) }
        let number = next
        next &+= 1
        listings.append(Listing(number: number, profile: profile, created: now, context: context,
                                rows: Array(rows.prefix(Self.rowLimit))))
        return number
    }

    static func token(listing: Int, index: Int) -> String { "s\(listing).\(index + 1)" }

    func lookup(_ token: String, profile: UUID?, now: ContinuousClock.Instant = .now) throws -> (context: Context, row: Row) {
        let parts = token.dropFirst().split(separator: ".")
        guard token.hasPrefix("s"), parts.count == 2, let number = Int(parts[0]), let position = Int(parts[1]),
              position >= 1 else {
            throw AgentError(code: .invalidArgument, message: "source looks like s1.3. Run sources.list first.")
        }
        guard let listing = listings.first(where: { $0.number == number }) else {
            throw AgentError(code: .stale, message: "That source list was replaced. Run sources.list again.")
        }
        guard listing.profile == profile else {
            throw AgentError(code: .stale, message: "That source list belongs to another profile.")
        }
        guard now - listing.created < Self.lifetime else {
            throw AgentError(code: .stale, message: "Sources expire after ten minutes. Run sources.list again.")
        }
        guard position <= listing.rows.count else {
            throw AgentError(code: .notFound, message: "No source \(token) in that list.")
        }
        return (listing.context, listing.rows[position - 1])
    }

    mutating func removeAll() { listings.removeAll() }
}
