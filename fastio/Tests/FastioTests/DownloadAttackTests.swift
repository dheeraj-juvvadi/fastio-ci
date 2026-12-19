import XCTest
@testable import Fastio

final class DownloadAttackTests: XCTestCase {
    private var directory: URL!
    private var configuration: URLSessionConfiguration!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownloadAttack-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
    }

    override func tearDown() {
        StubURLProtocol.uninstall()
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func target(_ name: String = "file.bin") -> URL {
        directory.appendingPathComponent(name)
    }

    private func write(_ text: String, to url: URL) {
        try? Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    private func stream(_ url: URL, offset: Int64, target: URL) -> DownloadStream {
        DownloadStream(url: url, fileURL: target, startOffset: offset,
                       configuration: configuration,
                       onProgress: { _, _ in })
    }

    func testResume200TruncatesInsteadOfAppending() async throws {
        let file = target()
        write("OLDDATA!", to: file)
        StubURLProtocol.install { _ in
            StubURLProtocol.Reply(headers: ["Content-Length": "8"], body: Data("NEWFILE!".utf8))
        }
        let url = URL(string: "https://stub.invalid/file")!
        try await stream(url, offset: 8, target: file).run()
        XCTAssertEqual(read(file), "NEWFILE!", "a 200 to a Range request must restart at zero")
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64
        XCTAssertEqual(size, 8, "the partial file must be truncated, not appended")
    }

    func testResume416WithCompleteFileSucceeds() async throws {
        let file = target()
        write("0123456789", to: file)
        StubURLProtocol.install { _ in
            StubURLProtocol.Reply(status: 416, headers: ["Content-Range": "bytes */10"])
        }
        let url = URL(string: "https://stub.invalid/file")!
        try await stream(url, offset: 10, target: file).run()
        XCTAssertEqual(read(file), "0123456789")
    }

    func testResume416OnExpiredLinkFails() async {
        let file = target()
        write("01234", to: file)
        StubURLProtocol.install { _ in
            StubURLProtocol.Reply(status: 416, headers: ["Content-Range": "bytes */10"])
        }
        let url = URL(string: "https://stub.invalid/file")!
        do {
            try await stream(url, offset: 5, target: file).run()
            XCTFail("416 with a short partial must throw")
        } catch let error as DownloadError {
            XCTAssertEqual(error.status, 416)
            XCTAssertTrue(error.isExpiredLink)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testBodyDropLeavesExactBytesAndResumeStartsThere() async throws {
        let file = target()
        write("HELLO", to: file)
        let url = URL(string: "https://stub.invalid/file")!
        StubURLProtocol.install { _ in
            StubURLProtocol.Reply(
                status: 206,
                headers: ["Content-Range": "bytes 5-9/10", "Content-Length": "5"],
                body: Data("abcde".utf8), dropAfter: 3
            )
        }
        do {
            try await stream(url, offset: 5, target: file).run()
            XCTFail("dropped body must throw")
        } catch {}
        let written = Int64(read(file).utf8.count)
        XCTAssertGreaterThanOrEqual(written, 5, "delivered bytes must be kept")
        XCTAssertLessThanOrEqual(written, 8, "bytes after the drop must not be invented")
        let remainder = Array("abcde".utf8)[Int(written - 5)...]
        StubURLProtocol.install { _ in
            StubURLProtocol.Reply(
                status: 206,
                headers: [
                    "Content-Range": "bytes \(written)-9/10",
                    "Content-Length": "\(remainder.count)"
                ],
                body: Data(remainder)
            )
        }
        try await stream(url, offset: written, target: file).run()
        XCTAssertEqual(read(file), "HELLOabcde")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testWriteFailureIsSurfaced() async {
        let blocker = target("blocker")
        write("not a directory", to: blocker)
        let file = blocker.appendingPathComponent("child.bin")
        StubURLProtocol.install { _ in StubURLProtocol.Reply(body: Data("data".utf8)) }
        let url = URL(string: "https://stub.invalid/file")!
        do {
            try await stream(url, offset: 0, target: file).run()
            XCTFail("an unwritable destination must fail")
        } catch {
            let cocoaError = error as NSError
            XCTAssertTrue(error.localizedDescription.contains("destination file")
                          || error.localizedDescription.contains("write")
                          || (cocoaError.domain == NSCocoaErrorDomain
                              && cocoaError.code == NSFileWriteFileExistsError),
                          "unexpected message: \(error.localizedDescription)")
        }
    }

    func testCancelBeforeResponseFailsWithCancellation() async {
        let file = target()
        StubURLProtocol.install { _ in
            StubURLProtocol.Reply(body: Data("late".utf8), stall: 2)
        }
        let url = URL(string: "https://stub.invalid/slow")!
        let download = stream(url, offset: 0, target: file)
        async let running = download.run()
        download.cancel()
        do {
            _ = try await running
            XCTFail("a cancelled download must throw")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testSanitizedNameCannotEscapeDownloadsFolder() {
        let root = URL(fileURLWithPath: "/Users/test/Movies/Fastio", isDirectory: true)
        for raw in ["../../etc/passwd", "..\\..\\evil", "/absolute/path"] {
            let name = DownloadFormat.sanitized(raw) + ".mp4"
            let resolved = root.appendingPathComponent(name).standardizedFileURL
            XCTAssertTrue(resolved.path.hasPrefix(root.path + "/"), "escaped with \(raw): \(resolved.path)")
            XCTAssertFalse(name.contains("/"))
        }
    }
}
