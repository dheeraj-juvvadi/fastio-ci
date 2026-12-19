import XCTest
@testable import Fastio

private final class PartyURLProtocol: URLProtocol {
    @MainActor static var handler: ((URLRequest) async throws -> Data)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task { @MainActor in
            do {
                guard let handler = Self.handler else { throw URLError(.badServerResponse) }
                let data = try await handler(request)
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                // Preserve PostgREST's missing-signature failure through the HTTP layer.
                if let failure = error as? PartyFailure, failure.code == "PGRST202" {
                    let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: Data("{\"code\":\"PGRST202\"}".utf8))
                    client?.urlProtocolDidFinishLoading(self)
                } else { client?.urlProtocol(self, didFailWithError: error) }
            }
        }
    }
    override func stopLoading() {}
}

/// Local, in-memory RPC backend. Two independent clients, no real account or network.
@MainActor
private final class PartyFixture {
    var members: [String: String] = [:]
    var host: String?
    var media: [String: Any] = [:]
    var playback: [String: Any]?
    var hostOnly = false
    var calls: [(String, [String: Any])] = []
    var offline = false
    var missing = false
    var legacy = false
    var error: String?
    var delayed: CheckedContinuation<Data, Error>?
    var delayNext = false
    func call(_ name: String, _ params: [String: Any]) async throws -> Data {
        calls.append((name, params))
        if delayNext {
            delayNext = false
            return try await withCheckedThrowingContinuation { delayed = $0 }
        }
        if offline { throw URLError(.notConnectedToInternet) }
        if missing { throw PartyFailure(code: "PGRST202") }
        if let error { return try encode(["error": error]) }
        if name == "watch_party_enabled" { return Data("true".utf8) }
        if legacy && params["p_profile_index"] != nil { throw PartyFailure(code: "PGRST202") }
        let device = params["p_device_id"] as? String ?? ""
        switch name {
        case "watch_party_create":
            host = device; media = params["p_media"] as! [String: Any]
            members[device] = params["p_display_name"] as? String
        case "watch_party_join":
            guard params["p_code"] as? String == "ABC234" else { return try encode(["error": "party_not_found"]) }
            members[device] = params["p_display_name"] as? String
        case "watch_party_preview":
            return try encode(["media": media, "members": members.count, "max_members": 3])
        case "watch_party_set_host_only":
            guard device == host else { return try encode(["error": "forbidden"]) }
            hostOnly = params["p_host_only"] as! Bool
        case "watch_party_update":
            guard !hostOnly || device == host else { return try encode(["error": "forbidden"]) }
            playback = params["p_playback"] as? [String: Any]
        case "watch_party_remove_member":
            guard device == host, let target = params["p_member_id"] as? String, target != host else {
                return try encode(["error": "forbidden"])
            }
            members.removeValue(forKey: target)
        case "watch_party_end":
            guard device == host else { return try encode(["error": "forbidden"]) }
            members.removeAll()
            return try encode(["ok": true])
        case "watch_party_leave":
            members.removeValue(forKey: device)
            return try encode(["ok": true])
        default: break
        }
        guard members[device] != nil else { return try encode(["error": "not_member"]) }
        return try snapshot(device)
    }
    func snapshot(_ device: String) throws -> Data {
        var room: [String: Any] = ["id": "room1", "code": "ABC234", "host_member_id": host ?? "", "host_only": hostOnly, "media": media, "max_members": 3]
        if let playback { room["playback"] = playback }
        return try encode(["party": room, "member_id": device,
                           "members": members.map { ["id": $0.key, "display_name": $0.value] },
                           "server_time_ms": Int64(Date().timeIntervalSince1970 * 1000)])
    }
    func encode(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
    func client(_ name: String) -> PartyStore {
        let store = PartyStore()
        PartyURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "fixture-key")
            XCTAssertTrue(request.url!.path.hasPrefix("/rest/v1/rpc/watch_party_"))
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    if n <= 0 { break }
                    body.append(contentsOf: buffer.prefix(n))
                }
            }
            let params = try JSONSerialization.jsonObject(with: body) as! [String: Any]
            return try await self.call(request.url!.lastPathComponent, params)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PartyURLProtocol.self]
        let transport = PartyTransport(baseURL: URL(string: "http://127.0.0.1:1")!, publishableKey: "fixture-key", session: URLSession(configuration: config))
        store.configure(name: name, profileIndex: 1) { try await transport.call($0, params: $1, token: "fixture-token") }
        return store
    }
}

