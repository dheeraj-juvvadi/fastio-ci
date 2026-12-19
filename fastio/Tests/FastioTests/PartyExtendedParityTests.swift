import XCTest
@testable import Fastio

@MainActor final class PartyExtendedParityTests: XCTestCase {
    func testUnlockedGuestControlsReachHostThenRelockGuardsFurtherUpdates() async {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        let hp = ControlledPartyPlayer(key: f.media.key, position: 20)
        let hs = PartyPlaybackSync(store: host, player: hp)
        await hs.tick()
        await partyEventually { guest.room?.playback?.member_id == host.memberID }
        await guest.publish(paused: true, position: 90_000, rate: 1)
        XCTAssertNil(f.saved)
        await host.setHostOnly(false); await guest.refresh()
        XCTAssertTrue(guest.canControl)
        await guest.publish(paused: true, position: 90_000, rate: 1)
        XCTAssertEqual(f.saved?["member_id"] as? String, guest.memberID)
        XCTAssertEqual(guest.room?.playback?.member_id, guest.memberID)
        XCTAssertEqual(host.room?.host_only, false)
        XCTAssertTrue(host.members.contains(where: { $0.id == guest.memberID }))
        await partyEventually { host.room?.playback?.member_id == guest.memberID }
        await hs.tick()
        XCTAssertEqual(hp.playbackControlSample?.position, 90)
        XCTAssertEqual(hp.playbackControlSample?.paused, true)
        XCTAssertEqual(hp.commands.count, 1)
        await hs.tick(); XCTAssertEqual(hp.commands.count, 1)
        await host.setHostOnly(true); await guest.reconnect()
        await partyEventually { guest.liveConnected }
        XCTAssertFalse(guest.canControl)
        let count = f.updateCount
        await guest.publish(paused: false, position: 3_000, rate: 1)
        XCTAssertEqual(f.updateCount, count)
    }

    func testNativeViewerIntentOnlyPublishesForUnlockedGuestAndCurrentSession() async {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { guest.liveConnected && host.liveConnected }
        let gp = ControlledPartyPlayer(key: f.media.key, position: 5)
        let sync = PartyPlaybackSync(store: guest, player: gp)
        let sample = gp.playbackControlSample!
        sync.viewerInput("1|75.000|1|1.000", sample: sample)
        await Task.yield(); XCTAssertNil(f.saved)
        await host.setHostOnly(false); await guest.refresh()
        sync.viewerInput("2|75.000|1|1.000", sample: sample)
        await partyEventually { f.saved?["position_ms"] as? Int64 == 75_000 }
        await host.setHostOnly(true); await guest.refresh()
        let count = f.updateCount
        sync.viewerInput("3|120.000|0|1.000", sample: sample)
        await Task.yield(); XCTAssertEqual(f.updateCount, count)
        sync.reset()
    }

    func testCompanionLinksExistingSeatRevalidatesAndDisconnectsLocally() async {
        let f = PartyLiveFixture(), host = f.client("Viewer", profileIndex: 1), companion = f.client("Tablet", profileIndex: 1)
        defer { host.reset(); companion.reset() }
        await host.create(media: f.media); await partyEventually { host.liveConnected }
        await companion.linkCompanion()
        await partyEventually { companion.liveConnected }
        XCTAssertTrue(companion.isCompanion)
        XCTAssertFalse(companion.canControl); XCTAssertFalse(companion.isHost)
        XCTAssertEqual(f.members.count, 1)
        XCTAssertNil(f.linkCalls.first?["p_member_id"])
        XCTAssertEqual(f.linkCalls.last?["p_member_id"] as? String, host.memberID)
        let player = ControlledPartyPlayer(key: f.media.key, position: 87)
        let sync = PartyPlaybackSync(store: companion, player: player)
        await sync.tick(); XCTAssertTrue(player.commands.isEmpty)
        await companion.reconnect(); await partyEventually { companion.liveConnected }
        XCTAssertEqual(f.linkCalls.last?["p_member_id"] as? String, host.memberID)
        await companion.leave()
        XCTAssertNil(companion.room); XCTAssertFalse(companion.isCompanion)
        XCTAssertEqual(f.leaveCalls, 0); XCTAssertEqual(f.members.count, 1)
    }

    func testUnconfirmedGuestBroadcastCannotMoveHostPlayer() async {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        await host.setHostOnly(false)
        let count = f.heartbeatCount
        let forged = PartyPlayback(seq: 20, member_id: guest.memberID, paused: true,
            position_ms: 100_000, at: f.clock, media_key: f.media.key)
        f.inject(forged, to: f.sockets[0])
        await partyEventually { f.heartbeatCount > count }
        XCTAssertNil(host.room?.playback)
    }

    func testSizeOnlyReleaseHintRequiresOneExactByteMatch() throws {
        var hints = BehaviorHints()
        hints.videoSize = 1_200
        let a = ScoredStream(stream: Stream(url: "https://example.invalid/one", behaviorHints: hints), addonName: "One", addonLogo: nil)
        let b = ScoredStream(stream: Stream(url: "https://example.invalid/two", behaviorHints: hints), addonName: "Two", addonLogo: nil)
        let hint = try XCTUnwrap(PartyReleaseHint(hash: nil, file: nil, bytes: 1_200))
        XCTAssertEqual(hint.match(in: [a])?.id, a.id)
        XCTAssertNil(hint.match(in: [a, b]))
        let foreign = try JSONDecoder().decode(PartyReleaseHint.self,
            from: Data(#"{"url":"https://example.invalid/secret","headers":{"Authorization":"ignored"},"info_hash":"not-a-hash"}"#.utf8))
        XCTAssertNil(foreign.info_hash)
        XCTAssertNil(foreign.match(in: [a,b]))
    }

    func testShareReleaseRequiresHostAndNeverSendsProviderURLOrHeaders() async throws {
        let f = PartyLiveFixture(), host = f.client("Host"), guest = f.client("Guest")
        defer { host.reset(); guest.reset() }
        await host.create(media: f.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        let hash = String(repeating: "b", count: 40)
        let hint = try XCTUnwrap(PartyReleaseHint(hash: hash, file: 2, bytes: 1_200))
        await guest.shareRelease(hint); XCTAssertNil(f.latestMedia)
        await host.shareRelease(hint); await guest.refresh()
        XCTAssertEqual(guest.room?.media.source, hint)
        let source = try XCTUnwrap(f.latestMedia?["source"] as? [String: Any])
        XCTAssertEqual(Set(source.keys), Set(["info_hash", "file_idx", "video_size"]))
        let row = ScoredStream(stream: Stream(url: "https://example.invalid/token", infoHash: hash, fileIdx: 2), addonName: "", addonLogo: nil)
        XCTAssertEqual(hint.match(in: [row])?.id, row.id)
        XCTAssertNil(PartyReleaseHint(hash: "https://example.invalid/private", file: nil, bytes: nil))
        await host.shareRelease(nil); await guest.refresh()
        XCTAssertNil(guest.room?.media.source)
    }
}
