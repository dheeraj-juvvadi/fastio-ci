import Foundation
import Combine

/// Owned by the app shell, not the room screen: source selection and navigation
/// must not tear down a room. No room or credentials are stored on disk.
@MainActor
final class PartySession: ObservableObject {
    static let shared = PartySession()
    let store = PartyStore()
    lazy var playback = PartyPlaybackSync(store: store, player: PlayerBridge.shared)
    private var attachedWindows = 0
    private var loop: Task<Void, Never>?
    private var maintenance: Task<Void, Never>?
    private var boundScope: String?
    private lazy var driver = PartySessionDriver(
        bind: { [weak self] in await self?.bindScope() },
        hasRoom: { [weak self] in self?.store.room != nil },
        maintain: { [weak self] in self?.startMaintenance() },
        tick: { [weak self] in await self?.playback.tick() })
    private var wake: PartyWakeSignal { driver.wake }
    private var subscriptions: Set<AnyCancellable> = []

    private init() {
        AuthStore.shared.$state.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.invalidate(); self?.wake.signal()
        }.store(in: &subscriptions)
        Settings.shared.$activeProfileID.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.invalidate(); self?.wake.signal()
        }.store(in: &subscriptions)
        // Profiles can load after the active ID is restored; binding needs the record.
        Settings.shared.$profiles.map { $0.first { $0.id == Settings.shared.activeProfileID } }
            .removeDuplicates().dropFirst().sink { [weak self] _ in self?.wake.signal() }
            .store(in: &subscriptions)
        // Joining, creating, linking, leaving and terminal failures all change
        // whether a room exists, which switches the loop between idle and live.
        store.$room.map { $0 != nil }.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.wake.signal()
        }.store(in: &subscriptions)
    }

    private func startMaintenance() {
        guard maintenance == nil else { return }
        maintenance = Task { [weak self] in
            guard let self else { return }
            await store.maintainConnection()
            if !Task.isCancelled { maintenance = nil }
        }
    }

    func invalidate() {
        maintenance?.cancel(); maintenance = nil
        playback.reset(); store.reset(); boundScope = nil
    }

    /// Rechecks the account, profile and backend binding without a room, e.g. when
    /// the Watch Party page is shown after the server was changed in Settings.
    func refreshScope() { wake.signal() }

    func run() async {
        attachedWindows += 1
        if loop == nil { loop = Task { [weak self] in await self?.runLoop() } }
        defer {
            attachedWindows -= 1
            if attachedWindows == 0 { loop?.cancel(); loop = nil; invalidate() }
        }
        // Held only for the window's lifetime; cancellation ends the sleep.
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(86_400)) } catch { return }
        }
    }

    private func runLoop() async {
        await driver.run()
    }

    private func bindScope() async {
        let auth = AuthStore.shared, settings = Settings.shared
        guard auth.state.isLoggedIn, !auth.state.isAnonymous,
              let profile = settings.activeProfile, let user = auth.state.userId else {
            if boundScope != nil { invalidate() }
            return
        }
        let config = await BackendConfiguration.shared.current()
        guard auth.state.userId == user, !auth.state.isAnonymous, settings.activeProfileID == profile.id else { return }
        let scope = user + "|" + profile.id.uuidString + "|" + config.normalizedBackendURL + "|" + config.publishableKey
        guard boundScope != scope else { return }
        invalidate()
        guard let url = URL(string: config.normalizedBackendURL) else { return }
        boundScope = scope
        let transport = PartyTransport(baseURL: url, publishableKey: config.publishableKey)
        @MainActor func valid() async -> Bool {
            let active = await BackendConfiguration.shared.current()
            return auth.state.userId == user && auth.state.isLoggedIn && !auth.state.isAnonymous &&
                settings.activeProfileID == profile.id && active == config
        }
        let token: PartyRealtime.Token = {
            guard await valid(), let token = await auth.currentAccessToken(), await valid() else {
                throw PartyFailure(code: "scope")
            }
            return token
        }
        store.configure(name: profile.name, profileIndex: profile.profileIndex, realtime: { partyID, memberID in
            PartyRealtime(baseURL: url, publishableKey: config.publishableKey, partyID: partyID, memberID: memberID, token: token)
        }) { name, params in
            let access = try await token()
            let data = try await transport.call(name, params: params, token: access)
            guard await valid() else { throw PartyFailure(code: "scope") }
            return data
        }
    }
}

/// The session's schedule. Inside a room it binds, maintains the connection and
/// ticks playback on a fixed cadence. Without one there is nothing to keep in
/// step, so it settles the status once and parks until `wake` is signalled:
/// no timer, no polling and no publication while idle.
@MainActor
final class PartySessionDriver {
    let wake = PartyWakeSignal()
    private let bind: @MainActor () async -> Void
    private let hasRoom: @MainActor () -> Bool
    private let maintain: @MainActor () -> Void
    private let tick: @MainActor () async -> Void
    private let interval: Duration

    init(interval: Duration = .milliseconds(250),
         bind: @escaping @MainActor () async -> Void,
         hasRoom: @escaping @MainActor () -> Bool,
         maintain: @escaping @MainActor () -> Void,
         tick: @escaping @MainActor () async -> Void) {
        self.interval = interval
        self.bind = bind; self.hasRoom = hasRoom; self.maintain = maintain; self.tick = tick
    }

    func run() async {
        while !Task.isCancelled {
            await bind()
            guard !Task.isCancelled else { return }
            guard hasRoom() else {
                // Deduplicated status settle: publishes nothing when unchanged.
                await tick()
                guard !Task.isCancelled else { return }
                await wake.wait()
                continue
            }
            maintain()
            await tick()
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }
}

/// A coalescing, cancellation-safe wake-up for the idle session loop. A signal
/// that arrives while nobody waits is kept, so an event raised between a check
/// and the wait is never lost. Signals raised after a wait was woken but before
/// it returned are absorbed: the pass that follows reads the latest state anyway.
@MainActor
final class PartyWakeSignal {
    private var waiter: CheckedContinuation<Void, Never>?
    private var pending = false
    private var waking = false

    var isWaiting: Bool { waiter != nil }

    func signal() {
        guard !waking else { return }
        if let waiter { self.waiter = nil; waking = true; waiter.resume() } else { pending = true }
    }

    /// Cancellation releases a parked wait without leaving a stale signal behind.
    private func releaseWaiter() {
        let waiter = self.waiter
        self.waiter = nil
        waiter?.resume()
    }

    func wait() async {
        if pending { pending = false; return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if pending || Task.isCancelled { pending = false; continuation.resume(); return }
                // One waiter: a superseded one is released rather than leaked.
                let previous = waiter
                waiter = continuation
                previous?.resume()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.releaseWaiter() }
        }
        waking = false
    }
}
