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
                                 fileIdx: first ? row?.stream.fileIdx : nil,
                                 sizeBytes: first ? row?.stream.exactSizeBytes : nil,
                                 playbackKey: current.playbackKey))
            step = current.following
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
    }

    /// One pass: mint/refresh/reuse every target's link. Pure dependencies so
    /// tests drive it with a mock provider.
    static func run(
        current: Current, row: ScoredStream?, targets: [Target], provider: DebridProvider,
        account: String?, linkCache: DebridLinkCache, resolver: SpeculativeResolver,
        files cachedFiles: [DebridFile]?, now: @Sendable () -> Date = { Date() }
    ) async -> (Outcome, files: [DebridFile]?) {
        var outcome = Outcome()
        guard samePack(current, row: row), let first = targets.first else { return (outcome, cachedFiles) }
        let currentKey = DebridResolveKey.make(hash: current.hash, fileIdx: current.fileIdx,
                                               season: current.season, episode: current.episode, account: account)
        guard let torrentID = await linkCache.entry(for: currentKey)?.torrentID, !torrentID.isEmpty else {
            return (outcome, cachedFiles)
        }
        var files = cachedFiles
        if files == nil { files = (try? await provider.torrent(torrentID: torrentID))?.files }
        guard let files, !files.isEmpty else { return (outcome, nil) }

        for target in targets {
            if Task.isCancelled { break }
            let key = DebridResolveKey.make(hash: current.hash, fileIdx: target.fileIdx,
                                            season: target.season, episode: target.episode, account: account)
            guard let fileID = DebridFilePicker.select(files: files, fileIdx: target.fileIdx, season: target.season,
                                                       episode: target.episode, sizeBytes: target.sizeBytes)?.id else { continue }
            var entry = await linkCache.entry(for: key)
            if entry?.fileID != fileID { entry = nil }
            // The batch minted this episode by name one episode earlier; the
            // discovered row now has an exact key. Same file: reuse it.
            if entry == nil, target.fileIdx != nil {
                let byName = DebridResolveKey.make(hash: current.hash, fileIdx: nil, season: target.season,
                                                   episode: target.episode, account: account)
                if let earlier = await linkCache.entry(for: byName), earlier.torrentID == torrentID,
                   earlier.fileID == fileID, !needsMint(earlier, now: now(), lifetime: DebridLinkCache.linkLifetime) {
                    await linkCache.store(earlier, for: key)
                    entry = earlier
                    outcome.reused += 1
                }
            }
            if needsMint(entry, now: now(), lifetime: DebridLinkCache.linkLifetime) {
                let refresh = entry != nil
                guard let fresh = await resolver.prepareKnown(
                    key: key, torrentID: torrentID, fileID: fileID, budgetKey: target.playbackKey,
                    playbackKey: target.playbackKey, refresh: refresh, provider: provider
                ) else { continue }
                entry = fresh
                if refresh { outcome.refreshed += 1 } else { outcome.minted += 1 }
            }
            if target == first, let entry {
                outcome.warmKey = NvpDaemonClient.cacheKey(hash: current.hash, fileIdx: target.fileIdx, size: target.sizeBytes)
                outcome.warmURL = entry.url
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
    private var lastPlan: String?
    private var lastRun = Date.distantPast
    /// The playing pack's file list, keyed by its info hash so a different
    /// pack never reuses it.
    private var files: (hash: String, list: [DebridFile])?
    private var warmed: String?
    private let linkCache: DebridLinkCache
    private let resolver: SpeculativeResolver

    init(linkCache: DebridLinkCache = .shared, resolver: SpeculativeResolver = .shared) {
        self.linkCache = linkCache
        self.resolver = resolver
    }

    func reset() {
        task?.cancel()
        task = nil
        lastPlan = nil
        lastRun = .distantPast
        // The nvp warm is kept on purpose: Next resets the prefetcher before
        // it plays the warmed episode. nvp's two-title limit bounds it.
    }

    /// Cheap check before the caller ranks rows: at most one pass per plan
    /// per minute, never two at once.
    func isDue(_ plan: NextEpisodePlan, now: Date = Date()) -> Bool {
        task == nil && !(lastPlan == plan.playbackKey && now.timeIntervalSince(lastRun) < ZeroWaitPlan.recheckInterval)
    }

    func prime(identity: PlaybackIdentity, plan: NextEpisodePlan, row: ScoredStream?, now: Date = Date()) {
        guard isDue(plan, now: now) else { return }
        // Recorded before the pack check, so a non-pack title is not
        // re-ranked on every one-second sample.
        lastPlan = plan.playbackKey
        lastRun = now
        guard let current = ZeroWaitPlan.current(daemonKey: identity.cacheKey, season: identity.season, episode: identity.episode),
              ZeroWaitPlan.samePack(current, row: row),
              let provider = Settings.shared.makeDebridProvider() else { return }
        let targets = ZeroWaitPlan.targets(plan, row: row)
        let account = (provider as? TorBoxClient)?.cacheAccount
        let known = files?.hash == current.hash ? files?.list : nil
        let duration = identity.durationSeconds
        let linkCache = linkCache, resolver = resolver
        task = Task { [weak self] in
            let (outcome, list) = await ZeroWaitPlan.run(
                current: current, row: row, targets: targets, provider: provider, account: account,
                linkCache: linkCache, resolver: resolver, files: known
            )
            guard let self, !Task.isCancelled else { return }
            if let list { self.files = (current.hash, list) }
            if outcome.minted + outcome.refreshed + outcome.reused > 0 {
                // Counts only: links carry the account key.
                print("zerowait: minted=\(outcome.minted) refreshed=\(outcome.refreshed) reused=\(outcome.reused)")
            }
            if let key = outcome.warmKey, let url = outcome.warmURL, self.warmed != key + url.suffix(8) {
                let daemon = NvpDaemonClient.shared
                if await daemon.isAvailable(), await daemon.warmNext(key: key, url: url, durationSeconds: duration,
                                                                    sizeBytes: targets.first?.sizeBytes) {
                    self.warmed = key + url.suffix(8)
                }
            }
            self.task = nil
        }
    }
}
