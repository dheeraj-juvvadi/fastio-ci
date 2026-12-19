import XCTest
@testable import Fastio

final class PartyRealtimeTests: XCTestCase {
    @MainActor func testJoinMustMatchRefAndTopicBeforeAnyBroadcastIsDelivered() async {
        let socket = PartyTestSocket()
        let channel = PartyRealtime(partyID: "one", memberID: "host", token: { "token" }, makeSocket: { socket })
        defer { channel.close() }
        var connected = false, events = 0
        channel.start(onEvent: { _, _ in events += 1 }, onConnection: { connected = $0 })
        await partyEventually { !socket.sent.isEmpty }
        let join = socket.sent[0]
        let reply: [String: Any] = ["topic": join["topic"]!, "event": "phx_reply", "ref": join["ref"]!, "payload": ["status": "ok"]]
        var wrong = reply; wrong["ref"] = "older-request"; socket.deliver(wrong)
        wrong = reply; wrong["topic"] = "realtime:watch-party:other"; socket.deliver(wrong)
        let broadcast: [String: Any] = ["topic": join["topic"]!, "event": "broadcast", "payload": ["event": "state", "payload": [:]]]
        socket.deliver(broadcast)
        for _ in 0..<30 { await Task.yield() }
        XCTAssertFalse(connected); XCTAssertEqual(events, 0)
        do { try await channel.send(event: "state", payload: Data("{}".utf8)); XCTFail("Unjoined send succeeded") } catch {}
        socket.deliver(reply); await partyEventually { connected }
        socket.deliver(broadcast); await partyEventually { events == 1 }
        XCTAssertEqual((join["payload"] as? [String: Any])?["access_token"] as? String, "token")
    }

    @MainActor func testJoinTimeoutAndHeartbeatTimeoutDisableLiveConnection() async {
        let socket = PartyTestSocket()
        let channel = PartyRealtime(partyID: "one", memberID: "host", token: { "token" },
            joinTimeout: .milliseconds(10), heartbeatInterval: .milliseconds(10), makeSocket: { socket })
        let joinTimedOut = expectation(description: "Unanswered join disconnects")
        var connection: Bool?
        channel.start(onEvent: { _, _ in }, onConnection: {
            connection = $0
            if !$0 { joinTimedOut.fulfill() }
        })
        await fulfillment(of: [joinTimedOut], timeout: 2)
        XCTAssertEqual(connection, false)
        XCTAssertTrue(socket.closed)
        channel.close()

        let joinedSocket = PartyTestSocket()
        let subscribed = expectation(description: "Join reply connects")
        let heartbeatSent = expectation(description: "Subscribed channel sends a heartbeat")
        let heartbeatTimedOut = expectation(description: "Unanswered heartbeat disconnects")
        joinedSocket.onSend = { frame in
            switch frame["event"] as? String {
            case "phx_join":
                joinedSocket.deliver(["topic": frame["topic"]!, "event": "phx_reply", "ref": frame["ref"]!, "payload": ["status": "ok"]])
            case "heartbeat":
                heartbeatSent.fulfill()
            default:
                break
            }
        }
        let joined = PartyRealtime(partyID: "two", memberID: "host", token: { "token" },
            joinTimeout: .milliseconds(10), heartbeatInterval: .milliseconds(10), makeSocket: { joinedSocket })
        defer { joined.close() }
        connection = nil
        joined.start(onEvent: { _, _ in }, onConnection: {
            connection = $0
            if $0 { subscribed.fulfill() } else { heartbeatTimedOut.fulfill() }
        })
        await fulfillment(of: [subscribed, heartbeatSent, heartbeatTimedOut], timeout: 2, enforceOrder: true)
        XCTAssertEqual(connection, false)
        XCTAssertTrue(joinedSocket.closed)
        XCTAssertTrue(joinedSocket.sent.contains { $0["event"] as? String == "heartbeat" })
    }

    @MainActor func testHeartbeatAcknowledgementsAndTokenRefreshStayOnPrivateChannel() async {
        let socket = PartyTestSocket()
        let heartbeats = expectation(description: "Acknowledged heartbeat permits another heartbeat")
        heartbeats.expectedFulfillmentCount = 2
        var tokenRequests = 0, connected = false
        var heartbeatCount = 0
        socket.onSend = { frame in
            let event = frame["event"] as? String
            if event == "phx_join" || event == "heartbeat" {
                socket.deliver(["topic": frame["topic"]!, "event": "phx_reply", "ref": frame["ref"]!, "payload": ["status": "ok"]])
            }
            if event == "heartbeat", heartbeatCount < 2 {
                heartbeatCount += 1
                heartbeats.fulfill()
            }
        }
        let channel = PartyRealtime(partyID: "one", memberID: "member", token: { tokenRequests += 1; return "token-\(tokenRequests)" },
            joinTimeout: .milliseconds(10), heartbeatInterval: .milliseconds(20), makeSocket: { socket })
        defer { channel.close() }
        channel.start(onEvent: { _, _ in }, onConnection: { connected = $0 })
        await fulfillment(of: [heartbeats], timeout: 2)
        XCTAssertTrue(connected); XCTAssertFalse(socket.closed); XCTAssertGreaterThan(tokenRequests, 1)
        let refresh = socket.sent.first { $0["event"] as? String == "access_token" }
        XCTAssertEqual(refresh?["topic"] as? String, "realtime:watch-party:one")
        XCTAssertEqual((refresh?["payload"] as? [String: Any])?["access_token"] as? String, "token-2")
        XCTAssertEqual(socket.sent.filter { $0["event"] as? String == "phx_join" }.count, 1)
    }

    @MainActor func testRevokedTokenAndClosedChannelCannotSendOrDeliverLateEvents() async throws {
        let socket = PartyTestSocket()
        let subscribed = expectation(description: "Join reply connects")
        let disconnected = expectation(description: "Token revocation disconnects")
        var count = 0, connected = false, events = 0
        socket.onSend = { frame in
            if frame["event"] as? String == "phx_join" {
                socket.deliver(["topic": frame["topic"]!, "event": "phx_reply", "ref": frame["ref"]!, "payload": ["status": "ok"]])
            }
        }
        let channel = PartyRealtime(partyID: "one", memberID: "member", token: {
            count += 1
            if count > 1 { throw PartyFailure(code: "scope") }
            return "token"
        }, joinTimeout: .milliseconds(10), heartbeatInterval: .milliseconds(10), makeSocket: { socket })
        defer { channel.close() }
        channel.start(onEvent: { _, _ in events += 1 }, onConnection: {
            connected = $0
            if $0 { subscribed.fulfill() } else { disconnected.fulfill() }
        })
        await fulfillment(of: [subscribed, disconnected], timeout: 2, enforceOrder: true)
        XCTAssertFalse(connected); XCTAssertTrue(socket.closed)
        socket.deliver(["topic": "realtime:watch-party:one", "event": "broadcast", "payload": ["event": "state", "payload": [:]]])
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(events, 0)
        do { try await channel.send(event: "state", payload: Data("{}".utf8)); XCTFail("Closed send succeeded") } catch {}
    }
}
