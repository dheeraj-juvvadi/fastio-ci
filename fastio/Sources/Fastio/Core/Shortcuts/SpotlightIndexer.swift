import Combine
import CoreSpotlight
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
        }
        for item in library.sorted(by: { $0.savedAt > $1.savedAt }) {
            guard let type = MediaType(rawValue: item.type), let ref = TitleRef(type: type, id: item.id) else { continue }
            let id = ShortcutCommand.spotlightIdentifier(ref)
            guard seen.insert(id).inserted else { continue }
            let kind = type == .movie ? "Movie" : "Series"
            let detail = [kind, item.releaseInfo, "Library"].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
            out.append(SpotlightRecord(identifier: id, title: item.name, detail: detail,
                                       keywords: [kind.lowercased(), "library"] + item.genres.prefix(3).map { $0.lowercased() }))
        }
        return Array(out.prefix(limit))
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
    private var fingerprints: [String: String]
    private var domain: String?
    private(set) var callCount = 0

    init(backend: SpotlightIndexing, stateURL: URL?) {
        self.backend = backend
        self.stateURL = stateURL
        let saved = stateURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        fingerprints = saved?.fingerprints ?? [:]
        domain = saved?.domain
    }

    private struct State: Codable { var domain: String?; var fingerprints: [String: String] }

    /// Applies the minimal plan. `domain` is the profile; a different profile
    /// wipes the index first so one profile's titles never surface for another.
    @discardableResult
    func apply(_ records: [SpotlightRecord], domain next: String) async -> SpotlightPlan {
        if domain != next {
            if domain != nil || !fingerprints.isEmpty {
                callCount += 1
                try? await backend.deleteAll()
            }
            fingerprints = [:]
            domain = next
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

    func clear() async {
        guard domain != nil || !fingerprints.isEmpty else { return }
        callCount += 1
        try? await backend.deleteAll()
        fingerprints = [:]
        domain = nil
        persist()
    }

    private func persist() {
        guard let stateURL else { return }
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(State(domain: domain, fingerprints: fingerprints)) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }
}

@MainActor
final class SpotlightIndexer {
    static let shared = SpotlightIndexer()

    static let debounce: DispatchQueue.SchedulerTimeType.Stride = .seconds(2)

    private var store: SpotlightIndexStore?
    private var cancellable: AnyCancellable?
    private var running: Task<Void, Never>?

    /// Starts observing. Safe to call repeatedly; a no-op without an app bundle
    /// (bare `swift run`, tests) because CoreSpotlight needs one.
    func start(backend: SpotlightIndexing? = nil, stateURL: URL? = SpotlightIndexer.defaultStateURL) {
        guard cancellable == nil else { return }
        guard backend != nil || (Bundle.main.bundleIdentifier != nil && CSSearchableIndex.isIndexingAvailable()) else { return }
        store = SpotlightIndexStore(backend: backend ?? CoreSpotlightIndex(), stateURL: stateURL)
        cancellable = Publishers.CombineLatest3(
            // Playback writes progress repeatedly; position is not indexed, so
            // those writes are filtered here and cause no projection at all.
            WatchHistory.shared.$entries.map(Self.historySignature).removeDuplicates(),
            LibraryStore.shared.$items.map(Self.librarySignature).removeDuplicates(),
            Settings.shared.$activeProfileID.removeDuplicates()
        )
        .debounce(for: Self.debounce, scheduler: DispatchQueue.main)
        .sink { [weak self] _, _, profile in self?.sync(profile: profile) }
    }

    /// The history fields that can change what Spotlight shows: membership,
    /// titles, episodes and completion (completion drives Next Up rows).
    nonisolated static func historySignature(_ entries: [WatchHistoryEntry]) -> [String] {
        entries.map { "\($0.id)|\($0.mediaType)|\($0.title)|\($0.isEffectivelyCompleted)|\($0.positionSeconds > 0)" }
    }

    nonisolated static func librarySignature(_ items: [LibraryItem]) -> [String] {
        items.map { "\($0.type)/\($0.id)|\($0.name)|\($0.releaseInfo ?? "")|\($0.genres.prefix(3).joined(separator: ","))" }
    }

    private func sync(profile: UUID?) {
        guard let store else { return }
        running?.cancel()
        guard let profile else {
            running = Task.detached(priority: .utility) { await store.clear() }
            return
        }
        // Value-type snapshot on main; the projection, diffing and IPC run off it.
        let continueRows = WatchHistory.shared.continueWatching
        let library = LibraryStore.shared.items
        running = Task.detached(priority: .utility) {
            let records = SpotlightCatalog.records(continueRows: continueRows, library: library)
            guard !Task.isCancelled else { return }
            await store.apply(records, domain: profile.uuidString)
        }
    }

    /// Follows `StoreLocation`, so tests and isolated runs never touch the real state.
    nonisolated static var defaultStateURL: URL? {
        StoreLocation.directory.appendingPathComponent("spotlight-index.json")
    }
}
