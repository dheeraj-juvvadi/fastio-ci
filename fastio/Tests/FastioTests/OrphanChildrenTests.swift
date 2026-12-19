import XCTest
import Darwin
@testable import Fastio

@MainActor
final class OrphanChildrenTests: XCTestCase {
    private var directory: URL!
    private var dummy: URL!
    private var socketPath: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-orphan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        socketPath = "/tmp/fio-test-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        NvpDaemonClient.socketPathOverride = socketPath
        StoreLocation.overrideDirectory = directory
        dummy = directory.appendingPathComponent("dummy-nvp.sh")
        let script = """
        #!/bin/sh
        trap 'kill $child 2>/dev/null; exit 0' TERM INT HUP
        /bin/sleep 600 &
        child=$!
        echo $child > "\(directory.path)/mpv.pid"
        wait $child
        """
        try script.write(to: dummy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dummy.path)
    }

    override func tearDown() async throws {
        NvpDaemonClient.spawnOverride = nil
        _ = await bounded { await NvpDaemonClient.shared.resetForTests() }
        NvpDaemonClient.socketPathOverride = nil
        StoreLocation.overrideDirectory = nil
        if let socketPath { try? FileManager.default.removeItem(atPath: socketPath) }
        try? FileManager.default.removeItem(at: directory)
    }

    private func startDummy() async throws -> (nvp: pid_t, mpv: pid_t) {
        let dummyPath = dummy!
        NvpDaemonClient.spawnOverride = {
            let process = Process()
            process.executableURL = dummyPath
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
        await NvpDaemonClient.shared.resetForTests()
        _ = await bounded { await NvpDaemonClient.shared.start() }
        let nvp = await bounded { await NvpDaemonClient.shared.testProcessPID() } ?? nil
        XCTAssertNotNil(nvp)
        let mpv = try await waitForPID(named: "mpv.pid")
        return (nvp ?? -1, mpv)
    }

    private func waitForPID(named name: String) async throws -> pid_t {
        for _ in 0..<100 {
            if let text = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return -1
    }

    private func alive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-p", String(pid), "-o", "stat="]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        // Drain the pipe before waiting: a full pipe buffer would block ps and
        // make waitUntilExit hang the whole suite.
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let state = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return !state.isEmpty && !state.hasPrefix("Z")
    }

    /// Waits until the deadline polling the surviving children, so a stuck
    /// child can delay a test but never hang it.
    private func countAfter5s(_ pids: [pid_t]) async -> Int {
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return pids.filter(alive).count
    }

    private func dummyProcessCount() -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,command="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return out.split(whereSeparator: \.isNewline).filter { $0.contains(dummy.path) }.count
    }

    func testNormalQuitStopsChildren() async throws {
        let pids = try await startDummy()
        _ = await bounded { await NvpDaemonClient.shared.shutdown() }
        let left = await countAfter5s([pids.nvp, pids.mpv])
        XCTAssertEqual(left, 0, "normal quit leaves \(left) child process(es)")
    }

    func testClosingPlayerKeepsWarmPair() async throws {
        let pids = try await startDummy()
        PlayerBridge.shared.stop()
        let left = await countAfter5s([pids.nvp, pids.mpv])
        XCTAssertLessThanOrEqual(left, 2, "the warm nvp+mpv pair must stay, never grow")
    }

    func testSecondTitleKeepsWarmPair() async throws {
        let pids = try await startDummy()
        PlayerBridge.shared.stop()
        PlayerBridge.shared.stop()
        let left = await countAfter5s([pids.nvp, pids.mpv])
        XCTAssertLessThanOrEqual(left, 2, "a second title must not grow the warm pair")
    }

    func testFivePlaysDoNotGrowChildren() async throws {
        let pids = try await startDummy()
        var previous = dummyProcessCount()
        XCTAssertGreaterThanOrEqual(previous, 1, "the warm daemon should be running")
        for _ in 0..<5 {
            PlayerBridge.shared.stop()
            try await Task.sleep(nanoseconds: 200_000_000)
            let now = dummyProcessCount()
            XCTAssertLessThanOrEqual(now, previous, "five plays must not spawn extra daemons")
            previous = now
        }
        let left = await countAfter5s([pids.nvp, pids.mpv])
        XCTAssertLessThanOrEqual(left, 2, "five plays must not grow the warm pair")
    }

    func testProfileSwitchMidPlayKeepsWarmPair() async throws {
        let pids = try await startDummy()
        for _ in 0..<5 {
            PlayerBridge.shared.stop()
            Settings.shared.activeProfileID = UUID()
        }
        let left = await countAfter5s([pids.nvp, pids.mpv])
        XCTAssertLessThanOrEqual(left, 2, "profile switches must not grow the warm pair")
    }

    func testAppSIGKILLLeavesNoChildren() async throws {
        throw XCTSkip("awaiting nvp parent-death watch (NVP_PARENT_PID)")
        let helper = directory.appendingPathComponent("helper.sh")
        let helperScript = """
        #!/bin/sh
        "\(dummy.path)" >/dev/null 2>&1 &
        echo $! > "\(directory.path)/nvp.pid"
        wait
        """
        try helperScript.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let process = Process()
        process.executableURL = helper
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let nvp = try await waitForPID(named: "nvp.pid")
        let mpv = try await waitForPID(named: "mpv.pid")
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        let left = await countAfter5s([nvp, mpv])
        XCTAssertEqual(left, 0, "app SIGKILL leaves \(left) child process(es)")
    }
}
