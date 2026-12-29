import Foundation

// MARK: - Season-pack next episode
//
// When an episode plays from a TorBox torrent that already sits in the account
// (a season pack), the next episode is usually another file of that torrent.
// Up next and EOF autoplay then play that file directly: no addon discovery,
// no checkcached/createtorrent, one `requestdl` (none when it was pre-minted).
// If that file fails to start, the ordinary discovery path takes over once.
//
// Safety:
// - Only the torrent already playing is used, verified by torrent ID and hash.
// - Only a file with a standalone tag for exactly the planned episode, unique
//   in the pack, qualifies. Combined files (S01E02E03), samples, specials (S0)
//   and ambiguous packs fall back to discovery.
// - Everything is bound to the playback scope (profile, signed-in account and
//   the TorBox account digest) and to the current playback generation.
// - A pack carries the resolver account digest, never an API key or a URL.
//   Nothing here is persisted except ordinary `DebridLinkCache` entries.

extension Stream {
    /// The addon's torrent file index, only when it is usable (non-negative):
    /// the top-level `fileIdx`, else `behaviorHints.fileIdx`. Without either,
    /// episode playback resolves by tag (`DebridFilePicker.episodeFile`) and
    /// keys by episode, never by guessing the largest file.
    var debridFileIdx: Int? {
        if let fileIdx, fileIdx >= 0 { return fileIdx }
        if let hinted = behaviorHints?.fileIdx, hinted >= 0 { return hinted }
        return nil
    }

    func debridSelection(season: Int?, episode: Int?) -> ResolvedPlaybackFile.Selection? {
        guard let infoHash else { return nil }
        return .init(hash: infoHash, fileIdx: debridFileIdx, season: season, episode: episode,
                     sizeBytes: exactSizeBytes, filename: behaviorHints?.filename)
    }
}

/// Why Up next picked its source (internal: telemetry and tests). The Up next
/// card never shows it; the viewer chose a card without match reasons.
enum NextEpisodeReason: String, Sendable {
    case samePack = "Same pack"
    case sameRelease = "Same release"
    case bestMatch = "Best match"
}

/// A verified debrid torrent and the file actually being played.
struct DebridEpisodePack: Equatable, Sendable {
    /// Lowercased info hash.
    let hash: String
    let torrentID: String
    /// `DebridResolveKey.account` digest of the TorBox key it was read with.
    let account: String
    let files: [DebridFile]
    let playingFileID: Int

    init(hash: String, torrentID: String, account: String, files: [DebridFile], playingFileID: Int) {
        self.hash = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.torrentID = torrentID
        self.account = account
        self.files = files
        self.playingFileID = playingFileID
    }

    /// The pack file for `plan`, or nil unless the pack names it unambiguously
    /// and the file playing now is exactly the plan's previous episode.
    /// Async so the tag scan of a long file list runs off the main actor.
    func nextFile(for plan: NextEpisodePlan, account: String) async -> DebridFile? {
        guard self.account == account, let season = plan.season, season > 0,
              let episode = plan.episode, episode > 0,
              let previousSeason = plan.previousSeason, previousSeason > 0,
              let previousEpisode = plan.previousEpisode,
              files.filter({ $0.id == playingFileID }).count == 1 else { return nil }
        let playable = DebridFilePicker.playableVideos(in: files)
        guard let current = playable.first(where: { $0.id == playingFileID }),
              let currentTag = DebridFilePicker.episodeTag(in: current.name),
              currentTag.season == previousSeason, currentTag.episode == previousEpisode,
              !currentTag.combined else { return nil }
        let matches = playable.filter { file in
            guard let tag = DebridFilePicker.episodeTag(in: file.name) else { return false }
            return tag.season == season && tag.episode == episode
        }
        guard matches.count == 1, let file = matches.first, file.id != playingFileID,
              files.filter({ $0.id == file.id }).count == 1,
              DebridFilePicker.episodeTag(in: file.name)?.combined == false else { return nil }
        return file
    }

