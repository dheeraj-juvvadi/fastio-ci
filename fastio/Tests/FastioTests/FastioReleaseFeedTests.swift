import XCTest
@testable import Fastio

final class FastioReleaseFeedTests: XCTestCase {
    private let os = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)

    private func row(_ build: Int, _ stage: String, os: String = "26", arch: [String] = ["universal"]) -> [String: Any] {
        ["version": "1.0.\(build)", "build": build, "stage": stage, "minimumMacOS": os, "architectures": arch]
    }

    private func index(_ rows: [[String: Any]], id: String = "com.fastio.app", schema: Int = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schema": schema, "bundleID": id, "releases": rows])
    }

    @MainActor func testNoticeShowsOnlyNewerUndismissedBuilds() {
        XCTAssertTrue(ReleaseNotice.shouldPresent(14, installed: 12, dismissed: 13))
        XCTAssertFalse(ReleaseNotice.shouldPresent(14, installed: 14, dismissed: 0))
        XCTAssertFalse(ReleaseNotice.shouldPresent(14, installed: 12, dismissed: 14))
    }

    func testChannelsUseBuildOrderAndCompatibility() throws {
        let data = try index([row(9, "nightly"), row(10, "stable", os: "27.2.2"),
                              row(3, "stable"), row(4, "beta"), row(5, "stable", arch: ["x86_64"])])
        for (audience, expected): (UpdateAudience, [Int]) in [(.stable, [3]), (.beta, [4, 3]), (.all, [9, 4, 3])] {
            let results = try FastioReleaseFeed.releases(in: data, audience: audience, os: os, architecture: "arm64")
            XCTAssertEqual(results.map(\.build), expected)
        }
    }

    func testRejectsForeignAndAmbiguousFeeds() throws {
        for data in [try index([row(1, "stable")], id: "com.nuvio.desktop"),
                     try index([], schema: 2), try index([row(1, "stable"), row(1, "nightly")]),
                     try index([row(2, "stable", os: "27..2")]), try index([row(0, "stable")]),
                     Data(repeating: 0x20, count: FastioReleaseFeed.maximumBytes + 1)] {
            XCTAssertThrowsError(try FastioReleaseFeed.releases(in: data, audience: .all, os: os, architecture: "arm64"))
        }
    }

    func testOnlyPublisherHTTPSURLsWithoutSecretsAreAccepted() {
        for raw in [nil, "/feed.json", "http://example.org/feed", "file:///tmp/data",
                    "https://u:p@example.org/feed", "https://example.org/feed?key=private",
                    "https://example.org/feed#fragment"] as [String?] {
            XCTAssertNil(FastioReleaseFeed.trustedURL(raw))
        }
        XCTAssertNotNil(FastioReleaseFeed.trustedURL("https://updates.example.org/releases.json"))
    }

    func testDiscoveryRunsThroughHTTPAndRejectsFailedResponse() async throws {
        let url = try XCTUnwrap(URL(string: "https://release-fixture.invalid/index.json"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); StubURLProtocol.uninstall() }
        let data = try index([row(12, "stable")])
        StubURLProtocol.install { _ in .init(body: data) }
        let response = try await FastioReleaseFeed.fetch(url, session: session)
        XCTAssertEqual(response, data)
        XCTAssertEqual(StubURLProtocol.requests.first?.httpMethod, "GET")
        XCTAssertNil(StubURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"))
        StubURLProtocol.install { _ in .init(status: 404) }
        do {
            _ = try await FastioReleaseFeed.fetch(url, session: session)
            XCTFail("Unpublished feed reported success")
        } catch FastioReleaseFeed.FeedError.badResponse {}
    }
}