final class PartyTests: XCTestCase {
    private let media = PartyMedia(type: "movie", meta_id: "tt123", meta_type: "movie", title: "Fixture Movie")

    @MainActor func testTwoClientsCreatePreviewJoinControlRefreshLeave() async throws {
        let backend = PartyFixture(), host = backend.client("Host"), guest = backend.client("Guest")
        await host.create(media: media)
        XCTAssertTrue(host.isHost)
        await guest.inspect(code: "abc 234")
        XCTAssertEqual(guest.preview?.members, 1)
        await guest.join(code: "abc 234")
        await host.refresh()
        XCTAssertEqual(host.members.count, 2)
        XCTAssertEqual(guest.room?.id, host.room?.id)
        await host.publish(paused: false, position: 12_000, rate: 1.25)
        await guest.refresh()
        XCTAssertEqual(guest.room?.playback?.position_ms, 12_000)
        XCTAssertEqual(guest.room?.playback?.rate, 1.25)
        await host.setHostOnly(true)
        await guest.refresh()
        let count = backend.calls.count
        await guest.publish(paused: true, position: 0, rate: 1)
        await guest.setHostOnly(false)
        XCTAssertEqual(backend.calls.count, count)
        XCTAssertFalse(guest.canControl)
        await guest.leave()
        XCTAssertNil(guest.room)
        await host.refresh()
        XCTAssertEqual(host.members.count, 1)
        await host.leave()
        XCTAssertTrue(backend.members.isEmpty)
    }
    @MainActor func testHostCanRemoveGuestAndEndRoom() async throws {
        let backend = PartyFixture(), host = backend.client("Host"), guest = backend.client("Guest")
        await host.create(media: media)
        await guest.join(code: "ABC234")
        await host.refresh()
        let count = backend.calls.count
        let hostID = try XCTUnwrap(host.memberID)
        await guest.removeMember(hostID)
        await guest.endRoom()
        await host.removeMember(hostID)
        XCTAssertEqual(backend.calls.count, count)
        let guestID = try XCTUnwrap(guest.memberID)
        await host.removeMember(guestID)
        XCTAssertEqual(host.members.map(\.id), [hostID])
        await guest.refresh()
        XCTAssertNil(guest.room)
        await host.endRoom()
        XCTAssertNil(host.room)
        XCTAssertTrue(backend.members.isEmpty)
    }

