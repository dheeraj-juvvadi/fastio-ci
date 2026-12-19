import Combine
import Foundation
import Network

/// The login is part of the destination. A profile may disconnect and then
/// connect a different account with the same provider while a stop is pending.
struct ScrobbleTarget: Hashable, Sendable {
    let profileID: UUID
    let provider: TrackingProviderId
    let grant: String
}

struct ScrobbleRequest: Sendable {
    let id: UUID
    let target: ScrobbleTarget
    let action: TrackingScrobbleAction
    let entry: WatchHistoryEntry
    let percent: Double
    var attempts = 0
    var retryAt: Date?

    var media: TrackingMediaReference { .from(entry: entry) }

    var pendingStop: PendingScrobbleStop {
        // Artwork URLs and source-specific video IDs are never needed to retry.
        var sample = entry
        sample.poster = nil
        sample.background = nil
        sample.still = nil
        sample.sourceVideoID = nil
        return PendingScrobbleStop(entry: sample, percent: percent, attempts: attempts,
                                   profileID: target.profileID, provider: target.provider,
                                   deliveryID: id, grant: target.grant, retryAt: retryAt)
    }
}

/// The player supplies transitions directly. Each provider account has its
/// own ordered queue, so one provider's retry cannot block another account.
@MainActor
public final class TrackingScrobbleRuntime {
    public static let shared = TrackingScrobbleRuntime(
        directory: StoreLocation.directory, grant: liveGrant, send: deliverLive, observeChanges: true
    )

    private let outbox: ScrobbleOutbox
    private let grant: @MainActor (UUID, TrackingProviderId) -> String?
    private let send: @MainActor (ScrobbleRequest) async throws -> Void
    private let now: @MainActor () -> Date
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private let observeChanges: Bool
    private var observers: [AnyCancellable] = []
    private weak var activeSession: PlaybackScrobbleSession?
    private var started = false
    private var loaded = false
    private var terminating = false
    private var online = true
    private var monitor: NWPathMonitor?
    private var nextTraktSend = Date.distantPast
    private var requests: [UUID: ScrobbleRequest] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var tails: [ScrobbleTarget: UUID] = [:]
    private var removedProfiles: Set<UUID> = []
    private var duringLoad: [UUID] = []
    private var discardedDuringLoad: [@Sendable (PendingScrobbleStop) -> Bool] = []
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []

    init(directory: URL,
         grant: @escaping @MainActor (UUID, TrackingProviderId) -> String?,
         send: @escaping @MainActor (ScrobbleRequest) async throws -> Void,
         now: @escaping @MainActor () -> Date = Date.init,
         sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         observeChanges: Bool = false) {
        self.outbox = ScrobbleOutbox(directory: directory)
        self.grant = grant
        self.send = send
        self.now = now
        self.sleep = sleep
        self.observeChanges = observeChanges
    }

    public func start() {
        guard !started, !terminating else { return }
        if observeChanges {
            guard !IsolatedRun.isActive, !OfflinePlaybackHarness.isActive, !SnapshotHarness.isActive else { return }
            observeDeletions()
        }
        started = true
        // Enqueue the scan before any new writes. Dispatch its older stops
        // ahead of events that arrive while the scan is running.
        outbox.load { [weak self] rows in self?.restore(rows) }
    }

    func attach(_ session: PlaybackScrobbleSession) {
        activeSession = session
    }

    public func terminate() {
        guard !terminating else { return }
        activeSession?.terminate()
        terminating = true
        monitor?.cancel()
        monitor = nil
        observers.removeAll()
        for task in tasks.values { task.cancel() }
        outbox.flush()
    }

    func targets(for profile: UUID) -> [ScrobbleTarget] {
        guard !removedProfiles.contains(profile) else { return [] }
        return TrackingProviderId.allCases.compactMap { provider in
            guard let binding = grant(profile, provider), !binding.isEmpty else { return nil }
            return ScrobbleTarget(profileID: profile, provider: provider, grant: binding)
        }
    }

    func submit(_ event: PlaybackScrobbleEvent, to recipients: [ScrobbleTarget]? = nil) {
        guard !terminating, let profile = event.profileID, event.entry.isScrobbleMedia else { return }
        start()
        guard started else { return }
        for target in recipients ?? targets(for: profile) {
            guard target.profileID == profile, current(target) else { continue }
            let request = ScrobbleRequest(id: UUID(), target: target, action: event.action,
                                          entry: event.entry, percent: event.percent)
            if event.action == .stop { outbox.save(request.pendingStop) }
            requests[request.id] = request
            if loaded { enqueue(request) } else { duringLoad.append(request.id) }
        }
    }

