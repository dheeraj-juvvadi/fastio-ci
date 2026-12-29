import Foundation
import Combine

extension PlaybackSourceAttempt.Scope {
    /// Also catches A -> B -> A while a cache or addon is suspended. A
    /// comparison of the final scope alone cannot see that transition.
    @MainActor static func observeChanges(_ changed: @escaping @MainActor () -> Void) -> AnyCancellable {
        let profile = Settings.shared.$activeProfileID.removeDuplicates().dropFirst().map { _ in () }
        let account = AuthStore.shared.$state.map(\.userId).removeDuplicates().dropFirst().map { _ in () }
        let resolver = DebridStore.shared.$settings.map { settings in
            [settings.enabled ? settings.providerID : "", DebridResolveKey.account(settings.torboxAPIKey)]
        }.removeDuplicates().dropFirst().map { _ in () }
        return Publishers.Merge3(profile, account, resolver).sink { _ in changed() }
    }
}

/// A warm is scoped to the same account, bytes and position as the open that
/// will adopt it. The URL stays in memory only, never in the daemon cache key.
struct PlaybackWarmTarget: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case details
        case resume(bytes: Int)
        case next
        case opening
    }

    let kind: Kind
    let scope: PlaybackSourceAttempt.Scope
    let key: String
    let url: String
    var at: Double = 0
    var durationSeconds: Double?
    var sizeBytes: Int64?
    var playbackKey: String? = nil

    func matches(_ other: Self) -> Bool {
        key == other.key && url == other.url && scope == other.scope && at == other.at
            && playbackKey == other.playbackKey && sizeBytes == other.sizeBytes
    }

    func sameRequest(as other: Self) -> Bool {
        matches(other) && kind == other.kind
    }

    var validForDaemon: Bool {
        guard ResolvedPlaybackFile.isValidKey(key), at.isFinite, at >= 0,
              QuickStart.linkURL(Stream(url: url)) != nil else { return false }
        if let sizeBytes { return sizeBytes > 0 && key.hasSuffix("/\(sizeBytes)") }
        return true
    }

    static func direct(kind: Kind, scope: PlaybackSourceAttempt.Scope, stream: Stream,
                       playbackKey: String, at: Double, durationSeconds: Double?) -> Self? {
        guard at.isFinite, at >= 0, let url = QuickStart.linkURL(stream),
              let file = ResolvedPlaybackFile.direct(scope: scope, playbackKey: playbackKey,
                  hash: stream.infoHash, fileIdx: stream.debridFileIdx, sizeBytes: stream.exactSizeBytes,
                  linkDigest: ResolvedPlaybackFile.linkDigest(stream)) else { return nil }
        return Self(kind: kind, scope: scope, key: file.cacheKey, url: url, at: at,
                    durationSeconds: durationSeconds, sizeBytes: file.sizeBytes, playbackKey: playbackKey)
    }

    /// Resolve exactly as PlayerBridge does, including the per-file fallback
    /// when a season pack did not advertise an index or an exact size.
    static func resolved(kind: Kind, scope: PlaybackSourceAttempt.Scope, entry: DebridLinkEntry,
                         hash: String, fileIdx: Int?, season: Int?, episode: Int?, sizeBytes: Int64?,
                         playbackKey: String, at: Double = 0, durationSeconds: Double? = nil,
                         now: Date = Date(), keys: ResolvedPlaybackFile.KeySpace = DebridLinkCache.shared.byteKeys) -> Self? {
        guard at.isFinite, at >= 0, ResumePlaybackCoordinator.canReuse(entry, for: playbackKey, now: now),
              let url = QuickStart.linkURL(Stream(url: entry.url)),
              let selection = ResolvedPlaybackFile.Selection(hash: hash, fileIdx: fileIdx, season: season,
                                                             episode: episode, sizeBytes: sizeBytes),
              let file = ResolvedPlaybackFile.provider(selection, scope: scope, playbackKey: playbackKey,
                  torrentID: entry.torrentID, fileID: entry.fileID, providerSize: entry.sizeBytes,
                  entryPlaybackKey: entry.playbackKey, keys: keys) else { return nil }
        return Self(kind: kind, scope: scope, key: file.cacheKey, url: url, at: at,
                    durationSeconds: durationSeconds, sizeBytes: file.sizeBytes, playbackKey: playbackKey)
    }
}

