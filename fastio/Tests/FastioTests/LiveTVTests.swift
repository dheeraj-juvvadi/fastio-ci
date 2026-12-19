import XCTest
import Combine
@testable import Fastio

@MainActor final class LiveTVTests: XCTestCase {
    private let base = URL(string: "https://fixture.invalid/network/channels.m3u")!
    private let playlist = """
    #EXTM3U x-tvg-url="guide.xml.gz"
    #EXTINF:-1 tvg-id="one" group-title="News, Local",Channel One
    stream/one.m3u8
    #EXTINF:-1 tvg-id="one" group-title="Music",Channel Two
    https://assets.invalid/two.m3u8?token=fixture-secret
    #EXTINF:-1,Protected
    #KODIPROP:inputstream.adaptive.license_key=omitted
    https://assets.invalid/protected.m3u8
    #EXTINF:-1,Not an HTTP channel
    file:///private/fixture
    #EXTINF:-1,Movie file
    https://assets.invalid/movie/sample.mkv
    """

    func testPlaylistPreservesGroupsRelativeURLsAndUniqueGuideIDsWithoutExposingKeys() throws {
        let result = try IPTVProvider.parseM3U(Data(playlist.utf8), base: base, guideOverride: nil)
        XCTAssertEqual(result.channels.map(\.name), ["Channel One", "Channel Two"])
        XCTAssertEqual(result.channels.map(\.group), ["News, Local", "Music"])
        XCTAssertEqual(result.guideURL?.absoluteString, "https://fixture.invalid/network/guide.xml.gz")
        XCTAssertEqual(result.channels[0].url.absoluteString, "https://fixture.invalid/network/stream/one.m3u8")
        XCTAssertEqual(Set(result.channels.map(\.id)).count, 2)
        XCTAssertEqual(result.channels.map(\.guideID), ["one", "one"])
        XCTAssertEqual(result.skipped, 3)
        let refreshed = try IPTVProvider.parseM3U(Data(playlist.replacingOccurrences(of: "fixture-secret", with: "rotated").utf8),
                                                    base: base, guideOverride: base)
        XCTAssertEqual(refreshed.channels.map(\.id), result.channels.map(\.id))
        XCTAssertEqual(refreshed.guideURL, base)
        XCTAssertThrowsError(try IPTVProvider.parseM3U(Data("#EXTM3U\n#EXT-X-TARGETDURATION:2".utf8), base: base, guideOverride: nil))
    }

