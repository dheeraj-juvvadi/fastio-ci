import Combine
import CryptoKit
import Foundation

/// Every title Fastio has already been shown, kept so search can answer before
/// any addon does. Rows remember which addon listed them and are only returned
/// to a profile that has that addon enabled.
final class TitleIndex: @unchecked Sendable {
    static let shared = TitleIndex(file: defaultFile)

    struct Row: Codable, Sendable {
        var item: MediaItem
        /// A hash, because a configured addon's address can hold its key.
        let source: String
        /// Best place the addon listed it: lower is more prominent.
        var rank: Int
    }

    private struct Stored {
        var row: Row
        let key: [UInt8]
        // An offset into one of three short leading articles.
        let start: UInt8
        let initials: UInt32

        init(row: Row, key: [UInt8], start: Int) {
            self.row = row
            self.key = key
            self.start = UInt8(start)
            self.initials = TitleMatcher.initialMask(key)
        }
    }

    static let capacity = 20_000
    static let searchRank = 5_000
    private let lock = NSLock()
    private let file: URL?
    private var rows: [Stored] = []
    private struct Place: Hashable {
        let source: String
        let id: String
        let type: MediaType
    }
    private var places: [Place: Int] = [:]
    private var loaded = false
    private var saveTask: Task<Void, Never>?
    /// Anything taken off disk after a clear would bring cleared titles back.
    private var epoch = 0

    init(file: URL?) { self.file = file }

    private static var defaultFile: URL? {
        // A test run must never write into the person's own index.
        if NSClassFromString("XCTestCase") != nil { return nil }
        return ResponseCache.diskDirectory?.deletingLastPathComponent().appendingPathComponent("titles.json")
    }

