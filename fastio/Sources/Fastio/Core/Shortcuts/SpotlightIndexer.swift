import Combine
import CoreSpotlight
import Dispatch
import Foundation
import UniformTypeIdentifiers

// MARK: - Spotlight indexing
//
// Library and Continue Watching titles go into a named CoreSpotlight index.
// The index is updated incrementally:
// - a fingerprint per title (the fields we index) is kept on disk;
// - only changed titles are re-indexed, and removed titles are deleted by
//   identifier;
// - an unchanged pass makes zero CoreSpotlight calls.
// Work only happens on data change events, debounced and coalesced. There are
// no timers and no polling, so an idle app does nothing. Thumbnails are never
// fetched; Spotlight shows the app icon.

struct SpotlightRecord: Equatable, Sendable {
    let identifier: String
    let title: String
    let detail: String
    let keywords: [String]

    /// Everything that reaches the index; a change here means re-index.
    var fingerprint: String { ([title, detail] + keywords).joined(separator: "\u{1F}") }
}

struct SpotlightPlan: Equatable, Sendable {
    var upserts: [SpotlightRecord] = []
    var deletes: [String] = []
    var isEmpty: Bool { upserts.isEmpty && deletes.isEmpty }
}

/// Copy-on-write values only. Never hand a live ObservableObject to the worker.
struct SpotlightSnapshot: Sendable {
    let profile: UUID
    let account: String?
    let history: [WatchHistoryEntry]
    let preferences: HomePreferences
    let library: [LibraryItem]
    let libraryRevision: UInt64
}

enum SpotlightCatalog {
    /// Spotlight is a launcher, not a database: cap it.
    static let limit = 500

    static func records(continueRows: [WatchHistoryEntry], library: [LibraryItem]) -> [SpotlightRecord] {
        var seen = Set<String>()
        var out: [SpotlightRecord] = []
        for row in continueRows.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            guard row.mediaType != MediaType.channel.rawValue else { continue }
            let type: MediaType = row.mediaType == MediaType.movie.rawValue ? .movie : .series
            guard let ref = TitleRef(type: type, id: row.itemID) else { continue }
            let id = ShortcutCommand.spotlightIdentifier(ref)
            guard seen.insert(id).inserted else { continue }
            let detail = row.isEpisode
                ? "Continue watching · Season \(row.season ?? 0), episode \(row.episode ?? 0)"
                : "Continue watching · Movie"
            out.append(SpotlightRecord(identifier: id, title: row.title, detail: detail,
                                       keywords: [type == .movie ? "movie" : "series", "continue watching"]))
            if out.count == limit { return out }
        }
        for item in library.sorted(by: { $0.savedAt > $1.savedAt }) {
            guard let type = MediaType(rawValue: item.type), let ref = TitleRef(type: type, id: item.id) else { continue }
            let id = ShortcutCommand.spotlightIdentifier(ref)
            guard seen.insert(id).inserted else { continue }
            let kind = type == .movie ? "Movie" : "Series"
            let detail = [kind, item.releaseInfo, "Library"].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
            out.append(SpotlightRecord(identifier: id, title: item.name, detail: detail,
                                       keywords: [kind.lowercased(), "library"] + item.genres.prefix(3).map { $0.lowercased() }))
            if out.count == limit { break }
        }
        return out
    }

    static func plan(previous: [String: String], next: [SpotlightRecord]) -> SpotlightPlan {
        var plan = SpotlightPlan()
        var live = Set<String>()
        for record in next {
            live.insert(record.identifier)
            if previous[record.identifier] != record.fingerprint { plan.upserts.append(record) }
        }
        plan.deletes = previous.keys.filter { !live.contains($0) }.sorted()
        return plan
    }
}

/// The CoreSpotlight surface, injectable for tests.
protocol SpotlightIndexing: Sendable {
    func index(_ records: [SpotlightRecord], domain: String) async throws
    func delete(_ identifiers: [String]) async throws
    func deleteAll() async throws
}

struct CoreSpotlightIndex: SpotlightIndexing {
    /// Not stored: CSSearchableIndex isn't Sendable, and a named handle is cheap
    /// to create. Calls are already serialized by SpotlightIndexStore.
    private var index: CSSearchableIndex { CSSearchableIndex(name: "fastio") }

    func index(_ records: [SpotlightRecord], domain: String) async throws {
        let items = records.map { record -> CSSearchableItem in
            let attributes = CSSearchableItemAttributeSet(contentType: .content)
            attributes.title = record.title
            attributes.displayName = record.title
            attributes.contentDescription = record.detail
            attributes.keywords = record.keywords
            let item = CSSearchableItem(uniqueIdentifier: record.identifier, domainIdentifier: domain, attributeSet: attributes)
            item.expirationDate = .distantFuture
            return item
        }
        try await index.indexSearchableItems(items)
    }

