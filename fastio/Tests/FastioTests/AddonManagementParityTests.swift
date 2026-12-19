import XCTest
@testable import Fastio

final class AddonManagementParityTests: XCTestCase {
    func testInstallAddressesPreserveTransportAndConfiguration() throws {
        for address in ["stremio://media.example/a%2Fb/?token=a%2Fb#ignored",
                        "media.example/a%2Fb/manifest.json/?token=a%2Fb"] {
            let client = try XCTUnwrap(AddonClient(urlString: address))
            XCTAssertEqual(client.manifestURL.absoluteString, "https://media.example/a%2Fb/manifest.json?token=a%2Fb")
            XCTAssertEqual(client.makeURL(path: "configure")?.absoluteString, "https://media.example/a%2Fb/configure?token=a%2Fb")
        }
        XCTAssertNil(AddonClient(urlString: "file:///tmp/x.json"))
    }

    func testRepositoryRootAndLegacyCustomManifest() throws {
        XCTAssertEqual(try PluginRepositoryClient.manifestAddress("plugins.example/demo?key=ab#info").absoluteString,
                       "https://plugins.example/demo/manifest.json?key=ab")
        XCTAssertEqual(try PluginRepositoryClient.manifestAddress("https://plugins.example/catalog.json").lastPathComponent,
                       "catalog.json")
    }

    @MainActor
    func testPluginSettingsLayoutAndPlaybackUseTheSameStoredProviderValues() async throws {
        let json = #"{"name":"Demo","version":"1","scrapers":[{"id":"fixture","name":"Fixture","version":"1","filename":"fixture.js","hasSettings":true}]}"#
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(json.utf8))
        var repository = PluginRepositoryEntry(address: "https://fixture.example/manifest.json", manifest: manifest)
        repository.scraperSettings = ["fixture": ["quality": .text("1080"), "enabled": .toggle(true)]]
        let restored = try JSONDecoder().decode(PluginRepositoryEntry.self, from: JSONEncoder().encode(repository))
        let script = """
        module.exports.onSettings = () => [{type:"select",key:"quality",label:"Quality",options:[{value:"1080",label:"Full HD"}]},
          {type:"toggle",key:"enabled",label:"Enabled",defaultValue:true}];
        module.exports.getStreams = (id, type) => SCRAPER_SETTINGS.enabled && id === "603" && type === "movie"
          ? [{url:"https://example.test/" + SCRAPER_SETTINGS.quality}] : [];
        """
        let source = PluginExecutionSource(repository: restored, scraper: manifest.scrapers[0], code: script)
        let fields = try await PluginExecution(source: source, tmdbID: "", type: "movie", video: nil).settingsLayout()
        XCTAssertEqual(fields.map(\.type), ["select", "toggle"])
        XCTAssertEqual(fields[1].defaultValue, .toggle(true))
        let results = try await PluginExecution(source: source, tmdbID: "603", type: "movie", video: nil).run()
        XCTAssertEqual(results.compactMap(\.playableURL).map(\.absoluteString), ["https://example.test/1080"])
    }

    func testForcedRefreshValidatesRemoteAndPreservesLastKnownGoodManifest() async throws {
        let client = try XCTUnwrap(AddonClient(urlString: "https://fixture-\(UUID()).example"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        HTTP.sessionOverride = URLSession(configuration: config)
        let previous = #"{"id":"a","name":"One"}"#
        let next = #"{"id":"a","name":"Two","behaviorHints":{"configurationRequired":true}}"#
        var response = previous
        StubURLProtocol.install { _ in .init(body: Data(response.utf8)) }
        defer { HTTP.sessionOverride = nil; StubURLProtocol.uninstall() }
        let original = try await client.fetchManifest()
        XCTAssertFalse(original.supportsConfiguration)
        response = next
        let refreshed = try await client.fetchManifest(forceRefresh: true)
        XCTAssertTrue(refreshed.supportsConfiguration)
        XCTAssertEqual(refreshed.name, "Two")
        response = #"{"error":"bad manifest"}"#
        do {
            _ = try await client.fetchManifest(forceRefresh: true)
            XCTFail("Malformed response was accepted")
        } catch AddonError.decoding { }
        let cached = try await client.fetchManifest()
        XCTAssertEqual(cached.name, "Two")
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
    }
}