    /// A source identity for one pack file: the full path keeps it distinct
    /// from every other file of the same hash in `RejectedPlaybackSources`.
    func stream(for file: DebridFile, bingeGroup: String? = nil) -> Stream {
        var hints = BehaviorHints()
        hints.filename = file.name
        hints.videoSize = file.sizeBytes.flatMap { $0 > 0 ? $0 : nil }
        hints.bingeGroup = bingeGroup
        return Stream(infoHash: hash, behaviorHints: hints)
    }

    func playing(_ file: DebridFile) -> Self {
        Self(hash: hash, torrentID: torrentID, account: account, files: files, playingFileID: file.id)
    }

    /// The `DebridLinkCache` key playback of `plan` resolves through: the
    /// pack stream has no addon index, so it is the by-episode key.
    func linkKey(for plan: NextEpisodePlan) -> String {
        DebridResolveKey.make(hash: hash, fileIdx: nil, season: plan.season, episode: plan.episode, account: account)
    }

    /// The nvp byte-cache key playback of `file` will use.
    func byteCacheKey(for file: DebridFile) -> String {
        if let size = file.sizeBytes, size > 0, files.contains(where: { $0.id != file.id && $0.sizeBytes == size }) {
            return DebridResolveKey.mediaCacheKey(hash: hash, torrentID: torrentID, fileID: file.id,
                                                   account: account, sizeBytes: size)
        }
        return SeasonPackKeys.byteCacheKey(hash: hash, torrentID: torrentID, fileID: file.id,
                                           sizeBytes: file.sizeBytes, account: account)
    }
}

enum SeasonPackKeys {
    /// The nvp byte-cache key for a provider file whose addon gave no index.
    /// With an exact size it is the key an addon row with that size produces
    /// (same bytes, shared warm cache); without one, a per-file digest.
    static func byteCacheKey(hash: String, torrentID: String, fileID: Int, sizeBytes: Int64?, account: String) -> String {
        guard let hash = ResolvedPlaybackFile.normalizedHash(hash), !torrentID.isEmpty, fileID >= 0 else { return "" }
        if let sizeBytes, sizeBytes > 0 {
            return NvpDaemonClient.cacheKey(hash: hash, fileIdx: nil, size: sizeBytes)
        }
        return DebridResolveKey.mediaCacheKey(hash: hash, torrentID: torrentID, fileID: fileID, account: account)
    }

    /// `hash/-/-`: the key names no file, so every episode of a pack would
    /// share one nvp cache entry.
    static func isFileAgnostic(_ key: String?) -> Bool {
        guard let parts = key?.split(separator: "/", omittingEmptySubsequences: false), parts.count == 3 else { return false }
        return parts[1] == "-" && parts[2] == "-"
    }
}

/// Per-player season-pack state. Everything is reset with the playback
/// generation (`PlayerBridge.cancelUpNext`), and no timer runs: work happens on
/// a playback start, a telemetry tick in the preload window, or a Next.
@MainActor
final class SeasonPackAdvance {
    typealias Scope = PlaybackSourceAttempt.Scope

    struct Choice: Equatable, Sendable {
        let pack: DebridEpisodePack
        let file: DebridFile
        let plan: NextEpisodePlan
        let scope: Scope
    }

    struct Fallback: Equatable, Sendable {
        let plan: NextEpisodePlan
        let prior: EpisodeReleaseGroup?
        let scope: Scope
    }

