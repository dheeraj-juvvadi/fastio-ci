import XCTest
@testable import Fastio

/// A completely new user can sign in with a Nuvio account without editing a
/// server address, supplying an API key, or borrowing a key from a prior run.
final class BackendDiscoveryTests: XCTestCase {
    private var directory: URL!
    private var session: URLSession!
    private var file: URL { directory.appendingPathComponent("backend.json") }
    private var backend: BackendConfiguration!
    private static let discovery = Data(#"{"version":1,"service":"nuvio","self_hosted":true,"backend_url":"https://api.nuvio.tv/","publishable_key":"fixture"}"#.utf8)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: config)
        backend = BackendConfiguration(session: session, storageFile: file)
    }

    override func tearDownWithError() throws {
        session.invalidateAndCancel()
        StubURLProtocol.uninstall()
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    func testFreshLoginJoinsLaunchDiscoveryAndPersistsOnlyPublicSettings() async throws {
        StubURLProtocol.install { request in
            if request.url?.path == "/.well-known/nuvio" {
                return .init(body: Self.discovery, stall: 0.02)
            }
            guard request.url?.path == "/auth/v1/token" else { return .init(status: 404) }
            return .init(body: Data(#"{"access_token":"synthetic-access","refresh_token":"synthetic-refresh","expires_in":3600,"user":{"id":"demo","email":"me@example.invalid"}}"#.utf8))
        }
        let settings = try XCTUnwrap(backend)
        let initial = await settings.current()
        XCTAssertTrue(initial.publishableKey.isEmpty)
        let client = SupabaseClient(session: session, backend: settings)
        async let launch = settings.refreshFromDiscoveryIfNeeded()
        let user = try await client.signInWithPassword(email: "me@example.invalid", password: "sample")
        let loaded = await launch
        XCTAssertEqual(user.user.id, "demo")
        XCTAssertEqual(loaded.publishableKey, "fixture")
        let calls = StubURLProtocol.requests
        XCTAssertEqual(calls.map { $0.httpMethod }, ["GET", "POST"])
        XCTAssertEqual(calls.compactMap { $0.url?.host }, ["api.nuvio.tv", "api.nuvio.tv"])
        XCTAssertNil(calls.first?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(calls.last?.value(forHTTPHeaderField: "apikey"), "fixture")
        XCTAssertEqual(calls.last?.url?.query, "grant_type=password")
        let stored = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(stored.contains("synthetic-access"))
        XCTAssertFalse(stored.contains("sample"))
        let recovered = BackendConfiguration(session: session, storageFile: file)
        let cached = try await recovered.configurationForRequest()
        XCTAssertEqual(cached, loaded)
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testOfflineFirstLaunchRetriesWhenAnAccountIsUsed() async throws {
        StubURLProtocol.install { _ in .init(status: 503) }
        let startup = await backend.refreshFromDiscoveryIfNeeded()
        XCTAssertTrue(startup.publishableKey.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        StubURLProtocol.install { _ in .init(body: Self.discovery) }
        let result = try await backend.configurationForRequest()
        XCTAssertEqual(result.publishableKey, "fixture")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testUnrelatedOriginNeverReceivesAccountRequests() async throws {
        StubURLProtocol.install { _ in
            .init(body: Data(#"{"version":1,"service":"nuvio","self_hosted":true,"backend_url":"https://unrelated.invalid","publishable_key":"fixture"}"#.utf8))
        }
        let client = SupabaseClient(session: session, backend: backend)
        do {
            _ = try await client.signInWithPassword(email: "me@example.invalid", password: "sample")
            XCTFail("Expected discovery to reject a changed origin.")
        } catch SupabaseError.notConfigured {}
        XCTAssertEqual(StubURLProtocol.requests.map(\.httpMethod), ["GET"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testCacheSurvivesFailedDiscoveryAndCustomServerKeepsIdentity() async throws {
        let custom = BackendServerConfiguration(backendURL: "https://personal.invalid",
                                                publishableKey: "old", isCustom: true)
        await backend.apply(custom)
        StubURLProtocol.install { _ in .init(status: 503) }
        let unchanged = await backend.refreshFromDiscovery()
        XCTAssertEqual(unchanged, custom)
        StubURLProtocol.install { _ in
            .init(body: Data(#"{"version":1,"service":"nuvio","self_hosted":true,"backend_url":"https://personal.invalid","publishable_key":"updated"}"#.utf8))
        }
        let next = await backend.refreshFromDiscovery()
        XCTAssertTrue(next.isCustom)
        XCTAssertEqual(next.publishableKey, "updated")
        XCTAssertEqual(next.backendURL, custom.backendURL)
    }
}
