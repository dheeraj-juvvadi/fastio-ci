import CoreMedia
import MediaPlayer
import XCTest
@testable import Fastio

/// Headless coverage for system PiP and media keys / Now Playing. No GL,
/// no AVKit window and no MediaPlayer center is touched: the system side is
/// a fake, and the frame path is tested through its pure pieces.
@MainActor
final class PictureInPictureNowPlayingTests: XCTestCase {
    func testPiPHostRejectsInvalidGeometry() {
        XCTAssertTrue(SystemPictureInPicture.validGeometry(CGRect(x: -10, y: 5, width: 1440, height: 900)))
        XCTAssertFalse(SystemPictureInPicture.validGeometry(.zero))
        XCTAssertFalse(SystemPictureInPicture.validGeometry(CGRect(x: CGFloat.nan, y: 0, width: 640, height: 360)))
        XCTAssertFalse(SystemPictureInPicture.validGeometry(CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 360)))
        XCTAssertFalse(SystemPictureInPicture.validGeometry(CGRect(x: 0, y: 0, width: 640, height: 0)))
    }

    // MARK: Fakes

    private final class FakeSystem: NowPlayingSystem {
        var published: [([String: Any]?, MPNowPlayingPlaybackState)] = []
        var artworkSets = 0
        var installs = 0
        var uninstalls = 0
        var nextEnabled: [Bool] = []
        var handler: (@MainActor (RemoteAction) -> Bool)?
        func publish(_ info: [String: Any]?, state: MPNowPlayingPlaybackState) { published.append((info, state)) }
        func setArtwork(_ image: CGImage?) { artworkSets += 1 }
        func install(_ handler: @escaping @MainActor (RemoteAction) -> Bool) { installs += 1; self.handler = handler }
        func uninstall() { uninstalls += 1; handler = nil }
        func setNextEnabled(_ enabled: Bool) { nextEnabled.append(enabled) }
    }

    private final class FakeClient: NowPlayingClient {
        var actions: [RemoteAction] = []
        var result = true
        func perform(_ action: RemoteAction) -> Bool { actions.append(action); return result }
    }

    private func snapshot(elapsed: Double = 10, paused: Bool = false, rate: Double = 1,
                          duration: Double = 1200, hasNext: Bool = false) -> NowPlayingSnapshot {
        NowPlayingSnapshot(title: "Severance", subtitle: "S2 · E3", duration: duration, elapsed: elapsed,
                           paused: paused, rate: rate, hasNext: hasNext)
    }

    // MARK: Snapshot

    func testSubtitleFormats() {
        XCTAssertEqual(NowPlayingSnapshot.subtitle(season: 2, episode: 3), "S2 · E3")
        XCTAssertEqual(NowPlayingSnapshot.subtitle(season: 1, episode: nil), "Season 1")
        XCTAssertEqual(NowPlayingSnapshot.subtitle(season: nil, episode: 4), "Episode 4")
        XCTAssertNil(NowPlayingSnapshot.subtitle(season: nil, episode: nil))
    }

    func testInfoDictionary() {
        let info = snapshot(elapsed: 42, paused: false, rate: 1.5).info
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Severance")
        XCTAssertEqual(info[MPMediaItemPropertyArtist] as? String, "S2 · E3")
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? Double, 1200)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 42)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1.5)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyMediaType] as? UInt, MPNowPlayingInfoMediaType.video.rawValue)
    }

    func testInfoPausedRateIsZeroAndUnknownDurationOmitted() {
        let info = snapshot(paused: true, duration: 0).info
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertNil(info[MPMediaItemPropertyPlaybackDuration])
        XCTAssertEqual(snapshot(elapsed: -.infinity).info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 0)
    }

    func testSteadyPlaybackNeverRepublishes() {
        let first = snapshot(elapsed: 10)
        // 5 s later the playhead is where MediaPlayer extrapolated it.
        XCTAssertFalse(snapshot(elapsed: 15.2).needsPublish(after: first, interval: 5))
        XCTAssertFalse(snapshot(elapsed: 10.4, paused: false).needsPublish(after: first, interval: 0.5))
    }

    func testStateChangesRepublish() {
        let first = snapshot(elapsed: 10)
        XCTAssertTrue(snapshot(elapsed: 10).needsPublish(after: nil, interval: 0))
        XCTAssertTrue(snapshot(elapsed: 10, paused: true).needsPublish(after: first, interval: 0))
        XCTAssertTrue(snapshot(elapsed: 10, rate: 2).needsPublish(after: first, interval: 0))
        XCTAssertTrue(snapshot(elapsed: 300).needsPublish(after: first, interval: 1), "seek")
        XCTAssertTrue(snapshot(elapsed: 10, duration: 1300).needsPublish(after: first, interval: 0))
        XCTAssertTrue(snapshot(elapsed: 10, hasNext: true).needsPublish(after: first, interval: 0))
    }

    func testPausedDoesNotExtrapolate() {
        let paused = snapshot(elapsed: 10, paused: true)
        XCTAssertFalse(snapshot(elapsed: 10, paused: true).needsPublish(after: paused, interval: 60))
        XCTAssertTrue(snapshot(elapsed: 40, paused: true).needsPublish(after: paused, interval: 60), "seek while paused")
    }

    // MARK: Remote commands

    func testRemoteActionCommands() {
        XCTAssertEqual(RemoteAction.play.mpvCommand, ["set", "pause", "no"])
        XCTAssertEqual(RemoteAction.pause.mpvCommand, ["set", "pause", "yes"])
        XCTAssertEqual(RemoteAction.toggle.mpvCommand, ["cycle", "pause"])
        XCTAssertEqual(RemoteAction.seek(to: 61.5).mpvCommand, ["seek", "61.500", "absolute"])
        XCTAssertEqual(RemoteAction.seek(to: -4).mpvCommand, ["seek", "0.000", "absolute"])
        XCTAssertNil(RemoteAction.seek(to: .nan).mpvCommand)
        XCTAssertEqual(RemoteAction.skip(by: -10).mpvCommand, ["seek", "-10.000", "relative"])
        XCTAssertNil(RemoteAction.skip(by: 0).mpvCommand)
        XCTAssertNil(RemoteAction.next.mpvCommand, "next goes through the Up Next gate, never mpv")
    }

    // MARK: Bridge

    func testBridgeDoesNothingUntilAttached() {
        let system = FakeSystem()
        let bridge = NowPlayingBridge(system: system)
        bridge.update(snapshot(), owner: UUID())
        bridge.setArtwork(nil, owner: UUID())
        bridge.detach(owner: UUID())
        XCTAssertEqual(system.installs, 0)
        XCTAssertTrue(system.published.isEmpty)
        XCTAssertEqual(system.artworkSets, 0)
        XCTAssertEqual(system.uninstalls, 0)
    }

    func testBridgeDedupesAndRoutesCommands() {
        var now: TimeInterval = 100
        let system = FakeSystem()
        let bridge = NowPlayingBridge(system: system, clock: { now })
        let client = FakeClient()
        let owner = UUID()
        bridge.attach(owner: owner, client: client)
        bridge.attach(owner: owner, client: client)
        XCTAssertEqual(system.installs, 1, "re-attach by the same owner is idempotent")

        bridge.update(snapshot(elapsed: 10, hasNext: true), owner: owner)
        now += 2
        bridge.update(snapshot(elapsed: 12, hasNext: true), owner: owner)
        XCTAssertEqual(bridge.publishCount, 1)
        XCTAssertEqual(system.published.last?.1, .playing)
        XCTAssertEqual(system.nextEnabled, [true])

        bridge.update(snapshot(elapsed: 12, paused: true, hasNext: true), owner: owner)
        XCTAssertEqual(bridge.publishCount, 2)
        XCTAssertEqual(system.published.last?.1, .paused)
        XCTAssertEqual(system.nextEnabled, [true], "unchanged next state is not re-sent")

        XCTAssertEqual(system.handler?(.toggle), true)
        client.result = false
        XCTAssertEqual(system.handler?(.next), false)
        XCTAssertEqual(client.actions, [.toggle, .next])

        bridge.update(snapshot(), owner: UUID())
        XCTAssertEqual(bridge.publishCount, 2, "a stale owner cannot publish")

        bridge.detach(owner: owner)
        XCTAssertFalse(bridge.isAttached)
        XCTAssertEqual(system.uninstalls, 1)
        XCTAssertNil(system.published.last?.0)
        XCTAssertEqual(system.published.last?.1, .stopped)
        bridge.detach(owner: owner)
        XCTAssertEqual(system.uninstalls, 1, "detach is idempotent")
    }

    func testNewOwnerReplacesOldOne() {
        let system = FakeSystem()
        let bridge = NowPlayingBridge(system: system)
        let first = UUID(), second = UUID()
        let a = FakeClient(), b = FakeClient()
        bridge.attach(owner: first, client: a)
        bridge.attach(owner: second, client: b)
        _ = system.handler?(.play)
        XCTAssertEqual(a.actions, [])
        XCTAssertEqual(b.actions, [.play])
        bridge.detach(owner: first)
        XCTAssertTrue(bridge.isAttached, "the old owner's late stop must not clear the new session")
    }

    // MARK: PiP frames

    func testFrameSizingKeepsAspectCapsAndIsEven() {
        let a = PiPFrameSizing.pixelSize(window: CGSize(width: 480, height: 270), scale: 2, aspect: 16.0 / 9)
        XCTAssertEqual(a.width, 960); XCTAssertEqual(a.height, 540)
        let b = PiPFrameSizing.pixelSize(window: CGSize(width: 1600, height: 900), scale: 2, aspect: 2.39)
        XCTAssertEqual(b.width, PiPFrameSizing.maxWidth)
        XCTAssertEqual(b.width % 2, 0); XCTAssertEqual(b.height % 2, 0)
        XCTAssertEqual(Double(b.width) / Double(b.height), 2.39, accuracy: 0.01)
        let c = PiPFrameSizing.pixelSize(window: .zero, scale: 2, aspect: .nan)
        XCTAssertEqual(c.width, 1280); XCTAssertEqual(c.height, 720)
        let d = PiPFrameSizing.pixelSize(window: CGSize(width: 333, height: 1), scale: 1, aspect: 4.0 / 3)
        XCTAssertEqual(d.width % 2, 0); XCTAssertEqual(d.height % 2, 0)
    }

    func testBackPressureDropsInsteadOfQueueing() {
        var pressure = PiPBackPressure()
        XCTAssertTrue(pressure.admit(ready: true))
        XCTAssertFalse(pressure.admit(ready: false))
        XCTAssertFalse(pressure.admit(ready: false))
        XCTAssertTrue(pressure.admit(ready: true))
        XCTAssertEqual(pressure.enqueued, 2)
        XCTAssertEqual(pressure.skipped, 2)
    }

    // MARK: PiP playback state

    func testPiPStateFromSnapshotAndTimeRange() {
        let state = PiPPlaybackState(snapshot(elapsed: 33, paused: true, rate: 1.25))
        XCTAssertEqual(state.position, 33)
        XCTAssertTrue(state.paused)
        XCTAssertEqual(state.timebaseRate, 0)
        XCTAssertEqual(state.timeRange.duration.seconds, 1200, accuracy: 0.01)
        XCTAssertEqual(state.timeRange.start, .zero)
        let live = PiPPlaybackState(position: 5, duration: 0)
        XCTAssertEqual(live.timeRange.duration, .positiveInfinity)
        XCTAssertEqual(live.timebaseRate, 1)
        XCTAssertEqual(PiPPlaybackState(position: 0, duration: 10, paused: false, rate: 2).timebaseRate, 2)
    }

    func testPiPControlCommands() {
        XCTAssertEqual(PiPPlaybackState.command(setPlaying: true), ["set", "pause", "no"])
        XCTAssertEqual(PiPPlaybackState.command(setPlaying: false), ["set", "pause", "yes"])
        XCTAssertEqual(PiPPlaybackState.command(skip: CMTime(seconds: 15, preferredTimescale: 600)),
                       ["seek", "15.000", "relative"])
        XCTAssertEqual(PiPPlaybackState.command(skip: CMTime(seconds: -15, preferredTimescale: 600)),
                       ["seek", "-15.000", "relative"])
    }
}

/// The gate method PiP frames use: runs with the existing context only, never
/// creates one, and never runs after stop.
final class RenderContextGatePiPTests: XCTestCase {
    private let context = OpaquePointer(bitPattern: 0x300)!

    func testWithContextNeedsAnExistingContextAndStopsAfterStop() {
        var creates = 0, frees = 0, bodies = 0
        let gate = RenderContextGate<Int>(create: { _ in creates += 1; return self.context },
                                          free: { _, _ in frees += 1 })
        XCTAssertFalse(gate.withContext { _ in bodies += 1 }, "not attached")
        gate.attach()
        XCTAssertFalse(gate.withContext { _ in bodies += 1 }, "no context yet: PiP must not create it")
        XCTAssertEqual(creates, 0)
        gate.prepare(cgl: 1)
        XCTAssertTrue(gate.withContext { XCTAssertEqual($0, self.context); bodies += 1 })
        gate.stop()
        XCTAssertFalse(gate.withContext { _ in bodies += 1 })
        XCTAssertEqual(bodies, 1)
        XCTAssertEqual(creates, 1)
        XCTAssertEqual(frees, 1)
    }
}