    private func restore(_ rows: [PendingScrobbleStop]) {
        defer {
            loaded = true
            duringLoad.removeAll()
            discardedDuringLoad.removeAll()
            for waiter in loadWaiters { waiter.resume() }
            loadWaiters.removeAll()
        }
        guard !terminating else { return }
        for row in rows {
            guard let id = row.deliveryID, let profile = row.profileID, let provider = row.provider else { continue }
            guard !removedProfiles.contains(profile), let binding = grant(profile, provider), !binding.isEmpty,
                  row.grant == nil || row.grant == binding else {
                outbox.remove(id)
                continue
            }
            let target = ScrobbleTarget(profileID: profile, provider: provider, grant: binding)
            let request = ScrobbleRequest(id: id, target: target, action: .stop, entry: row.entry,
                                          percent: min(100, max(0, row.percent)), attempts: row.attempts,
                                          retryAt: row.retryAt)
            guard !discardedDuringLoad.contains(where: { $0(row) }) else {
                outbox.remove(id)
                continue
            }
            if row.grant == nil { outbox.save(request.pendingStop) }
            requests[id] = request
            enqueue(request)
        }
        for id in duringLoad {
            if let request = requests[id] { enqueue(request) }
        }
    }

    private func enqueue(_ request: ScrobbleRequest) {
        let id = request.id
        let target = request.target
        guard tasks[id] == nil else { return }
        let preceding = tails[target].flatMap { tasks[$0] }
        tails[target] = id
        tasks[id] = Task { [weak self] in
            await preceding?.value
            guard let self else { return }
            defer {
                self.tasks[id] = nil
                if self.tails[target] == id { self.tails[target] = nil }
            }
            guard !Task.isCancelled else { return }
            await self.deliver(request)
        }
    }

    private func deliver(_ initial: ScrobbleRequest) async {
        var request = initial
        while !Task.isCancelled {
            if request.action == .stop { await outbox.waitForWrites() }
            guard !Task.isCancelled, requests[request.id] != nil else { return }
            guard current(request.target) else { finish(request); return }
            guard online else { park(request); return }
            do {
                if let due = request.retryAt {
                    let remaining = due.timeIntervalSince(now())
                    if remaining > 0 { try await sleep(remaining) }
                }
                if request.target.provider == .trakt {
                    // The host limit applies across profiles and includes retries.
                    let instant = now()
                    let slot = max(instant, nextTraktSend)
                    nextTraktSend = slot.addingTimeInterval(1)
                    if slot > instant { try await sleep(slot.timeIntervalSince(instant)) }
                }
                try Task.checkCancellation()
                guard current(request.target) else { finish(request); return }
                guard online else { park(request); return }
                try await send(request)
                if observeChanges, requests[request.id] != nil, current(request.target) {
                    IntegrationsActivity.shared.record(request, .sent)
                }
                finish(request)
                return
            } catch {
                // Cancellation on quit leaves the already persisted stop alone.
                // Deletion independently removes both its task and its file.
                guard !Task.isCancelled, requests[request.id] != nil else { return }
                guard current(request.target) else { finish(request); return }
                if let delay = ScrobbleStopRetry.delay(action: request.action,
                                                       attempts: request.attempts, error: error) {
                    request.attempts = 1
                    request.retryAt = now().addingTimeInterval(delay)
                    requests[request.id] = request
                    outbox.save(request.pendingStop)
                    if observeChanges { IntegrationsActivity.shared.record(request, .pending) }
                    if ScrobbleStopRetry.isTransport(error) { watchConnectivity() }
                    continue
                }
                if ScrobbleStopRetry.isTransport(error) || error is CancellationError {
                    park(request)
                } else {
                    print("[fastio] \(request.target.provider.rawValue) scrobble \(request.action.rawValue) failed.")
                    if observeChanges { IntegrationsActivity.shared.record(request, .failed) }
                    finish(request)
                }
                return
            }
        }
    }

    private func current(_ target: ScrobbleTarget) -> Bool {
        !removedProfiles.contains(target.profileID) && !target.grant.isEmpty
            && grant(target.profileID, target.provider) == target.grant
    }

    private func finish(_ request: ScrobbleRequest) {
        guard requests.removeValue(forKey: request.id) != nil else { return }
        if request.action == .stop { outbox.remove(request.id) }
        if monitor != nil, !requests.values.contains(where: { $0.action == .stop }) {
            monitor?.cancel()
            monitor = nil
            online = true
        }
    }

    private func park(_ request: ScrobbleRequest) {
        if observeChanges { IntegrationsActivity.shared.record(request, request.action == .stop ? .pending : .failed) }
        guard request.action == .stop else { finish(request); return }
        // No timer loop while the network is down. A positive path change,
        // explicit sync or relaunch will pick this row up again.
        watchConnectivity()
    }

    func retryPending(for profile: UUID? = nil) {
        guard loaded, online, !terminating else { return }
        let parked = requests.values.filter {
            $0.action == .stop && tasks[$0.id] == nil && (profile == nil || $0.target.profileID == profile)
        }
        for request in parked.sorted(by: { $0.entry.updatedAt < $1.entry.updatedAt }) { enqueue(request) }
    }

    func connectivityChanged(online value: Bool) {
        guard online != value else { return }
        online = value
        if value { retryPending() }
    }

    private func watchConnectivity() {
        guard observeChanges, monitor == nil, !terminating else { return }
        let path = NWPathMonitor()
        path.pathUpdateHandler = { [weak self, weak path] update in
            let available = update.status == .satisfied
            Task { @MainActor in
                guard let self, let path, self.monitor === path else { return }
                self.connectivityChanged(online: available)
            }
        }
        monitor = path
        path.start(queue: DispatchQueue(label: "com.fastio.tracking.reachability", qos: .utility))
    }

