import XCTest
@testable import Fastio

@MainActor final class CustomPosterTemplateTests: XCTestCase {
    private func item(_ id: String, type: MediaType = .movie) -> MediaItem {
        MediaItem(id: id, type: type, name: "Fixture")
    }

    func testNamespaceTypedIDShapesAndOptionalServiceIDs() throws {
        let template = try XCTUnwrap(CustomPosterTemplate("https://art.example/{id_type}/{typed_id}/{type}/{shape}.jpg?raw={id}&alt={imdb_id?}"))
        XCTAssertEqual(template.resolve(item: item("tmdb:1399", type: .series), shape: .landscape)?.absoluteString,
                       "https://art.example/tmdb/series-1399/series/landscape.jpg?raw=tmdb:1399&alt=")
        XCTAssertEqual(template.resolve(item: item("tt0816692"), shape: .circle)?.absoluteString,
                       "https://art.example/imdb/tt0816692/movie/square.jpg?raw=tt0816692&alt=tt0816692")
        let supported = try XCTUnwrap(CustomPosterTemplate("https://art.example/%7Bimdb_id%7Ckitsu_id%7D.jpg"))
        XCTAssertEqual(supported.resolve(item: item("kitsu:77"), shape: .poster)?.lastPathComponent, "77.jpg")
        XCTAssertNil(supported.resolve(item: item("anidb:77"), shape: .poster))
    }

    func testRpdbFallbackIsLimitedToRealServiceHostname() throws {
        let template = try XCTUnwrap(CustomPosterTemplate("https://api.ratingposterdb.com/local-key/imdb/poster/{imdb_id}.jpg"))
        XCTAssertEqual(template.resolve(item: item("tmdb:1399", type: .series), shape: .poster)?.path, "/local-key/tmdb/poster/series-1399.jpg")
        let impostor = try XCTUnwrap(CustomPosterTemplate("https://ratingposterdb.com.example.test/imdb/{imdb_id}.jpg"))
        XCTAssertNil(impostor.resolve(item: item("tmdb:1399"), shape: .poster))
    }

    func testPrivateServerIDsAndInvalidTemplatesNeverProduceRequests() throws {
        for raw in ["file:///tmp/{id}", "https://{id}.example.com/img", "https://user:password@img.test/{id}",
                    "https://art.test/{unknown}", "https://art.test/{id", "https://art.test/poster#frag"] {
            XCTAssertNil(CustomPosterTemplate(raw), raw)
        }
        let template = try XCTUnwrap(CustomPosterTemplate("https://art.test/poster/{id}"))
        for id in ["srv1:private-machine:1234", "https://server.test/?key=private", "file:///Users/private", "..", "id&credential=secret"] {
            XCTAssertNil(template.resolve(item: item(id), shape: .poster))
        }
        let clean = try XCTUnwrap(PrivatePosterSession.Redirect.follow(from: URL(string: "https://private.example/key/secret"),
                                                                      to: URL(string: "https://cdn.example/poster.jpg")))
        XCTAssertNil(clean.value(forHTTPHeaderField: "Referer"))
        XCTAssertNil(clean.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(clean.httpShouldHandleCookies)
        XCTAssertNil(PrivatePosterSession.Redirect.follow(from: URL(string: "https://private.example/x"), to: URL(string: "http://cdn.example/y")))
    }

    func testProfileVaultAndExportedSettingsKeepSecretsSeparate() throws {
        var secrets: [String: String] = [:]
        let vault = CustomPosterVault(available: { true }, read: { secrets[$0] }, write: { secrets[$1] = $0 },
                                      remove: { secrets[$0] = nil })
        let a = UUID(), b = UUID()
        var style = PosterCustomization()
        let pattern = "https://art.example/private-token/{id}.jpg"
        style.templateRevision = try vault.save(pattern, profile: a)
        style.templateSurfaces = [.library, .details]
        let export = try JSONEncoder().encode(style)
        XCTAssertFalse(String(decoding: export, as: UTF8.self).contains("private-token"))
        XCTAssertEqual(try JSONDecoder().decode(PosterCustomization.self, from: export).templateSurfaces, [.library,.details])
        XCTAssertNotNil(vault.template(profile: a, revision: style.templateRevision))
        XCTAssertNil(vault.template(profile: b, revision: style.templateRevision))
        vault.clear(a)
        XCTAssertNil(vault.template(profile: a, revision: style.templateRevision))
    }

    func testEnablingSurfacesIsOptInAndEmptySelectionSurvivesRelaunch() throws {
        var style = PosterCustomization()
        XCTAssertFalse(style.usesTemplate(on: .home))
        style.templateRevision = UUID()
        XCTAssertTrue(CustomPosterSurface.allCases.allSatisfy(style.usesTemplate))
        style.templateSurfaces = [.collections, .search]
        XCTAssertFalse(style.usesTemplate(on: .details))
        XCTAssertTrue(style.usesTemplate(on: .collections))
        style.templateSurfaces = []
        let restored = try JSONDecoder().decode(PosterCustomization.self, from: JSONEncoder().encode(style))
        XCTAssertFalse(CustomPosterSurface.allCases.contains(where: restored.usesTemplate))
    }

    func testImageHTTPFailureAndOversizedBodyTriggerFallback() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { StubURLProtocol.uninstall(); session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://fixture.invalid/img"))
        StubURLProtocol.install { _ in .init(status: 404, body: Data()) }
        do { _ = try await PrivatePosterSession.bytes(url, using: session); XCTFail("Expected fallback") } catch {}
        StubURLProtocol.install { _ in .init(body: Data(repeating: 1, count: 16)) }
        do { _ = try await PrivatePosterSession.bytes(url, using: session, maximum: 8); XCTFail("Expected fallback") } catch {}
        let bytes = try await PrivatePosterSession.bytes(url, using: session, maximum: 16)
        XCTAssertEqual(bytes.count, 16)
    }
}