    func testGzipGuideAndInflatedSizeGuard() throws {
        let archive = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAA/7MpKbOzSc5IzMtLzVHITLFVys9LVdK3s9EHigMA8uEgRRwAAAA="))
        XCTAssertEqual(try IPTVProvider.inflateIfNeeded(archive, limit: 100), Data(#"<tv><channel id="one"/></tv>"#.utf8))
        XCTAssertThrowsError(try IPTVProvider.inflateIfNeeded(archive, limit: 4))
        XCTAssertThrowsError(try IPTVProvider.inflateIfNeeded(Data([0x1f, 0x8b, 0]), limit: 100))
    }

    func testXtreamAPIFiltersGroupsAndBuildsEncodedHLSandGuidePaths() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { StubURLProtocol.uninstall(); session.invalidateAndCancel() }
        StubURLProtocol.install { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "username" }?.value, "a/b")
            XCTAssertEqual(query.first { $0.name == "password" }?.value, "s+& p")
            let body = query.contains(where: { $0.value == "get_live_categories" })
                ? #"[{"category_id":"1","category_name":"News"}]"#
                : #"[{"stream_id":17,"name":"TV","category_id":1,"epg_channel_id":"tv.guide"}]"#
            return .init(body: Data(body.utf8))
        }
        let connection = IPTVConnection(address: "https://fixture.invalid/base", username: "a/b", password: "s+& p")
        let result = try await IPTVProvider(session: session).lineup(.init(id: UUID(), name: "Fixture", kind: .xtream), connection: connection)
        XCTAssertEqual(result.channels.first?.url.absoluteString, "https://fixture.invalid/base/live/a%2Fb/s%2B%26%20p/17.m3u8")
        XCTAssertEqual(result.channels.first?.group, "News")
        XCTAssertEqual(result.guideURL?.lastPathComponent, "xmltv.php")
    }

    func testXMLTVResolvesChannelAndNameAliasWithTimezoneAndHalfOpenBoundary() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        let xml = """
        <tv><channel id="one"><display-name>Channel One</display-name></channel>
        <programme channel="one" start="20261201170000 +0530" stop="20261201173500 +0530"><title><![CDATA[First show]]></title></programme>
        <programme channel="one" start="20261201173500 +0530" stop="20261201180500 +0530"><title>Second</title></programme>
        <programme channel="unknown" start="20261201120000 +0000" stop="20261201130000 +0000"><title>Other</title></programme></tv>
        """
        let channel = IPTVChannel(id: "1", name: "Channel One", group: "News", guideID: "", url: base)
        let guide = try IPTVGuide.read(Data(xml.utf8), channels: [channel], now: date)
        XCTAssertEqual(guide.listings(for: channel, at: date).now?.title, "First show")
        XCTAssertEqual(guide.listings(for: channel, at: date).next?.title, "Second")
        XCTAssertEqual(guide.listings(for: channel, at: date.addingTimeInterval(300)).now?.title, "Second")
        XCTAssertEqual(guide.schedules.count, 1)
    }

    func testIndexedGuideMatchesLinearListingsForOverlapsAndGaps() {
        let start = Date()
        let rows = [(0, 120), (30, 60), (35, 130), (140, 160), (200, 220)].map { from, to in
            IPTVProgramme(title: "Show \(from)", start: start.addingTimeInterval(Double(from)),
                          stop: start.addingTimeInterval(Double(to)))
        }
        let schedule = IPTVGuide.Schedule(rows.reversed())
        for offset in -1...230 {
            let date = start.addingTimeInterval(Double(offset))
            let expected = rows.first { $0.start <= date && date < $0.stop }
            let actual = schedule.listings(at: date)
            XCTAssertEqual(actual.now, expected)
            XCTAssertEqual(actual.next, rows.first { $0.start >= (expected?.stop ?? date) })
        }
    }

    func testProfilesPersistFavoritesWithoutProviderURLsAndCanRecoverFromBadGuide() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { StubURLProtocol.uninstall(); session.invalidateAndCancel() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = UUID(), b = UUID()
        var live = a, secrets: [String: String] = [:], works = false
        let input = Data(playlist.utf8)
        StubURLProtocol.install { req in
            if req.url?.pathExtension == "m3u" { return .init(body: input) }
            return works ? .init(body: Data("<tv/>".utf8)) : .init(status: 502)
        }
        func store(_ id: UUID) -> IPTVStore {
            IPTVStore(profile: id, file: dir.appendingPathComponent(id.uuidString), client: .init(session: session),
                      currentProfile: { live }, read: { secrets[$0] }, write: { secrets[$1] = $0 }, erase: { secrets[$0] = nil })
        }
        let first = store(a)
        try first.save(id: nil, name: "Fixture", kind: .playlist, connection: .init(address: base.absoluteString + "?key=secret-fixture"))
        await first.load()
        let ch = try XCTUnwrap(first.channels.first)
        XCTAssertNotNil(first.guideError)
        XCTAssertNil(first.error)
        works = true
        await first.loadGuide()
        XCTAssertNil(first.guideError)
        let selected = try XCTUnwrap(first.selected)
        let connection = try XCTUnwrap(first.connection(selected.id))
        var publishes = 0
        let subscription = first.objectWillChange.sink { publishes += 1 }
        try first.save(id: selected.id, name: selected.name, kind: selected.kind, connection: connection)
        try first.select(selected.id)
        await first.load()
        XCTAssertEqual(publishes, 0)
        subscription.cancel()
        try first.toggleFavorite(ch)
        let persisted = try String(contentsOf: dir.appendingPathComponent(a.uuidString), encoding: .utf8)
        XCTAssertFalse(persisted.contains("fixture.invalid"))
        XCTAssertFalse(persisted.contains("secret-fixture"))
        XCTAssertEqual(store(a).favoriteIDs, [ch.id])
        live = b
        XCTAssertTrue(store(b).document.sources.isEmpty)
        XCTAssertThrowsError(try first.toggleFavorite(ch))
        live = a
        try first.remove(try XCTUnwrap(first.selected?.id))
        XCTAssertTrue(first.document.sources.isEmpty)
        XCTAssertTrue(secrets.isEmpty)
    }
}
