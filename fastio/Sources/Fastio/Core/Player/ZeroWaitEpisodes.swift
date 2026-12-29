import Foundation

// MARK: - Zero-wait episodes
//
// While an episode plays, links for the next episodes of the same season pack
// are minted ahead (and refreshed before TorBox's ~3 h expiry), and nvp
// prepares the next episode's head and seek index. Next, Up next and EOF
// autoplay then resolve from DebridLinkCache (0 TorBox calls) and open an
// already prepared nvp cache with the same link (no redirect walk, head local).
//
// Account safety: only a torrent already in the account (the pack the current
// episode plays from) is used. TorBox calls are the read-only `mylist?id=`
// (once per pack per session) and `requestdl`, shared with the hover budget
// in SpeculativeResolver. Never createtorrent, settings or deletes. Links are
// never logged.

enum ZeroWaitPlan {
    /// Episodes minted ahead: the next one and the one after it.
    static let batch = 2
    /// Re-mint a pre-minted link this long before the reuse window closes.
    static let refreshMargin: TimeInterval = 15 * 60
    /// Telemetry ticks arrive every second; re-check at most this often.
    static let recheckInterval: TimeInterval = 60

    struct Target: Equatable, Sendable {
        var season: Int
        var episode: Int
        /// Addon file index: known only for the discovered row (the next episode).
        var fileIdx: Int?
        var sizeBytes: Int64?
        var playbackKey: String
    }

    struct Current: Equatable, Sendable {
        var hash: String
        var fileIdx: Int?
        var season: Int?
        var episode: Int?
    }

    /// The daemon key is `hash/fileIdx/size` (`-` for unknown parts).
    static func current(daemonKey: String?, season: Int?, episode: Int?) -> Current? {
        guard let parts = daemonKey?.split(separator: "/", omittingEmptySubsequences: false),
              parts.count == 3, parts[0].count >= 32, parts[0] != "-" else { return nil }
        return Current(hash: parts[0].lowercased(), fileIdx: Int(parts[1]), season: season, episode: episode)
    }

    /// Only a row from the same torrent is a season pack we can mint without
    /// adding anything to the account.
    static func samePack(_ current: Current, row: ScoredStream?) -> Bool {
        guard let hash = row?.stream.infoHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !hash.isEmpty else { return false }
        return hash == current.hash
    }

    static func targets(_ plan: NextEpisodePlan, row: ScoredStream?, limit: Int = batch) -> [Target] {
        var result: [Target] = []
        var step: NextEpisodePlan? = plan
        while let current = step, result.count < limit {
            guard let season = current.season, let episode = current.episode else { break }
            let first = result.isEmpty
            result.append(Target(season: season, episode: episode,
                                 fileIdx: first ? row?.stream.debridFileIdx : nil,
                                 sizeBytes: first ? row?.stream.exactSizeBytes : nil,
                                 playbackKey: current.playbackKey))
            if result.count < limit { step = current.following }
        }
        return result
    }

    static func needsMint(_ entry: DebridLinkEntry?, now: Date, lifetime: TimeInterval) -> Bool {
        guard let entry else { return true }
        return now.timeIntervalSince(entry.mintedAt) >= max(0, lifetime - refreshMargin)
    }

    struct Outcome: Equatable, Sendable {
        var minted = 0
        var refreshed = 0
        var reused = 0
        var warmKey: String?
        var warmURL: String?
        var torrentID: String?
    }

    struct Ready: Sendable {
        let key: String
        let url: String
        let sizeBytes: Int64?
    }

