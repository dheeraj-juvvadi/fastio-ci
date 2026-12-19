import XCTest
@testable import Fastio

@MainActor final class PartyPresenceTests: XCTestCase {
    func testPlayerBufferingPausesHostUntilGuestIsReady() async throws {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        await host.refresh()
        let own = try XCTUnwrap(guest.memberID)
        let hp = ControlledPartyPlayer(key: f.media.key, position: 30)
        let gp = ControlledPartyPlayer(key: f.media.key, position: 30)
        let hs = PartyPlaybackSync(store: host, player: hp), gs = PartyPlaybackSync(store: guest, player: gp)
        await hs.tick()
        gp.playbackControlSample?.buffering = true
        await gs.tick()
        await partyEventually { host.presence.entries[own]?.status == .buffering }
        await hs.tick()
        XCTAssertEqual(hp.playbackControlSample?.paused, true)
        XCTAssertEqual(host.room?.playback?.waiting, true)
        await partyEventually { guest.room?.playback?.waiting == true }
        gp.playbackControlSample?.buffering = false
        await gs.tick()
        await partyEventually { host.presence.entries[own]?.status == .ready }
        await hs.tick()
        XCTAssertEqual(hp.playbackControlSample?.paused, false)
        XCTAssertEqual(host.room?.playback?.waiting, false)
        let tracked = f.sockets.flatMap(\.sent).filter { $0["event"] as? String == "presence" }
        XCTAssertTrue(tracked.contains { frame in
            let payload = frame["payload"] as? [String: Any]
            let presence = payload?["payload"] as? [String: Any]
            return payload?["event"] as? String == "track" && presence?["status"] as? String == "buffering"
        })
    }

    func testRoomUnblocksTheActualPlayerAfterTimeoutAndClearsWaitsOnLeave() async throws {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        await host.refresh()
        let own = try XCTUnwrap(guest.memberID)
        let hp = ControlledPartyPlayer(key: f.media.key, position: 20)
        let hs = PartyPlaybackSync(store: host, player: hp)
        await hs.tick()
        await guest.updatePresence(status: .loading, media: f.media.key)
        await partyEventually { host.presence.entries[own]?.status == .loading }
        await hs.tick(); XCTAssertEqual(hp.playbackControlSample?.paused, true)
        f.clock += 16_000
        await hs.tick(); XCTAssertEqual(hp.playbackControlSample?.paused, false)
        f.clock += 4_000
        await hs.tick(); XCTAssertEqual(hp.playbackControlSample?.paused, false)
        await guest.updatePresence(status: .ready, media: f.media.key)
        await partyEventually { host.presence.entries[own]?.status == .ready }
        await hs.tick()
        await guest.updatePresence(status: .buffering, media: f.media.key)
        await partyEventually { host.presence.entries[own]?.status == .buffering }
        await hs.tick(); XCTAssertEqual(hp.playbackControlSample?.paused, true)
        await host.leave(); await hs.tick()
        XCTAssertEqual(hp.playbackControlSample?.paused, false)
        XCTAssertTrue(host.presence.entries.isEmpty)
    }

    func testWaitLimitDoesNotRepauseSameStuckMemberAndRespectsManualPause() {
        var gate = PartyBufferWait()
        XCTAssertNil(gate.decide(paused: true, waitingState: false, waiters: ["A"], now: 100))
        XCTAssertEqual(gate.decide(paused: false, waitingState: false, waiters: ["A"], now: 200), .pause)
        XCTAssertNil(gate.decide(paused: true, waitingState: true, waiters: ["A"], now: 14_000))
        XCTAssertEqual(gate.decide(paused: true, waitingState: true, waiters: ["A"], now: 15_200), .resume)
        XCTAssertNil(gate.decide(paused: false, waitingState: false, waiters: ["A"], now: 30_000))
        XCTAssertNil(gate.decide(paused: false, waitingState: false, waiters: [], now: 31_000))
        XCTAssertEqual(gate.decide(paused: false, waitingState: false, waiters: ["A"], now: 31_500), .pause)
        gate.override(["A"], now: 31_600)
        XCTAssertNil(gate.decide(paused: false, waitingState: false, waiters: ["B"], now: 33_000))
        XCTAssertEqual(gate.decide(paused: false, waitingState: false, waiters: ["B"], now: 35_000), .pause)
    }

    func testPhoenixPresenceRefsDeparturesUnknownMembersAndBroadcastOnlyExpiry() throws {
        let book = PartyPresenceBook(), members: Set<String> = ["self", "A", "B", "C"]
        func packet(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
        func meta(_ ref: String, member: String = "A") -> [String: Any] {
            ["phx_ref": ref, "member_id": member, "media_key": "film", "status": "loading"]
        }
        try book.receive(packet(["A": ["metas": [meta("one"), meta("two")]], "outsider": ["metas": [meta("spoof")]]]),
                         snapshot: true, members: members, own: "self", now: 0)
        XCTAssertEqual(book.waiting(for: "film", excluding: "self"), ["A"])
        try book.receive(packet(["leaves": ["A": ["metas": [["phx_ref":"one"]]]]]), snapshot: false, members: members, own: "self", now: 2)
        XCTAssertNotNil(book.entries["A"])
        try book.receive(packet(["leaves": ["A": ["metas": [["phx_ref":"two"]]]]]), snapshot: false, members: members, own: "self", now: 3)
        book.set(.init(member_id: "A", status: .buffering, media_key: "film", behind_ms: nil), now: 4)
        XCTAssertNil(book.entries["A"])
        book.set(.init(member_id: "B", status: .buffering, media_key: "other", behind_ms: nil), now: 4)
        XCTAssertTrue(book.waiting(for: "film", excluding: "self").isEmpty)
        book.prune(members: members, now: 31_000)
        XCTAssertNil(book.entries["B"])
        try book.receive(packet(["joins": ["A":["metas":[meta("three")]]]]), snapshot: false, members: members, own: "self", now: 31_001)
        XCTAssertEqual(book.entries["A"]?.status, .loading)
        book.reset()
        XCTAssertTrue(book.entries.isEmpty); XCTAssertFalse(book.hasSnapshot)
    }

    func testTemporaryCoordinatorRequiresUnlockedRoomAndServerPresenceSnapshot() async throws {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        await host.setHostOnly(false); await guest.refresh()
        XCTAssertFalse(guest.coordinatesBuffering)
        let socket = f.sockets[1], join = try XCTUnwrap(socket.sent.first)
        socket.deliver(["topic": join["topic"]!, "event":"presence_state", "payload": [:], "join_ref":join["ref"]!])
        await partyEventually { guest.presence.hasSnapshot }
        XCTAssertTrue(guest.coordinatesBuffering)
        let hostID = try XCTUnwrap(host.memberID)
        socket.deliver(["topic":join["topic"]!, "event":"presence_diff", "join_ref":join["ref"]!,
                        "payload":["joins":[hostID:["metas":[["phx_ref":"back","member_id":hostID,"status":"ready"]]]]]])
        await partyEventually { guest.presence.entries[hostID]?.status == .ready }
        XCTAssertFalse(guest.coordinatesBuffering)
        await guest.reconnect()
        await partyEventually { guest.liveConnected }
        XCTAssertFalse(guest.presence.hasSnapshot)
    }
}
