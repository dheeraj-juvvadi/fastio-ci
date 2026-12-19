import Foundation

struct EpisodeAutomationScope: Equatable, Sendable {
    let profile: UUID
    let generation: Int
    let account: String?
    let selection: StreamSelectionSettings
    let addons: Set<UUID>

    @MainActor static func current(_ settings: Settings) -> Self? {
        // Settings already exposes a generation that rejects locked profiles
        // and the window in which history still belongs to the last profile.
        guard let owner = settings.stremioImportOwner else { return nil }
        let debrid = settings.debrid
        let account = debrid.enabled && debrid.hasCredentials
            ? DownloadItem.identity(for: debrid.apiKey(for: "torbox")) : nil
        return Self(profile: owner.id, generation: owner.generation, account: account,
                    selection: settings.streamSelection, addons: Set(settings.addons.lazy.filter(\.enabled).map(\.id)))
    }
}

enum EpisodeAutomationError: Error, Equatable {
    case invalidPreferences, stale
}

/// The actor owns preference writes and the bounded, ephemeral source queue.
/// Losing a cache entry (including Clear cache) withdraws the suggestion.
/// No source, account, filename or URL is serialized.
actor EpisodeAutomationStore {
    static let shared = EpisodeAutomationStore(directory: StoreLocation.directory)
    typealias Lookup = @Sendable (String) async -> CachedEntry?
    private let directory: URL
    private let lookup: Lookup
    private var saved: [UUID: EpisodeAutomationPreferences] = [:]
    private var removed = Set<UUID>()
    private var scope: EpisodeAutomationScope?
    private var revisions: [EpisodeAutomationKey: UUID] = [:]
    private var sources: [EpisodeAutomationSource] = []

    init(directory: URL, lookup: @escaping Lookup = { hash in
        await ResponseCache.shared.lookup("torbox:cached:\(hash)")
    }) {
        self.directory = directory
        self.lookup = lookup
    }

    private func location(_ profile: UUID) -> URL {
        directory.appendingPathComponent("episode-plans-\(profile.uuidString).json")
    }

    func preferences(_ profile: UUID) throws -> EpisodeAutomationPreferences {
        guard !removed.contains(profile) else { throw EpisodeAutomationError.stale }
        if let value = saved[profile] { return value }
        let url = location(profile)
        var value = EpisodeAutomationPreferences()
        if FileManager.default.fileExists(atPath: url.path) {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  let bytes = info.fileSize, bytes <= 1_048_576 else { throw EpisodeAutomationError.invalidPreferences }
            value = try JSONDecoder().decode(EpisodeAutomationPreferences.self, from: Data(contentsOf: url))
            guard value.valid else { throw EpisodeAutomationError.invalidPreferences }
        }
        saved[profile] = value
        return value
    }

    func save(_ value: EpisodeAutomationPreferences, replacing previous: EpisodeAutomationPreferences,
              profile: UUID) throws {
        guard try preferences(profile) == previous else { throw EpisodeAutomationError.stale }
        guard value != previous else { return }
        let data = try JSONEncoder().encode(value)
        guard value.valid, data.count <= 1_048_576 else { throw EpisodeAutomationError.invalidPreferences }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: location(profile), options: .atomic)
        saved[profile] = value
        if !value.betterCopies, scope?.profile == profile { reset() }
    }

    func profileRemoved(_ profile: UUID) {
        removed.insert(profile)
        saved[profile] = nil
        if scope?.profile == profile { reset() }
        _ = StoreLocation.moveAside(location(profile))
    }

    private func reset() {
        scope = nil
        sources.removeAll()
        revisions.removeAll()
    }

    /// Consume only settled episode rows and already-fetched TorBox cache
    /// facts. The actor never initiates discovery, checkCached or requestdl.
    @discardableResult
    func observe(key: EpisodeAutomationKey, rows: [ScoredStream], verified: [String: Bool],
                 scope next: EpisodeAutomationScope, now: Date) async -> Bool {
        guard next.account != nil, (try? preferences(next.profile).betterCopies) == true else { return false }
        if scope != next { reset(); scope = next }
        let revision = UUID()
        revisions[key] = revision
        defer { if revisions[key] == revision { revisions[key] = nil } }
        var facts: [String: CachedEntry] = [:]
        var examined = Set<String>()
        var results: [String: EpisodeAutomationSource] = [:]
        var conflicts = Set<String>()
        for row in rows.prefix(500) {
            guard !Task.isCancelled, revisions[key] == revision else { return false }
            guard row.stream.isCached, let hash = EpisodeAutomationSource.normalizedHash(row.stream.infoHash),
                  verified[hash] == true else { continue }
            if examined.count < 100, examined.insert(hash).inserted { facts[hash] = await lookup(hash) }
            guard let source = EpisodeAutomationSource(key: key, row: row, fact: facts[hash], now: now,
                                                       selection: next.selection, enabledAddons: next.addons) else { continue }
            if let previous = results[hash], previous.quality != source.quality ||
                (previous.bytes != nil && source.bytes != nil && previous.bytes != source.bytes) {
                conflicts.insert(hash)
            }
            if results[hash]?.bytes == nil { results[hash] = source }
        }
        guard !Task.isCancelled, revisions[key] == revision, scope == next else { return false }
        let before = sources
        sources.removeAll { $0.key == key || now.timeIntervalSince($0.checkedAt) >= CacheKind.checkCached.ttl }
        let valid = results.values.filter { !conflicts.contains($0.hash) }.sorted { $0.hash < $1.hash }
        sources.append(contentsOf: valid)
        if sources.count > 512 { sources.removeFirst(sources.count - 512) }
        return sources != before
    }

    func copies(scope expected: EpisodeAutomationScope, downloads: [DownloadItem],
                now: Date) async -> [EpisodeAutomationCopy] {
        guard scope == expected, expected.account != nil, (try? preferences(expected.profile).betterCopies) == true else {
            return []
        }
        let observed = sources
        let present = Set(downloads.compactMap { EpisodeAutomationKey($0) })
        var confirmed: [String: Bool] = [:]
        for source in observed where present.contains(source.key) && confirmed[source.hash] == nil {
            guard !Task.isCancelled, scope == expected else { return [] }
            let fact = await lookup(source.hash)
            confirmed[source.hash] = EpisodeAutomationSource.verified(fact, now: now)
        }
        guard !Task.isCancelled, scope == expected, observed == sources else { return [] }
        let verified = observed.filter { confirmed[$0.hash] == true }
        return EpisodeAutomationQueue.copies(downloads: downloads, sources: verified, enabled: true, now: now)
    }

    func shows(media: CloudProfileMedia, downloads: [DownloadItem], preferences: EpisodeAutomationPreferences,
               now: Date) -> [EpisodeAutomationShow] {
        EpisodeAutomationPlanner.shows(media, downloads: downloads, preferences: preferences, now: now)
    }

    /// Repeat all evidence and scheduling checks at the user's click.
    func review(_ copy: EpisodeAutomationCopy, scope expected: EpisodeAutomationScope, board: CloudBoard,
                downloads: [DownloadItem], activeID: UUID?, playing: Bool, now: Date) async -> EpisodeAutomationReview {
        guard let first = await copies(scope: expected, downloads: downloads, now: now).first(where: { $0.id == copy.id }),
              first == copy else { return .stale }
        if let hold = EpisodeAutomationQueue.hold(board: board, downloads: downloads, activeID: activeID,
                                                 playing: playing, now: now) { return .held(hold) }
        guard let file = EpisodeAutomationQueue.ownedFile(copy, board: board, now: now) else { return .held(.absent) }
        return .ready(file)
    }
}

