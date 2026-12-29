import Foundation

/// Hover and next-episode mints share a provider budget and a flight per
/// account/file/episode. Superseded read-only requests can be cancelled. A
/// submitted mutation or a request claimed by Play must finish exactly once.
actor SpeculativeResolver {
    static let shared = SpeculativeResolver(warmResolvedLinks: true)

    private static let fileWindow: TimeInterval = 2 * 60 * 60 + 15 * 60
    private static let rowsPerTitle = 3
    private static let globalWindow: TimeInterval = 60
    private static let globalLimit = 6

    private struct Flight: Sendable {
        let id: UUID
        let title: String
        let task: Task<DebridLinkEntry?, Never>
        var reserved = false
        var mutated = false
        var claims = Set<UUID>()
        var claimed: Bool { !claims.isEmpty }
        var hover = true
        var refreshing = false
        var startFromBeginning = false
        var durationSeconds: Double?
    }

    private struct KnownFile: Hashable, Sendable {
        let provider: String
        let account: String?
        let torrentID: String
        let fileID: Int
        let playbackKey: String?
    }

    /// Two pack aliases may refer to the same provider file. An unresolved
    /// row already has an account, hash, episode and index in its cache key.
    private enum File: Hashable {
        case selection(String)
        case known(KnownFile)
    }

    private var inFlight: [String: Flight] = [:]
    private var knownFiles: [KnownFile: String] = [:]
    private var prepared: [File: (title: String, date: Date)] = [:]
    private var retryAt: [File: Date] = [:]
    private var recentMints: [Date] = []
    private var reservedDownloads = 0
    private let linkCache: DebridLinkCache
    private let warmResolvedLinks: Bool
    private let clock: @Sendable () -> Date

    init(linkCache: DebridLinkCache = .shared, warmResolvedLinks: Bool = false,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.linkCache = linkCache
        self.warmResolvedLinks = warmResolvedLinks
        self.clock = clock
    }

    func prepare(
        hash: String,
        fileIdx: Int?,
        season: Int?,
        episode: Int?,
        title: String,
        playbackKey: String?,
        budgetKey: String? = nil,
        sizeBytes: Int64? = nil,
        filename: String? = nil,
        provider: DebridProvider
    ) {
        guard let selection = ResolvedPlaybackFile.Selection(hash: hash, fileIdx: fileIdx, season: season,
            episode: episode, sizeBytes: sizeBytes, filename: filename) else { return }
        prepare(selection: selection, title: title, playbackKey: playbackKey, budgetKey: budgetKey, provider: provider)
    }

    func prepare(selection: ResolvedPlaybackFile.Selection, title: String, playbackKey: String?,
                 budgetKey: String? = nil, startFromBeginning: Bool = false,
                 durationSeconds: Double? = nil, provider: DebridProvider) {
        guard !Task.isCancelled, DebridLinkCache.linkLifetime > 0 else { return }
        let account = (provider as? TorBoxClient)?.cacheAccount
        let key = selection.resolveKey(account: account)
        cancelPending(except: key)
        if inFlight[key] != nil {
            inFlight[key]?.startFromBeginning = startFromBeginning
            inFlight[key]?.durationSeconds = durationSeconds
            return
        }
        let titleKey = (account ?? "") + "/" + (budgetKey ?? title)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let id = UUID()
        let task = Task { [weak self] () -> DebridLinkEntry? in
            guard let self else { return nil }
            return await self.resolveHover(id: id, selection: selection, key: key, account: account,
                                           title: title, playbackKey: playbackKey, provider: provider)
        }
        inFlight[key] = Flight(id: id, title: titleKey, task: task, startFromBeginning: startFromBeginning,
                               durationSeconds: durationSeconds)
    }

    /// Remove the old owner before signalling cancellation. Otherwise a
    /// rapid A -> B -> A cannot restart A until its old provider call returns.
    func cancelPending(except retained: String? = nil) {
        for (key, flight) in inFlight where key != retained && flight.hover {
            if flight.mutated || flight.claimed {
                inFlight[key]?.hover = false
                continue
            }
            clear(key, id: flight.id)
            flight.task.cancel()
        }
    }

    func finishPreparation(for key: String) async {
        _ = await join(key)
    }

    /// A claimed flight must survive navigation until its consumer has the
    /// result. Exposed internally for deterministic cancellation tests.
    func claimCount(for key: String) -> Int { inFlight[key]?.claims.count ?? 0 }

    /// The hover already performed the exact lookup and published any
    /// new mint. Pass that result to the click without another cache roundtrip.
    func cachedOrPrepared(for key: String, playbackKey: String) async -> DebridLinkEntry? {
        cancelPending(except: key)
        if let result = await preparedLink(for: key, playbackKey: playbackKey) { return result }
        guard !Task.isCancelled else { return nil }
        guard let entry = await linkCache.entry(for: key, playbackKey: playbackKey),
              entry.playbackKey == nil || entry.playbackKey == playbackKey else { return nil }
        return entry
    }

    /// A proactive refresh starts fifteen minutes before expiry. Play can
    /// use the current link during that interval without waiting for a mint.
    func preparedLink(for key: String, playbackKey: String) async -> DebridLinkEntry? {
        guard let flight = inFlight[key], !Task.isCancelled else { return nil }
        if flight.refreshing, let usable = await linkCache.entry(for: key, playbackKey: playbackKey),
           ResumePlaybackCoordinator.canReuse(usable, for: playbackKey) { return usable }
        guard let link = await join(key), link.playbackKey == nil || link.playbackKey == playbackKey
        else { return nil }
        return link
    }

    private func join(_ key: String) async -> DebridLinkEntry? {
        guard !Task.isCancelled, let flight = inFlight[key] else { return nil }
        let claim = UUID()
        inFlight[key]?.claims.insert(claim)
        return await withTaskCancellationHandler {
            await flight.task.value
        } onCancel: {
            Task { await self.releaseClaim(key, id: flight.id, claim: claim) }
        }
    }

    private func releaseClaim(_ key: String, id: UUID, claim: UUID) {
        guard inFlight[key]?.id == id else { return }
        inFlight[key]?.claims.remove(claim)
        guard let flight = inFlight[key], !flight.claimed, !flight.mutated else { return }
        clear(key, id: id)
        flight.task.cancel()
    }

    private func clear(_ key: String, id: UUID) {
        guard let flight = inFlight[key], flight.id == id else { return }
        inFlight[key] = nil
    }

    /// Count both successful rows and reservations. Cancelling a read-only
    /// flight automatically releases its row when it leaves inFlight.
    private func canPrepare(_ file: File, title: String, refresh: Bool = false) -> Bool {
        let now = clock()
        guard hasSlot(at: now) else { return false }
        prepared = prepared.filter { now.timeIntervalSince($0.value.date) < Self.fileWindow }
        retryAt = Self.pruned(retryAt, now: now, olderThan: Self.fileWindow)
        guard now >= (retryAt[file] ?? .distantPast) else { return false }
        if prepared[file] != nil { return refresh }
        let saved = prepared.values.lazy.filter { $0.title == title }.count
        let reserved = inFlight.values.lazy.filter { $0.reserved && $0.title == title }.count
        return saved + reserved < Self.rowsPerTitle
    }

    private func succeeded(_ file: File, key: String, title: String) {
        inFlight[key]?.reserved = false
        prepared[file] = (title, clock())
        retryAt[file] = nil
    }

    private func failed(_ file: File, error: Error) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        retryAt[file] = clock().addingTimeInterval(retryAt[file] == nil ? 30 : 120)
    }

    static func pruned<Key: Hashable>(_ entries: [Key: Date], now: Date, olderThan interval: TimeInterval) -> [Key: Date] {
        entries.filter { now.timeIntervalSince($0.value) < interval }
    }

    private func hasSlot(at now: Date, needed: Int = 1) -> Bool {
        let cutoff = now.addingTimeInterval(-Self.globalWindow)
        recentMints.removeAll { $0 <= cutoff }
        return recentMints.count + reservedDownloads + needed <= Self.globalLimit
    }

    /// Both createtorrent and requestdl consume one of the six slots.
    /// Avoid creating a torrent when its link could not be requested.
    private func consumeSlot(reserveDownload: Bool = false) -> Bool {
        let now = clock()
        guard hasSlot(at: now, needed: reserveDownload ? 2 : 1) else { return false }
        if reserveDownload { reservedDownloads += 1 }
        recentMints.append(now)
        return true
    }

    private func resolveHover(
        id: UUID, selection: ResolvedPlaybackFile.Selection, key: String, account: String?,
        title: String, playbackKey: String?, provider: DebridProvider
    ) async -> DebridLinkEntry? {
        defer { clear(key, id: id) }
        guard !Task.isCancelled, let flight = inFlight[key], flight.id == id else { return nil }
        let hash = selection.hash
        var hoverID: UUID?
        if warmResolvedLinks {
            hoverID = await PlaybackWarmer.shared.beginHover(key: key, playbackKey: playbackKey,
                season: selection.season, episode: selection.episode, account: account)
        }
        guard !Task.isCancelled, inFlight[key]?.id == id else { return nil }
        if warmResolvedLinks, hoverID == nil, inFlight[key]?.claimed != true {
            // A standalone picker can lack a mounted details page. Allow the
            // original cache-only resolve in that case, never a stale account.
            let allowed = await MainActor.run {
                !PlayerBridge.shared.isRunning && Settings.shared.debrid.instantPlaybackLimit > 0
                    && Settings.shared.debrid.enabled && PlaybackSourceAttempt.Scope.current.resolverAccount == account
            }
            guard !Task.isCancelled, allowed || inFlight[key]?.claimed == true else { return nil }
        }
        var cached = await linkCache.entry(for: key, playbackKey: playbackKey)
        if cached?.playbackKey != nil && cached?.playbackKey != playbackKey { cached = nil }
        guard !Task.isCancelled, inFlight[key]?.id == id else { return nil }
        let entry: DebridLinkEntry
        if let cached, clock().timeIntervalSince(cached.mintedAt) < DebridLinkCache.linkLifetime {
            entry = cached
        } else {
            let row = File.selection(key)
            guard canPrepare(row, title: flight.title) else { return nil }
            inFlight[key]?.reserved = true
            do {
                var torrentID = cached?.torrentID
                var fileID = cached?.fileID
                var fileSize = cached?.sizeBytes
                if torrentID == nil {
                    let cachedHashes = try await provider.checkCached(hashes: [hash])
                    guard !Task.isCancelled, inFlight[key]?.id == id,
                          cachedHashes[hash] == true, consumeSlot(reserveDownload: true) else { return nil }
                    // Release on any failure, or just before the synchronous
                    // requestdl admission below. Other flights cannot take it.
                    defer { reservedDownloads -= 1 }
                    inFlight[key]?.mutated = true
                    let encoded = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? title
                    var torrent = try await provider.addMagnet(
                        "magnet:?xt=urn:btih:\(hash)&dn=\(encoded)", name: title)
                    if torrent.files.isEmpty, let fetched = try await provider.torrent(torrentID: torrent.id) {
                        torrent = fetched
                    }
                    guard !torrent.id.isEmpty, let file = await selection.pick(in: torrent.files) else {
                        throw DebridError.emptyResponse
                    }
                    torrentID = torrent.id
                    fileID = file.id
                    fileSize = file.sizeBytes
                }
                guard let torrentID, !Task.isCancelled, inFlight[key]?.id == id, consumeSlot() else { return nil }
                inFlight[key]?.mutated = true
                let url = try await provider.requestDownloadURL(torrentID: torrentID, fileID: fileID)
                entry = DebridLinkEntry(torrentID: torrentID, fileID: fileID, url: url.absoluteString,
                                        mintedAt: clock(), playbackKey: playbackKey, sizeBytes: fileSize)
                succeeded(row, key: key, title: flight.title)
                await linkCache.store(entry, for: key)
            } catch {
                if inFlight[key]?.id == id { failed(row, error: error) }
                return nil
            }
        }
        if let hoverID, let current = inFlight[key], current.id == id, current.hover, !current.claimed {
            await PlaybackWarmer.shared.resolvedHover(hoverID, entry: entry, hash: hash,
                fileIdx: selection.fileIdx, season: selection.season, episode: selection.episode,
                sizeBytes: selection.sizeBytes, startFromBeginning: current.startFromBeginning,
                durationSeconds: current.durationSeconds, keys: linkCache.byteKeys)
        }
        return entry
    }

    /// A known pack file requires requestdl only. Concurrent refreshes share
    /// the first request before either the per-episode or global gate is spent.
    func prepareKnown(
        key: String, torrentID: String, fileID: Int, budgetKey: String,
        playbackKey: String?, refresh: Bool, provider: DebridProvider
    ) async -> DebridLinkEntry? {
        await prepareKnown(key: key, torrentID: torrentID, fileID: fileID, budgetKey: budgetKey,
                            playbackKey: playbackKey, refresh: refresh, provider: provider, sizeBytes: nil)
    }

    func prepareKnown(
        key: String, torrentID: String, fileID: Int, budgetKey: String,
        playbackKey: String?, refresh: Bool, provider: DebridProvider, sizeBytes: Int64?
    ) async -> DebridLinkEntry? {
        guard !Task.isCancelled, fileID >= 0, !torrentID.isEmpty, DebridLinkCache.linkLifetime > 0 else { return nil }
        let account = (provider as? TorBoxClient)?.cacheAccount
        if let account, !key.hasPrefix(account + "/") { return nil }
        let file = KnownFile(provider: provider.id, account: account, torrentID: torrentID,
                             fileID: fileID, playbackKey: playbackKey)
        if let existing = knownFiles[file] ?? (inFlight[key] != nil ? key : nil) {
            guard let entry = await join(existing), entry.torrentID == torrentID, entry.fileID == fileID,
                  entry.playbackKey == nil || entry.playbackKey == playbackKey else { return nil }
            // The pack's by-name key and the addon's indexed key can describe
            // the same provider file. Publish both after a single mint.
            if existing != key { await linkCache.storeRenewed(entry, for: key) }
            return entry
        }
        let titleKey = (account ?? "") + "/" + budgetKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let row = File.known(file)
        guard canPrepare(row, title: titleKey, refresh: refresh), consumeSlot() else { return nil }
        let id = UUID()
        let task = Task { [linkCache] () -> DebridLinkEntry? in
            defer {
                knownFiles[file] = nil
                clear(key, id: id)
            }
            do {
                let url: URL
                if let torbox = provider as? TorBoxClient {
                    url = try await torbox.requestDownloadURL(torrentID: torrentID, fileID: fileID,
                                                              failedHost: nil, forceRefresh: refresh)
                } else {
                    url = try await provider.requestDownloadURL(torrentID: torrentID, fileID: fileID)
                }
                let entry = DebridLinkEntry(torrentID: torrentID, fileID: fileID, url: url.absoluteString,
                                            mintedAt: clock(), playbackKey: playbackKey, sizeBytes: sizeBytes)
                succeeded(row, key: key, title: titleKey)
                await linkCache.storeRenewed(entry, for: key)
                return entry
            } catch {
                failed(row, error: error)
                return nil
            }
        }
        knownFiles[file] = key
        inFlight[key] = Flight(id: id, title: titleKey, task: task, reserved: prepared[row] == nil,
                               mutated: true, hover: false, refreshing: refresh)
        return await task.value
    }
}
