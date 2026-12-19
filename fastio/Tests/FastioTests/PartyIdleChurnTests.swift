import Combine
import XCTest
@testable import Fastio

/// Idle Watch Party must not re-render or reschedule: the release gate counted
/// 33-35 page updates in 11 s with no room. These isolate each cause with
/// private fixtures (no app session, account, settings or network).
final class PartyIdleChurnTests: XCTestCase {
    // MARK: Playback status publication

    @MainActor func testTickWithoutRoomPublishesNothing() async {
        let store = PartyStore(clock: { 1_000_000 })
        let sync = PartyPlaybackSync(store: store, player: ControlledPartyPlayer(key: "fixture"))
        var published = 0
        let watch = sync.objectWillChange.sink { published += 1 }
        defer { watch.cancel() }
        for _ in 0..<44 { await sync.tick() } // 11 s at the former 250 ms cadence
        XCTAssertEqual(published, 0)
        XCTAssertEqual(sync.status, "Join a room to synchronize playback.")
        sync.reset(); sync.reset()
        XCTAssertEqual(published, 0, "reset is not a publication")
    }

    @MainActor func testRoomStatusPublishesOnlyRealChangesAcrossReconnection() async {
        let f = PartyLiveFixture(), host = f.client("Host")
        defer { host.reset() }
        await host.create(media: f.media); await partyEventually { host.liveConnected }
        let player = ControlledPartyPlayer(key: f.media.key, position: 30)
        player.playbackControlSample = nil
        let sync = PartyPlaybackSync(store: host, player: player)
        var statuses: [String] = []
        let watch = sync.$status.dropFirst().sink { statuses.append($0) }
        defer { watch.cancel() }

        for _ in 0..<10 { await sync.tick() }
        XCTAssertEqual(statuses, ["Choose a source for the room’s title to synchronize this Mac."])

        player.playbackControlSample = ControlledPartyPlayer(key: f.media.key, position: 30).playbackControlSample
        for _ in 0..<10 { await sync.tick() }
        XCTAssertEqual(statuses.last, "Live · Your player controls the room.")
        XCTAssertEqual(statuses.count, 2)
        let statesBeforeReconnect = f.stateCount
        XCTAssertGreaterThan(statesBeforeReconnect, 0, "host coordination still publishes its player")

        // Reconnection: a status change on the way down and on the way back, no repeats.
        f.rejectJoin = true
        await host.reconnect()
        for _ in 0..<5 { await sync.tick() }
        XCTAssertFalse(host.liveConnected)
        f.rejectJoin = false
        await host.reconnect()
        await partyEventually { host.liveConnected }
        for _ in 0..<10 { await sync.tick() }
        XCTAssertEqual(statuses.last, "Live · Your player controls the room.")
        XCTAssertEqual(statuses.count, 4, "\(statuses)")
        for (a, b) in zip(statuses, statuses.dropFirst()) { XCTAssertNotEqual(a, b) }
        XCTAssertGreaterThan(f.stateCount, statesBeforeReconnect, "a reconnected host republishes a fresh sample")
    }

    @MainActor func testBufferSyncStatusIsPublishedOnceWhileWaiting() async {
        let f = PartyLiveFixture(), host = f.client("Host")
        defer { host.reset() }
        await host.create(media: f.media); await partyEventually { host.liveConnected }
        let player = ControlledPartyPlayer(key: f.media.key, position: 10)
        let sync = PartyPlaybackSync(store: host, player: player)
        await sync.tick()
        player.playbackControlSample?.buffering = true
        var published = 0
        let watch = sync.objectWillChange.sink { published += 1 }
        defer { watch.cancel() }
        for _ in 0..<12 { await sync.tick() }
        XCTAssertEqual(sync.status, "Host is buffering. Guests wait at the shared position.")
        XCTAssertEqual(published, 1)
        XCTAssertEqual(host.room?.playback?.paused, true, "guests still hold at the shared position")
    }

    // MARK: Session schedule

    /// Real-time settle for the in-room cadence, which sleeps between ticks.
    @MainActor private func settle(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2_000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(condition(), "Condition did not settle", file: file, line: line)
    }

