import XCTest
@testable import Fastio

final class AddonMalformedStreamRefreshTests: XCTestCase {
    func testMalformedRefreshPreservesFreshCachedListing() async throws {
        let client = try XCTUnwrap(AddonClient(urlString: "https://\(UUID().uuidString).invalid"))
        let key = try XCTUnwrap(client.makeURL(path: "stream/movie/tt1.json")).absoluteString
        let cached = Data(#"{"streams":[{"url":"https://media.invalid/current"}]}"#.utf8)
        await ResponseCache.shared.store(key, data: cached)
        let previous = HTTP.sessionOverride
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        HTTP.sessionOverride = session
        defer {
            HTTP.sessionOverride = previous
            StubURLProtocol.uninstall()
            session.invalidateAndCancel()
        }
        StubURLProtocol.install { _ in .init(body: Data(#"{"streams":false}"#.utf8)) }
        do {
            _ = try await client.streams(type: "movie", id: "tt1", forceRefresh: true)
            XCTFail("Malformed refresh succeeded")
        } catch AddonError.decoding { }
        let listing = try await client.streams(type: "movie", id: "tt1")
        XCTAssertEqual(listing.streams?.first?.url, "https://media.invalid/current")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        await ResponseCache.shared.invalidate(key)
    }
}
