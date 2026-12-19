import AppKit
import Combine
import Foundation

/// A lock followed by display sleep (or the reverse) is one absence. Wake and
/// unlock only re-arm the next transition. There is no resume command.
struct WalkAwayCycle {
    private var locked = false
    private var asleep = false

    mutating func began(_ signal: WalkAwaySignal) -> Bool {
        let away = locked || asleep
        switch signal {
        case .lock: locked = true
        case .unlock: locked = false
        case .sleep: asleep = true
        case .wake: asleep = false
        }
        return !away && (locked || asleep)
    }
}

struct WalkAwayAccess: Equatable {
    var profile: UUID?
    var enabled: Bool = false
    var casting = false
    var companion = false
    var inRoom = false
    var host = false

    func allows(_ owner: UUID) -> Bool {
        profile == owner && enabled && !casting && !companion && (!inRoom || host)
    }
}

@MainActor
final class WalkAwayPause {
    private weak var player: (any PlaybackControlling)?
    private let sessionID: UUID
    private let profileID: UUID
    private let access: @MainActor () -> WalkAwayAccess
    private let listen: WalkAwaySignals.Listen
    private var subscriptions = Set<AnyCancellable>()
    private var signals: AnyCancellable?
    private var cycle = WalkAwayCycle()
    private var generation: UInt64 = 0
    private var enabled = false
    private var stopped = false

    private struct Account: Equatable {
        let id: String?
        let signedIn: Bool
        let anonymous: Bool

        init(_ state: AuthState) {
            id = state.userId
            signedIn = state.isLoggedIn
            anonymous = state.isAnonymous
        }
    }

    /// Bind to a single session at startup. The live setting belongs to the
    /// selected profile, including an offline profile. No global player lookup.
    convenience init?(player: any PlaybackControlling, sessionID: UUID, profileID: UUID?,
                      preference: KeyPath<PlaybackSettings, Bool>) {
        guard !IsolatedRun.isActive, !SnapshotHarness.isActive, !OfflinePlaybackHarness.isActive,
              !StartupPlaybackHarness.isActive, let profileID else { return nil }
        let settings = Settings.shared
        guard let profile = settings.activeProfile, profile.id == profileID,
              !profile.isLocked || settings.sessionProfileID == profileID else { return nil }
        let auth = AuthStore.shared
        let account = Account(auth.state)
        self.init(player: player, sessionID: sessionID, profileID: profileID, access: {
            guard Account(auth.state) == account, let active = settings.activeProfile, active.id == profileID,
                  !active.isLocked || settings.sessionProfileID == profileID,
                  settings.playback[keyPath: preference] else { return WalkAwayAccess(profile: nil) }
            let room = PartySession.shared.store
            let cast = CastController.shared
            return WalkAwayAccess(profile: active.id, enabled: true,
                                  casting: cast.active != nil || cast.waitingForPlayback,
                                  companion: room.isCompanion, inRoom: room.room != nil,
                                  host: room.isHost && room.connected && room.liveConnected)
        }, listen: WalkAwaySignals.listen)

        settings.$activeProfileID.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.stop()
        }.store(in: &subscriptions)
        settings.$profiles.map { profiles in profiles.contains { $0.id == profileID } }
            .removeDuplicates().dropFirst().sink { [weak self] present in
                if !present { self?.stop() }
            }.store(in: &subscriptions)
        auth.$state.map { Account($0) }.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.stop()
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.stop() }.store(in: &subscriptions)
        // @Published delivers the new setting before the getter changes.
        PlaybackStore.shared.$settings.map { $0[keyPath: preference] }.removeDuplicates()
            .sink { [weak self] value in self?.setEnabled(value) }.store(in: &subscriptions)
    }

    init(player: any PlaybackControlling, sessionID: UUID, profileID: UUID,
         access: @escaping @MainActor () -> WalkAwayAccess, listen: @escaping WalkAwaySignals.Listen) {
        self.player = player
        self.sessionID = sessionID
        self.profileID = profileID
        self.access = access
        self.listen = listen
    }

    func setEnabled(_ value: Bool) {
        guard !stopped, value != enabled else { return }
        generation &+= 1
        enabled = value
        signals?.cancel()
        signals = nil
        cycle = WalkAwayCycle()
        guard enabled else { return }
        let token = generation
        signals = listen { [weak self] event in
            self?.receive(event, token: token)
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        generation &+= 1
        signals?.cancel()
        signals = nil
        subscriptions.removeAll()
        player = nil
    }

    private func receive(_ event: WalkAwaySignal, token: UInt64) {
        guard !stopped, enabled, generation == token, cycle.began(event),
              access().allows(profileID), let player, let sample = player.playbackControlSample,
              sample.sessionID == sessionID, sample.ready, !sample.paused else { return }
        // A ready player waiting for bytes should remain paused when data
        // returns. Both playback adapters recheck the target before dispatch.
        player.applyPlaybackControl(.init(paused: true), sessionID: sessionID)
    }
}