    func delete(_ identifiers: [String]) async throws {
        try await index.deleteSearchableItems(withIdentifiers: identifiers)
    }

    func deleteAll() async throws { try await index.deleteAllSearchableItems() }
}

/// Serializes index writes and owns the fingerprint state. All of it runs off
/// the main actor.
actor SpotlightIndexStore {
    private let backend: SpotlightIndexing
    private let stateURL: URL?
    private var fingerprints: [String: String] = [:]
    private var domain: String?
    private var account: String?
    private var needsDeletion = false
    private(set) var hasLoadedState = false
    private(set) var callCount = 0
    private(set) var projectionCount = 0

    // Keep only the projected rows and index fields, never the source arrays.
    // A playback tick that changes only position can reuse the previous plan.
    private struct Projection {
        let history: [String]
        let queue: ContinueWatchingProjection
        let libraryRevision: UInt64
        let records: [SpotlightRecord]
    }
    private var projection: Projection?

    init(backend: SpotlightIndexing, stateURL: URL?) {
        self.backend = backend
        self.stateURL = stateURL
    }

    private struct State: Codable {
        var domain: String?
        var account: String?
        var fingerprints: [String: String]
    }

    private func loadIfNeeded() {
        guard !hasLoadedState else { return }
        hasLoadedState = true
        guard let stateURL else { return }
        let saved: State?
        do { saved = try JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL)) }
        catch {
            // A damaged cache cannot identify stale searchable items by ID.
            needsDeletion = !ProfileLibraryStorage.isMissing(error)
            return
        }
        fingerprints = saved?.fingerprints ?? [:]
        domain = saved?.domain
        account = saved?.account
    }

    func index(_ snapshot: SpotlightSnapshot) async {
        guard !Task.isCancelled else { return }
        let next = snapshot.profile.uuidString
        let now = Date()
        let signature = SpotlightIndexer.historySignature(snapshot.history)
        if let projection, domain == next, account == snapshot.account,
           projection.libraryRevision == snapshot.libraryRevision, projection.history == signature,
           projection.queue.applies(to: snapshot.preferences, at: now) {
            // Retry failed IPC if needed, without sorting the library again.
            await apply(projection.records, domain: next, account: snapshot.account)
            return
        }
        // Reuse Home's exact Next Up, dismissal and completion rules without
        // reading shared state, attaching observers or writing history.
        let history = WatchHistory(startsTracking: false)
        history.replaceEntries(snapshot.history)
        let queue = history.projectContinueWatching(preferences: snapshot.preferences, now: now)
        guard !Task.isCancelled else { return }
        let records = SpotlightCatalog.records(continueRows: queue.rows, library: snapshot.library)
        guard !Task.isCancelled else { return }
        projectionCount += 1
        await apply(records, domain: next, account: snapshot.account)
        if !Task.isCancelled, domain == next, account == snapshot.account {
            projection = Projection(history: signature, queue: queue, libraryRevision: snapshot.libraryRevision, records: records)
        }
    }

    /// Applies the minimal plan. `domain` is the profile; a different profile
    /// wipes the index first so one profile's titles never surface for another.
    @discardableResult
    func apply(_ records: [SpotlightRecord], domain next: String, account nextAccount: String? = nil) async -> SpotlightPlan {
        loadIfNeeded()
        if needsDeletion || domain != next || account != nextAccount {
            guard await removePreviousDomain() else { return SpotlightPlan() }
            domain = next
            account = nextAccount
        }
        let plan = SpotlightCatalog.plan(previous: fingerprints, next: records)
        guard !plan.isEmpty else { return plan }
        if !plan.deletes.isEmpty {
            callCount += 1
            if (try? await backend.delete(plan.deletes)) != nil {
                for id in plan.deletes { fingerprints[id] = nil }
            }
        }
        if !plan.upserts.isEmpty {
            callCount += 1
            if (try? await backend.index(plan.upserts, domain: next)) != nil {
                for record in plan.upserts { fingerprints[record.identifier] = record.fingerprint }
            }
        }
        persist()
        return plan
    }

    func clear(force: Bool = false) async {
        loadIfNeeded()
        if force { needsDeletion = true }
        _ = await removePreviousDomain()
    }

    private func removePreviousDomain() async -> Bool {
        guard needsDeletion || domain != nil || !fingerprints.isEmpty else { return true }
        projection = nil
        callCount += 1
        needsDeletion = true
        do { try await backend.deleteAll() }
        catch { return false }
        needsDeletion = false
        fingerprints = [:]
        domain = nil
        account = nil
        persist()
        return true
    }

    private func persist() {
        guard let stateURL else { return }
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(State(domain: domain, account: account, fingerprints: fingerprints)) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }
}

@MainActor
final class SpotlightIndexer {
    static let shared = SpotlightIndexer()

    static let debounce: DispatchQueue.SchedulerTimeType.Stride = .seconds(2)