/// One replaceable request, including the time spent waiting for nvp. The
/// owner remains attached after admission so navigation can also discard work
/// already running inside the daemon. A click transfers that work to open.
@MainActor
final class PlaybackWarmSlot {
    typealias Send = @MainActor @Sendable (PlaybackWarmTarget, UUID) async -> Bool
    typealias Discard = @Sendable (String, UUID) async -> Void
    enum Skip: Hashable, Sendable {
        case cancelled, unavailable, staleScope, externalPlayer, playing, duplicate, recent, budget
    }
    enum Rejection: Hashable, Sendable { case invalidTarget, excludedSource, daemon }
    enum Outcome: Equatable, Sendable {
        case admitted
        case skipped(Skip)
        case rejected(Rejection)
    }
    typealias Completion = @MainActor @Sendable (Outcome) -> Void

    private struct Request {
        let target: PlaybackWarmTarget
        let owner: UUID
        let task: Task<Void, Never>
        let completion: Completion?
        var admitted = false
    }
    private var request: Request?
    private let send: @MainActor @Sendable (PlaybackWarmTarget, UUID) async -> Outcome
    private let discard: Discard

    init(send: Send? = nil,
         discard: @escaping Discard = { key, owner in
             await NvpDaemonClient.shared.discardWarm(key: key, owner: owner)
         }) {
        if let send {
            self.send = { target, owner in
                await send(target, owner) ? .admitted : .rejected(.daemon)
            }
        } else {
            self.send = { target, owner in await PlaybackWarmSlot.submit(target, owner: owner) }
        }
        self.discard = discard
    }

    private static func submit(_ target: PlaybackWarmTarget, owner: UUID) async -> Outcome {
        guard target.validForDaemon else { return .rejected(.invalidTarget) }
        let daemon = NvpDaemonClient.shared
        let available = target.kind == .opening ? true : await daemon.isAvailable()
        guard !Task.isCancelled else { return .skipped(.cancelled) }
        guard PlaybackSourceAttempt.Scope.current == target.scope else { return .skipped(.staleScope) }
        guard !Settings.shared.playback.externalPlayerEnabled else { return .skipped(.externalPlayer) }
        guard !RejectedPlaybackSources.shared.excludes(Stream(url: target.url), scope: target.scope)
        else { return .rejected(.excludedSource) }
        switch target.kind {
        case .details, .resume:
            guard !PlayerBridge.shared.isRunning else { return .skipped(.playing) }
        case .opening, .next: break
        }
        if available {
            return await daemon.prepareWarm(target, owner: owner) ? .admitted : .rejected(.daemon)
        }
        // The legacy helper is only for a missing daemon. A refusal must
        // never turn into a second request to the same provider.
        if case .resume = target.kind {
            return await NvpControl.shared.prefetchURL(target.url, seconds: target.at) ? .admitted : .skipped(.unavailable)
        }
        return .skipped(.unavailable)
    }

    @discardableResult
    func start(_ target: PlaybackWarmTarget, replaceAdmitted: Bool = false, completion: Completion? = nil) -> Bool {
        guard request?.target.sameRequest(as: target) != true || (replaceAdmitted && request?.admitted == true)
        else { return false }
        cancel()
        let owner = UUID()
        let task = Task { [weak self, send] in
            guard !Task.isCancelled else { return }
            let outcome = await send(target, owner)
            guard !Task.isCancelled, self?.request?.owner == owner else { return }
            if outcome == .admitted { self?.request?.admitted = true }
            else { self?.request = nil }
            completion?(outcome)
        }
        request = Request(target: target, owner: owner, task: task, completion: completion)
        return true
    }

    func cancel(keeping handoff: PlaybackWarmTarget? = nil) {
        guard let old = request else { return }
        request = nil
        old.task.cancel()
        if !old.admitted { old.completion?(.skipped(.cancelled)) }
        if let handoff, old.target.matches(handoff) { return }
        Task { [discard] in await discard(old.target.key, old.owner) }
    }

