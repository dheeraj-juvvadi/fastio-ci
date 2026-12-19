import XCTest
@testable import Fastio

@MainActor
final class ControlledPartyPlayer: PlaybackControlling {
    var playbackControlSample: PlaybackControlSample?
    var commands: [(UUID, PlaybackControlCommand)] = []
    init(key: String, position: Double = 0, paused: Bool = false) {
        playbackControlSample = PlaybackControlSample(sessionID: UUID(), mediaKey: key, position: position,
            duration: 600, paused: paused, buffering: false, rate: 1, ready: true)
    }
    func applyPlaybackControl(_ command: PlaybackControlCommand, sessionID: UUID) -> Bool {
        guard playbackControlSample?.sessionID == sessionID else { return false }
        commands.append((sessionID, command))
        if let value = command.position { playbackControlSample?.position = value }
        if let value = command.paused { playbackControlSample?.paused = value }
        if let value = command.rate { playbackControlSample?.rate = value }
        return true
    }
}

/// An isolated wire endpoint per client, routed by a deterministic local bus.
/// Production PartyRealtime still encodes/decodes every Phoenix frame.
@MainActor
final class PartyTestSocket: PartyWebSocket {
    var sent: [[String: Any]] = []
    var incoming: [String] = []
    var waiter: CheckedContinuation<String, Error>?
    var closed = false
    var onSend: (([String: Any]) -> Void)?
    func send(_ text: String) async throws {
        guard !closed else { throw URLError(.networkConnectionLost) }
        let frame = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        sent.append(frame); onSend?(frame)
    }
    func receive() async throws -> String {
        if !incoming.isEmpty { return incoming.removeFirst() }
        if closed { throw URLError(.cancelled) }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func deliver(_ frame: [String: Any]) {
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
        if let waiter { self.waiter = nil; waiter.resume(returning: text) }
        else { incoming.append(text) }
    }
    func close() {
        closed = true
        let pending = waiter; waiter = nil
        pending?.resume(throwing: URLError(.cancelled))
    }
}

@MainActor
final class PartyLiveFixture {
    var clock: Int64 = 1_000_000
    var roomID = "room-one"
    let media = PartyMedia(type: "movie", meta_id: "fixture-film", meta_type: "movie", title: "Local fixture")
    var hostID: String?
    var members: [String: String] = [:]
    var saved: [String: Any]?
    var sockets: [PartyTestSocket] = []
    var broadcasts: [[String: Any]] = []
    var rejectJoin = false
    var failHeartbeat = false
    var heartbeatCount = 0
    var terminalError: String?
    var holdUpdate = false
    var heldUpdate: CheckedContinuation<Data, Error>?
    var updateCount = 0
    var hostOnly = true
    var latestMedia: [String: Any]?
    var linkCalls: [[String: Any]] = []
    var leaveCalls = 0
    var chatRPC: PartyStore.RPC?
    func client(_ name: String, profileIndex: Int? = nil) -> PartyStore {
        let store = PartyStore(clock: { self.clock })
        store.configure(name: name, profileIndex: profileIndex, realtime: { partyID, memberID in
            PartyRealtime(partyID: partyID, memberID: memberID, token: { "fixture-token" }, makeSocket: {
                let socket = PartyTestSocket()
                self.sockets.append(socket)
                socket.onSend = { [weak socket] frame in
                    guard let socket else { return }
                    if frame["event"] as? String == "phx_join" {
                        let payload = frame["payload"] as! [String: Any]
                        XCTAssertEqual(payload["access_token"] as? String, "fixture-token")
                        XCTAssertEqual((payload["config"] as? [String: Any])?["private"] as? Bool, true)
                        socket.deliver(["topic": frame["topic"]!, "event": "phx_reply", "ref": frame["ref"]!,
                                        "join_ref": frame["join_ref"]!, "payload": ["status": self.rejectJoin ? "error" : "ok", "response": [:]]])
                    } else if frame["event"] as? String == "broadcast" {
                        self.broadcasts.append(frame)
                        for other in self.sockets where other !== socket && !other.closed {
                            guard let join = other.sent.first, join["topic"] as? String == frame["topic"] as? String else { continue }
                            other.deliver(["topic": frame["topic"]!, "event": "broadcast", "payload": frame["payload"]!,
                                           "join_ref": join["ref"]!])
                        }
                    }
                }
                return socket
            })
        }) { name, params in
            if name == "watch_party_enabled" { return Data("true".utf8) }
            if name == "watch_party_heartbeat" { self.heartbeatCount += 1 }
            if name == "watch_party_heartbeat", self.failHeartbeat { throw URLError(.notConnectedToInternet) }
            if let error = self.terminalError { return try JSONSerialization.data(withJSONObject: ["error": error]) }
            if ["watch_party_list_messages", "watch_party_send_message"].contains(name), let chat = self.chatRPC {
                return try await chat(name, params)
            }
            let device = params["p_device_id"] as? String ?? ""
            if name == "watch_party_create" { self.hostID = device }
            if name == "watch_party_create" || name == "watch_party_join" { self.members[device] = params["p_display_name"] as? String }
            if name == "watch_party_link_profile" { self.linkCalls.append(params) }
            if name == "watch_party_set_host_only" {
                guard device == self.hostID else { throw PartyFailure(code: "forbidden") }
                self.hostOnly = params["p_host_only"] as? Bool ?? true
            }
            if name == "watch_party_update" {
                guard self.members[device] != nil, device == self.hostID || !self.hostOnly else { throw PartyFailure(code: "forbidden") }
                if let media = params["p_media"] as? [String: Any] {
                    guard device == self.hostID else { throw PartyFailure(code: "forbidden") }
                    self.latestMedia = media
                }
                self.updateCount += 1
                if self.holdUpdate { return try await withCheckedThrowingContinuation { self.heldUpdate = $0 } }
                if let playback = params["p_playback"] as? [String: Any] { self.saved = playback }
            }
            if name == "watch_party_leave" { self.leaveCalls += 1; self.members.removeValue(forKey: device); return Data("{\"ok\":true}".utf8) }
            var room: [String: Any] = ["id": self.roomID, "code": "ABC234", "host_member_id": self.hostID!,
                "host_only": self.hostOnly, "media": try self.latestMedia ?? JSONSerialization.jsonObject(with: JSONEncoder().encode(self.media)), "max_members": 8]
            if let saved = self.saved { room["playback"] = saved }
            return try JSONSerialization.data(withJSONObject: ["party": room, "member_id": name == "watch_party_link_profile" ? self.hostID! : device,
                "members": self.members.map { ["id": $0.key, "display_name": $0.value] }, "server_time_ms": self.clock])
        }
        return store
    }
    func inject(_ playback: PartyPlayback, to socket: PartyTestSocket, topic: String? = nil, joinRef: String? = nil) {
        let join = socket.sent.first!
        socket.deliver(["topic": topic ?? (join["topic"] as! String), "event": "broadcast",
            "join_ref": joinRef ?? (join["ref"] as! String),
            "payload": ["event": "state", "payload": try! JSONSerialization.jsonObject(with: JSONEncoder().encode(playback))]])
    }
    var stateCount: Int { broadcasts.filter { ($0["payload"] as? [String: Any])?["event"] as? String == "state" }.count }
}

@MainActor
func partyEventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0..<300 {
        if condition() { return }
        await Task.yield()
    }
    XCTAssertTrue(condition(), "Condition did not settle", file: file, line: line)
}

