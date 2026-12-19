import XCTest
@testable import Fastio

@MainActor
final class DownloadRemintTests: XCTestCase {
    private var root: URL!
    private var queue: URL!

    override func setUp() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-remint-\(UUID().uuidString)")
        root = base.appendingPathComponent("Movies", isDirectory: true)
        queue = base.appendingPathComponent("downloads.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        StubURLProtocol.uninstall()
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func testTwoExpiredLinksReMintOnceThenFail() async throws {
        StubURLProtocol.install { _ in StubURLProtocol.Reply(status: 416) }
        var calls: [Bool] = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let manager = DownloadManager(
            configuration: configuration,
            mintOverride: { _, useCache in
                calls.append(useCache)
                return URL(string: "https://expired.test/file")!
            },
            rootURL: root, file: queue
        )
        manager.enqueue(
            title: "Expired", subtitle: nil, poster: nil, url: nil,
            infoHash: "deadbeef", sizeBytes: 10
        )

        for _ in 0..<100 where manager.items.first?.state != .failed {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(calls, [true, false], "exactly one cache-bypassing re-mint")
        XCTAssertEqual(manager.items.first?.state, .failed)
        XCTAssertFalse(manager.items.first?.error?.isEmpty ?? true, "failure must be visible")
        XCTAssertEqual(StubURLProtocol.requests.count, 2, "no third request after the re-mint")
    }
}