    /// Wait for the current batch without forcing an offline or delayed retry.
    func waitUntilIdle() async {
        if started && !loaded { await withCheckedContinuation { loadWaiters.append($0) } }
        while !tasks.isEmpty {
            let batch = Array(tasks.values)
            for task in batch { await task.value }
        }
        await outbox.waitForWrites()
    }
}

extension TrackingScrobbleRuntime {
    /// Unlike clearing history, deleting a profile invalidates even late
    /// events from a session that hasn't yet reported its first frame.
    func profileRemoved(_ profileID: UUID) {
        guard removedProfiles.insert(profileID).inserted else { return }
        discard(profileID: profileID)
    }

    func discard(profileID: UUID, entryKey: String? = nil) {
        if observeChanges { IntegrationsActivity.shared.clear(profile: profileID, entryKey: entryKey) }
        activeSession?.discard(profileID: profileID, entryKey: entryKey)
        invalidate { row in
            guard row.profileID == profileID else { return false }
            let key = WatchHistory.key(itemID: row.entry.itemID, season: row.entry.season, episode: row.entry.episode)
            return entryKey == nil || key == entryKey
        }
    }

    func disconnected(_ target: ScrobbleTarget) {
        if observeChanges { IntegrationsActivity.shared.clear(profile: target.profileID, provider: target.provider) }
        invalidate {
            $0.profileID == target.profileID && $0.provider == target.provider
                && ($0.grant == nil || $0.grant == target.grant)
        }
    }

    private func invalidate(_ matches: @escaping @Sendable (PendingScrobbleStop) -> Bool) {
        if !loaded {
            discardedDuringLoad.append(matches)
            outbox.discardDuringLoad(matches)
        }
        for request in requests.values.filter({ matches($0.pendingStop) }) {
            tasks[request.id]?.cancel()
            finish(request)
        }
    }

    private func observeDeletions() {
        let settings = Settings.shared
        let credentials = TrackingCredentialStore.shared
        var previous = Set(settings.profiles.map(\.id))
        observers.append(settings.$profiles.map { Set($0.map(\.id)) }.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] current in
                let deleted = previous.subtracting(current)
                self?.removedProfiles.subtract(current.subtracting(previous))
                previous = current
                guard !deleted.isEmpty else { return }
                for profile in deleted { self?.profileRemoved(profile) }
                credentials.clearProfiles(Set(deleted.map(\.uuidString)))
            })

        // Read the emitted snapshot. @Published fires before the getter has
        // changed, including when a disconnect is followed by a new login.
        var connections = Self.connections(in: credentials.profileStates)
        observers.append(credentials.$profileStates.receive(on: DispatchQueue.main)
            .sink { [weak self] states in
                let next = Self.connections(in: states)
                for removed in connections.subtracting(next) { self?.disconnected(removed) }
                connections = next
            })

        observers.append(WatchHistory.shared.observe { [weak self] change in
            guard let owner = settings.activeProfileID else { return }
            switch change {
            case .upsert: return
            case .remove(let itemID, let season, let episode):
                let key = WatchHistory.key(itemID: itemID, season: season, episode: episode)
                self?.discard(profileID: owner, entryKey: key)
            case .clear:
                self?.discard(profileID: owner)
            }
        })
    }

    private static func connections(in states: [String: [String: TrackerAuthState]]) -> Set<ScrobbleTarget> {
        var result = Set<ScrobbleTarget>()
        for (key, providers) in states {
            guard let profile = UUID(uuidString: key) else { continue }
            for (name, state) in providers {
                guard state.enabled, let provider = TrackingProviderId(rawValue: name), let token = state.token,
                      !token.accessToken.isEmpty else { continue }
                result.insert(ScrobbleTarget(profileID: profile, provider: provider, grant: token.scrobbleGrant))
            }
        }
        return result
    }

    private static func liveGrant(profile: UUID, provider: TrackingProviderId) -> String? {
        guard Settings.shared.profiles.contains(where: { $0.id == profile }) else { return nil }
        let state = TrackingCredentialStore.shared.state(for: provider, profileID: profile.uuidString)
        guard state.enabled, let token = state.token, !token.accessToken.isEmpty else { return nil }
        return token.scrobbleGrant
    }

    private static func deliverLive(_ request: ScrobbleRequest) async throws {
        let profile = request.target.profileID.uuidString
        let grant = request.target.grant
        switch request.target.provider {
        case .trakt:
            try await TraktClient.shared.scrobble(action: request.action, media: request.media,
                progressPercent: request.percent, profileID: profile, grant: grant)
        case .simkl:
            try await SimklClient.shared.scrobble(action: request.action, media: request.media,
                progressPercent: request.percent, profileID: profile, grant: grant)
        case .mdblist:
            try await MdbListClient.shared.scrobble(action: request.action, media: request.media,
                progressPercent: request.percent, profileID: profile, grant: grant)
        }
    }
}