    @MainActor func testDisconnectAndReconnectPreservesRoom() async {
        let backend = PartyFixture(), client = backend.client("Host")
        await client.create(media: media)
        backend.offline = true
        await client.refresh()
        XCTAssertNotNil(client.room)
        XCTAssertFalse(client.connected)
        XCTAssertNotNil(client.message)
        backend.offline = false
        await client.refresh()
        XCTAssertTrue(client.connected)
        XCTAssertNil(client.message)
    }
    @MainActor func testFailedLeaveIsNotFakeSuccess() async {
        let backend = PartyFixture(), client = backend.client("Host")
        await client.create(media: media)
        backend.offline = true
        await client.leave()
        XCTAssertNotNil(client.room)
        XCTAssertNotNil(client.message)
        backend.offline = false
        await client.leave()
        XCTAssertNil(client.room)
    }
    @MainActor func testMissingAPIAndDisabledServerNeverCreateRoom() async {
        let backend = PartyFixture(), client = backend.client("Host")
        backend.missing = true
        await client.create(media: media)
        XCTAssertNil(client.room)
        XCTAssertTrue(client.message?.contains("not available") == true)
        client.configure(name: "Host", profileIndex: nil) { _, _ in Data("false".utf8) }
        await client.create(media: media)
        XCTAssertNil(client.room)
    }
    @MainActor func testLegacyProfileFallbackOnlyForMissingFunction() async {
        let backend = PartyFixture(), client = backend.client("Host")
        backend.legacy = true
        await client.create(media: media)
        XCTAssertNotNil(client.room)
        let creates = backend.calls.filter { $0.0 == "watch_party_create" }
        XCTAssertEqual(creates.count, 2)
        XCTAssertEqual(creates[0].1["p_profile_index"] as? Int, 1)
        XCTAssertNil(creates[1].1["p_profile_index"])
    }
    @MainActor func testTerminalMembershipErrorClearsRoom() async {
        for code in ["removed", "not_member", "party_ended", "party_not_found", "unavailable"] {
            let backend = PartyFixture(), client = backend.client("Host")
            await client.create(media: media)
            backend.error = code
            await client.refresh()
            XCTAssertNil(client.room, code)
            XCTAssertNotNil(client.message)
        }
    }
    @MainActor func testScopeResetRejectsDelayedResponse() async throws {
        let backend = PartyFixture(), client = backend.client("Host")
        await client.create(media: media)
        let data = try backend.snapshot(try XCTUnwrap(client.memberID))
        backend.delayNext = true
        let task = Task { await client.refresh() }
        while backend.delayed == nil { await Task.yield() }
        client.reset()
        backend.delayed?.resume(returning: data)
        await task.value
        XCTAssertNil(client.room)
        XCTAssertFalse(client.busy)
        XCTAssertNil(client.message)
    }
    @MainActor func testMalformedSnapshotNeverPublishesSuccess() async {
        let client = PartyStore()
        client.configure(name: "A", profileIndex: nil) { name, _ in
            Data((name == "watch_party_enabled" ? "true" : "{\"ok\":true}").utf8)
        }
        await client.create(media: media)
        XCTAssertNil(client.room)
        XCTAssertFalse(client.connected)
        XCTAssertNotNil(client.message)
    }
    @MainActor func testInvalidCodeDoesNotCallBackend() async {
        let backend = PartyFixture(), client = backend.client("A")
        await client.join(code: "123")
        XCTAssertTrue(backend.calls.isEmpty)
        XCTAssertNotNil(client.message)
    }
    @MainActor func testEditedCodeDiscardsPendingPreview() async throws {
        let backend = PartyFixture(), client = backend.client("Guest")
        backend.delayNext = true
        let task = Task { await client.inspect(code: "ABC234") }
        while backend.delayed == nil { await Task.yield() }
        client.clearPreview()
        backend.delayed?.resume(returning: try backend.encode(["members": 2, "max_members": 3]))
        await task.value
        XCTAssertNil(client.preview)
        XCTAssertFalse(client.busy)
    }
    @MainActor func testOlderSnapshotDoesNotRewindPlaybackState() async {
        let backend = PartyFixture(), client = backend.client("Host")
        await client.create(media: media)
        await client.publish(paused: true, position: 20_000, rate: 1)
        backend.playback?["seq"] = 0
        backend.playback?["position_ms"] = 0
        await client.refresh()
        XCTAssertEqual(client.room?.playback?.position_ms, 20_000)
    }
    func testPlaybackClockAndOrdering() {
        var playback = PartyPlayback(seq: 4, member_id: "b", paused: false, position_ms: 1000, rate: 1.5, at: 2000, media_key: "movie|tt123||")
        XCTAssertEqual(playback.position(at: 4000), 4000)
        XCTAssertEqual(playback.position(at: 1000), 1000)
        var old = playback; old.member_id = "a"
        XCTAssertTrue(playback.isNewer(than: old))
        old.seq = 5
        XCTAssertFalse(playback.isNewer(than: old))
        playback.paused = true
        XCTAssertEqual(playback.position(at: 4000), 1000)
    }
}
