import XCTest
import Darwin
@testable import Fastio

@MainActor
final class NvpDaemonSocketTests: XCTestCase {
    private var directory: URL!
    private var socketPath: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-socket-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        socketPath = "/tmp/fio-test-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        NvpDaemonClient.socketPathOverride = socketPath
    }

    override func tearDown() async throws {
        NvpDaemonClient.spawnOverride = nil
        _ = await bounded { await NvpDaemonClient.shared.resetForTests() }
        NvpDaemonClient.socketPathOverride = nil
        if let socketPath { try? FileManager.default.removeItem(atPath: socketPath) }
        try? FileManager.default.removeItem(at: directory)
    }

    func testTestsNeverUseTheProductionSocket() {
        XCTAssertEqual(NvpDaemonClient.socketPath, socketPath)
        XCTAssertTrue(socketPath.hasPrefix("/tmp/fio-test-\(getpid())-"))
        XCTAssertNotEqual(NvpDaemonClient.socketPath, NvpDaemonClient.productionSocketPath)
    }

    func testBufferStateIsScopedOnTheWireEvenWithoutCapabilityProbe() async throws {
        let capture = directory.appendingPathComponent("operations.jsonl")
        let path = socketPath!
        let source = """
        import json, socket, sys
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(sys.argv[1])
        listener.listen()
        conn, _ = listener.accept()
        with conn.makefile("rb") as reader, open(sys.argv[2], "w", buffering=1) as out:
            for line in reader:
                request = json.loads(line)
                print(json.dumps(request), file=out)
                conn.sendall(b'{"ok":true}\\n')
        """
        NvpDaemonClient.spawnOverride = {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", source, path, capture.path]
            return process
        }
        let client = NvpDaemonClient.shared
        await client.resetForTests()
        await client.start()
        let opened = await client.open(key: "fixture-key", url: "http://127.0.0.1:1/local", start: 0, windowID: nil)
        XCTAssertTrue(opened)
        let state = "position=7.500 duration=900.000 paused=0 buffering=0 frame=1 seeking=0 buffer_ahead_s=175.250"
        await client.forwardMPVState(state, key: "old-key")
        await client.forwardMPVState(state, key: "fixture-key")
        let rows = try String(contentsOf: capture, encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        let reports = rows.filter { $0["op"] as? String == "mpv_state" }
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first?["key"] as? String, "fixture-key")
        XCTAssertEqual(reports.first?["line"] as? String, state)
    }

    func testStateReconnectsAfterControlSocketLoss() async throws {
        let capture = directory.appendingPathComponent("state.jsonl")
        let path = socketPath!
        let source = """
        import json, socket, sys
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(sys.argv[1])
        listener.listen()
        with open(sys.argv[2], "w", buffering=1) as out:
            for _ in range(2):
                conn, _ = listener.accept()
                with conn, conn.makefile("rb") as reader:
                    for line in reader:
                        request = json.loads(line)
                        print(json.dumps(request), file=out)
                        conn.sendall(b'{"ok":true}\\n')
        """
        NvpDaemonClient.spawnOverride = {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", source, path, capture.path]
            return process
        }
        let client = NvpDaemonClient.shared
        await client.resetForTests()
        await client.start()
        let opened = await client.open(key: "fixture-key", url: "http://127.0.0.1:1/test", start: 0, windowID: nil)
        XCTAssertTrue(opened)
        await client.dropConnectionForTests()
        try await Task.sleep(for: .milliseconds(80))
        await client.forwardMPVState("frame=1 seeking=0", key: "fixture-key")
        let text = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertTrue(text.contains("mpv_state"))
    }

    func testRecoversAfterSocketIsDeleted() async throws {
        let path = socketPath!
        NvpDaemonClient.spawnOverride = {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            process.arguments = ["-lU", path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
        _ = await bounded { await NvpDaemonClient.shared.resetForTests() }
        _ = await bounded { await NvpDaemonClient.shared.start() }
        let first = await bounded { await NvpDaemonClient.shared.testProcessPID() } ?? nil
        XCTAssertNotNil(first)
        let connected = await bounded {
            await NvpDaemonClient.shared.ensureConnectedForTests()
        } ?? false
        XCTAssertTrue(connected, "the stub listener should accept the first connect")

        // Let the child pass the startup grace period, then unlink its socket
        // while the child itself is still alive.
        try await Task.sleep(nanoseconds: 2_200_000_000)
        try FileManager.default.removeItem(atPath: path)
        let stillRunning = await bounded {
            await NvpDaemonClient.shared.testProcessPID()
        } ?? nil
        XCTAssertNotNil(stillRunning, "the child is alive, only its socket vanished")
        _ = await bounded { await NvpDaemonClient.shared.dropConnectionForTests() }

        let recovered = await bounded {
            await NvpDaemonClient.shared.ensureConnectedForTests()
        } ?? false
        XCTAssertTrue(recovered, "three failed connects must respawn the child")
        let second = await bounded { await NvpDaemonClient.shared.testProcessPID() } ?? nil
        let firstPID = try XCTUnwrap(first)
        let secondPID = try XCTUnwrap(second)
        XCTAssertNotEqual(firstPID, secondPID, "the stale child must be replaced")
    }

    func testRestartWaitsForTheOldChildToUnlinkItsSocket() async throws {
        let path = socketPath!
        let script = directory.appendingPathComponent("slow-cleanup.sh")
        let body = """
        #!/bin/sh
        trap 'kill $child 2>/dev/null; wait $child 2>/dev/null; sleep 0.3; rm -f "\(path)"; exit 0' TERM INT
        /usr/bin/nc -lkU "\(path)" &
        child=$!
        wait $child
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let scriptURL = script
        NvpDaemonClient.spawnOverride = {
            let process = Process()
            process.executableURL = scriptURL
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
        _ = await bounded { await NvpDaemonClient.shared.resetForTests() }
        _ = await bounded { await NvpDaemonClient.shared.start() }
        let firstConnect = await bounded {
            await NvpDaemonClient.shared.ensureConnectedForTests()
        } ?? false
        XCTAssertTrue(firstConnect, "the fake child should accept the first connect")
        try await Task.sleep(nanoseconds: 2_200_000_000)
        try FileManager.default.removeItem(atPath: path)
        _ = await bounded { await NvpDaemonClient.shared.dropConnectionForTests() }
        let stillRunning = await bounded {
            await NvpDaemonClient.shared.testProcessPID()
        } ?? nil
        XCTAssertNotNil(stillRunning, "only the socket vanished; the child is alive")

        let recovered = await bounded {
            await NvpDaemonClient.shared.ensureConnectedForTests()
        } ?? false
        XCTAssertTrue(recovered, "the replacement must connect after the old child cleaned up")
        let restarts = await bounded {
            await NvpDaemonClient.shared.unreachableRestartCountForTests()
        } ?? nil
        XCTAssertEqual(restarts, 1, "the cleanup race must not cause a second restart")
    }
}