final class PartyPlaybackSyncTests: XCTestCase {
    @MainActor func testTwoIsolatedClientsPropagateHostPlayPauseSeekWithoutGuestFeedback() async {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        let hp = ControlledPartyPlayer(key: f.media.key, position: 20)
        let gp = ControlledPartyPlayer(key: f.media.key, paused: true)
        let hs = PartyPlaybackSync(store: host, player: hp), gs = PartyPlaybackSync(store: guest, player: gp)
        await hs.tick(); await partyEventually { guest.room?.playback?.position_ms == 20_000 }
        await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.position, 20)
        XCTAssertEqual(gp.playbackControlSample?.paused, false)
        hp.playbackControlSample?.paused = true; f.clock += 1_100
        await hs.tick(); await partyEventually { guest.room?.playback?.paused == true }; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.paused, true)
        hp.playbackControlSample?.position = 120; f.clock += 1_100
        await hs.tick(); await partyEventually { guest.room?.playback?.position_ms == 120_000 }; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.position, 120)
        hp.playbackControlSample?.paused = false; hp.playbackControlSample?.rate = 1.5; f.clock += 1_100
        await hs.tick(); await partyEventually { guest.room?.playback?.rate == 1.5 }; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.paused, false)
        XCTAssertEqual(gp.playbackControlSample?.rate, 1.5)
        let count = f.stateCount
        gp.playbackControlSample?.position = 400 // guest's local seek must not become a broadcast
        f.clock += 1_100; await gs.tick(); await gs.tick()
        XCTAssertEqual(f.stateCount, count)
        XCTAssertTrue(hp.commands.isEmpty)
    }

    @MainActor func testLateJoinReconnectAndPlayerReplacementCatchUpFromFreshHostState() async {
        let f = PartyLiveFixture(), host = f.client("Host")
        defer { host.reset() }
        await host.create(media: f.media); await partyEventually { host.liveConnected }
        let hp = ControlledPartyPlayer(key: f.media.key, position: 40)
        let hs = PartyPlaybackSync(store: host, player: hp)
        await hs.tick()
        f.clock += 5_000; hp.playbackControlSample?.position = 45
        let guest = f.client("Late guest"); defer { guest.reset() }
        await guest.join(code: "ABC234"); await partyEventually { guest.liveConnected }
        let gp = ControlledPartyPlayer(key: f.media.key), gs = PartyPlaybackSync(store: guest, player: gp)
        await hs.tick(); await partyEventually { guest.room?.playback?.position_ms == 45_000 }; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.position, 45)
        await guest.reconnect(); await partyEventually { guest.liveConnected }
        f.clock += 8_000; hp.playbackControlSample?.position = 53
        gp.playbackControlSample?.sessionID = UUID(); gp.playbackControlSample?.position = 0
        await hs.tick(); await partyEventually { guest.room?.playback?.position_ms == 53_000 }; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.position, 53)
        XCTAssertEqual(gp.commands.last?.0, gp.playbackControlSample?.sessionID)
    }

    @MainActor func testDriftHysteresisHardSeekPausedToleranceAndRateRestoration() async {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        await host.publishLive(paused: false, position: 10_000, rate: 1, persist: false)
        await partyEventually { guest.room?.playback != nil }
        let gp = ControlledPartyPlayer(key: f.media.key, position: 10.5), gs = PartyPlaybackSync(store: guest, player: gp)
        await gs.tick(); XCTAssertEqual(gp.playbackControlSample?.rate, 0.95)
        gp.playbackControlSample?.position = 10.15; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.rate, 0.95) // keep nudging inside start threshold
        gp.playbackControlSample?.position = 10.05; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.rate, 1)
        gp.playbackControlSample?.position = 9.5; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.rate, 1.05)
        gs.reset(); XCTAssertEqual(gp.playbackControlSample?.rate, 1)
        gp.playbackControlSample?.position = 14; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.position, 10)
        await host.publishLive(paused: true, position: 10_000, rate: 1, persist: false)
        await partyEventually { guest.room?.playback?.paused == true }
        f.clock += 1_100; gp.playbackControlSample?.position = 10.4; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.position, 10.4)
        gp.playbackControlSample?.position = 10.6; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.position, 10)
    }

    @MainActor func testStaleDuplicateWrongMediaOldRoomOldJoinAndNonHostEventsIgnored() async {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        await host.publishLive(paused: true, position: 20_000, rate: 1, persist: false)
        await partyEventually { guest.room?.playback != nil }
        let accepted = guest.room!.playback!, wire = f.sockets.last!
        var bad = accepted; bad.position_ms = 400_000
        f.inject(bad, to: wire) // duplicate identity with altered data
        bad.seq = 0; f.inject(bad, to: wire)
        bad.seq = 99; bad.media_key = "other"; f.inject(bad, to: wire)
        bad.media_key = f.media.key; f.inject(bad, to: wire, topic: "realtime:watch-party:old-room")
        f.inject(bad, to: wire, joinRef: "old-join")
        bad.member_id = guest.memberID; f.inject(bad, to: wire)
        bad.member_id = host.memberID; bad.at = f.clock + 20_000; f.inject(bad, to: wire)
        bad.at = f.clock; bad.rate = -1; f.inject(bad, to: wire)
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(guest.room?.playback, accepted)
        guest.reset()
        f.inject(accepted, to: wire)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(guest.room)
        XCTAssertFalse(guest.liveConnected)
    }

    @MainActor func testLoadingBufferingWrongTitleAndDisconnectedPlayersAreNotCommanded() async {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        await host.publishLive(paused: false, position: 40_000, rate: 1, persist: false)
        await partyEventually { guest.room?.playback != nil }
        let gp = ControlledPartyPlayer(key: f.media.key), gs = PartyPlaybackSync(store: guest, player: gp)
        gp.playbackControlSample?.ready = false; await gs.tick()
        gp.playbackControlSample?.ready = true; gp.playbackControlSample?.buffering = true; await gs.tick()
        gp.playbackControlSample?.buffering = false; gp.playbackControlSample?.mediaKey = "wrong"; await gs.tick()
        XCTAssertTrue(gp.commands.isEmpty)
        gp.playbackControlSample?.mediaKey = f.media.key; await gs.tick()
        XCTAssertEqual(gp.playbackControlSample?.position, 40)
        gp.commands = []; f.failHeartbeat = true; await guest.refresh(); await gs.tick()
        XCTAssertTrue(gp.commands.isEmpty)
        XCTAssertFalse(guest.liveConnected)
    }

    @MainActor func testRejectedPrivateChannelNeverClaimsLiveOrAppliesSavedState() async {
        let f = PartyLiveFixture(); f.rejectJoin = true
        let host = f.client("Host"); defer { host.reset() }
        await host.create(media: f.media)
        await partyEventually { f.sockets.first?.closed == true }
        let player = ControlledPartyPlayer(key: f.media.key), sync = PartyPlaybackSync(store: host, player: player)
        await sync.tick()
        XCTAssertFalse(host.liveConnected); XCTAssertTrue(host.connected)
        XCTAssertTrue(player.commands.isEmpty)
        XCTAssertNotNil(host.liveMessage)
        XCTAssertEqual(f.stateCount, 0)
        await host.publish(paused: true, position: 10_000, rate: 1)
        XCTAssertEqual(host.room?.playback?.position_ms, 10_000)
        XCTAssertFalse(host.liveConnected)
    }

    @MainActor func testHostBufferingPublishesPauseAndRecoveryResumes() async {
        let f = PartyLiveFixture(), host = f.client("Host")
        defer { host.reset() }
        await host.create(media: f.media); await partyEventually { host.liveConnected }
        let player = ControlledPartyPlayer(key: f.media.key), sync = PartyPlaybackSync(store: host, player: player)
        await sync.tick(); player.playbackControlSample?.buffering = true; await sync.tick()
        XCTAssertEqual(host.room?.playback?.paused, true)
        player.playbackControlSample?.buffering = false; await sync.tick()
        XCTAssertEqual(host.room?.playback?.paused, false)
    }

    @MainActor func testInFlightSaveCoalescesNewActionsWithoutDisconnectOrStaleRollback() async throws {
        let f = PartyLiveFixture(), host = f.client("Host")
        defer { host.reset() }
        await host.create(media: f.media); await partyEventually { host.liveConnected }
        f.holdUpdate = true
        await host.publishLive(paused: true, position: 10_000, rate: 1, persist: true)
        try await Task.sleep(for: .milliseconds(1600))
        await partyEventually { f.heldUpdate != nil }
        XCTAssertTrue(host.busy)
        let stale = host.room!.playback!
        await host.publishLive(paused: false, position: 30_000, rate: 1.5, persist: true)
        XCTAssertTrue(host.liveConnected)
        let oldRoom: [String: Any] = ["id": f.roomID, "code": "ABC234", "host_member_id": host.memberID!, "host_only": true,
            "media": try JSONSerialization.jsonObject(with: JSONEncoder().encode(f.media)),
            "playback": try JSONSerialization.jsonObject(with: JSONEncoder().encode(stale))]
        let reply = try JSONSerialization.data(withJSONObject: ["party": oldRoom, "member_id": host.memberID!,
            "members": [["id": host.memberID!, "display_name": "Host"]], "server_time_ms": f.clock])
        f.holdUpdate = false
        f.heldUpdate?.resume(returning: reply); f.heldUpdate = nil
        await partyEventually { !host.busy }
        XCTAssertTrue(host.liveConnected)
        XCTAssertEqual(host.room?.playback?.position_ms, 30_000)
        try await Task.sleep(for: .milliseconds(1600))
        XCTAssertEqual(f.saved?["position_ms"] as? Int, 30_000)
        XCTAssertEqual(f.updateCount, 2)
        XCTAssertTrue(host.liveConnected)
    }

    @MainActor func testLeavingCancelsPendingSaveAndLateOldRoomState() async throws {
        let f = PartyLiveFixture(), host = f.client("Host")
        defer { host.reset() }
        await host.create(media: f.media); await partyEventually { host.liveConnected }
        await host.publishLive(paused: false, position: 10_000, rate: 1, persist: true)
        let old = host.room!.playback!, wire = f.sockets[0]
        await host.leave()
        f.roomID = "new-room"
        await host.create(media: f.media); await partyEventually { host.liveConnected }
        f.inject(old, to: wire)
        try await Task.sleep(for: .milliseconds(1600))
        XCTAssertEqual(host.room?.id, "new-room")
        XCTAssertNil(host.room?.playback)
        XCTAssertEqual(f.updateCount, 0)
    }

    @MainActor func testHostClosingPlayerPublishesOnePause() async {
        let f = PartyLiveFixture(), host = f.client("Host")
        defer { host.reset() }
        await host.create(media: f.media); await partyEventually { host.liveConnected }
        let player = ControlledPartyPlayer(key: f.media.key, position: 40), sync = PartyPlaybackSync(store: host, player: player)
        await sync.tick(); player.playbackControlSample = nil; await sync.tick()
        XCTAssertEqual(host.room?.playback?.paused, true)
        let count = f.stateCount
        await sync.tick(); XCTAssertEqual(f.stateCount, count)
    }

    func testActualMPVCommandMappingAndValidation() {
        XCTAssertEqual(PlaybackControlCommand(position: 12.5, paused: true, rate: 1.25).mpvCommands,
                       [["seek", "12.5", "absolute+exact"], ["set", "speed", "1.25"], ["set", "pause", "yes"]])
        XCTAssertFalse(PlaybackControlCommand(position: .infinity).isValid)
        XCTAssertFalse(PlaybackControlCommand(rate: .nan).isValid)
        XCTAssertFalse(PlaybackControlCommand(position: -1).isValid)
        XCTAssertTrue(PlaybackControlCommand(rate: 4.2).isValid)
    }
}