    func handOff() {
        cancel(keeping: request?.target)
    }

    @discardableResult
    func cancelPending() -> Bool {
        guard request?.admitted == false else { return false }
        cancel()
        return true
    }

    func cancelUnlessMatching(_ target: PlaybackWarmTarget) {
        if request?.target.sameRequest(as: target) != true { cancel() }
    }

    func holdsAdmission(for target: PlaybackWarmTarget) -> Bool {
        request?.admitted == true && request?.target.sameRequest(as: target) == true
    }

    func keepOnly(_ playbackKey: String) {
        if request?.target.playbackKey != playbackKey { cancel() }
    }
}

/// Details and source-row warms. Only admitted requests suppress the same
/// link and offset for ten minutes. Attempts still have a three/minute cap.
/// Hash-only autoplay uses the existing opt-in and speculative provider budget.
@MainActor
final class PlaybackWarmer {
    static let shared = PlaybackWarmer()

    struct Metrics {
        var attempted = 0
        var admitted = 0
        var skipped: [PlaybackWarmSlot.Skip: Int] = [:]
        var rejected: [PlaybackWarmSlot.Rejection: Int] = [:]
    }
    private(set) var metrics = Metrics()
    private var admittedAt: Date?
    private var recent: [Date] = []
    private var dwell: Task<Void, Never>?
    private var details: (id: String, name: String, type: MediaType, scope: PlaybackSourceAttempt.Scope)?
    private let slot: PlaybackWarmSlot
    private let now: @MainActor () -> Date
    private var hover: (key: String, id: UUID)?

    init(slot: PlaybackWarmSlot? = nil, now: @escaping @MainActor () -> Date = { Date() }) {
        self.slot = slot ?? PlaybackWarmSlot()
        self.now = now
    }

