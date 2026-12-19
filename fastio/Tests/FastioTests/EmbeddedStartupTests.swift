import Darwin
import Foundation
import XCTest
@testable import Fastio

/// No libmpv handles, GL contexts, media, user stores or app sockets.
final class EmbeddedStartupTests: XCTestCase {
    func testRetirementDuringStartupIsFinal() {
        let player = EmbeddedPlaybackLifetime()
        XCTAssertTrue(player.reserveStart())
        XCTAssertTrue(player.isStarting)
        XCTAssertFalse(player.isRunning)
        XCTAssertFalse(player.reserveStart())
        XCTAssertTrue(player.retire())
        XCTAssertFalse(player.start())
        XCTAssertFalse(player.reserveStart())
        XCTAssertFalse(player.isRunning)
        XCTAssertFalse(player.retire())

        let replacement = EmbeddedPlaybackLifetime()
        XCTAssertTrue(replacement.reserveStart())
        XCTAssertTrue(replacement.start())
        XCTAssertFalse(replacement.isStarting)
        XCTAssertTrue(replacement.isRunning)
        XCTAssertFalse(replacement.start())
        XCTAssertTrue(replacement.retire())
    }

    func testReadyChecksCompleteDuringPreparationWithoutPublishingAContextEarly() async {
        let gate = RenderContextGate<Int>()
        gate.create = { [weak gate] _ in
            guard let gate else { return nil }
            let observed = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                if gate.acceptsDraws && !gate.isReady { observed.signal() }
            }
            // The reader must finish before create can return. A lock
            // regression fails the test instead of hanging the test runner.
            guard observed.wait(timeout: .now() + 3) == .success else { return nil }
            return OpaquePointer(bitPattern: 1)
        }
        gate.attach()
        let ready = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: gate.prepare(cgl: 123))
            }
        }
        XCTAssertTrue(ready)
        XCTAssertTrue(gate.isReady)
        gate.stop()
        XCTAssertFalse(gate.isReady)
        XCTAssertFalse(gate.acceptsDraws)
        gate.attach()
        XCTAssertFalse(gate.prepare(cgl: 123))
    }

    @MainActor
    func testAClaimCannotReplaceALivePlayerOrUnlinkItsSuccessor() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("media").path
        let first = EmbeddedIPCStartup(), next = EmbeddedIPCStartup()
        defer {
            first.didTerminate()
            first.relinquish()
            next.didTerminate()
            next.relinquish()
        }
        let original = await first.run {
            !Thread.isMainThread && first.prepare(path) ? .started : .failed
        }
        XCTAssertEqual(original, .started)
        let fd = try bindSocket(at: path)
        defer { Darwin.close(fd) }
        XCTAssertTrue(first.capture())
        let originalID = try XCTUnwrap(IPCSocketIdentity.current(at: path))
        let collision = await next.run { next.prepare(path) ? .started : .failed }
        XCTAssertEqual(collision, .failed)
        XCTAssertEqual(IPCSocketIdentity.current(at: path), originalID)

        first.didTerminate()
        first.relinquish()
        let replacement = await next.run { next.prepare(path) ? .started : .failed }
        XCTAssertEqual(replacement, .started)
        let secondFD = try bindSocket(at: path)
        defer { Darwin.close(secondFD) }
        let currentID = try XCTUnwrap(IPCSocketIdentity.current(at: path))
        XCTAssertNotEqual(currentID, originalID)
        XCTAssertTrue(next.capture())
        // The outgoing pump and duplicate close race no longer own a path.
        XCTAssertTrue(first.capture())
        first.relinquish()
        _ = await next.run { .started }
        XCTAssertEqual(IPCSocketIdentity.current(at: path), currentID)
        next.didTerminate()
        next.relinquish()
        _ = await next.run { .started }
        XCTAssertNil(IPCSocketIdentity.current(at: path))
    }

    func testUnboundRetirementAndNonSocketPath() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("media").path
        let first = EmbeddedIPCStartup(), next = EmbeddedIPCStartup()
        defer { next.didTerminate(); next.relinquish() }
        let started = await first.run { first.prepare(path) ? .started : .failed }
        XCTAssertEqual(started, .started)
        XCTAssertFalse(first.capture())
        first.relinquish()
        first.didTerminate()
        let file = Data([0x46])
        try file.write(to: URL(fileURLWithPath: path))
        let refusal = await next.run { next.prepare(path) ? .started : .failed }
        XCTAssertEqual(refusal, .failed)
        XCTAssertEqual(FileManager.default.contents(atPath: path), file)
        try FileManager.default.removeItem(atPath: path)
        let recovered = await next.run { next.prepare(path) ? .started : .failed }
        XCTAssertEqual(recovered, .started)
    }

    func testListenerCreatedDuringCancelledStartupDoesNotLeaveAStaleSocket() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("media").path
        let outgoing = EmbeddedIPCStartup()
        let started = await outgoing.run { outgoing.prepare(path) ? .started : .failed }
        XCTAssertEqual(started, .started)
        XCTAssertFalse(outgoing.capture())
        outgoing.relinquish()
        defer { outgoing.didTerminate() }
        let fd = try bindSocket(at: path)
        defer { Darwin.close(fd) }
        outgoing.didTerminate()
        // A barrier on the same startup queue, without touching the path.
        _ = await outgoing.run { .started }
        XCTAssertNil(IPCSocketIdentity.current(at: path))
    }

    private func temporaryDirectory() throws -> URL {
        // AF_UNIX paths are short on macOS. Use a fresh private directory.
        let folder = URL(fileURLWithPath: "/tmp").appendingPathComponent("fastio-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    private func bindSocket(at path: String) throws -> Int32 {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(descriptor)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(descriptor)
            throw POSIXError(.EADDRINUSE)
        }
        return descriptor
    }
}
