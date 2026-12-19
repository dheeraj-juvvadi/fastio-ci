import CSQLite
import Foundation

public actor RecsStore {
    private let database: Database

    public init(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        database = try Database(url.path)
    }

    init() throws { database = try Database(":memory:") }

    public func record(_ events: [Event]) throws {
        guard events.allSatisfy({
            ($0.title.tmdb > 0 || $0.title.tmdb == 0 && $0.signal == .sessionOpened)
            && !$0.profile.isEmpty && !$0.key.isEmpty && $0.value.isFinite
            && ($0.signal != .rating || (0.5...5).contains($0.value))
            && ($0.propensity.map { $0.isFinite && $0 > 0 && $0 <= 1 } ?? true)
            && ($0.timezoneOffsetMinutes.map { (-840...840).contains($0) } ?? true)
        }) else { throw RecsError.input("Invalid event") }
        try database.save(events.map { ("events", $0.profile, $0.key, $0) })
    }

    public func recordSessionOpened(profile: String, session: String, at date: Date = .now) throws {
        guard !session.isEmpty else { throw RecsError.input("A browse session needs an identifier") }
        var event = Event(key: "browse-session:" + session, profile: profile, title: TitleID(.movie, 0),
                          date: date, source: .app, signal: .sessionOpened)
        event.session = session
        try record([event])
    }

    public func save(titles: [Title], communities: [Community] = [], trends: [Trend] = []) throws {
        try database.transaction {
            var existing = [TitleID: Title]()
            for title in titles {
                let old: Title? = if let pending = existing[title.id] { pending } else {
                    try database.get("titles", "", title.id.description)
                }
                existing[title.id] = old.map { title.combining($0) } ?? title
            }
            try database.write(existing.values.map { ("titles", "", $0.id.description, $0) })
            try database.write(communities.map { group in
                let stamp = group.observed?.formatted(.iso8601.year().month().day()) ?? ""
                return ("communities", group.profile ?? "", group.id + stamp, group)
            })
            try database.write(trends.map {
                ("trends", $0.profile ?? "", "\($0.date.timeIntervalSince1970):\($0.source):\($0.title)", $0)
            })
        }
    }

    public func titles() throws -> [Title] { try database.load("titles", profile: "") }

    public func titles(ids: Set<TitleID>) throws -> [TitleID: Title] {
        var titles: [TitleID: Title] = [:]
        for id in ids {
            titles[id] = try database.get("titles", "", id.description)
        }
        return titles
    }
    func titlesWithoutEmbeddings(after: String, limit: Int) throws -> [Title] {
        try database.titlesWithoutEmbeddings(after: after, limit: limit)
    }
    func detailCandidates(languages: [String], perLanguage: Int) throws -> [Title] {
        try languages.flatMap { try database.detailCandidates(language: $0, limit: perLanguage) }
    }
    func pendingCollections(limit: Int) throws -> [Int] { try database.pendingCollections(limit: limit) }
    public func profiles() throws -> [String] { try database.profiles() }

    public func recordPage(_ page: Page, profile: String, week: String, day: String? = nil) throws {
        // Episode eligibility changes as soon as playback starts. Never pin a
        // profile's episode or its local artwork reference for the whole week.
        let weekly = page.campaignSpotlights.filter { $0.template != "new-episode" }
        let saved: [Page.Spotlight]? = try database.get("spotlights", profile, week)
        if let saved {
            let templates = Set(saved.map(\.template))
            let additions = weekly.filter { !templates.contains($0.template) }
            if !additions.isEmpty { try database.save([("spotlights", profile, week, saved + additions)]) }
        } else {
            try database.save([("spotlights", profile, week, weekly)])
        }
        if let day, let hero = page.hero { try database.save([("hero", profile, day, hero)]) }
    }

    public func hero(profile: String, day: String) throws -> TitleID? {
        try database.get("hero", profile, day)
    }

    public func spotlights(profile: String, week: String) throws -> [Page.Spotlight]? {
        try database.get("spotlights", profile, week)
    }

    public func snapshot(profile: String) throws -> Snapshot {
        try snapshot(profile: profile, loadArtwork: true)
    }

    private func snapshot(profile: String, loadArtwork: Bool) throws -> Snapshot {
        try Snapshot(
            titles: database.catalog(loadArtwork: loadArtwork),
            events: database.load("events", profile: profile),
            communities: database.load("communities", profile: profile, includeShared: true),
            trends: database.load("trends", profile: profile, includeShared: true),
            controls: database.get("controls", profile, "current") ?? TasteControls(),
            music: database.get("music", profile, "current") ?? []
        )
    }

    package func metricV2Snapshot(profile: String, includeTimePool: Bool = true) throws -> Snapshot {
        var snapshot = try snapshot(profile: profile, loadArtwork: false)
        if includeTimePool {
            let observed = snapshot.events.map(\.title) + snapshot.trends.map(\.title)
            snapshot.historicalCandidateIDs = try database.rankingCandidateIDs().union(observed)
        }
        return snapshot
    }

    /// A private Stats page needs the viewer's observations and edits. Leave
    /// recommendations, other profiles' activity and music out of this read.
    public func tasteSnapshot(profile: String) throws -> Snapshot {
        let events: [Event] = try database.load("events", profile: profile)
        return try Snapshot(titles: titles(ids: Set(events.map(\.title))), events: events,
                            controls: database.get("controls", profile, "current") ?? TasteControls())
    }

    public func rankingSnapshot(profile: String, historicalCandidates: Bool = false) throws -> Snapshot {
        let events: [Event] = try database.load("events", profile: profile)
        let communities: [Community] = try database.load("communities", profile: profile, includeShared: true)
        let trends: [Trend] = try database.load("trends", profile: profile, includeShared: true)
        var titles = try database.rankableCatalog(historical: historicalCandidates)
        // Keep all observed titles for training, even if the bounded catalog omitted their language.
        let observed = Set(events.map(\.title) + trends.map(\.title))
        for id in observed where titles[id] == nil {
            titles[id] = try database.get("titles", "", id.description)
        }
        return try Snapshot(titles: titles, events: events, communities: communities, trends: trends,
            controls: database.get("controls", profile, "current") ?? TasteControls(),
            music: database.get("music", profile, "current") ?? [])
    }

    func recommendationSnapshot(profile: String, now: Date) throws -> Snapshot {
        var snapshot = try rankingSnapshot(profile: profile)
        let market = try database.editorialMarket(now: now)
        snapshot.editorialMarket = market
        let watchedLanguages = Set(snapshot.events.compactMap { event in
            guard event.date <= now, [.rating, .finish, .rewatch].contains(event.signal) else { return nil as String? }
            return snapshot.titles[event.title]?.language
        })
        let cutoffs = market.gemCutoff.filter { watchedLanguages.isEmpty || watchedLanguages.contains($0.key) }
        let gems = try database.underseenCatalogue(cutoffs: cutoffs, now: now)
        snapshot.titles.merge(gems, uniquingKeysWith: { current, _ in current })
        return snapshot
    }

    public func updateTaste(profile: String, person: Int, action: TasteControls.Action) throws {
        var controls: TasteControls = try database.get("controls", profile, "current") ?? TasteControls()
        controls.set(person: person, action)
        try database.save([("controls", profile, "current", controls)])
    }

    public func updateTaste(profile: String, group: String, action: TasteControls.Action) throws {
        var controls: TasteControls = try database.get("controls", profile, "current") ?? TasteControls()
        controls.set(group: group, action)
        try database.save([("controls", profile, "current", controls)])
    }

    public func save(music: [MusicSignal], profile: String) throws {
        try database.save([("music", profile, "current", music)])
    }

    /// A saved, empty import is distinct from a profile that has never opted in.
    public func musicSignalCount(profile: String) throws -> Int? {
        let signals: [MusicSignal]? = try database.get("music", profile, "current")
        return signals?.count
    }

    public func forgetMusic(profile: String) throws {
        try database.removeMusic(profile)
    }

    func twins(profile: String, month: String) throws -> [TasteTwin]? {
        try database.get("twins", profile, month)
    }

    func save(twins: [TasteTwin], profile: String, month: String) throws {
        try database.save([("twins", profile, month, twins)])
    }

    func enrichmentSnapshot(profile: String, titleLimit: Int) throws -> Snapshot {
        let events: [Event] = try database.load("events", profile: profile)
        var titles = Dictionary(uniqueKeysWithValues: try database.enrichmentTitles(limit: titleLimit).map { ($0.id, $0) })
        for id in Set(events.map(\.title)).sorted() where titles[id] == nil {
            titles[id] = try database.get("titles", "", id.description)
        }
        return try Snapshot(titles: titles, events: events,
                            communities: database.load("communities", profile: profile, includeShared: true),
                            trends: database.load("trends", profile: profile, includeShared: true))
    }

    func catalogCounts() throws -> (titles: Int, detailed: Int) { try database.catalogCounts() }

    public func configuration(profile: String) throws -> Tuning? { try database.get("tuning", profile, "current") }

    public func saveRollingSelection(_ tuning: Tuning, asOf: Date, profile: String) throws {
        try save(configuration: tuning, profile: profile)
        try database.save([("rollingSelection", profile, "current", RollingSelection(asOf: asOf, tuning: tuning))])
    }

    public func rollingSelection(profile: String) throws -> RollingSelection? {
        try database.get("rollingSelection", profile, "current")
    }

    public func heldOutReceipt(profile: String, asOf: Date) throws -> SatisfactionFold? {
        try database.get("heldOutReceipt", profile, String(asOf.timeIntervalSinceReferenceDate))
    }

    public func saveHeldOutReceipt(_ result: SatisfactionFold, profile: String, asOf: Date) throws {
        try database.save([("heldOutReceipt", profile, String(asOf.timeIntervalSinceReferenceDate), result)])
    }

    public func saveMetricV2Selection(_ tuning: Tuning, asOf: Date, profile: String) throws {
        try database.transaction {
            try database.write([("metricV2Selection", profile, "current", RollingSelection(asOf: asOf, tuning: tuning))])
            try database.write([("tuning", profile, "current", tuning)])
        }
    }

    public func metricV2Selection(profile: String) throws -> RollingSelection? {
        try database.get("metricV2Selection", profile, "current")
    }

    public func metricV2HeldOutReceipt(profile: String, asOf: Date) throws -> SatisfactionFold? {
        try database.get("metricV2HeldOutReceipt", profile, String(asOf.timeIntervalSinceReferenceDate))
    }

    public func saveMetricV2HeldOutReceipt(_ result: SatisfactionFold, profile: String, asOf: Date) throws {
        try database.save([("metricV2HeldOutReceipt", profile, String(asOf.timeIntervalSinceReferenceDate), result)])
    }

    public func metricV2HeldOutReceipt(profile: String, asOf: Date, revision: Int) throws -> SatisfactionFold? {
        try database.get("metricV2HeldOutReceipt", profile, "\(asOf.timeIntervalSinceReferenceDate):v\(revision)")
    }

    public func saveMetricV2HeldOutReceipt(_ result: SatisfactionFold, profile: String, asOf: Date, revision: Int) throws {
        let id = "\(asOf.timeIntervalSinceReferenceDate):v\(revision)"
        try database.save([("metricV2HeldOutReceipt", profile, id, result)])
    }

    public func lastTunedWeek(profile: String) throws -> String? {
        try database.get("tuningWeek", profile, "current")
    }

    public func save(configuration: Tuning, profile: String, week: String? = nil) throws {
        try database.save([("tuning", profile, "current", configuration)])
        if let week { try database.save([("tuningWeek", profile, "current", week)]) }
    }
}