    private var store: SpotlightIndexStore?
    private var subscriptions = Set<AnyCancellable>()
    private let revisions = PassthroughSubject<UInt64, Never>()
    private var revision: UInt64 = 0
    private var libraryRevision: UInt64 = 0
    private var submitted: UInt64?
    private var running: Task<Void, Never>?
    private var indexing: Task<Void, Never>?

    init(store: SpotlightIndexStore? = nil) { self.store = store }

    /// Starts observing. Safe to call repeatedly; a no-op without an app bundle
    /// (bare `swift run`, tests) because CoreSpotlight needs one.
    func start(backend: SpotlightIndexing? = nil, stateURL: URL? = SpotlightIndexer.defaultStateURL) {
        guard store == nil else { return }
        guard backend != nil || (Bundle.main.bundleIdentifier != nil && CSSearchableIndex.isIndexingAvailable()) else { return }
        store = SpotlightIndexStore(backend: backend ?? CoreSpotlightIndex(), stateURL: stateURL)
        revisions.debounce(for: Self.debounce, scheduler: DispatchQueue.main)
            .sink { [weak self] revision in
                guard let self else { return }
                self.submit(revision, snapshot: self.currentSnapshot)
            }
            .store(in: &subscriptions)

        // Discard the published arrays immediately. Holding them in CombineLatest
        // would force a full copy on the next progress tick or library edit.
        Publishers.Merge3(
            WatchHistory.shared.$entries.map { _ in false },
            LibraryStore.shared.$items.map { _ in true },
            Settings.shared.$sessionProfileID.removeDuplicates().map { _ in false }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] libraryChanged in
            guard let self else { return }
            if libraryChanged { self.libraryRevision &+= 1 }
            self.invalidate()
        }
        .store(in: &subscriptions)

        Settings.shared.$activeProfileID.removeDuplicates()
            .combineLatest(AuthStore.shared.$state.map(\.userId).removeDuplicates())
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.ownerChanged() }
            .store(in: &subscriptions)
    }

    /// The history fields that can change what Spotlight shows: membership,
    /// titles, episodes and completion (completion drives Next Up rows).
    nonisolated static func historySignature(_ entries: [WatchHistoryEntry]) -> [String] {
        entries.map { "\($0.id)|\($0.mediaType)|\($0.title)|\($0.isEffectivelyCompleted)|\($0.positionSeconds > 0)" }
    }

    nonisolated static func librarySignature(_ items: [LibraryItem]) -> [String] {
        items.map { "\($0.type)/\($0.id)|\($0.name)|\($0.releaseInfo ?? "")|\($0.genres.prefix(3).joined(separator: ","))" }
    }

    enum Input {
        case waiting, clear, index(SpotlightSnapshot)
    }

    private func currentSnapshot() -> Input {
        let settings = Settings.shared
        let account = AuthStore.shared.state.userId
        guard let profile = settings.activeProfile,
              !profile.isLocked || settings.sessionProfileID == profile.id,
              profile.remoteOwnerID == nil || profile.remoteOwnerID == account else { return .clear }
        guard settings.launchHistoryReady, LibraryStore.shared.isHydrated,
              WatchHistory.shared.fileURL == Settings.historyFile(profileKey: profile.id.uuidString),
              LibraryStore.fileURL == ProfileLibraryStorage.file("library", profileID: profile.id) else { return .waiting }
        return .index(SpotlightSnapshot(profile: profile.id, account: account,
                                        history: WatchHistory.shared.entries, preferences: settings.home,
                                        library: LibraryStore.shared.items, libraryRevision: libraryRevision))
    }

    @discardableResult
    func invalidate() -> UInt64 {
        revision &+= 1
        revisions.send(revision)
        return revision
    }

    func ownerChanged() {
        invalidate()
        enqueue(nil, forceDeletion: true)
    }

    func submit(_ requested: UInt64, snapshot: @MainActor () -> Input) {
        guard requested == revision, submitted != requested else { return }
        submitted = requested
        switch snapshot() {
        case .waiting: break // Hydration publishes a new revision.
        case .clear: enqueue(nil)
        case .index(let value): enqueue(value)
        }
    }

    private func enqueue(_ snapshot: SpotlightSnapshot?, forceDeletion: Bool = false) {
        guard let store else { return }
        // Actors can re-enter while CoreSpotlight is suspended. Chain operations
        // so an old upsert cannot finish after an account wipe. Never cancel a wipe.
        indexing?.cancel()
        let previous = running
        let next = Task.detached(priority: .utility) {
            await previous?.value
            if let snapshot { await store.index(snapshot) }
            else { await store.clear(force: forceDeletion) }
        }
        running = next
        indexing = snapshot == nil ? nil : next
    }

    func flush() async { await running?.value }

    /// Follows `StoreLocation`, so tests and isolated runs never touch the real state.
    nonisolated static var defaultStateURL: URL? {
        StoreLocation.directory.appendingPathComponent("spotlight-index.json")
    }
}