    /// Injected so tests drive every path with fixtures and no network.
    struct Dependencies {
        /// The configured TorBox account digest; nil when TorBox is not the provider.
        var account: @MainActor () -> String?
        var currentScope: @MainActor () -> Scope
        /// Read-only `mylist?id=`.
        var torrent: @Sendable (_ torrentID: String) async -> DebridTorrent?
        /// `requestdl` for one file (TorBoxClient answers a recent mint from its cache).
        var mint: @Sendable (_ torrentID: String, _ fileID: Int) async throws -> URL
        /// Pre-mint through the hover/zero-wait budget (`SpeculativeResolver.prepareKnown`).
        var preMint: @Sendable (_ key: String, _ torrentID: String, _ fileID: Int,
                                _ playbackKey: String, _ refresh: Bool) async -> DebridLinkEntry?
        /// nvp warm of the next file's head and seek index.
        var warm: @Sendable (_ key: String, _ url: String, _ durationSeconds: Double?, _ sizeBytes: Int64?) async -> Bool
        var excludes: @MainActor (Stream, Scope) -> Bool
        var linkCache: DebridLinkCache
        var now: @Sendable () -> Date

        static var live: Dependencies {
            Dependencies(
                account: { (Settings.shared.makeDebridProvider() as? TorBoxClient)?.cacheAccount },
                currentScope: { .current },
                torrent: { torrentID in
                    guard let provider = await MainActor.run(body: { Settings.shared.makeDebridProvider() as? TorBoxClient })
                    else { return nil }
                    return try? await provider.torrent(torrentID: torrentID)
                },
                mint: { torrentID, fileID in
                    guard let provider = await MainActor.run(body: { Settings.shared.makeDebridProvider() as? TorBoxClient })
                    else { throw DebridError.torboxKeyRemoved }
                    return try await provider.requestDownloadURL(torrentID: torrentID, fileID: fileID)
                },
                preMint: { key, torrentID, fileID, playbackKey, refresh in
                    guard let provider = await MainActor.run(body: { Settings.shared.makeDebridProvider() as? TorBoxClient })
                    else { return nil }
                    return await SpeculativeResolver.shared.prepareKnown(
                        key: key, torrentID: torrentID, fileID: fileID, budgetKey: playbackKey,
                        playbackKey: playbackKey, refresh: refresh, provider: provider)
                },
                warm: { key, url, duration, size in
                    let daemon = NvpDaemonClient.shared
                    guard await daemon.isAvailable() else { return false }
                    return await daemon.warmNext(key: key, url: url, durationSeconds: duration, sizeBytes: size)
                },
                excludes: { RejectedPlaybackSources.shared.excludes($0, scope: $1) },
                linkCache: .shared,
                now: { Date() }
            )
        }
    }

    private let deps: Dependencies
    private var epoch: UInt64 = 0
    private var lookup: Task<Choice?, Never>?
    private var lookupFinished = true
    private(set) var choice: Choice?
    private(set) var fallback: Fallback?
    private var warmTask: Task<Void, Never>?
    private var lastWarm: (playbackKey: String, at: Date)?
    private var warmed: String?
    private(set) var issuedWarmKey: String?
    /// The last verified file list, so the next episode of the same pack needs
    /// no second `mylist` read. In memory only.
    private var knownFiles: (account: String, torrentID: String, hash: String, files: [DebridFile])?

    init(dependencies: Dependencies? = nil) {
        deps = dependencies ?? .live
    }

    var byteKeys: ResolvedPlaybackFile.KeySpace { deps.linkCache.byteKeys }

    private func byteCacheKey(for choice: Choice, providerSize: Int64?) -> String? {
        let plan = choice.plan
        guard let selected = choice.pack.stream(for: choice.file).debridSelection(
            season: plan.season, episode: plan.episode) else { return nil }
        return ResolvedPlaybackFile.provider(selected, scope: choice.scope, playbackKey: plan.playbackKey,
            torrentID: choice.pack.torrentID, fileID: choice.file.id, providerSize: providerSize,
            entryPlaybackKey: plan.playbackKey, keys: byteKeys)?.cacheKey
    }

    /// True while a lookup started for this playback is still reading the pack.
    var isLookingUp: Bool { lookup != nil && !lookupFinished }

    func reset() {
        epoch &+= 1
        lookup?.cancel()
        lookup = nil
        lookupFinished = true
        choice = nil
        fallback = nil
        warmTask?.cancel()
        warmTask = nil
        lastWarm = nil
        issuedWarmKey = nil
        // `warmed` and `knownFiles` survive on purpose: Next resets the player
        // before it plays the warmed file of the same pack.
    }

