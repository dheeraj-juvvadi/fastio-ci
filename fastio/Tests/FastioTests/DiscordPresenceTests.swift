import Darwin
import Foundation
import XCTest
@testable import Fastio

final class DiscordPresenceTests: XCTestCase {
    private func sample(_ title: String = "A title", paused: Bool = false) -> PlaybackTelemetry {
        PlaybackTelemetry(sessionID: UUID(), itemID: "sensitive-id", mediaType: "series", title: title,
            poster: "https://private.invalid/art?token=hidden", season: 2, episode: 8,
            position: 893, duration: 4000, paused: paused, buffering: false)
    }

    func testConsentPayloadContainsOnlyTitleEpisodeAndState() throws {
        let activity = try XCTUnwrap(DiscordWatchActivity(sample(paused: true)))
        XCTAssertEqual(activity.state, "S2 E8 · Paused")
        XCTAssertEqual(activity.details, "A title")
        XCTAssertEqual(Set(activity.json.keys), ["details", "state", "type"])
        XCTAssertNil(DiscordWatchActivity(nil))
        XCTAssertNil(DiscordWatchActivity(sample("https://private.invalid/source?token=key")))
        XCTAssertNil(DiscordWatchActivity(sample("/Users/test/Downloads/film.mkv")))
        let unicode = try XCTUnwrap(DiscordWatchActivity(sample(String(repeating: "🍿", count: 100))))
        XCTAssertLessThanOrEqual(unicode.details.utf16.count, 128)
    }

    @MainActor
    func testApplicationIDIsPublicNumericIdentifier() {
        XCTAssertTrue(DiscordPresence.validClientID("123456789012345678"))
        XCTAssertFalse(DiscordPresence.validClientID("0"))
        XCTAssertFalse(DiscordPresence.validClientID("0123456789012345678"))
        XCTAssertFalse(DiscordPresence.validClientID("99999999999999999999"))
        XCTAssertFalse(DiscordPresence.validClientID("client-secret-or-token"))
    }

    func testLocalHandshakePingRepublishAndClear() async throws {
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("fp-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("socket").path
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(server, 0)
        defer { Darwin.close(server) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) { addr in
            addr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(server, 2), 0)
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(server, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let secondPublication = expectation(description: "republished after reconnect")
        let cleared = expectation(description: "activity cleared after revoke")
        let clientID = "123456789012345678"
        let target = PresenceTarget(clientID: clientID, activity: try XCTUnwrap(DiscordWatchActivity(sample())))
        let worker = DiscordPresenceWorker(paths: [path], interval: 0.08) { _ in }
        DispatchQueue.global().async {
            do {
                for attempt in 1...2 {
                    let fd = accept(server, nil, nil)
                    guard fd >= 0 else { throw FixtureError.io }
                    let peer = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                    defer { try? peer.close() }
                    var limit = timeval(tv_sec: 3, tv_usec: 0), one: Int32 = 1
                    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
                    let hello = try Self.readFrame(peer)
                    XCTAssertEqual(hello.0, 0)
                    XCTAssertEqual(hello.1["client_id"] as? String, clientID)
                    try Self.writeFrame(peer, opcode: 3, data: ["probe": "ping"])
                    let pong = try Self.readFrame(peer)
                    XCTAssertEqual(pong.0, 4)
                    XCTAssertEqual(pong.1["probe"] as? String, "ping")
                    try Self.writeFrame(peer, opcode: 1, data: ["evt":"READY"])
                    let publish = try Self.readFrame(peer).1
                    XCTAssertEqual(publish["cmd"] as? String, "SET_ACTIVITY")
                    let args = try XCTUnwrap(publish["args"] as? [String: Any])
                    let activity = try XCTUnwrap(args["activity"] as? [String: Any])
                    XCTAssertEqual(Set(activity.keys), ["type","details","state"])
                    XCTAssertEqual(activity["state"] as? String, "S2 E8 · Playing")
                    try Self.writeFrame(peer, opcode: 1, data: ["cmd":"SET_ACTIVITY", "nonce":try XCTUnwrap(publish["nonce"])])
                    if attempt == 2 {
                        secondPublication.fulfill()
                        let clear = try Self.readFrame(peer).1
                        XCTAssertTrue((clear["args"] as? [String: Any])?["activity"] is NSNull)
                        try Self.writeFrame(peer, opcode: 1, data: ["cmd":"SET_ACTIVITY", "nonce":try XCTUnwrap(clear["nonce"])])
                        cleared.fulfill()
                    }
                }
            } catch { XCTFail("Local IPC fixture failed: \(error)") }
        }
        worker.update(target)
        await fulfillment(of: [secondPublication], timeout: 5)
        worker.update(target) // duplicate must not cause a third publication
        worker.update(nil)
        await fulfillment(of: [cleared], timeout: 4)
    }

    private enum FixtureError: Error { case io }

    private static func readFrame(_ file: FileHandle) throws -> (UInt32, [String: Any]) {
        func read(_ n: Int) throws -> Data {
            var result = Data()
            while result.count < n {
                guard let next = try file.read(upToCount: n - result.count), !next.isEmpty else { throw FixtureError.io }
                result.append(next)
            }
            return result
        }
        let head = try read(8)
        let (op, n) = head.withUnsafeBytes {
            (UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)),
             UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
        }
        guard n < 65536 else { throw FixtureError.io }
        let payload = try read(Int(n))
        return (op, try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any]))
    }

    private static func writeFrame(_ file: FileHandle, opcode: UInt32, data: [String: Any]) throws {
        let payload = try JSONSerialization.data(withJSONObject: data)
        var header = Data()
        withUnsafeBytes(of: opcode.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { header.append(contentsOf: $0) }
        try file.write(contentsOf: header)
        try file.write(contentsOf: payload)
    }
}
