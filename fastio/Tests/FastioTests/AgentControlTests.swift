import XCTest
import Darwin
@testable import Fastio

@MainActor
final class AgentControlTests: XCTestCase {
    private func request(_ text: String) throws -> AgentRequest { try AgentRequest.parse(Data(text.utf8)) }
    private func code(_ body: @autoclosure () throws -> Any) -> AgentErrorCode? {
        do { _ = try body(); return nil } catch { return (error as? AgentError)?.code }
    }

    func testRequestsAreValidated() throws {
        let good = try request(#"{"v":1,"id":7,"cmd":"player.seek","args":{"by":-10}}"#)
        XCTAssertEqual(good.id, "7")
        XCTAssertEqual(try good.number("by"), -10)
        XCTAssertEqual(code(try request("nope")), .badRequest)
        XCTAssertEqual(code(try request("[1]")), .badRequest)
        XCTAssertEqual(code(try request(#"{"cmd":"hello"}"#)), .badRequest)
        XCTAssertEqual(code(try request(#"{"v":2,"cmd":"hello"}"#)), .unsupportedVersion)
        XCTAssertEqual(code(try request(#"{"v":1}"#)), .badRequest)
        XCTAssertEqual(code(try request(#"{"v":1,"cmd":"x","args":[]}"#)), .badRequest)
        XCTAssertEqual(code(try request(#"{"v":1,"cmd":"x","args":{"percent":true}}"#).number("percent")), .invalidArgument)
        XCTAssertEqual(code(try request(#"{"v":1,"cmd":"x","args":{"id":"  "}}"#).string("id")), .invalidArgument)
    }

    func testAccessLevelsNest() {
        XCTAssertFalse(AgentAccess.off.allows(.read))
        XCTAssertTrue(AgentAccess.read.allows(.read))
        XCTAssertFalse(AgentAccess.read.allows(.control))
        XCTAssertTrue(AgentAccess.control.allows(.read))
    }

    func testReadAccessCannotRunAnyControlCommand() async {
        let router = AgentRouter()
        for info in AgentRouter.commands where info.access == .control {
            do {
                _ = try await router.run(AgentRequest(id: "1", command: info.name, args: [:]), access: .read)
                XCTFail("\(info.name) ran")
            } catch { XCTAssertEqual((error as? AgentError)?.code, .denied, info.name) }
        }
    }

    func testNothingButDiscoveryRunsWithoutAProfileOnScreen() async {
        AppNavigator.shared.tab = nil
        let router = AgentRouter()
        for info in AgentRouter.commands where !["hello", "commands"].contains(info.name) {
            do {
                _ = try await router.run(AgentRequest(id: "1", command: info.name, args: [:]), access: .control)
                XCTFail("\(info.name) ran")
            } catch { XCTAssertEqual((error as? AgentError)?.code, .notReady, info.name) }
        }
        do {
            _ = try await router.run(AgentRequest(id: "1", command: "profile.switch", args: [:]), access: .control)
            XCTFail("unknown command ran")
        } catch { XCTAssertEqual((error as? AgentError)?.code, .unknownCommand) }
    }

    func testEveryCommandIsHandledAndNamesAreUnique() {
        XCTAssertEqual(Set(AgentRouter.commands.map(\.name)).count, AgentRouter.commands.count)
        for word in ["profile", "credential", "token", "delete", "stream", "password"] {
            XCTAssertFalse(AgentRouter.commands.contains { $0.name.contains(word) }, word)
        }
        XCTAssertEqual(Set(SettingsRoute.agentPages.map(\.name)).count, SettingsRoute.agentPages.count)
    }

    func testLinksAndSecretsAreRemovedFromFreeText() {
        let text = AgentRedactor.clean("""
        Failed https://cdn.example/a.mkv?sig=abc&token=def then magnet:?xt=urn:btih:aaa Bearer abc.def api_key=XYZ \
        eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig 0123456789abcdef0123456789abcdef01234567 at 42%
        """)
        for secret in ["cdn.example", "sig=abc", "def then", "btih", "abc.def", "XYZ", "eyJ", "0123456789abcdef"] {
            XCTAssertFalse(text.contains(secret), "\(secret) in \(text)")
        }
        XCTAssertTrue(text.contains("Failed"))
        XCTAssertTrue(text.contains("42%"))
        XCTAssertLessThanOrEqual(AgentRedactor.clean(String(repeating: "a ", count: 900)).count, 400)
    }

    func testVolumeCommandIsBoundedAndReachesThePlayer() {
        XCTAssertEqual(PlaybackControlCommand(volume: 40).mpvCommands, [["set", "volume", "40.0"]])
        XCTAssertFalse(PlaybackControlCommand(volume: 130).isValid)
        XCTAssertFalse(PlaybackControlCommand(volume: -1).isValid)
        XCTAssertFalse(PlaybackControlCommand(volume: .nan).isValid)
    }

    // MARK: Socket

    nonisolated private static func exchange(_ path: String, _ text: String) -> String? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        let ok = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { return nil }
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { break }
            offset += count
        }
        var reply = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !reply.contains(0x0A) {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { break }
            reply.append(contentsOf: chunk[0..<count])
        }
        return String(decoding: reply, as: UTF8.self)
    }

    func testSocketIsUserOnlyAnswersInOrderAndDisappears() async throws {
        let folder = URL(fileURLWithPath: "/tmp/fio-agent-\(getpid())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("v1.sock")
        let server = AgentServer(url: url) { line in line + Data([0x0A]) }
        try server.start()
        let path = url.path
        func mode(_ path: String) throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        }
        XCTAssertEqual(try mode(path), 0o600)
        XCTAssertEqual(try mode(folder.path), 0o700)
        let first = await Task.detached { Self.exchange(path, "one\ntwo\n") }.value
        XCTAssertTrue(first?.hasPrefix("one\n") == true)
        let big = await Task.detached { Self.exchange(path, String(repeating: "x", count: 80_000)) }.value
        XCTAssertTrue(big?.contains("bad_request") == true)

        let second = AgentServer(url: url) { $0 }
        XCTAssertThrowsError(try second.start(), "a live socket is never taken over")
        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        let gone = await Task.detached { Self.exchange(path, "hi\n") }.value
        XCTAssertNil(gone)

        FileManager.default.createFile(atPath: path, contents: nil)
        XCTAssertNoThrow(try second.start(), "a leftover file does not block the next launch")
        second.stop()
        XCTAssertThrowsError(try AgentServer(url: folder.appendingPathComponent(String(repeating: "p", count: 120))) { $0 }.start())
    }
}
