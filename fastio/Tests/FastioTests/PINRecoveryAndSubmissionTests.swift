import XCTest
@testable import Fastio

final class PINRecoveryAndSubmissionTests: XCTestCase {
    private actor Server {
        var replies: [(String, Int)]
        var requests: [URLRequest] = []
        init(_ replies: [(String, Int)]) { self.replies = replies }
        func send(_ req: URLRequest) throws -> (Data, Int) {
            requests.append(req)
            guard !replies.isEmpty else { throw URLError(.badServerResponse) }
            let (value, status) = replies.removeFirst()
            return (Data(value.utf8), status)
        }
    }

    @MainActor func testRecoveryRequiresPasswordAndMatchingExplicitRemoteUnlock() async throws {
        let scope = ProfilePINRecovery.Target(profile: UUID(), index: 2, account: "viewer", backend: URL(string: "https://backend.invalid")!)
        let before = #"[{"profile_index":2,"pin_enabled":true}]"#
        let after = #"[{"profile_index":2,"pin_enabled":false}]"#
        let endpoint = Server([(before,200),("null",204),(after,200)])
        let recovery = ProfilePINRecovery(send: { try await endpoint.send($0) })
        try await recovery.clear(target: scope, password: " fixture password ", token: "fixture-jwt", publishableKey: "fixture-api", stillCurrent: { true })
        let writes = await endpoint.requests
        XCTAssertEqual(writes.map { $0.url!.lastPathComponent }, ["sync_pull_profile_locks","clear_profile_pin_with_account_password","sync_pull_profile_locks"])
        XCTAssertEqual(writes[1].url?.host, "backend.invalid")
        XCTAssertNil(writes[1].url?.query)
        XCTAssertEqual(writes[1].value(forHTTPHeaderField: "Authorization"), "Bearer fixture-jwt")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: writes[1].httpBody!) as? [String: Any])
        XCTAssertEqual(body["p_profile_id"] as? Int, 2)
        XCTAssertEqual(body["p_account_password"] as? String, " fixture password ")
        for replies in [[(before,200),("false",200)], [(before,200),("denied",403)], [(before,200),("null",200),(before,200)],
                        [(before,200),("null",200),(#"[{"profile_index":1,"pin_enabled":false}]"#,200)],
                        [(#"[{"profile_index":2}]"#,200)]] {
            let server = Server(replies)
            do {
                try await ProfilePINRecovery(send: { try await server.send($0) }).clear(target: scope, password: "wrong", token: "test", publishableKey: "test", stillCurrent: { true })
                XCTFail("Unconfirmed reset")
            } catch { XCTAssertNotNil(error as? ProfilePINRecovery.Failure) }
        }
        let changed = Server([(before,200)])
        var checks = 0
        do {
            try await ProfilePINRecovery(send: { try await changed.send($0) }).clear(target: scope, password: "test", token: "one", publishableKey: "two") {
                checks += 1; return checks == 1
            }
            XCTFail("Account changed")
        } catch {}
        let received = await changed.requests
        XCTAssertEqual(received.count, 1)
    }

    func testRestoredOwnerAndBackendMustMatchBeforeRecoveryCanBeOffered() throws {
        let legacy = try JSONDecoder().decode(RemoteProfile.self, from: Data(#"{"name":"Legacy"}"#.utf8))
        XCTAssertFalse(legacy.hasExplicitProfileIndex)
        let declared = try JSONDecoder().decode(RemoteProfile.self, from: Data(#"{"profile_index":2,"name":"Restored"}"#.utf8))
        XCTAssertTrue(declared.hasExplicitProfileIndex)
        var remote = Profile(name: "Cinema", profileIndex: 2, pinEnabled: true)
        XCTAssertFalse(ProfilePINRecovery.owns(remote, account: "owner", anonymous: false))
        XCTAssertFalse(ProfilePINRecovery.matchesRestored(remote, index: 2, owner: "owner", backend: "https://a.invalid", serverID: nil))
        XCTAssertTrue(ProfilePINRecovery.matchesRestored(remote, index: 2, owner: "owner", backend: "https://a.invalid", serverID: remote.id.uuidString))
        remote.remoteOwnerID = "owner"
        remote.remoteOwnerBackend = "https://a.invalid"
        XCTAssertTrue(ProfilePINRecovery.owns(remote, account: "owner", anonymous: false))
        XCTAssertFalse(ProfilePINRecovery.owns(remote, account: "other", anonymous: false))
        XCTAssertFalse(ProfilePINRecovery.owns(remote, account: "owner", anonymous: true))
        XCTAssertFalse(ProfilePINRecovery.matchesRestored(remote, index: 2, owner: "owner", backend: "https://b.invalid", serverID: remote.id.uuidString))
        XCTAssertFalse(ProfilePINRecovery.matchesRestored(remote, index: 2, owner: "other", backend: "https://a.invalid", serverID: remote.id.uuidString))
    }

    func testSubmissionErrorsAreSanitizedAndNeverRetriedAutomatically() async throws {
        let target = URL(string: "https://timing.invalid")!
        let show = try XCTUnwrap(IntroDBSubmission.Episode(identity: identity("tt7654321")))
        for (status, expected) in [(401, IntroDBSubmission.Failure.unauthorized), (302, .rejected), (422, .rejected), (429, .limited), (503, .uncertain)] {
            let fixture = Server([("private fixture response", status)])
            do {
                try await IntroDBSubmission(send: { try await fixture.send($0) }).submit(show, kind: .outro, start: 1, end: 2, duration: 30, base: target, key: "secret fixture key")
                XCTFail("Unexpected approval")
            } catch {
                XCTAssertEqual(error as? IntroDBSubmission.Failure, expected)
                XCTAssertFalse(error.localizedDescription.contains("private fixture response"))
                XCTAssertFalse(error.localizedDescription.contains("secret fixture key"))
            }
            let requests = await fixture.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    private func identity(_ id: String, season: Int? = 1, episode: Int? = 2) -> PlaybackIdentity {
        PlaybackIdentity(itemID: id, mediaType: .series, title: "Fixture", season: season, episode: episode,
                         resumeSeconds: 0, cacheKey: nil, nextEpisode: nil)
    }

    func testIntroDBExplicitUploadCarriesEpisodeKindAndBothTimeUnits() async throws {
        let fixture = Server([("invalid payload",400),("accepted",201)])
        let client = IntroDBSubmission(send: { try await fixture.send($0) })
        let target = URL(string: "https://timing.invalid/introdb")!
        let show = try XCTUnwrap(IntroDBSubmission.Episode(identity: identity("tt1234567")))
        try await client.verify(base: target, key: "fixture")
        try await client.submit(show, kind: .recap, start: 7.25, end: 73.5, duration: 130, base: target, key: "fixture")
        let requests = await fixture.requests
        XCTAssertEqual(requests.map { $0.url?.absoluteString }, Array(repeating: "https://timing.invalid/introdb/submit", count: 2))
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[1].httpBody!) as? [String:Any])
        XCTAssertEqual(json["imdb_id"] as? String, "tt1234567")
        XCTAssertEqual(json["season"] as? Int, 1); XCTAssertEqual(json["episode"] as? Int, 2)
        XCTAssertEqual(json["start_ms"] as? Int, 7250); XCTAssertEqual(json["end_ms"] as? Int, 73500)
        XCTAssertEqual(json["start_sec"] as? Double, 7.25); XCTAssertEqual(json["end_sec"] as? Double, 73.5)
        XCTAssertEqual(json["segment_type"] as? String, "recap")
        XCTAssertNil(json["api_key"])
        let original = IntroDBSubmission.Destination(profile: UUID(), account: "owner", base: target)
        XCTAssertNotEqual(original.credentialID, IntroDBSubmission.Destination(profile: original.profile, account: "other", base: target).credentialID)
        XCTAssertNotEqual(original.credentialID, IntroDBSubmission.Destination(profile: UUID(), account: original.account, base: target).credentialID)
        XCTAssertNotEqual(original.credentialID, IntroDBSubmission.Destination(profile: original.profile, account: original.account, base: URL(string: "https://timing.invalid/other")!).credentialID)
    }

    func testInvalidEpisodeTimeAndDestinationNeverTransmit() async throws {
        let client = IntroDBSubmission(send: { _ in XCTFail("Invalid write reached network"); throw URLError(.badURL) })
        XCTAssertNil(IntroDBSubmission.Episode(identity: identity("tt1234567?token=wrong")))
        XCTAssertNil(IntroDBSubmission.Episode(identity: identity("tt1234567", episode: nil)))
        var mixed = identity("tmdb:15"); mixed.addonEventID = "tt123:1:2"
        XCTAssertEqual(IntroDBSubmission.Episode(identity: mixed)?.imdb, "tt123")
        mixed.addonEventID = "tt123:1:3"
        XCTAssertNil(IntroDBSubmission.Episode(identity: mixed))
        let show = try XCTUnwrap(IntroDBSubmission.Episode(identity: identity("tt1234567")))
        for (start,end,duration) in [(-1.0,4.0,10.0), (2,2,10), (1,12,10), (.nan,3,10), (1,3,.infinity), (1,1.0001,10)] {
            do { try await client.submit(show, kind:.outro, start:start, end:end, duration:duration, base:URL(string:"https://timing.invalid")!, key:"fixture"); XCTFail("Accepted invalid time") }
            catch { XCTAssertEqual(error as? IntroDBSubmission.Failure, .invalidTimes) }
        }
        for address in ["http://timing.invalid","https://user:pass@timing.invalid","https://timing.invalid?key=x"] {
            XCTAssertNil(PrivateWriteRequest.base(address))
        }
        XCTAssertEqual(IntroDBSubmission.time("1:24.500"), 84.5)
        for text in ["1:60","1::4","-1","nan","1.2:20","2:4.0008"] { XCTAssertNil(IntroDBSubmission.time(text)) }
    }
}
