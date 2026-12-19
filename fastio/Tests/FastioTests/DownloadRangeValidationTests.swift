import XCTest
@testable import Fastio

final class DownloadRangeValidationTests: XCTestCase {
    func testWrongAndMalformedRangesDoNotModifyPartialFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("range-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { StubURLProtocol.uninstall(); try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("video.part")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        for range in ["bytes 0-3/8", "bytes 4-9/8", "bytes 4-7/*", "garbage", "bytes -4-7/8"] {
            try Data("HEAD".utf8).write(to: file)
            StubURLProtocol.install { _ in
                StubURLProtocol.Reply(status: 206, headers: ["Content-Range": range, "Content-Length": "4"], body: Data("TAIL".utf8))
            }
            let stream = DownloadStream(url: URL(string: "https://stub.invalid/video")!, fileURL: file,
                startOffset: 4, configuration: configuration, onProgress: { _, _ in })
            do { try await stream.run(); XCTFail("Accepted invalid range: \(range)") } catch {}
            XCTAssertEqual(try Data(contentsOf: file), Data("HEAD".utf8))
        }
    }

    func testCompleted416ReportsTotalWithoutDependingOnProgressCallback() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("range-\(UUID()).part")
        defer { StubURLProtocol.uninstall(); try? FileManager.default.removeItem(at: file) }
        try Data("DONE".utf8).write(to: file)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.install { _ in StubURLProtocol.Reply(status: 416, headers: ["Content-Range": "bytes */4"]) }
        let stream = DownloadStream(url: URL(string: "https://stub.invalid/video")!, fileURL: file,
            startOffset: 4, configuration: configuration, onProgress: { _, _ in })
        let total = try await stream.run()
        XCTAssertEqual(total, 4)
    }
}
