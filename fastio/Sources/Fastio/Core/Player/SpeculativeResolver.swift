import Foundation

/// Hover and next-episode mints share a provider budget and a flight per
/// account/file/episode. Superseded read-only requests can be cancelled. A
/// submitted mutation or a request claimed by Play must finish exactly once.
actor SpeculativeResolver {
    static let shared = SpeculativeResolver(warmResolvedLinks: true)

    private static let perTitleInterval: TimeInterval = 2 * 60 * 60 + 15 * 60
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

    private var inFlight: [String: Flight] = [:]
    private var knownFiles: [KnownFile: String] = [:]
    private var lastMint: [String: Date] = [:]
    private var recentMints: [Date] = []
    private let linkCache: DebridLinkCache
    private let warmResolvedLinks: Bool

    init(linkCache: DebridLinkCache = .shared, warmResolvedLinks: Bool = false) {
        self.linkCache = linkCache
        self.warmResolvedLinks = warmResolvedLinks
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
        if flight.reserved && !flight.mutated { lastMint[flight.title] = nil }
    }

    private func reserveTitle(_ titleKey: String) -> Bool {
        let now = Date()
        lastMint = Self.pruned(lastMint, now: now, olderThan: Self.perTitleInterval)
        guard lastMint[titleKey] == nil else { return false }
        lastMint[titleKey] = now
        return true
    }

    static func pruned(_ entries: [String: Date], now: Date, olderThan interval: TimeInterval) -> [String: Date] {
        entries.filter { now.timeIntervalSince($0.value) < interval }
    }

    /// Both createtorrent and requestdl consume one of the six slots.
    private func consumeSlot() -> Bool {
        let cutoff = Date().addingTimeInterval(-Self.globalWindow)
        recentMints.removeAll { $0 < cutoff }
        guard recentMints.count < Self.globalLimit else { return false }
        recentMints.append(Date())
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
        if let cached, Date().timeIntervalSince(cached.mintedAt) < DebridLinkCache.linkLifetime {
            entry = cached
        } else {
            guard reserveTitle(flight.title) else { return nil }
            inFlight[key]?.reserved = true
            do {
                var torrentID = cached?.torrentID
                var fileID = cached?.fileID
                var fileSize = cached?.sizeBytes
                if torrentID == nil {
                    let cachedHashes = try await provider.checkCached(hashes: [hash])
                    guard !Task.isCancelled, inFlight[key]?.id == id,
                          cachedHashes[hash] == true, consumeSlot() else { return nil }
                    inFlight[key]?.mutated = true
                    let encoded = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? title
                    var torrent = try await provider.addMagnet(
                        "magnet:?xt=urn:btih:\(hash)&dn=\(encoded)", name: title)
                    if torrent.files.isEmpty, let fetched = try await provider.torrent(torrentID: torrent.id) {
                        torrent = fetched
                    }
                    guard !torrent.id.isEmpty, let file = await selection.pick(in: torrent.files) else { return nil }
                    torrentID = torrent.id
                    fileID = file.id
                    fileSize = file.sizeBytes
                }
                guard let torrentID, !Task.isCancelled, inFlight[key]?.id == id, consumeSlot() else { return nil }
                inFlight[key]?.mutated = true
                let url = try await provider.requestDownloadURL(torrentID: torrentID, fileID: fileID)
                entry = DebridLinkEntry(torrentID: torrentID, fileID: fileID, url: url.absoluteString,
                                        mintedAt: Date(), playbackKey: playbackKey, sizeBytes: fileSize)
                await linkCache.store(entry, for: key)
            } catch {
                // Cancellation releases an unspent reservation. A provider
                // error keeps the title gate even when checkCached failed
                // before mutation, so pointer churn cannot retry it.
                if !Task.isCancelled, !(error is CancellationError), inFlight[key]?.id == id {
                    inFlight[key]?.reserved = false
                }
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
        guard refresh || reserveTitle(titleKey) else { return nil }
        guard consumeSlot() else {
            if !refresh { lastMint[titleKey] = nil }
            return nil
        }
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
                                            mintedAt: Date(), playbackKey: playbackKey, sizeBytes: sizeBytes)
                await linkCache.storeRenewed(entry, for: key)
                return entry
            } catch { return nil }
        }
        knownFiles[file] = key
        inFlight[key] = Flight(id: id, title: titleKey, task: task, mutated: true, hover: false, refreshing: refresh)
        return await task.value
    }
}
