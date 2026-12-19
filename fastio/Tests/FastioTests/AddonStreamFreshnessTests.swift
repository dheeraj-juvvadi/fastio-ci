import CryptoKit
import XCTest
@testable import Fastio

final class AddonStreamFreshnessTests: XCTestCase {
    func testExpiredSourceListRefreshesOnceAndNeverReturnsTheRetiredLink() async throws {
        struct DiskRecord: Encodable { let key: String; let fetchedAt: Date; let data: Data }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousDirectory = ResponseCache.diskDirectoryOverride
        let previousSession = HTTP.sessionOverride
        ResponseCache.diskDirectoryOverride = directory
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        HTTP.sessionOverride = session
        defer {
            HTTP.sessionOverride = previousSession
            ResponseCache.diskDirectoryOverride = previousDirectory
            StubURLProtocol.uninstall()
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: directory)
        }
        let client = try XCTUnwrap(AddonClient(urlString: "https://streams-\(UUID().uuidString).invalid"))
        func seedOld(_ id: String) throws {
            let key = try XCTUnwrap(client.makeURL(path: "stream/movie/\(id).json")).absoluteString
            let filename = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
            let old = DiskRecord(key: key, fetchedAt: Date().addingTimeInterval(-400),
                data: Data(#"{"streams":[{"url":"https://media.invalid/retired"}]}"#.utf8))
            try JSONEncoder().encode(old).write(to: directory.appendingPathComponent(filename))
        }
        try seedOld("tt123")
        try seedOld("tt456")
        StubURLProtocol.install { request in
            if request.url?.lastPathComponent == "tt456.json" { return .init(status: 404) }
            return .init(body: Data(#"{"streams":[{"url":"https://media.invalid/current"}]}"#.utf8))
        }
        let fresh = try await client.streams(type: "movie", id: "tt123")
        XCTAssertEqual(fresh.streams?.first?.url, "https://media.invalid/current")
        _ = try await client.streams(type: "movie", id: "tt123")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        do { _ = try await client.streams(type: "movie", id: "tt456"); XCTFail("A retired URL escaped the stale cache") }
        catch AddonError.http(let status, _) { XCTAssertEqual(status, 404) }
    }
}