    /// One pass: mint/refresh/reuse every target's link. Pure dependencies so
    /// tests drive it with a mock provider.
    static func run(
        current: Current, row: ScoredStream?, targets: [Target], provider: DebridProvider,
        account: String?, linkCache: DebridLinkCache, resolver: SpeculativeResolver,
        files cachedFiles: [DebridFile]?, now: @Sendable () -> Date = { Date() },
        cachedTorrentID: String? = nil,
        shouldContinue: @Sendable () async -> Bool = { true },
        onReady: (@Sendable (Ready) async -> Void)? = nil
    ) async -> (Outcome, files: [DebridFile]?) {
        var outcome = Outcome()
        guard !Task.isCancelled, DebridLinkCache.linkLifetime > 0, samePack(current, row: row),
              let first = targets.first else { return (outcome, cachedFiles) }
        let currentKey = DebridResolveKey.make(hash: current.hash, fileIdx: current.fileIdx,
                                               season: current.season, episode: current.episode, account: account)
        guard let playing = await linkCache.entry(for: currentKey), !playing.torrentID.isEmpty,
              !Task.isCancelled, await shouldContinue() else {
            return (outcome, cachedFiles)
        }
        let torrentID = playing.torrentID
        var usedFiles = Set([playing.fileID].compactMap { $0 })
        var files = cachedTorrentID == nil || cachedTorrentID == torrentID ? cachedFiles : nil
        if files == nil {
            guard let torrent = try? await provider.torrent(torrentID: torrentID), torrent.id == torrentID,
                  torrent.hash.map({ $0.lowercased() == current.hash }) != false else { return (outcome, nil) }
            files = torrent.files
        }
        guard !Task.isCancelled, let files, !files.isEmpty else { return (outcome, nil) }
        outcome.torrentID = torrentID

        for target in targets.prefix(batch) {
            guard !Task.isCancelled, await shouldContinue() else { break }
            let key = DebridResolveKey.make(hash: current.hash, fileIdx: target.fileIdx,
                                            season: target.season, episode: target.episode, account: account)
            guard let file = await DebridFilePicker.resolve(files: files, fileIdx: target.fileIdx, season: target.season,
                    episode: target.episode, sizeBytes: target.sizeBytes,
                    filename: target == first ? row?.stream.behaviorHints?.filename : nil),
                  !Task.isCancelled else { continue }
            let fileID = file.id
            // A missing tag must never make lookahead mint the currently
            // playing file again, or use one file for two planned episodes.
            guard !usedFiles.contains(fileID) else { continue }
            if let tag = DebridFilePicker.episodeTag(in: file.name) {
                guard !tag.combined, tag.season == target.season, tag.episode == target.episode else { continue }
            } else if target != first { continue }
            usedFiles.insert(fileID)
            var entry = await linkCache.entry(for: key, playbackKey: target.playbackKey)
            if entry?.fileID != fileID || entry?.torrentID != torrentID ||
                (entry?.playbackKey != nil && entry?.playbackKey != target.playbackKey) { entry = nil }
            // The batch minted this episode by name one episode earlier; the
            // discovered row now has an exact key. Same file: reuse it.
            if entry == nil, target.fileIdx != nil {
                let byName = DebridResolveKey.make(hash: current.hash, fileIdx: nil, season: target.season,
                                                   episode: target.episode, account: account)
                if let earlier = await linkCache.entry(for: byName, playbackKey: target.playbackKey),
                   !Task.isCancelled, earlier.torrentID == torrentID, earlier.fileID == fileID,
                   earlier.playbackKey == nil || earlier.playbackKey == target.playbackKey,
                   !needsMint(earlier, now: now(), lifetime: DebridLinkCache.linkLifetime) {
                    await linkCache.store(earlier, for: key)
                    entry = earlier
                    outcome.reused += 1
                }
            }
            if needsMint(entry, now: now(), lifetime: DebridLinkCache.linkLifetime) {
                let refresh = entry != nil
                guard !Task.isCancelled, await shouldContinue() else { break }
                guard let fresh = await resolver.prepareKnown(
                    key: key, torrentID: torrentID, fileID: fileID, budgetKey: target.playbackKey,
                    playbackKey: target.playbackKey, refresh: refresh, provider: provider, sizeBytes: file.sizeBytes
                ) else { continue }
                entry = fresh
                if refresh { outcome.refreshed += 1 } else { outcome.minted += 1 }
            }
            if target == first, let entry, !Task.isCancelled, let url = QuickStart.linkURL(Stream(url: entry.url)) {
                var byteKey = NvpDaemonClient.cacheKey(hash: current.hash, fileIdx: target.fileIdx, size: target.sizeBytes)
                var size = target.sizeBytes
                if SeasonPackKeys.isFileAgnostic(byteKey) {
                    size = entry.sizeBytes
                    byteKey = SeasonPackKeys.byteCacheKey(hash: current.hash, torrentID: torrentID,
                        fileID: fileID, sizeBytes: size, account: account ?? "")
                }
                outcome.warmKey = byteKey
                outcome.warmURL = url
                // Hand off the first file before the secondary mint. The
                // driver schedules daemon work independently of this loop.
                await onReady?(Ready(key: byteKey, url: url, sizeBytes: size))
            }
        }
        return (outcome, files)
    }
}

/// Per-playback driver, ticked by the next-episode prefetcher's telemetry
/// sample (no timers: a hidden or stopped player does nothing).
@MainActor
final class ZeroWaitEpisodes {
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var lastPlan: String?
    private var lastRun = Date.distantPast
    private var files: (scope: PlaybackSourceAttempt.Scope, hash: String, torrent: String, list: [DebridFile])?
    private let linkCache: DebridLinkCache
    private let resolver: SpeculativeResolver
    private let slot: PlaybackWarmSlot

    init(linkCache: DebridLinkCache = .shared, resolver: SpeculativeResolver = .shared,
         slot: PlaybackWarmSlot? = nil) {
        self.linkCache = linkCache
        self.resolver = resolver
        self.slot = slot ?? PlaybackWarmSlot()
    }