    /// Called once the current episode's TorBox file is known. `files` is the
    /// list from the add that just happened, when there was one.
    func prepare(identity: PlaybackIdentity, hash: String, torrentID: String, fileID: Int,
                 files: [DebridFile]?, scope: Scope) {
        guard let plan = identity.nextEpisode, fileID >= 0, !torrentID.isEmpty,
              let account = deps.account(), account == scope.resolverAccount,
              identity.sourceAttempt?.scope == scope else { return }
        let normalized = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        lookup?.cancel()
        choice = nil
        warmTask?.cancel()
        warmTask = nil
        lastWarm = nil
        issuedWarmKey = nil
        epoch &+= 1
        let epoch = epoch
        lookupFinished = false
        let known: [DebridFile]? = {
            if let files, !files.isEmpty { return files }
            guard let cached = knownFiles, cached.account == account, cached.torrentID == torrentID,
                  cached.hash == normalized else { return nil }
            return cached.files
        }()
        let deps = deps
        lookup = Task { [weak self] in
            defer { if self?.epoch == epoch { self?.lookupFinished = true } }
            var list = known
            if list == nil {
                guard let torrent = await deps.torrent(torrentID), torrent.id == torrentID,
                      torrent.hash.map({ $0.caseInsensitiveCompare(normalized) == .orderedSame }) != false,
                      !torrent.files.isEmpty else { return nil }
                list = torrent.files
            }
            guard let list, !Task.isCancelled, let owner = self, owner.epoch == epoch,
                  deps.currentScope() == scope, deps.account() == account else { return nil }
            owner.knownFiles = (account, torrentID, normalized, list)
            let pack = DebridEpisodePack(hash: normalized, torrentID: torrentID, account: account,
                                         files: list, playingFileID: fileID)
            let file = await pack.nextFile(for: plan, account: account)
            guard let file, !Task.isCancelled, owner.epoch == epoch, deps.currentScope() == scope else { return nil }
            let found = Choice(pack: pack, file: file, plan: plan, scope: scope)
            owner.choice = found
            return found
        }
    }

    /// The pack file for `plan`, if the lookup finished with one that is still
    /// valid for `scope`: same TorBox account, not rejected this session.
    func ready(for plan: NextEpisodePlan, scope: Scope) -> Choice? {
        guard let choice, choice.plan.playbackKey == plan.playbackKey, choice.plan.videoID == plan.videoID,
              choice.scope == scope, deps.account() == choice.pack.account,
              !deps.excludes(choice.pack.stream(for: choice.file), scope) else { return nil }
        return choice
    }

    /// Waits for a lookup still in flight (one `mylist` read at most).
    func awaitChoice(for plan: NextEpisodePlan, scope: Scope) async -> Choice? {
        if let lookup { _ = await lookup.value }
        return ready(for: plan, scope: scope)
    }

    func reason(for plan: NextEpisodePlan, scope: Scope) -> NextEpisodeReason? {
        ready(for: plan, scope: scope) == nil ? nil : .samePack
    }

    /// The link for a choice: a fresh cached one for exactly this file, else a
    /// mint. Stored under the pack's by-episode key, so the ordinary resolve
    /// path consumes it and keeps the torrent and file IDs.
    func link(for choice: Choice) async throws -> DebridLinkEntry {
        let key = choice.pack.linkKey(for: choice.plan)
        if let entry = await deps.linkCache.entry(for: key, playbackKey: choice.plan.playbackKey),
           entry.torrentID == choice.pack.torrentID, entry.fileID == choice.file.id,
           ResumePlaybackCoordinator.canReuse(entry, for: choice.plan.playbackKey, now: deps.now()) {
            return entry
        }
        let url = try await deps.mint(choice.pack.torrentID, choice.file.id)
        try Task.checkCancellation()
        guard deps.account() == choice.pack.account else { throw DebridError.torboxKeyRemoved }
        let entry = DebridLinkEntry(torrentID: choice.pack.torrentID, fileID: choice.file.id,
                                    url: url.absoluteString, mintedAt: deps.now(),
                                    playbackKey: choice.plan.playbackKey, sizeBytes: choice.file.sizeBytes)
        await deps.linkCache.store(entry, for: key)
        return entry
    }

