import Foundation
import XCTest
@testable import Fastio

@MainActor
final class SiloProviderTests: XCTestCase {
    private let base = "https://silo.invalid/service"
    private var account: [String:Any] {
        ["access_token":"access-fixture","refresh_token":"refresh-fixture","expires_in":3600,
         "user":["id":"one","username":"Name"]]
    }

    override func tearDown() async throws {
        SourceHTTP.sessionOverride = nil
        StubURLProtocol.uninstall()
        try await super.tearDown()
    }

    private func fixture(_ respond: @escaping (URLRequest, String) -> [String: Any]) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        SourceHTTP.sessionOverride = URLSession(configuration: config)
        StubURLProtocol.install { request in
            let route = request.url!.path.replacingOccurrences(of: "/service/api/v2/", with: "")
            return .init(body: try! JSONSerialization.data(withJSONObject: respond(request,route)))
        }
    }

    func testPasswordAndLockedProfileRequireVerificationThenScopeLibraries() async throws {
        let tokens = account
        var valid = false
        fixture { request, path in
            switch path {
            case "system/info": return ["api_major":2]
            case "auth/providers": return ["password_login":true]
            case "auth/login": return tokens
            case "profiles":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-fixture")
                return ["items":[["id":"kid","name":"Family","has_pin":true]]]
            case "profiles/kid/verify-pin": return ["valid":valid, "profile_token":"pin-fixture"]
            case "user/libraries":
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Profile-Id"), "kid")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Profile-Token"), "pin-fixture")
                return ["items":[["id":"l1","name":"Movies","type":"movies"],["id":"l2","type":"music"]]]
            default: XCTFail("Unexpected route \(path)"); return [:]
            }
        }
        let login = try await SiloClient.login(address: base, username: "user", password: "password-fixture")
        XCTAssertEqual(login.profiles.count, 1)
        do {
            _ = try await SiloClient.finish(login, profile: login.profiles[0], pin: "0000")
            XCTFail("An unverified PIN created a connection")
        } catch {}
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.url!.path.hasSuffix("libraries") })
        valid = true
        let (connection, credential) = try await SiloClient.finish(login, profile: login.profiles[0], pin: "1234")
        XCTAssertEqual(connection.libraries.map(\.id), ["l1"])
        XCTAssertEqual(connection.provider.librarySource, .silo)
        let storedConnection = String(decoding: try JSONEncoder().encode(connection), as: UTF8.self)
        for value in ["pin-fixture","access-fixture","refresh-fixture","password-fixture"] { XCTAssertFalse(storedConnection.contains(value)) }
        XCTAssertEqual(try SiloClient(connection: connection, token: credential).credential.profileToken, "pin-fixture")
    }

    func testCodePendingThenApprovalAndDenied() async throws {
        let tokens = account
        var polls = 0
        fixture { _, path in
            switch path {
            case "system/info": return ["api_major":2]
            case "auth/device/start": return ["device_code":"private-code","user_code":"ABCD",
                "verification_uri":"https://silo.invalid/connect", "expires_in":90, "interval":2]
            case "auth/device/poll":
                polls += 1
                if polls == 1 { return ["status":"pending","poll_after":3] }
                if polls == 2 { return ["status":"approved","tokens":tokens] }
                return ["status":"denied"]
            case "profiles": return ["items":[["id":"home","name":"Home"]]]
            case "auth/device/cancel": return [:]
            default: XCTFail("Unexpected route \(path)"); return [:]
            }
        }
        let code = try await SiloClient.startCode(address: base)
        var waits: [Double] = []
        let session = try await SiloClient.poll(code, wait: { waits.append($0) })
        XCTAssertEqual(session.profiles.first?.id, "home")
        XCTAssertEqual(waits, [2,3])
        do { _ = try await SiloClient.poll(code, wait: { _ in }); XCTFail("Denial accepted") } catch {}
        await SiloClient.cancel(code)
        XCTAssertEqual(StubURLProtocol.requests.last?.url?.lastPathComponent, "cancel")
    }

    func testCatalogCursorEpisodeMetadataAndDeferredPlaybackPlan() async throws {
        var conn = MediaServerConnection(provider: .silo, address: base, userID: "one/home", name: "Fixture")
        conn.libraries = [.init(id:"tv",name:"Series",type:"series")]
        let secret = try SiloCredential(access:"access",refresh:"refresh",expiry:Date().addingTimeInterval(3600),profile:"home").encode()
        fixture { request, path in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Profile-Id"), "home")
            switch path {
            case "catalog":
                let cursor = URLComponents(url:request.url!,resolvingAgainstBaseURL:false)?.queryItems?.first { $0.name == "cursor" }?.value
                return cursor == nil
                    ? ["items":[["content_id":"s1","title":"A","type":"series","imdb_id":"tt1234567"]],"page":["has_more":true,"next_cursor":"next"]]
                    : ["items":[["content_id":"s2","title":"B","type":"series"]],"page":["has_more":false]]
            case "catalog/series/s1/seasons": return ["items":[["season_number":1]]]
            case "catalog/series/s1/seasons/1/episodes": return ["items":[["content_id":"ep1","episode_number":2,"season_number":1,"title":"Second"]]]
            case "watch/ep1": return ["versions":[["file_id":"f1","resolution":"1080p"],["file_id":"f2","resolution":"2160p"]]]
            case "playback/capabilities": return ["allowed":true,"state":"available","protocol_versions":[3],
                "features":["sequenced_progress_v1"],"installation_id":"install"]
            case "playback/start": return ["outcome":"playable","session_id":"play1",
                "playback_plan":["delivery":"original_http","stream":["url":"/media/video.mkv"]]]
            case "playback/play1": XCTAssertEqual(request.httpMethod,"DELETE"); return [:]
            default: XCTFail("Unexpected route \(path)"); return [:]
            }
        }
        let cache = try await MediaServerClient.sync(conn, token:secret)
        XCTAssertEqual(cache.snapshot.items.count,2)
        let item = try XCTUnwrap(cache.snapshot.items.first?.mediaItem)
        let metadata = try await MediaServerClient.metadata(item, connection:conn, remoteID:"s1", token:secret)
        let video = try XCTUnwrap(metadata.videos?.first)
        XCTAssertEqual(video.id, "tt1234567:1:2")
        let streams = try await MediaServerClient.streams(conn, token:secret, itemID:"s1", video:video)
        XCTAssertEqual(Set(streams.map(\.id)).count,2)
        XCTAssertTrue(streams.allSatisfy(\.canRankForPlayback))
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.url!.path.hasSuffix("playback/start") })
        let source = try XCTUnwrap(streams.last?.stream)
        let persisted = try JSONEncoder().encode(source)
        XCTAssertNil(try JSONDecoder().decode(Stream.self, from:persisted).siloSelection)
        let lease = try await SiloClient(connection:conn,token:secret).prepare(try XCTUnwrap(source.siloSelection))
        XCTAssertEqual(lease.url?.absoluteString,base+"/media/video.mkv")
        lease.stop()
        for _ in 0..<100 where !StubURLProtocol.requests.contains(where: { $0.httpMethod == "DELETE" }) {
            try await Task.sleep(for:.milliseconds(20))
        }
        XCTAssertEqual(StubURLProtocol.requests.filter { $0.httpMethod == "DELETE" }.count,1)
    }

    func testExpiredCredentialRefreshCoalescesAndPreservesProfileToken() async throws {
        let connection = MediaServerConnection(provider: .silo, address: base, userID: "one/kid", name: "Fixture")
        let expired = try SiloCredential(access: "old", refresh: "initial-refresh", expiry: .distantPast,
                                         profile: "kid", profileToken: "verified-pin").encode()
        var vault: String? = expired
        var writes = 0
        let auth = SiloAuthorization(read: { _ in vault }, save: { value, _ in vault = value; writes += 1 })
        fixture { request, path in
            XCTAssertEqual(path, "auth/refresh")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Profile-Token"))
            return ["access_token":"rotated", "refresh_token":"rotated-refresh", "expires_in":3600]
        }
        async let first = auth.client(connection, token: expired)
        async let second = auth.client(connection, token: expired)
        let (one, two) = try await (first, second)
        XCTAssertEqual(one.credential.access, "rotated")
        XCTAssertEqual(two.credential.profileToken, "verified-pin")
        XCTAssertEqual(try SiloClient(connection: connection, token: XCTUnwrap(vault)).credential.refresh, "rotated-refresh")
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testCrossOriginMediaAndUnsafeIdentifiersAreRejected() throws {
        for value in ["//other.invalid/file","https://other.invalid/file","http://silo.invalid/file","file:///tmp/file","https://test@silo.invalid/file"] {
            XCTAssertThrowsError(try SiloClient.mediaURL(value,base:base))
        }
        for value in ["../session","a?b","a/b","%2F",""] { XCTAssertThrowsError(try SiloClient.segment(value)) }
    }
}