enum EpisodeAutomationReview: Equatable, Sendable {
    case stale, held(EpisodeAutomationQueue.Hold), ready(EpisodeAutomationQueue.File)
}

@MainActor enum EpisodeAutomation {
    static let changed = Notification.Name("Fastio.EpisodeAutomation.changed")

    /// One handoff from StreamsLoader after its final cache-enriched publish.
    /// Snapshot and isolated harnesses never touch application services here.
    static func observe(target: DetailSourceTarget, rows: [ScoredStream], verified: [String: Bool] = [:],
                        settings: Settings) {
        guard !SnapshotHarness.isActive, !IsolatedRun.isActive, settings === Settings.shared,
              let key = EpisodeAutomationKey(id: target.title, type: target.type.rawValue,
                                             season: target.season, episode: target.episode),
              let video = target.videoID, !video.isEmpty,
              let scope = EpisodeAutomationScope.current(settings), scope.profile == target.profile,
              scope.account != nil else { return }
        let parsed = Video.parseID(video)
        if let season = parsed.season, let episode = parsed.episode,
           season != key.season || episode != key.episode { return }
        Task(priority: .utility) {
            guard EpisodeAutomationScope.current(settings) == scope else { return }
            let updated = await EpisodeAutomationStore.shared.observe(key: key, rows: rows, verified: verified,
                                                                       scope: scope, now: Date())
            if updated, EpisodeAutomationScope.current(settings) == scope {
                NotificationCenter.default.post(name: changed, object: scope.profile)
            }
        }
    }
}
