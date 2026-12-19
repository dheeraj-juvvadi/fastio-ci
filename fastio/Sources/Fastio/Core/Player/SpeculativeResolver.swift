import Foundation

// MARK: - A5 speculative resolve
//
// Details-screen hover/focus may mint the link the click is about to need, so
// the click path finds it in DebridLinkCache and pays 0 ms. TorBox budget is
// hard: at most one requestdl per title per 2h15m and <= 6 requestdl per
// minute globally; an uncached hash is never passed to createtorrent here.
// Failures are silent — this is an optimisation, not a user-visible action.

actor SpeculativeResolver {
    static let shared = SpeculativeResolver()

    private static let perTitleInterval: TimeInterval = 2 * 60 * 60 + 15 * 60
    private static let globalWindow: TimeInterval = 60
    private static let globalLimit = 6

    private var inFlight: [String: Task<Void, Never>] = [:]
    /// Keys whose attempt has already sent a mutating TorBox call. A newer
    /// hover may cancel stale attempts only while they are still read-only.
    private var mutated: Set<String> = []
    private var lastMint: [String: Date] = [:]
    private var recentMints: [Date] = []
    private let linkCache: DebridLinkCache

    init(linkCache: DebridLinkCache = .shared) {
        self.linkCache = linkCache
    }

    /// `budgetKey` (usually the episode's playback key) gates the per-title
    /// budget; `title` is only the torrent's display name.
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
        let normalized = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        let key = DebridResolveKey.make(
            hash: normalized, fileIdx: fileIdx, season: season, episode: episode, account: (provider as? TorBoxClient)?.cacheAccount
        )
        // Cancel stale hovers that have not mutated anything yet; their inner
        // Task is not reachable from the view's warmTask.cancel(). Never cancel
        // the warm being re-requested for this same stream.
        for (other, task) in inFlight where other != key && !mutated.contains(other) {
            task.cancel()
        }
        guard inFlight[key] == nil else { return }

        let titleKey = (budgetKey ?? title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        inFlight[key] = Task { [weak self] in
            await self?.run(
                hash: normalized,
                key: key,
                titleKey: ((provider as? TorBoxClient)?.cacheAccount ?? "") + "/" + titleKey,
                fileIdx: fileIdx,
                season: season,
                episode: episode,
                title: title,
                playbackKey: playbackKey,
                sizeBytes: sizeBytes,
                filename: filename,
                provider: provider
            )
            await self?.clear(key)
        }
    }

    /// A click joins an already running hover instead of minting a second link.
    /// The task remains resolver-owned: cancelling the click must not cancel a
    /// provider mutation already sent by the hover.
    func finishPreparation(for key: String) async {
        guard let task = inFlight[key] else { return }
        await task.value
    }

    private func clear(_ key: String) {
        inFlight[key] = nil
        mutated.remove(key)
    }

    /// Synchronous check-and-reserve: the actor cannot re-enter between these
    /// lines, so 20 hovers cannot all pass the budget before one records it.
    private func reserveTitle(_ titleKey: String) -> Bool {
        let now = Date()
        lastMint = Self.pruned(lastMint, now: now, olderThan: Self.perTitleInterval)
        if let last = lastMint[titleKey],
           now.timeIntervalSince(last) < Self.perTitleInterval {
            return false
        }
        lastMint[titleKey] = now
        return true
    }

    /// Expired budgets are dropped so a long session does not keep one date
    /// per title forever.
    static func pruned(_ entries: [String: Date], now: Date, olderThan interval: TimeInterval) -> [String: Date] {
        entries.filter { now.timeIntervalSince($0.value) < interval }
    }

    private func refundTitle(_ titleKey: String) {
        lastMint[titleKey] = nil
    }

    /// One slot per mutating TorBox call (createtorrent and requestdl both).
    private func consumeSlot() -> Bool {
        let cutoff = Date().addingTimeInterval(-Self.globalWindow)
        recentMints.removeAll { $0 < cutoff }
        guard recentMints.count < Self.globalLimit else { return false }
        recentMints.append(Date())
        return true
    }

    private func run(
        hash: String,
        key: String,
        titleKey: String,
        fileIdx: Int?,
        season: Int?,
        episode: Int?,
        title: String,
        playbackKey: String?,
        sizeBytes: Int64?,
        filename: String?,
        provider: DebridProvider
    ) async {
        guard reserveTitle(titleKey) else { return }
        var didMutate = false
        defer { if !didMutate { refundTitle(titleKey) } }
        guard !Task.isCancelled else { return }

        do {
            let cached = await linkCache.entry(for: key, playbackKey: playbackKey)
            if let cached,
               Date().timeIntervalSince(cached.mintedAt) < DebridLinkCache.linkLifetime {
                return
            }
            var torrentID = cached?.torrentID
            var fileID = cached?.fileID
            var fileSize = cached?.sizeBytes

            if torrentID == nil {
                guard !Task.isCancelled else { return }
                let cachedHashes = try await provider.checkCached(hashes: [hash])
                let isCached = cachedHashes[hash] ?? false
                // No mutating call was sent: release the title reservation.
                guard isCached, !Task.isCancelled else { return }
                guard consumeSlot() else { return }
                didMutate = true
                mutated.insert(key)
                var torrent = try await provider.addMagnet(
                    "magnet:?xt=urn:btih:\(hash)&dn=\(encoded(title))",
                    name: title
                )
                if torrent.files.isEmpty, let fetched = try await provider.torrent(torrentID: torrent.id) {
                    torrent = fetched
                }
                guard !torrent.id.isEmpty, !torrent.files.isEmpty else { return }
                torrentID = torrent.id
                guard let file = await DebridFilePicker.resolve(
                    files: torrent.files, fileIdx: fileIdx, season: season, episode: episode,
                    sizeBytes: sizeBytes, filename: filename
                ) else { return }
                fileID = file.id
                fileSize = file.sizeBytes
            }
            guard let torrentID else { return }
            guard !Task.isCancelled, consumeSlot() else { return }
            didMutate = true
            mutated.insert(key)
            let url = try await provider.requestDownloadURL(torrentID: torrentID, fileID: fileID)
            await linkCache.store(
                DebridLinkEntry(
                    torrentID: torrentID,
                    fileID: fileID,
                    url: url.absoluteString,
                    mintedAt: Date(),
                    playbackKey: playbackKey, sizeBytes: fileSize
                ),
                for: key
            )
        } catch {
            // Best effort: the click path does the real error reporting.
        }
    }

    /// Zero-wait episodes: mint `requestdl` for one file of a torrent already
    /// in the account (a season pack). Never checkCached or createtorrent.
    /// Shares the hover budgets: a first mint takes the per-episode gate, a
    /// refresh (the old link is near the end of its reuse window) skips it,
    /// and both take one of the global per-minute slots.
    func prepareKnown(
        key: String, torrentID: String, fileID: Int, budgetKey: String,
        playbackKey: String?, refresh: Bool, provider: DebridProvider
    ) async -> DebridLinkEntry? {
        let titleKey = ((provider as? TorBoxClient)?.cacheAccount ?? "") + "/"
            + budgetKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !refresh, !reserveTitle(titleKey) { return nil }
        guard !Task.isCancelled, consumeSlot() else {
            if !refresh { refundTitle(titleKey) }
            return nil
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
                                        mintedAt: Date(), playbackKey: playbackKey)
            await linkCache.store(entry, for: key)
            return entry
        } catch {
            return nil
        }
    }

    private func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }
}