    @MainActor func testIdleSessionParksWithoutPollingAndRebindsOnWake() async {
        var binds = 0, ticks = 0, maintains = 0, room = false
        let driver = PartySessionDriver(interval: .milliseconds(1), bind: { binds += 1 }, hasRoom: { room },
                                        maintain: { maintains += 1 }, tick: { ticks += 1 })
        let loop = Task { await driver.run() }
        await partyEventually { driver.wake.isWaiting }
        XCTAssertEqual([binds, ticks, maintains], [1, 1, 0])
        try? await Task.sleep(for: .milliseconds(30)) // a 1 ms poll would have ticked ~30 times
        XCTAssertEqual([binds, ticks], [1, 1], "no timer while idle")

        // An account, profile or backend change wakes it to rebind for the next join.
        driver.wake.signal(); driver.wake.signal(); driver.wake.signal()
        await partyEventually { binds == 2 && driver.wake.isWaiting }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual([binds, ticks], [2, 2], "signals coalesce into one pass")

        // A room (join, invitation, companion link) restores the live cadence.
        room = true; driver.wake.signal()
        await settle { ticks >= 6 }
        XCTAssertGreaterThan(maintains, 0)
        XCTAssertFalse(driver.wake.isWaiting)

        // Leaving parks it again.
        room = false
        await settle { driver.wake.isWaiting }
        let parked = ticks
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(ticks, parked)

        loop.cancel()
        await loop.value
        XCTAssertFalse(driver.wake.isWaiting)
    }

    @MainActor func testWakeSignalKeepsEarlySignalAndCancellationLeavesNoneBehind() async {
        let wake = PartyWakeSignal()
        wake.signal()
        await wake.wait() // returns: a signal raised before the wait is not lost

        var woke = false
        let waiter = Task { await wake.wait(); woke = true }
        await partyEventually { wake.isWaiting }
        waiter.cancel()
        await waiter.value
        XCTAssertTrue(woke)
        XCTAssertFalse(wake.isWaiting)

        var second = false
        let next = Task { await wake.wait(); second = true }
        await partyEventually { wake.isWaiting }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(second, "cancellation must not leave a stale signal")
        wake.signal()
        await next.value
        XCTAssertTrue(second)
    }

    // MARK: Page update scope

    @MainActor func testHiddenPageDefersSourceChangesToOneRefreshOnReturn() {
        let shown = CurrentValueSubject<Bool, Never>(true), room = PassthroughSubject<Void, Never>()
        let status = PassthroughSubject<Void, Never>(), account = PassthroughSubject<Void, Never>()
        var shows = 0
        let updates = PartyScreenUpdates(shown: shown.eraseToAnyPublisher(),
                                         deferrable: [room.eraseToAnyPublisher(), status.eraseToAnyPublisher()],
                                         immediate: [account.eraseToAnyPublisher()], onShow: { shows += 1 })
        var renders = 0
        let watch = updates.objectWillChange.sink { renders += 1 }
        defer { watch.cancel() }
        XCTAssertEqual(shows, 1, "showing the page rechecks the session scope")

        room.send(); status.send()
        XCTAssertEqual(renders, 2, "a shown page follows the room")

        shown.send(false)
        for _ in 0..<35 { room.send(); status.send() }
        XCTAssertEqual(renders, 2, "a hidden page does not re-render")
        XCTAssertTrue(updates.hasPendingRefresh)

        shown.send(true)
        XCTAssertEqual(renders, 3, "one refresh brings the returning page up to date")
        XCTAssertEqual(shows, 2)
        XCTAssertFalse(updates.hasPendingRefresh)

        shown.send(false); shown.send(true)
        XCTAssertEqual(renders, 3, "nothing changed while hidden, nothing to render")
    }

    @MainActor func testAccountProfileAndRoomIdentityRefreshHiddenPageImmediately() {
        let shown = CurrentValueSubject<Bool, Never>(false), status = PassthroughSubject<Void, Never>()
        let identity = PassthroughSubject<Void, Never>()
        let updates = PartyScreenUpdates(shown: shown.eraseToAnyPublisher(), deferrable: [status.eraseToAnyPublisher()],
                                         immediate: [identity.eraseToAnyPublisher()])
        var renders = 0
        let watch = updates.objectWillChange.sink { renders += 1 }
        defer { watch.cancel() }
        status.send()
        XCTAssertTrue(updates.hasPendingRefresh)
        identity.send()
        XCTAssertEqual(renders, 1, "stale code and source fields are cleared without waiting for the tab")
        XCTAssertFalse(updates.hasPendingRefresh, "that render already carried the deferred change")
        shown.send(true)
        XCTAssertEqual(renders, 1)
    }

    @MainActor func testPageScopeIgnoresDuplicateShownValues() {
        let shown = PassthroughSubject<Bool, Never>()
        var shows = 0
        let updates = PartyScreenUpdates(shown: shown.eraseToAnyPublisher(), deferrable: [], immediate: [],
                                         onShow: { shows += 1 })
        var renders = 0
        let watch = updates.objectWillChange.sink { renders += 1 }
        defer { watch.cancel() }
        shown.send(true); shown.send(true); shown.send(true)
        XCTAssertEqual(shows, 1)
        XCTAssertEqual(renders, 0)
        XCTAssertEqual(updates.isShown, true)
    }
}
