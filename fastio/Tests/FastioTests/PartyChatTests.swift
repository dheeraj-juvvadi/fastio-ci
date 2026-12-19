import XCTest
@testable import Fastio

@MainActor final class PartyChatTests: XCTestCase {
    func testTwoClientsDeliverCanonicalMessageFromLiveHintAndRecoverHistory() async {
        let fixture = PartyLiveFixture()
        let host = fixture.client("Host"), guest = fixture.client("Guest")
        defer { host.reset(); guest.reset() }
        var messages: [[String: Any]] = []
        var notify = true
        var loseReply = false
        var keys: [String] = []

        func hint() {
            for socket in fixture.sockets where !socket.closed {
                guard let join = socket.sent.first else { continue }
                socket.deliver(["topic": join["topic"]!, "event": "broadcast", "join_ref": join["ref"]!,
                                "payload": ["event": "chat", "payload": ["body": "Untrusted broadcast text"]]])
            }
        }
        fixture.chatRPC = { name, params in
            guard params["p_party_id"] as? String == fixture.roomID,
                  let device = params["p_device_id"] as? String,
                  let member = fixture.members[device] else { throw PartyFailure(code: "not_member") }
            if name == "watch_party_list_messages" {
                let after = params["p_after"] as? Int64 ?? 0
                return try JSONSerialization.data(withJSONObject: ["messages": messages.filter { ($0["id"] as! Int64) > after }])
            }
            let key = try XCTUnwrap(params["p_client_id"] as? String)
            XCTAssertEqual(key.count, 20)
            keys.append(key)
            let body = try XCTUnwrap(params["p_body"] as? String)
            let row: [String: Any] = messages.first { $0["client_id"] as? String == key } ?? [
                "id": Int64(messages.count + 1), "client_id": key, "member_id": device, "name": member,
                "body": body, "sent_at": fixture.clock]
            if !messages.contains(where: { $0["client_id"] as? String == key }) { messages.append(row) }
            if notify { hint() }
            if loseReply { throw URLError(.networkConnectionLost) }
            return try JSONSerialization.data(withJSONObject: ["message": row])
        }

        await host.create(media: fixture.media); await guest.join(code: "ABC234")
        await partyEventually { host.liveConnected && guest.liveConnected }
        await host.chat.refresh(); await guest.chat.refresh()
        host.chat.draft = "  Welcome!  "
        await host.chat.sendDraft()
        await partyEventually { guest.chat.rows.count == 1 }
        XCTAssertEqual(guest.chat.rows[0].body, "Welcome!")
        XCTAssertFalse(guest.chat.rows[0].mine)
        XCTAssertTrue(host.chat.rows[0].mine)
        XCTAssertEqual(guest.chat.unread, 1)
        hint()
        guest.chat.setOpen(true)
        XCTAssertEqual(guest.chat.unread, 0)
        await partyEventually { !host.chat.loading && !guest.chat.loading }

        notify = false; loseReply = true
        guest.chat.draft = "Ready"
        await guest.chat.sendDraft()
        let optimisticKey = try! XCTUnwrap(guest.chat.rows.last?.id)
        XCTAssertEqual(guest.chat.rows.last?.delivery, .failed)
        let firstKey = keys.last
        loseReply = false
        await guest.chat.retry(optimisticKey)
        XCTAssertEqual(keys.last, firstKey)
        XCTAssertEqual(guest.chat.rows.last?.id, optimisticKey)
        XCTAssertEqual(guest.chat.rows.last?.delivery, .sent)
        XCTAssertEqual(messages.count, 2)
        await host.reconnect()
        await partyEventually { host.chat.rows.count == 2 }
        XCTAssertEqual(host.chat.rows.last?.body, "Ready")
        await guest.leave()
        XCTAssertNil(guest.room)
        XCTAssertTrue(guest.chat.rows.isEmpty)
        XCTAssertEqual(guest.chat.draft, "")
    }

    func testMissingBackendChatFeaturePreservesRoomAndFailedMessage() async {
        let fixture = PartyLiveFixture(), host = fixture.client("Host")
        defer { host.reset() }
        await host.create(media: fixture.media)
        fixture.chatRPC = { _, _ in throw PartyFailure(code: "PGRST202") }
        host.chat.draft = "Hello"
        await host.chat.sendDraft()
        XCTAssertNotNil(host.room)
        XCTAssertEqual(host.chat.rows.last?.delivery, .failed)
        XCTAssertTrue(host.chat.error?.contains("unavailable on this server") == true)
        fixture.chatRPC = { _, _ in throw PartyFailure(code: "removed") }
        await host.chat.refresh()
        XCTAssertNil(host.room)
        XCTAssertTrue(host.chat.rows.isEmpty)
    }

    func testResetDuringHistoryRequestDiscardsPreviousProfileReply() async {
        let chat = PartyChatStore()
        var pending: CheckedContinuation<Data, Error>?
        chat.attach(room: "old", member: "A", device: "old-device", name: "A", rpc: { _, _ in
            try await withCheckedThrowingContinuation { pending = $0 }
        }, roomEnded: { _ in })
        let task = Task { await chat.refresh() }
        await partyEventually { pending != nil }
        chat.draft = "Private draft"
        chat.reset()
        chat.attach(room: "new", member: "B", device: "new-device", name: "B", rpc: { _, _ in
            Data(#"{"messages":[]}"#.utf8)
        }, roomEnded: { _ in })
        pending?.resume(returning: Data(#"{"messages":[{"id":1,"member_id":"A","body":"Old message"}]}"#.utf8))
        await task.value
        XCTAssertTrue(chat.rows.isEmpty); XCTAssertTrue(chat.draft.isEmpty)
        XCTAssertFalse(chat.loading)
    }

    func testComposerLengthMatchesUpstreamLimit() {
        XCTAssertNil(PartyChatStore.body(" \n "))
        XCTAssertEqual(PartyChatStore.body(" \n hello "), "hello")
        XCTAssertNotNil(PartyChatStore.body(String(repeating: "😀", count: 250)))
        XCTAssertNil(PartyChatStore.body(String(repeating: "😀", count: 251)))
    }
}
