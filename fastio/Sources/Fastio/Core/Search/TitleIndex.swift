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
        let start: Int
    }

    static let capacity = 20_000
    static let searchRank = 5_000
    private let lock = NSLock()
    private let file: URL?
    private var rows: [Stored] = []
    private var places: [String: Int] = [:]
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
        let stored = saved.map { row in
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
        guard !query.isEmpty else { return [] }
        struct Hit { let score, owned, rank: Int; let item: MediaItem }
        var hits: [Hit] = []
        for item in own {
            let key = TitleMatcher.fold(item.name)
            if let score = TitleMatcher.score(query, key: key, start: TitleMatcher.start(of: key)) {
                hits.append(Hit(score: score, owned: 0, rank: 0, item: item))
            }
        }
        let snapshot = lock.withLock { rows }
        for entry in snapshot where sources.contains(entry.row.source) {
            if let score = TitleMatcher.score(query, key: entry.key, start: entry.start) {
                hits.append(Hit(score: score, owned: 1, rank: entry.row.rank, item: entry.row.item))
            }
        }
        if hits.count < 3, query.key.count > 4 {
            for entry in snapshot where sources.contains(entry.row.source) && TitleMatcher.nearly(query, key: entry.key) {
                hits.append(Hit(score: 4, owned: 1, rank: entry.row.rank, item: entry.row.item))
            }
        }
        hits.sort { ($0.score, $0.owned, $0.rank, -($0.item.year ?? 0)) < ($1.score, $1.owned, $1.rank, -($1.item.year ?? 0)) }
        var placed: [String: Int] = [:], out: [MediaItem] = []
        for hit in hits {
            let id = "\(hit.item.type.rawValue):\(hit.item.id)"
            if let index = placed[id] {
                // A saved title keeps its place and takes the fuller details.
                if out[index].description == nil, hit.item.description != nil { out[index] = hit.item }
            } else if out.count < limit {
                placed[id] = out.count
                out.append(hit.item)
            }
        }
        return out
    }

    // MARK: Storage

    /// True when the index now holds something it did not.
    private func insert(_ entry: Stored) -> Bool {
        let place = "\(entry.row.source):\(entry.row.item.type.rawValue):\(entry.row.item.id)"
        if let index = places[place] {
            var row = entry.row
            let old = rows[index].row
            row.rank = min(row.rank, old.rank)
            guard row.rank != old.rank || row.item != old.item else { return false }
            rows[index] = Stored(row: row, key: entry.key, start: entry.start)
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
        guard let data = try? JSONEncoder().encode(snapshot.map(\.row)) else { return }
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