    static func source(_ manifestURL: String) -> String {
        SHA256.hash(data: Data(manifestURL.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    var count: Int { lock.withLock { rows.count } }

    /// Reads the saved index once, off the main thread.
    func load() {
        let (go, at) = lock.withLock { () -> (Bool, Int) in
            defer { loaded = true }
            return (!loaded, epoch)
        }
        guard go, let file, let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([Row].self, from: data) else { return }
        var canonical = Set<String>()
        let stored = saved.prefix(Self.capacity).map { original in
            var row = original
            let source = canonical.insert(row.source).memberAfterInsert
            row = Row(item: row.item, source: source, rank: row.rank)
            let key = TitleMatcher.fold(row.item.name)
            return Stored(row: row, key: key, start: TitleMatcher.start(of: key))
        }
        lock.withLock {
            guard epoch == at else { return }
            for entry in stored { _ = insert(entry) }
        }
    }

    func ingest(_ items: [MediaItem], manifestURL: String, firstRank: Int) {
        guard !items.isEmpty else { return }
        let source = Self.source(manifestURL)
        let fresh = items.enumerated().compactMap { offset, item -> Stored? in
            let key = TitleMatcher.fold(item.name)
            guard key.count > 1 else { return nil }
            return Stored(row: Row(item: Self.slim(item), source: source, rank: firstRank + offset),
                          key: key, start: TitleMatcher.start(of: key))
        }
        let changed = lock.withLock { fresh.reduce(false) { insert($1) || $0 } }
        if changed { scheduleSave() }
    }

    func clear() {
        lock.withLock {
            epoch += 1
            rows = []; places = [:]
            saveTask?.cancel(); saveTask = nil
        }
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    /// Best first. `own` is the profile's library and history: always allowed,
    /// and ahead of an equally good catalog title.
    func matches(_ text: String, sources: Set<String>, own: [MediaItem] = [], limit: Int = 18) -> [MediaItem] {
        let query = TitleMatcher.Query(text)
        guard !query.isEmpty, limit > 0 else { return [] }
        // Keep indexes into a consistent snapshot. A common word can match
        // every catalog record. Sorting full MediaItems here copied posters,
        // descriptions and genres for thousands of invisible results.
        struct Hit {
            let score, rank, year, position: Int
            let owned: Bool

            func precedes(_ other: Hit) -> Bool {
                if score != other.score { return score < other.score }
                if owned != other.owned { return owned }
                if rank != other.rank { return rank < other.rank }
                return year > other.year
            }
        }
        struct Identity: Hashable { let id: String; let kind: MediaType }
        var hits: [Hit] = []
        for (position, item) in own.enumerated() {
            let key = TitleMatcher.fold(item.name)
            if let score = TitleMatcher.score(query, key: key, start: TitleMatcher.start(of: key)) {
                hits.append(Hit(score: score, rank: 0, year: item.year ?? 0, position: position, owned: true))
            }
        }
        let snapshot = lock.withLock { rows }
        let single = sources.count == 1 ? sources.first : nil
        func eligible(_ i: Int) -> Bool {
            guard snapshot[i].initials & query.mask == query.mask else { return false }
            if let single { return single == snapshot[i].row.source }
            return sources.contains(snapshot[i].row.source)
        }
        if !sources.isEmpty {
            for i in snapshot.indices where eligible(i) {
                if let score = TitleMatcher.score(query, key: snapshot[i].key, start: Int(snapshot[i].start)) {
                    hits.append(Hit(score: score, rank: snapshot[i].row.rank,
                                    year: snapshot[i].row.item.year ?? 0, position: i, owned: false))
                }
            }
            if hits.count < 3, query.key.count > 4 {
                for i in snapshot.indices where eligible(i) && TitleMatcher.nearly(query, key: snapshot[i].key) {
                    hits.append(Hit(score: 4, rank: snapshot[i].row.rank,
                                    year: snapshot[i].row.item.year ?? 0, position: i, owned: false))
                }
            }
        }
        hits.sort { $0.precedes($1) }
        var placed: [Identity: Int] = [:], out: [MediaItem] = []
        var missingDetails = 0
        for hit in hits {
            if out.count == limit && missingDetails == 0 { break }
            let item = hit.owned ? own[hit.position] : snapshot[hit.position].row.item
            if out.count == limit && item.description == nil { continue }
            let id = Identity(id: item.id, kind: item.type)
            if let index = placed[id] {
                // A saved title keeps its place and takes the fuller details.
                if out[index].description == nil, item.description != nil {
                    out[index] = item
                    missingDetails -= 1
                }
            } else if out.count < limit {
                placed[id] = out.count
                out.append(item)
                if item.description == nil { missingDetails += 1 }
            }
        }
        return out
    }

    // MARK: Storage

    /// True when the index now holds something it did not.
    private func insert(_ entry: Stored) -> Bool {
        let place = Place(source: entry.row.source, id: entry.row.item.id, type: entry.row.item.type)
        if let index = places[place] {
            var row = entry.row
            let old = rows[index].row
            row.rank = min(row.rank, old.rank)
            guard row.rank != old.rank || row.item != old.item else { return false }
            rows[index] = entry
            rows[index].row.rank = row.rank
            return true
        }
        guard rows.count < Self.capacity else { return false }
        places[place] = rows.count
        rows.append(entry)
        return true
    }

    /// What a result needs to be drawn and opened; the page loads the rest.
    private static func slim(_ item: MediaItem) -> MediaItem {
        var copy = item
        copy.videos = nil; copy.trailers = nil; copy.trailerStreams = nil
        if let text = copy.description, text.count > 240 { copy.description = String(text.prefix(240)) }
        return copy
    }

    private func scheduleSave() {
        guard file != nil else { return }
        lock.withLock {
            saveTask?.cancel()
            saveTask = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                self?.save()
            }
        }
    }

    func save() {
        load() // Never replace a saved index that was not read yet.
        guard let file else { return }
        let (snapshot, at) = lock.withLock { (rows, epoch) }
        struct DiskRows: Encodable {
            let rows: [Stored]
            func encode(to encoder: Encoder) throws {
                var container = encoder.unkeyedContainer()
                for entry in rows {
                    if Task.isCancelled { throw CancellationError() }
                    try container.encode(entry.row)
                }
            }
        }
        guard let data = try? JSONEncoder().encode(DiskRows(rows: snapshot)) else { return }
        guard lock.withLock({ epoch == at }) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

/// Fills the index from catalogs the profile already uses, slowly and only when
/// nothing is playing, so common titles are known before they are searched for.
@MainActor
final class TitleIndexWarmer {
    static let shared = TitleIndexWarmer()
    static let pagesPerDay = 40, pagesPerCatalog = 8
    private var task: Task<Void, Never>?
    private var profileObservation: AnyCancellable?
    private var connections: [String: (date: Date, job: Task<Void, Never>)] = [:]

    private var disabled: Bool { SnapshotHarness.isActive || IsolatedRun.isActive }

    func start() {
        guard !disabled, profileObservation == nil else { return }
        Task.detached(priority: .utility) { TitleIndex.shared.load() }
        profileObservation = Settings.shared.$activeProfileID.removeDuplicates()
            .receive(on: DispatchQueue.main).sink { [weak self] profile in
                self?.schedule(profile: profile)
            }
    }

    private func schedule(profile: UUID?) {
        task?.cancel()
        for (_, entry) in connections { entry.job.cancel() }
        connections.removeAll()
        guard let profile else { return }
        task = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard Settings.shared.activeProfileID == profile else { return }
            await self?.run(profile: profile)
        }
    }

    private func run(profile: UUID) async {
        let catalogs = HomeCatalogSection.sections(from: Settings.shared).filter { $0.catalog.canPaginate }
        await Self.warm(profile: profile, catalogs: catalogs, defaults: .standard,
                        currentProfile: { Settings.shared.activeProfileID }, playing: { PlayerBridge.shared.nowPlaying != nil },
                        sleep: { try await Task.sleep(for: $0) }) { section, skip in
            guard Settings.shared.addons.contains(where: { $0.id == section.addon.id && $0.enabled
                && $0.manifestURL == section.addon.manifestURL && $0.isCatalogEnabled(section.catalog) }),
                  let client = AddonClient(urlString: section.addon.manifestURL) else { return [] }
            return try await client.catalog(type: section.catalog.type, id: section.requestCatalogID,
                                            skip: skip == 0 ? nil : skip).metas
        }
    }

    static func warm(profile: UUID, catalogs: [HomeCatalogSection], defaults: UserDefaults,
                     currentProfile: () -> UUID?, playing: () -> Bool,
                     sleep: (Duration) async throws -> Void,
                     fetch: (HomeCatalogSection, Int) async throws -> [MediaItem]) async {
        let key = "fastio.titleIndex.warmed.\(profile.uuidString)"
        if let last = defaults.object(forKey: key) as? Date, Date().timeIntervalSince(last) < 86_400 { return }
        // Preserve the budget even when the app quits or a profile switches
        // half-way through a sweep. Failed and empty requests still cost one.
        let attemptsKey = key + ".attempts"
        let stored = defaults.dictionary(forKey: attemptsKey)
        let since = stored?["since"] as? Date ?? .distantPast
        let window = Date().timeIntervalSince(since) < 86_400 ? since : Date()
        var attempts = window == since ? (stored?["count"] as? Int ?? 0) : 0
        for section in catalogs {
            var skip = 0, duplicates = 0
            var seen = Set<String>()
            for _ in 0..<Self.pagesPerCatalog {
                guard attempts < Self.pagesPerDay, currentProfile() == profile, !Task.isCancelled else { return }
                while playing() {
                    do { try await sleep(.seconds(30)) } catch { return }
                    guard currentProfile() == profile, !Task.isCancelled else { return }
                }
                attempts += 1
                defaults.set(["since": window, "count": attempts], forKey: attemptsKey)
                guard let page = try? await fetch(section, skip), !page.isEmpty else { break }
                guard currentProfile() == profile, !Task.isCancelled else { return }
                let before = seen.count
                for item in page { seen.insert("\(item.type.rawValue):\(item.id)") }
                duplicates = seen.count == before ? duplicates + 1 : 0
                guard duplicates < 3 else { break }
                skip += page.count
                do { try await sleep(.milliseconds(900)) } catch { return }
            }
        }
        if currentProfile() == profile && !Task.isCancelled { defaults.set(Date(), forKey: key) }
    }

    /// Opens the addons' connections while the query is still being typed.
    func warmConnections(_ addons: [InstalledAddon]) {
        guard !disabled else { return }
        let now = Date()
        connections = connections.filter { now.timeIntervalSince($0.value.date) < 45 }
        let profile = Settings.shared.activeProfileID
        for addon in addons where addon.enabled && (addon.manifest?.catalogs ?? []).contains(where: \.canSearch) {
            guard let client = AddonClient(urlString: addon.manifestURL), let host = client.manifestURL.host,
                  connections[host] == nil else { continue }
            let job = Task(priority: .userInitiated) {
                guard !Task.isCancelled, Settings.shared.activeProfileID == profile else { return }
                // Only the connection matters, so the answer never counts
                // against the addon.
                _ = try? await HTTP.shared.data(for: HTTP.request(url: client.manifestURL, method: "HEAD", timeout: 5))
            }
            connections[host] = (now, job)
        }
    }
}