public struct RollingSelection: Codable, Sendable {
    public let asOf: Date
    public let tuning: Tuning
}

public struct Snapshot: Sendable {
    public var titles: [TitleID: Title]
    public var events: [Event]
    public var communities: [Community]
    public var trends: [Trend]
    public var controls: TasteControls
    public var music: [MusicSignal]
    var historical = false
    var editorialMarket: EditorialMarket?
    var historicalCandidateIDs: Set<TitleID>?

    var timeReplay: Self {
        guard let historicalCandidateIDs else { return self }
        var copy = self
        copy.titles = titles.filter { historicalCandidateIDs.contains($0.key) }
        return copy
    }

    public init(titles: [TitleID: Title], events: [Event], communities: [Community] = [], trends: [Trend] = [], controls: TasteControls = TasteControls(), music: [MusicSignal] = []) {
        self.titles = titles
        self.events = events
        self.communities = communities
        self.trends = trends
        self.controls = controls
        self.music = music
    }
}

private final class Database {
    private let handle: OpaquePointer
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(_ path: String) throws {
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let pointer else {
            sqlite3_close(pointer)
            throw RecsError.store("Could not open SQLite store")
        }
        handle = pointer
        do {
            sqlite3_busy_timeout(handle, 5_000)
            try execute("PRAGMA journal_mode = WAL")
            try execute("PRAGMA cache_size = -1024")
            try execute("""
                CREATE TABLE IF NOT EXISTS records (
                    kind TEXT NOT NULL, profile TEXT NOT NULL, id TEXT NOT NULL, payload BLOB NOT NULL,
                    PRIMARY KEY(kind, profile, id)
                ) WITHOUT ROWID
                """)
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    deinit { sqlite3_close(handle) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func failure() -> Error { RecsError.store(String(cString: sqlite3_errmsg(handle))) }

    private func prepared<T>(_ sql: String, _ run: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        return try run(statement)
    }

    private func bind(_ strings: [String], to statement: OpaquePointer) throws {
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in strings.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, copy) == SQLITE_OK else { throw failure() }
        }
    }

    func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func save<T: Encodable>(_ rows: [(String, String, String, T)]) throws {
        guard !rows.isEmpty else { return }
        try transaction { try write(rows) }
    }

    func write<T: Encodable>(_ rows: [(String, String, String, T)]) throws {
        guard !rows.isEmpty else { return }
        try prepared("INSERT OR REPLACE INTO records VALUES (?, ?, ?, ?)") { statement in
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (kind, profile, id, value) in rows {
                try bind([kind, profile, id], to: statement)
                let data = try encoder.encode(value)
                let status = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, 4, $0.baseAddress, Int32($0.count), copy)
                }
                guard status == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
                sqlite3_reset(statement)
            }
        }
    }

    private func forEachValue<T: Decodable>(_ type: T.Type, _ sql: String, bindings: [String], visit: (T) -> Void) throws {
        try prepared(sql) { statement in
            try bind(bindings, to: statement)
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return
                case SQLITE_ROW:
                    guard let bytes = sqlite3_column_blob(statement, 0) else { throw failure() }
                    try autoreleasepool {
                        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                        visit(try decoder.decode(type, from: data))
                    }
                default: throw failure()
                }
            }
        }
    }

    private func values<T: Decodable>(_ sql: String, bindings: [String]) throws -> [T] {
        var result = [T]()
        try forEachValue(T.self, sql, bindings: bindings) { result.append($0) }
        return result
    }

    func catalog(loadArtwork: Bool = true) throws -> [TitleID: Title] {
        var result = [TitleID: Title]()
        try forEachValue(Title.self, "SELECT payload FROM records WHERE kind = 'titles' AND profile = '' ORDER BY id",
                         bindings: []) { stored in
            var title = stored
            if !loadArtwork {
                title.poster = nil
                title.backdrop = nil
                title.logo = nil
                title.lastAiredEpisode = nil
            }
            result[title.id] = title
        }
        return result
    }

    func editorialMarket(now: Date) throws -> EditorialMarket {
        let sql = """
            SELECT id, json_extract(payload, '$.language'),
                json_extract(payload, '$.popularity'), json_extract(payload, '$.votes')
            FROM records
            WHERE kind = 'titles' AND profile = '' AND json_type(payload, '$.release') IN ('real','integer')
                AND json_extract(payload, '$.release') <= ?
            """
        return try prepared(sql) { statement in
            guard sqlite3_bind_double(statement, 1, now.timeIntervalSinceReferenceDate) == SQLITE_OK else { throw failure() }
            var entries = [EditorialMarket.Entry]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return EditorialMarket(entries)
                case SQLITE_ROW:
                    guard let raw = sqlite3_column_text(statement, 0),
                          let rawLanguage = sqlite3_column_text(statement, 1) else { continue }
                    guard let id = Self.titleID(String(cString: raw)) else { continue }
                    entries.append(EditorialMarket.Entry(id: id, language: String(cString: rawLanguage),
                        popularity: sqlite3_column_double(statement, 2), votes: sqlite3_column_double(statement, 3)))
                default: throw failure()
                }
            }
        }
    }

    func underseenCatalogue(cutoffs: [String: Double], now: Date) throws -> [TitleID: Title] {
        guard !cutoffs.isEmpty else { return [:] }
        let limits = String(decoding: try encoder.encode(cutoffs), as: UTF8.self)
        let query = """
            WITH rarity AS (
                SELECT records.id, row_number() OVER (
                    PARTITION BY language.key
                    ORDER BY
                        (json_extract(payload, '$.votes') * json_extract(payload, '$.vote') + 292.5) /
                        (json_extract(payload, '$.votes') + 45) DESC,
                        records.id
                ) AS position
                FROM records
                JOIN json_each(?) AS language ON language.key = json_extract(payload, '$.language')
                WHERE kind = 'titles' AND profile = ''
                    AND json_type(payload, '$.release') IN ('real','integer')
                    AND json_extract(payload, '$.release') <= CAST(? AS REAL)
                    AND json_extract(payload, '$.popularity') > 0
                    AND json_extract(payload, '$.popularity') <= language.value
                    AND json_extract(payload, '$.votes') >= 5
            ), chosen AS (
                SELECT id FROM rarity WHERE position <= 30 ORDER BY position, id LIMIT 240
            )
            SELECT payload FROM chosen JOIN records USING (id) WHERE kind = 'titles' AND profile = ''
            """
        var result = [TitleID: Title]()
        try forEachValue(Title.self, query, bindings: [limits, String(now.timeIntervalSinceReferenceDate)]) {
            result[$0.id] = $0
        }
        return result
    }

    private func rankingCandidates(historical: Bool) -> String {
        let preference = historical
            ? "length(json_extract(payload, '$.overview')) > 100 DESC"
            : "min(125, json_extract(payload, '$.votes')) * (json_extract(payload, '$.vote') - 5.5) DESC"
        return """
            WITH ranked AS (
                SELECT id, row_number() OVER (
                    PARTITION BY json_extract(payload, '$.language')
                    ORDER BY json_extract(payload, '$.detailed') DESC,
                             coalesce(json_extract(payload, '$.craftRetrieved'), 0) DESC,
                             \(preference),
                             id
                ) AS position
                FROM records WHERE kind = 'titles' AND profile = '' AND json_extract(payload, '$.language') != ''
            ), chosen AS (
                SELECT id FROM ranked WHERE position <= 530 ORDER BY position, id LIMIT 3300
            )
            """
    }

    func rankableCatalog(historical: Bool) throws -> [TitleID: Title] {
        var result = [TitleID: Title]()
        let query = rankingCandidates(historical: historical) +
            " SELECT payload FROM chosen JOIN records USING (id) WHERE kind = 'titles' AND profile = ''"
        try forEachValue(Title.self, query, bindings: []) { result[$0.id] = $0 }
        return result
    }

    func rankingCandidateIDs() throws -> Set<TitleID> {
        try prepared(rankingCandidates(historical: true) + " SELECT id FROM chosen") { statement in
            var result = Set<TitleID>()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    if let raw = sqlite3_column_text(statement, 0), let id = Self.titleID(String(cString: raw)) {
                        result.insert(id)
                    }
                default: throw failure()
                }
            }
        }
    }

    private static func titleID(_ raw: String) -> TitleID? {
        let parts = raw.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let kind = TitleID.Kind(rawValue: String(parts[0])),
              let id = Int(parts[1]) else { return nil }
        return TitleID(kind, id)
    }

    func load<T: Decodable>(_ kind: String, profile: String, includeShared: Bool = false) throws -> [T] {
        let query = includeShared
            ? "SELECT payload FROM records WHERE kind = ? AND profile IN (?, '') ORDER BY profile,id"
            : "SELECT payload FROM records WHERE kind = ? AND profile = ? ORDER BY id"
        return try values(query, bindings: [kind, profile])
    }

    func get<T: Decodable>(_ kind: String, _ profile: String, _ id: String) throws -> T? {
        let rows: [T] = try values("SELECT payload FROM records WHERE kind = ? AND profile = ? AND id = ?",
                                   bindings: [kind, profile, id])
        return rows.first
    }

    func removeMusic(_ profile: String) throws {
        try prepared("DELETE FROM records WHERE kind = 'music' AND profile = ? AND id = 'current'") { statement in
            try bind([profile], to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
        }
    }

    func enrichmentTitles(limit: Int) throws -> [Title] {
        try values("""
            SELECT payload FROM records WHERE kind = 'titles' AND profile = ''
            ORDER BY json_extract(payload, '$.detailed') DESC,
                     json_extract(payload, '$.popularity') DESC, id
            LIMIT CAST(? AS INTEGER)
            """, bindings: [String(limit)])
    }

    func catalogCounts() throws -> (Int, Int) {
        try prepared("""
            SELECT count(*), coalesce(sum(json_extract(payload, '$.detailed')), 0)
            FROM records WHERE kind = 'titles' AND profile = ''
            """) { statement in
                guard sqlite3_step(statement) == SQLITE_ROW else { throw failure() }
                return (Int(sqlite3_column_int64(statement, 0)), Int(sqlite3_column_int64(statement, 1)))
            }
    }

    func titlesWithoutEmbeddings(after: String, limit: Int) throws -> [Title] {
        try values("""
            SELECT payload FROM records
            WHERE kind = 'titles' AND profile = '' AND id > ?
                AND coalesce(json_extract(payload, '$.embeddingVersion'), 0) != CAST(? AS INTEGER)
                AND (length(json_extract(payload, '$.overview')) > 0 OR json_array_length(payload, '$.keywords') > 0)
            ORDER BY id LIMIT CAST(? AS INTEGER)
            """, bindings: [after, String(CompactEmbedding.version), String(limit)])
    }

    func detailCandidates(language: String, limit: Int) throws -> [Title] {
        try values("""
            SELECT payload FROM records
            WHERE kind = 'titles' AND profile = '' AND json_extract(payload, '$.language') = ?
              AND json_extract(payload, '$.detailed') = 0
            ORDER BY coalesce(json_extract(payload, '$.craftRetrieved'), 0) DESC,
                     min(100, json_extract(payload, '$.votes')) * (json_extract(payload, '$.vote') - 5) DESC, id
            LIMIT CAST(? AS INTEGER)
            """, bindings: [language, String(limit)])
    }

    func pendingCollections(limit: Int) throws -> [Int] {
        try prepared("""
            SELECT DISTINCT json_extract(payload, '$.franchise') AS collection FROM records
            WHERE kind = 'titles' AND profile = '' AND json_type(payload, '$.franchise') = 'integer'
              AND json_extract(payload, '$.detailed') = 1 AND json_type(payload, '$.collectionPosition') IS NULL
            ORDER BY collection LIMIT CAST(? AS INTEGER)
            """) { statement in
            try bind([String(limit)], to: statement)
            var result = [Int]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return result
                case SQLITE_ROW: result.append(Int(sqlite3_column_int64(statement, 0)))
                default: throw failure()
                }
            }
        }
    }

    func profiles() throws -> [String] {
        try prepared("SELECT DISTINCT profile FROM records WHERE kind = 'events' ORDER BY profile") { statement in
            var result = [String]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    guard let bytes = sqlite3_column_text(statement, 0) else { throw failure() }
                    result.append(String(cString: bytes))
                default: throw failure()
                }
            }
        }
    }
}
