import AppKit
import Combine
import XCTest
@testable import Fastio

/// In-memory fixtures only. No notification is registered with or posted to
/// the workspace, distributed centre, display or window server.
@MainActor
final class WalkAwayTests: XCTestCase {
    @MainActor
    private final class Player: PlaybackControlling {
        let profile = UUID()
        let session = UUID()
        var playbackControlSample: PlaybackControlSample?
        var access: WalkAwayAccess
        var commands: [(PlaybackControlCommand, UUID)] = []
        var accepted = true

        init() {
            access = WalkAwayAccess(profile: profile, enabled: true)
            playbackControlSample = PlaybackControlSample(sessionID: session, mediaKey: "fixture",
                                                        position: 40, duration: 7200, paused: false,
                                                        buffering: false, rate: 1.5, ready: true)
        }

        func applyPlaybackControl(_ command: PlaybackControlCommand, sessionID: UUID) -> Bool {
            commands.append((command, sessionID))
            // Do not update paused. The real player confirms asynchronously.
            return accepted
        }
    }

    @MainActor
    private final class Events {
        var listeners: [WalkAwaySignals.Receive] = []
        var cancellations = 0

        func listen(_ handler: @escaping WalkAwaySignals.Receive) -> AnyCancellable {
            listeners.append(handler)
            return AnyCancellable { [weak self] in self?.cancellations += 1 }
        }

        func send(_ signal: WalkAwaySignal) { listeners.last?(signal) }
    }

    private func make(_ player: Player, _ source: Events) -> WalkAwayPause {
        WalkAwayPause(player: player, sessionID: player.session, profileID: player.profile,
                      access: { player.access }, listen: source.listen)
    }

    func testPreferenceDefaultsOffAndPersistsPerProfile() throws {
        XCTAssertFalse(PlaybackSettings().pauseOnLockOrDisplaySleep)
        for json in ["{}", #"{"pauseOnLockOrDisplaySleep":"true"}"#, #"{"pauseOnLockOrDisplaySleep":null}"#] {
            let legacy = try JSONDecoder().decode(PlaybackSettings.self, from: Data(json.utf8))
            XCTAssertFalse(legacy.pauseOnLockOrDisplaySleep)
        }
        var enabled = ProfileData()
        enabled.playback.pauseOnLockOrDisplaySleep = true
        let saved = try JSONEncoder().encode(["one": enabled, "two": ProfileData()])
        let restored = try JSONDecoder().decode([String: ProfileData].self, from: saved)
        XCTAssertEqual(restored["one"]?.playback.pauseOnLockOrDisplaySleep, true)
        XCTAssertEqual(restored["two"]?.playback.pauseOnLockOrDisplaySleep, false)
    }

    func testOnlyConfirmedScreenLockAndWorkspaceDisplaySleepCanStartAnAbsence() {
        func unexpected() -> Any? {
            XCTFail("Only a screen-lock notification should query lock state")
            return nil
        }
        for name in [NSApplication.didResignActiveNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.willSleepNotification,
                     NSWorkspace.didWakeNotification, Notification.Name("com.apple.screensaver.didstart")] {
            XCTAssertNil(WalkAwaySignal.resolve(name, lockState: unexpected))
        }
        XCTAssertEqual(WalkAwaySignal.resolve(NSWorkspace.screensDidSleepNotification, lockState: unexpected), .sleep)
        XCTAssertEqual(WalkAwaySignal.resolve(NSWorkspace.screensDidWakeNotification, lockState: unexpected), .wake)
        XCTAssertEqual(WalkAwaySignal.resolve(WalkAwaySignal.unlockName, lockState: unexpected), .unlock)
        XCTAssertEqual(WalkAwaySignal.resolve(WalkAwaySignal.lockName) { true }, .lock)
        XCTAssertEqual(WalkAwaySignal.resolve(WalkAwaySignal.lockName) { NSNumber(value: 1) }, .lock)
        XCTAssertNil(WalkAwaySignal.resolve(WalkAwaySignal.lockName) { nil })
        XCTAssertNil(WalkAwaySignal.resolve(WalkAwaySignal.lockName) { false })
        XCTAssertNil(WalkAwaySignal.resolve(WalkAwaySignal.lockName) { NSNumber(value: 2) })
        XCTAssertNil(WalkAwaySignal.resolve(WalkAwaySignal.lockName) { "true" })
    }