    /// Zero-wait for a pack advance, ticked from telemetry inside the preload
    /// window: pre-mint the next file (and the one after it) through the shared
    /// budget and let nvp prepare the next file's head. One pass per plan per
    /// `ZeroWaitPlan.recheckInterval`, never two at once.
    func prewarm(for plan: NextEpisodePlan, scope: Scope, durationSeconds: Double?) {
        guard warmTask == nil, let choice = ready(for: plan, scope: scope) else { return }
        let now = deps.now()
        if let lastWarm, lastWarm.playbackKey == plan.playbackKey,
           now.timeIntervalSince(lastWarm.at) < ZeroWaitPlan.recheckInterval { return }
        lastWarm = (plan.playbackKey, now)
        let epoch = epoch
        let deps = deps
        warmTask = Task { [weak self] in
            defer { if self?.epoch == epoch { self?.warmTask = nil } }
            var targets: [(plan: NextEpisodePlan, file: DebridFile)] = [(choice.plan, choice.file)]
            if ZeroWaitPlan.batch > 1, let following = choice.plan.following,
               let file = await choice.pack.playing(choice.file).nextFile(for: following, account: choice.pack.account) {
                targets.append((following, file))
            }
            for (index, target) in targets.enumerated() {
                guard !Task.isCancelled, self?.epoch == epoch, deps.currentScope() == scope,
                      deps.account() == choice.pack.account else { return }
                let key = choice.pack.linkKey(for: target.plan)
                var entry = await deps.linkCache.entry(for: key, playbackKey: target.plan.playbackKey)
                if entry?.torrentID != choice.pack.torrentID || entry?.fileID != target.file.id { entry = nil }
                if ZeroWaitPlan.needsMint(entry, now: deps.now(), lifetime: DebridLinkCache.linkLifetime) {
                    entry = await deps.preMint(key, choice.pack.torrentID, target.file.id,
                                               target.plan.playbackKey, entry != nil)
                }
                guard index == 0, let entry, !Task.isCancelled, let owner = self, owner.epoch == epoch,
                      deps.currentScope() == scope, deps.account() == choice.pack.account,
                      entry.torrentID == choice.pack.torrentID, entry.fileID == target.file.id,
                      entry.sizeBytes == nil || target.file.sizeBytes == nil || entry.sizeBytes == target.file.sizeBytes,
                      ResumePlaybackCoordinator.canReuse(entry, for: target.plan.playbackKey, now: deps.now()),
                      let byteKey = owner.byteCacheKey(for: choice, providerSize: entry.sizeBytes) else { continue }
                let marker = byteKey + PlaybackSourceAttempt.measurementTag(url: entry.url, scope: scope)
                owner.issuedWarmKey = byteKey
                let size = entry.sizeBytes.flatMap { $0 > 0 ? $0 : nil } ?? target.file.sizeBytes
                if owner.warmed != marker,
                   await deps.warm(byteKey, entry.url, durationSeconds, size),
                   owner.epoch == epoch {
                    owner.warmed = marker
                }
            }
        }
    }

    /// Armed right after a pack file starts. A startup failure then runs the
    /// discovery path once instead of failing the player.
    func armFallback(plan: NextEpisodePlan, prior: EpisodeReleaseGroup?, scope: Scope) {
        fallback = Fallback(plan: plan, prior: prior, scope: scope)
    }

    func clearFallback() { fallback = nil }

    func takeFallback(scope: Scope) -> Fallback? {
        guard let fallback, fallback.scope == scope else {
            self.fallback = nil
            return nil
        }
        self.fallback = nil
        return fallback
    }
}
