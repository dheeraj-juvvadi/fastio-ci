import XCTest
@testable import Fastio

@MainActor
final class DownloadOversizeTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }

    func testOversizedPartIsMovedAsideAndRestartedOnce() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-oversize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let counter = Counter()
        StubURLProtocol.install { _ in
            if counter.next() == 1 {
                return StubURLProtocol.Reply(status: 416, headers: ["Content-Range": "bytes */5"])
            }
            return StubURLProtocol.Reply(headers: ["Content-Length": "5"], body: Data("HELLO".utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let manager = DownloadManager(
            configuration: configuration,
            mintOverride: { _, _ in throw DownloadError.message("no provider in tests") },
            rootURL: base,
            file: base.appendingPathComponent("downloads.json")
        )

        manager.enqueue(title: "Oversize", subtitle: nil, poster: nil,
                        url: URL(string: "https://stub.invalid/file"), sizeBytes: 5)
        let item = try XCTUnwrap(manager.items.first)
        let part = base.appendingPathComponent(item.fileName + ".part")
        try Data("GARBAGE!".utf8).write(to: part)

        for _ in 0..<100 {
            if manager.items.first?.state == .completed { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(manager.items.first?.state, .completed, "the restart must finish the item")
        let final = base.appendingPathComponent(item.fileName)
        XCTAssertEqual(try String(contentsOf: final, encoding: .utf8), "HELLO")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: base.path)
        let kept = siblings.filter { $0.hasPrefix(item.fileName + ".part.bak-") }
        XCTAssertEqual(kept.count, 1, "the oversized bytes are kept aside, never deleted")
        let keptSize = try FileManager.default
            .attributesOfItem(atPath: base.appendingPathComponent(kept[0]).path)[.size] as? Int64
        XCTAssertEqual(keptSize, 8)
    }
}