    /// Keep a head already admitted for this episode across a brief pause.
    /// No more lookahead requests should follow while playback is stalled.
    func suspend() {
        if slot.cancelPending() { lastRun = .distantPast }
        cancelLookup()
    }

    private func cancelLookup() {
        guard let task else { return }
        generation &+= 1
        task.cancel()
        self.task = nil
        lastRun = .distantPast
    }

    func reset() { reset(keeping: nil) }

    func reset(keeping playbackKey: String?) {
        cancelLookup()
        if let playbackKey, playbackKey == lastPlan { slot.handOff() }
        else { slot.cancel() }
        lastPlan = nil
        lastRun = .distantPast
    }

    func isDue(_ plan: NextEpisodePlan, now: Date = Date()) -> Bool {
        lastPlan != plan.playbackKey || (task == nil && now.timeIntervalSince(lastRun) >= ZeroWaitPlan.recheckInterval)
    }

    func prime(identity: PlaybackIdentity, plan: NextEpisodePlan, row: ScoredStream?, now: Date = Date()) {
        guard isDue(plan, now: now) else { return }
        if lastPlan != plan.playbackKey { reset() }
        lastPlan = plan.playbackKey
        lastRun = now
        let scope = PlaybackSourceAttempt.Scope.current
        guard identity.cacheKey != nil, let row, row.stream.availability.canStartAutomatically,
              identity.sourceAttempt.map({ $0.scope == scope }) != false,
              !Settings.shared.playback.externalPlayerEnabled,
              !(Settings.shared.playback.torrent.enabled && TorrentSource.identity(row.stream) != nil),
              !RejectedPlaybackSources.shared.excludes(row.stream, scope: scope) else {
            slot.cancel()
            return
        }

        // A selected HTTP row will open its own URL, even if it also carries
        // a hash. Warming a different provider URL would waste a cache title.
        if let url = QuickStart.linkURL(row.stream) {
            let source = PlayerBridge.nextSource(row, plan: plan)
            let key = PlayerBridge.byteCacheKey(itemID: plan.itemID, season: plan.season,
                                                episode: plan.episode, source: source)
            guard key != identity.cacheKey else { slot.cancel(); return }
            slot.start(.init(kind: .next, scope: scope, key: key, url: url,
                             durationSeconds: source.durationSeconds ?? identity.durationSeconds,
                             sizeBytes: row.stream.exactSizeBytes, playbackKey: plan.playbackKey))
            return
        }

        guard row.stream.url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
              row.stream.siloSelection == nil, DebridLinkCache.linkLifetime > 0,
              let current = ZeroWaitPlan.current(daemonKey: identity.cacheKey, season: identity.season, episode: identity.episode),
              ZeroWaitPlan.samePack(current, row: row), let provider = Settings.shared.makeDebridProvider()
        else { slot.cancel(); return }
        let targets = ZeroWaitPlan.targets(plan, row: row)
        let account = (provider as? TorBoxClient)?.cacheAccount
        let known = files?.scope == scope && files?.hash == current.hash ? files : nil
        let duration = identity.durationSeconds
        let linkCache = linkCache, resolver = resolver
        generation &+= 1
        let epoch = generation
        let deliver: @Sendable (ZeroWaitPlan.Ready) async -> Void = { [weak self] ready in
            await self?.warm(ready, duration: duration, scope: scope, epoch: epoch)
        }
        task = Task { [weak self] in
            let (outcome, list) = await ZeroWaitPlan.run(
                current: current, row: row, targets: targets, provider: provider, account: account,
                linkCache: linkCache, resolver: resolver, files: known?.list, cachedTorrentID: known?.torrent,
                shouldContinue: { await MainActor.run { scope == .current && Settings.shared.playback.preloadNextEpisodeSources } },
                onReady: deliver
            )
            guard let self, !Task.isCancelled, generation == epoch else { return }
            task = nil
            guard scope == .current else { slot.cancel(); return }
            if let list, let torrent = outcome.torrentID { files = (scope, current.hash, torrent, list) }
        }
    }

    private func warm(_ ready: ZeroWaitPlan.Ready, duration: Double?, scope: PlaybackSourceAttempt.Scope, epoch: UInt64) {
        guard !Task.isCancelled, generation == epoch, scope == .current,
              Settings.shared.playback.preloadNextEpisodeSources,
              !RejectedPlaybackSources.shared.excludes(Stream(url: ready.url), scope: scope) else { return }
        slot.start(.init(kind: .next, scope: scope, key: ready.key, url: ready.url,
                         durationSeconds: duration, sizeBytes: ready.sizeBytes))
    }
}