    func testOptInOnlyAndQueuedNotificationsCannotOutliveTheirRegistration() {
        let player = Player(), events = Events()
        let pause = make(player, events)
        pause.setEnabled(false)
        XCTAssertTrue(events.listeners.isEmpty)
        pause.setEnabled(true)
        pause.setEnabled(true)
        XCTAssertEqual(events.listeners.count, 1)
        pause.setEnabled(false)
        XCTAssertEqual(events.cancellations, 1)
        events.send(.sleep)
        pause.setEnabled(true)
        events.listeners[0](.lock)
        XCTAssertTrue(player.commands.isEmpty)
        events.send(.lock)
        XCTAssertEqual(player.commands.count, 1)
        pause.stop()
        pause.stop()
        pause.setEnabled(true)
        events.send(.unlock)
        events.send(.sleep)
        XCTAssertEqual(events.listeners.count, 2)
        XCTAssertEqual(events.cancellations, 2)
        XCTAssertEqual(player.commands.count, 1)
    }

    func testOverlappingLockAndSleepPauseOnceAndNeverResumeOrToggle() {
        let player = Player(), events = Events()
        let pause = make(player, events)
        pause.setEnabled(true)
        for event in [WalkAwaySignal.lock, .lock, .sleep, .unlock, .sleep, .wake, .wake, .unlock] {
            events.send(event)
            XCTAssertEqual(player.commands.count, 1, "Only the initial lock should pause playback. Received \(event).")
        }
        XCTAssertEqual(player.commands.count, 1)
        for event in [WalkAwaySignal.sleep, .lock, .wake, .lock, .unlock] {
            events.send(event)
            XCTAssertEqual(player.commands.count, 2, "Only the initial display sleep should pause playback. Received \(event).")
        }
        XCTAssertEqual(player.commands.count, 2)
        for (command, target) in player.commands {
            XCTAssertEqual(command, PlaybackControlCommand(paused: true))
            XCTAssertEqual(command.mpvCommands, [["set", "pause", "yes"]])
            XCTAssertEqual(target, player.session)
        }
        pause.stop()
    }

    func testRejectsMissingStaleUnreadyAndAlreadyPausedPlayback() {
        let player = Player(), events = Events()
        let pause = make(player, events)
        pause.setEnabled(true)
        func lock() { events.send(.lock); events.send(.unlock) }
        let active = player.playbackControlSample
        player.playbackControlSample = nil
        lock()
        player.playbackControlSample = active
        player.playbackControlSample?.sessionID = UUID()
        lock()
        player.playbackControlSample = active
        player.playbackControlSample?.ready = false
        lock()
        player.playbackControlSample = active
        player.playbackControlSample?.paused = true
        lock()
        XCTAssertTrue(player.commands.isEmpty)
        player.playbackControlSample = active
        player.playbackControlSample?.buffering = true
        lock()
        XCTAssertEqual(player.commands.count, 1, "A ready player must remain paused after its buffer fills")
        pause.stop()
    }

    func testPermissionIsRecheckedAtDeliveryIncludingPartyAndCastOwnership() {
        let player = Player(), events = Events()
        let pause = make(player, events)
        pause.setEnabled(true)
        func sleep() { events.send(.sleep); events.send(.wake) }
        player.access.enabled = false
        sleep()
        player.access.enabled = true
        player.access.profile = nil
        sleep()
        player.access.profile = UUID()
        sleep()
        player.access = WalkAwayAccess(profile: player.profile, enabled: true, casting: true)
        sleep()
        player.access = WalkAwayAccess(profile: player.profile, enabled: true, companion: true)
        sleep()
        player.access = WalkAwayAccess(profile: player.profile, enabled: true, inRoom: true)
        sleep()
        XCTAssertTrue(player.commands.isEmpty)
        player.access.host = true
        sleep()
        player.access = WalkAwayAccess(profile: player.profile, enabled: true)
        sleep()
        XCTAssertEqual(player.commands.count, 2)
        pause.stop()
    }

    func testCommandRejectionDoesNotCreateRetriesOrResumeOnWake() {
        let player = Player(), events = Events()
        player.accepted = false
        let pause = make(player, events)
        pause.setEnabled(true)
        events.send(.sleep)
        events.send(.sleep)
        events.send(.wake)
        XCTAssertEqual(player.commands.count, 1)
        XCTAssertEqual(player.commands.first?.0.paused, true)
        pause.stop()
    }

    func testReleaseUnregistersWithoutHoldingThePlayerOpen() {
        let player = Player(), events = Events()
        weak var observer: WalkAwayPause?
        do {
            let pause = make(player, events)
            observer = pause
            pause.setEnabled(true)
        }
        XCTAssertNil(observer)
        XCTAssertEqual(events.cancellations, 1)
        events.send(.lock)
        XCTAssertTrue(player.commands.isEmpty)
    }
}