    func detailsOpened(_ item: MediaItem) {
        let scope = PlaybackSourceAttempt.Scope.current
        guard details?.id != item.id || details?.type != item.type || details?.scope != scope else { return }
        detailsClosed()
        ContinueWatchingPrefetcher.shared.cancel()
        details = (item.id, item.name, item.type, scope)
        dwell = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard !Task.isCancelled, !PlayerBridge.shared.isRunning,
                  PlaybackSourceAttempt.Scope.current == scope,
                  let (stream, source) = await ResumePlaybackCoordinator.cachedSource(for: item),
                  !Task.isCancelled, self?.details?.id == item.id, self?.details?.scope == scope else { return }
            self?.dwell = nil
            self?.warm(stream: stream, source: source, itemID: item.id,
                       mediaType: item.type, season: source.season, episode: source.episode)
        }
    }

    func detailsClosed() {
        details = nil
        let player = PlayerBridge.shared
        if player.isRunning, let playing = player.nowPlaying {
            // A hash click closes the picker before its asynchronous lookup
            // returns. Keep that title until startDaemon verifies the URL.
            selecting(playing.key)
            return
        }
        stopBrowsing()
        Task { await SpeculativeResolver.shared.cancelPending() }
    }

    func stopBrowsing(keeping handoff: PlaybackWarmTarget? = nil) {
        dwell?.cancel()
        dwell = nil
        hover = nil
        slot.cancel(keeping: handoff)
    }

    func selecting(_ key: String) {
        dwell?.cancel()
        dwell = nil
        hover = nil
        slot.keepOnly(key)
    }

    /// The hover resolver supplies only an account-scoped link. Match it to
    /// the visible episode again before allowing any speculative media I/O.
    func beginHover(key: String, playbackKey: String?, season: Int?, episode: Int?, account: String?) -> UUID? {
        guard let details, !PlayerBridge.shared.isRunning, details.scope == .current,
              account == details.scope.resolverAccount,
              playbackKey == WatchHistory.key(itemID: details.id, season: season, episode: episode) else { return nil }
        if let hover, hover.key == key { return hover.id }
        stopBrowsing()
        let id = UUID()
        hover = (key, id)
        return id
    }

    func resolvedHover(_ id: UUID, entry: DebridLinkEntry, hash: String, fileIdx: Int?,
                       season: Int?, episode: Int?, sizeBytes: Int64?, startFromBeginning: Bool = false,
                       durationSeconds: Double? = nil,
                       keys: ResolvedPlaybackFile.KeySpace = DebridLinkCache.shared.byteKeys) {
        guard hover?.id == id, let details, details.scope == .current,
              !PlayerBridge.shared.isRunning, Settings.shared.debrid.instantPlaybackLimit > 0 else { return }
        let at = PlayerBridge.shared.resumeSeconds(itemID: details.id, season: season, episode: episode,
            startFromBeginning: startFromBeginning, resumeOverride: !startFromBeginning)
        guard let target = PlaybackWarmTarget.resolved(kind: .details, scope: details.scope, entry: entry,
                  hash: hash, fileIdx: fileIdx, season: season, episode: episode, sizeBytes: sizeBytes,
                  playbackKey: WatchHistory.key(itemID: details.id, season: season, episode: episode),
                  at: at, durationSeconds: durationSeconds, keys: keys)
        else { return }
        submit(target)
    }

    func warm(stream: Stream, source: PlayerBridge.PlaybackSource?, itemID: String,
              mediaType: MediaType, season: Int?, episode: Int?,
              startFromBeginning: Bool = false) {
        dwell?.cancel()
        dwell = nil
        guard !PlayerBridge.shared.isRunning else { return }
        if stream.url == nil, stream.availability.canStartAutomatically,
           let selection = stream.debridSelection(season: season, episode: episode),
           let details, details.id == itemID, details.scope == .current,
           Settings.shared.debrid.instantPlaybackLimit > 0, !Settings.shared.playback.externalPlayerEnabled,
           !(Settings.shared.playback.torrent.enabled && TorrentSource.identity(stream) != nil),
           !RejectedPlaybackSources.shared.excludes(stream, scope: details.scope),
           let provider = Settings.shared.makeDebridProvider() {
            // The autoplay countdown can select a hash-only row before the
            // pointer has hovered it. Reuse the same opt-in and mint budget.
            let key = WatchHistory.key(itemID: itemID, season: season, episode: episode)
            dwell = Task {
                guard !Task.isCancelled, details.scope == .current else { return }
                await SpeculativeResolver.shared.prepare(selection: selection, title: details.name, playbackKey: key,
                    budgetKey: key, startFromBeginning: startFromBeginning, durationSeconds: source?.durationSeconds,
                    provider: provider)
            }
            return
        }
        hover = nil
        Task { await SpeculativeResolver.shared.cancelPending() }
        PlayerBridge.shared.warm(stream: stream, source: source, itemID: itemID,
                                 mediaType: mediaType, season: season, episode: episode,
                                 startFromBeginning: startFromBeginning)
    }

    func submit(_ target: PlaybackWarmTarget?) {
        guard let target else { slot.cancel(); return }
        guard target.validForDaemon else {
            metrics.rejected[.invalidTarget, default: 0] += 1
            slot.cancel()
            return
        }
        let now = self.now()
        // A discarded slot no longer owns any prepared bytes. Returning to
        // that row may warm again within the normal per-minute budget.
        if let admittedAt, now.timeIntervalSince(admittedAt) < 600, slot.holdsAdmission(for: target) {
            metrics.skipped[.recent, default: 0] += 1
            return
        }
        recent = recent.filter { now.timeIntervalSince($0) < 60 }
        guard recent.count < 3 else {
            metrics.skipped[.budget, default: 0] += 1
            // A repeated hover keeps its own request. A different target
            // still cancels the previous one even when out of budget.
            slot.cancelUnlessMatching(target)
            return
        }
        let started = slot.start(target, replaceAdmitted: true) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .admitted:
                self.metrics.admitted += 1
                self.admittedAt = self.now()
            case .skipped(let reason): self.metrics.skipped[reason, default: 0] += 1
            case .rejected(let reason): self.metrics.rejected[reason, default: 0] += 1
            }
        }
        guard started else { metrics.skipped[.duplicate, default: 0] += 1; return }
        metrics.attempted += 1
        recent.append(now)
    }
}
