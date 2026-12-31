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
    typealias Pause = @MainActor (Duration) async throws -> Void
    private struct Work {
        let target: Target
        let entry: WatchHistoryEntry
        let slot: PlaybackWarmSlot
        let lookup: Task<Void, Never>
        var order = 0
        var admitted: ContinuousClock.Instant?
    }
    private struct Eviction {
        let key: String
        let scope: Scope
        let revision: Int
    }
    private var requests: [String: Work] = [:]
    private var scope: Scope?
    private var admissionOrder = 0
    private var refill: Task<Void, Never>?
    private var nextRefill: ContinuousClock.Instant?
    private let currentScope: @MainActor () -> Scope
    private let enabled: @MainActor () -> Bool
    private let homeIdle: @MainActor () -> Bool
    private let now: @MainActor () -> ContinuousClock.Instant
    private let pause: Pause
    private let resolve: Lookup
    private let makeSlot: @MainActor () -> PlaybackWarmSlot

    init(currentScope: @escaping @MainActor () -> Scope = { .current },
         enabled: @escaping @MainActor () -> Bool = {
             !PlayerBridge.shared.isRunning && !Settings.shared.playback.externalPlayerEnabled
                 && DebridLinkCache.linkLifetime > 0
         },
         homeIdle: @escaping @MainActor () -> Bool = {
             AppNavigator.shared.tab == .home && AppNavigator.shared.openTitles.isEmpty
                 && Settings.shared.home.showContinueWatching && !SnapshotHarness.isActive
                 && !ArtworkVisibility.shared.suspended && ResumePlaybackCoordinator.shared.startingKey == nil
         },
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         pause: @escaping Pause = { try await Task.sleep(for: $0) },
         resolve: @escaping Lookup = { await ResumePlaybackCoordinator.resumeWarm(for: $0, scope: $1) },
         makeSlot: @escaping @MainActor () -> PlaybackWarmSlot = { PlaybackWarmSlot() }) {
        self.currentScope = currentScope
        self.enabled = enabled
        self.homeIdle = homeIdle
        self.now = now
        self.pause = pause
        self.resolve = resolve
        self.makeSlot = makeSlot
    }

    func cancel(keeping handoff: PlaybackWarmTarget? = nil) {
        refill?.cancel()
        refill = nil
        for work in requests.values {
            work.lookup.cancel()
            work.slot.cancel(keeping: handoff)
        }
        requests.removeAll(keepingCapacity: true)
        scope = nil
    }

    func selecting(_ playbackKey: String) {
        refill?.cancel()
        refill = nil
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
        let now = self.now()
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
                guard !Task.isCancelled else { return }
                self?.submit(warm, target: target, owner: owner, slot: slot)
            }
            requests[target.key] = Work(target: target, entry: entry, slot: slot, lookup: lookup)
        }
    }

    private func submit(_ warm: PlaybackWarmTarget?, target: Target, owner: Scope, slot: PlaybackWarmSlot) {
        guard requests[target.key]?.slot === slot else { return }
        guard let warm, scope == owner, currentScope() == owner, warm.scope == owner,
              enabled(), target.accepts(warm) else {
            requests[target.key] = nil
            return
        }
        requests[target.key]?.admitted = nil
        slot.start(warm) { [weak self, weak slot] outcome in
            guard let self, let slot, self.requests[target.key]?.slot === slot else { return }
            switch outcome {
            case .admitted:
                // The daemon acknowledges in wire order. Parallel cache
                // lookups (and the availability probe) may finish out of order.
                self.admissionOrder &+= 1
                self.requests[target.key]?.order = self.admissionOrder
                self.requests[target.key]?.admitted = self.now()
            case .skipped(.cancelled): break
            case .skipped, .rejected: self.requests[target.key] = nil
            }
        }
    }

    /// Only PlaybackWarmer reports admissions here. Two distinct Home byte
    /// keys plus a third key evict the least recently issued one in nvp.
    /// Keep the other row intact and never compete with the third title.
    func notifyExternalWarm(_ warm: PlaybackWarmTarget, in external: PlaybackWarmSlot) {
        guard warm.kind == .details, let playbackKey = warm.playbackKey,
              external.holdsAdmission(for: warm), scope == warm.scope,
              currentScope() == warm.scope, enabled(), homeIdle(), requests.count == 2,
              requests.values.allSatisfy({ $0.admitted != nil && $0.target.key != playbackKey }),
              let victim = requests.values.min(by: { $0.order < $1.order }) else { return }
        let keys = Set(requests.values.compactMap { $0.slot.activeKey })
        guard keys.count == 2, !keys.contains(warm.key) else { return }

        let eviction = Eviction(key: victim.target.key, scope: warm.scope, revision: admissionOrder)
        // A successful prediction can remain parked indefinitely without
        // another pointer event. Give it its full ten-minute admission first.
        scheduleRefill(eviction, external: external, parked: warm)
        external.afterDiscard { [weak self, weak external, expiry = refill] in
            guard let self, let external, expiry?.isCancelled == false, self.canRefill(eviction) else { return }
            self.scheduleRefill(eviction, external: external)
        }
    }

    private func canRefill(_ eviction: Eviction) -> Bool {
        // Choosing a row, replacing either lookup or changing profiles
        // invalidates even a discard acknowledgement already in flight.
        scope == eviction.scope && currentScope() == eviction.scope && admissionOrder == eviction.revision
            && requests.count == 2 && requests.values.allSatisfy { $0.admitted != nil } && enabled() && homeIdle()
    }

    private func scheduleRefill(_ eviction: Eviction, external: PlaybackWarmSlot, parked: PlaybackWarmTarget? = nil) {
        refill?.cancel()
        let quiet = Duration.seconds(parked == nil ? 2 : 600)
        let delay = max(quiet, nextRefill.map { now().duration(to: $0) } ?? .zero)
        refill = Task { [weak self, weak external, pause] in
            do { try await pause(delay) } catch { return }
            guard !Task.isCancelled, let self, let external, self.canRefill(eviction),
                  external.activeKey == parked?.key, let work = self.requests[eviction.key] else { return }
            // One cached lookup per minute, including misses. Recheck the
            // actual row and all gates after the cache read suspends.
            self.nextRefill = self.now() + .seconds(60)
            let warm = await self.resolve(work.entry, eviction.scope)
            guard !Task.isCancelled, self.canRefill(eviction), external.activeKey == parked?.key else { return }
            guard let warm, warm.scope == eviction.scope, work.target.accepts(warm), warm.validForDaemon,
                  warm.key == work.slot.activeKey else {
                // A cache miss must not cost the user a still-useful third title.
                work.slot.handOff()
                self.requests[eviction.key] = nil
                return
            }
            let replace: @MainActor @Sendable () -> Void = { [weak self, weak external] in
                guard let self, let external, external.activeKey == nil, self.canRefill(eviction) else { return }
                work.slot.handOff() // Already evicted. Don't send forget for a Home row.
                self.submit(warm, target: work.target, owner: eviction.scope, slot: work.slot)
            }
            if let parked {
                guard external.holdsAdmission(for: parked) else { return }
                external.afterDiscard(replace)
                external.cancel()
            } else {
                replace()
            }
        }
    }
}
