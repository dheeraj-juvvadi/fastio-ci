import Foundation

/// Resolve only the first two Home rows, from local caches. Each lookup has
/// its own lifetime so a change to row two never restarts row one. nvp owns
/// the media reads and shares the same four transfer slots as playback.
@MainActor
final class ContinueWatchingPrefetcher {
    static let shared = ContinueWatchingPrefetcher()

    struct Target: Equatable, Sendable {
        let key: String
        let seconds: Double
        var videoID: String? = nil

        static func leading(_ entries: [WatchHistoryEntry]) -> [Self] {
            entries.prefix(2).compactMap(Self.make)
        }

        static func make(_ entry: WatchHistoryEntry) -> Self? {
            guard !entry.itemID.isEmpty, (entry.season == nil) == (entry.episode == nil),
                  entry.durationSeconds.isFinite, entry.durationSeconds > 0,
                  entry.positionSeconds.isFinite, entry.positionSeconds >= 0 else { return nil }
            return Self(key: WatchHistory.key(itemID: entry.itemID, season: entry.season, episode: entry.episode),
                        seconds: entry.positionSeconds, videoID: entry.sourceVideoID)
        }

        func accepts(_ warm: PlaybackWarmTarget) -> Bool {
            guard case .resume = warm.kind, warm.at == seconds else { return false }
            // Older injected slots supply just the URL and owner. Production
            // targets always carry both a history row and a separate byte key.
            guard let playbackKey = warm.playbackKey else { return true }
            return playbackKey == key && ResolvedPlaybackFile.isValidKey(warm.key)
        }
    }

    typealias Scope = PlaybackSourceAttempt.Scope
    typealias Lookup = @MainActor (WatchHistoryEntry, Scope) async -> PlaybackWarmTarget?
    private struct Work {
        let target: Target
        let slot: PlaybackWarmSlot
        let lookup: Task<Void, Never>
        var admitted: ContinuousClock.Instant?
    }
    private var requests: [String: Work] = [:]
    private var scope: Scope?
    private let currentScope: @MainActor () -> Scope
    private let enabled: @MainActor () -> Bool
    private let resolve: Lookup
    private let makeSlot: @MainActor () -> PlaybackWarmSlot

    init(currentScope: @escaping @MainActor () -> Scope = { .current },
         enabled: @escaping @MainActor () -> Bool = {
             !PlayerBridge.shared.isRunning && !Settings.shared.playback.externalPlayerEnabled
                 && DebridLinkCache.linkLifetime > 0
         },
         resolve: @escaping Lookup = { await ResumePlaybackCoordinator.resumeWarm(for: $0, scope: $1) },
         makeSlot: @escaping @MainActor () -> PlaybackWarmSlot = { PlaybackWarmSlot() }) {
        self.currentScope = currentScope
        self.enabled = enabled
        self.resolve = resolve
        self.makeSlot = makeSlot
    }

    func cancel(keeping handoff: PlaybackWarmTarget? = nil) {
        for work in requests.values {
            work.lookup.cancel()
            work.slot.cancel(keeping: handoff)
        }
        requests.removeAll(keepingCapacity: true)
        scope = nil
    }

    func selecting(_ playbackKey: String) {
        for (key, work) in requests where key != playbackKey {
            work.lookup.cancel()
            work.slot.cancel()
            requests[key] = nil
        }
    }

    func prefetch(_ entries: [WatchHistoryEntry]) {
        let targets = Target.leading(entries)
        guard !targets.isEmpty, enabled() else { cancel(); return }
        let owner = currentScope()
        if scope != owner { cancel(); scope = owner }
        let now = ContinuousClock.now
        for (key, work) in requests where !targets.contains(work.target)
            || work.admitted.map({ now >= $0 + .seconds(600) }) == true {
            work.lookup.cancel()
            work.slot.cancel()
            requests[key] = nil
        }
        for entry in entries.prefix(2) {
            guard let target = Target.make(entry), requests[target.key] == nil else { continue }
            let slot = makeSlot()
            let lookup = Task { [weak self, resolve] in
                guard !Task.isCancelled, self?.currentScope() == owner else { return }
                let warm = await resolve(entry, owner)
                guard !Task.isCancelled, let self, requests[target.key]?.slot === slot else { return }
                guard let warm, scope == owner, currentScope() == owner, warm.scope == owner,
                      enabled(), target.accepts(warm) else {
                    requests[target.key] = nil
                    return
                }
                slot.start(warm) { [weak self, weak slot] outcome in
                    guard let self, let slot, self.requests[target.key]?.slot === slot else { return }
                    switch outcome {
                    case .admitted: self.requests[target.key]?.admitted = .now
                    case .skipped(.cancelled): break
                    case .skipped, .rejected: self.requests[target.key] = nil
                    }
                }
            }
            requests[target.key] = Work(target: target, slot: slot, lookup: lookup)
        }
    }
}
