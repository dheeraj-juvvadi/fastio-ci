import Darwin
import Foundation
import XCTest
@testable import Fastio

/// Exercise both ends of the newline-delimited protocol using a private
/// socket. No running player or installed daemon is needed.
final class MpvIPCWireTests: XCTestCase {
    private enum Failure: Error { case socket, timeout, closed }

    private func withConnection(observePlayback: Bool, onReady: @escaping (MpvIPC) -> Void,
                                check: (MpvIPC, Int32) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("m-\(UUID().uuidString.prefix(8))")
        let path = directory.appendingPathComponent("m").path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        try XCTSkipIf(path.utf8.count >= capacity, "Temporary path exceeds the local socket limit")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            bytes.copyBytes(from: path.utf8CString.map { UInt8(bitPattern: $0) })
        }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure.socket }
        defer { Darwin.close(listener) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 1) == 0 else { throw Failure.socket }
        let ipc = MpvIPC(path: path)
        ipc.onReady = { [weak ipc] in
            if let ipc { onReady(ipc) }
        }
        ipc.start(deadline: Date().addingTimeInterval(3), observePlayback: observePlayback)
        defer { ipc.close() }
        try readable(listener)
        let peer = accept(listener, nil, nil)
        guard peer >= 0 else { throw Failure.socket }
        defer { Darwin.close(peer) }
        var one: Int32 = 1
        guard setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw Failure.socket
        }
        try check(ipc, peer)
    }

    private func readable(_ socket: Int32) throws {
        var item = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        guard Darwin.poll(&item, 1, 3_000) > 0 else { throw Failure.timeout }
    }

    private func commands(_ peer: Int32, count: Int) throws -> [[Any]] {
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 256)
        while data.filter({ $0 == 10 }).count < count {
            try readable(peer)
            let length = Darwin.read(peer, &bytes, bytes.count)
            guard length > 0 else { throw Failure.closed }
            data.append(contentsOf: bytes.prefix(length))
        }
        return try data.split(separator: 10).map { line in
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
            return try XCTUnwrap(object["command"] as? [Any])
        }
    }

    func testPlaybackRegistersAllPropertiesAndSendsScriptsAsSingleJSONObjects() throws {
        let body = "S2 · E4\nA \"title\" with a backslash \\ and a newline\n"
        try withConnection(observePlayback: true, onReady: { ipc in
            ipc.scriptMessage("fastio-meta", body)
            ipc.quit()
        }) { _, peer in
            let expected = ["playback-time", "duration", "pause", "paused-for-cache", "user-data/fastio-next",
                            "user-data/fastio-osc-visible", "user-data/fastio-source", "speed", "eof-reached",
                            "demuxer-cache-duration", "seeking", "aid", "sid", "chapter-list"]
            let requests = try commands(peer, count: expected.count + 2)
            XCTAssertEqual(requests.count, expected.count + 2)
            for (offset, property) in expected.enumerated() {
                let values = requests[offset]
                guard values.count == 3 else { return XCTFail("Malformed subscription") }
                XCTAssertEqual(values[0] as? String, "observe_property")
                XCTAssertEqual(values[1] as? Int, offset + 1)
                XCTAssertEqual(values[2] as? String, property)
            }
            XCTAssertEqual(requests[expected.count] as? [String], ["script-message", "fastio-meta", body])
            XCTAssertEqual(requests[expected.count + 1] as? [String], ["quit"])
        }
    }

    func testAuxiliaryClientOnlyRegistersItsOwnPropertyAndReceivesSplitUpdates() throws {
        let update = expectation(description: "Track update")
        let end = expectation(description: "End event")
        try withConnection(observePlayback: false, onReady: { ipc in
            ipc.onEvent = { name, value in
                if name == "sid" {
                    XCTAssertEqual(value as? Int, 7)
                    update.fulfill()
                } else if name == "end-file" {
                    XCTAssertEqual(value as? String, "eof")
                    end.fulfill()
                }
            }
            ipc.command(["observe_property", 8102, "sid"])
        }) { ipc, peer in
            let subscription = try XCTUnwrap(try commands(peer, count: 1).first)
            guard subscription.count == 3 else { return XCTFail("Malformed track subscription") }
            XCTAssertEqual(subscription[0] as? String, "observe_property")
            XCTAssertEqual(subscription[1] as? Int, 8102)
            XCTAssertEqual(subscription[2] as? String, "sid")
            for part in ["{\"event\":\"property-ch", "ange\",\"name\":\"sid\",\"data\":7}\n{\"event\":\"end-file\",\"reason\":\"eof\"}\n"] {
                let bytes = Array(part.utf8)
                let sent = bytes.withUnsafeBytes { Darwin.write(peer, $0.baseAddress!, $0.count) }
                XCTAssertEqual(sent, bytes.count)
            }
            wait(for: [update, end], timeout: 3, enforceOrder: true)
            ipc.close()
            ipc.close()
            ipc.scriptMessage("fastio-meta", "late")
            try readable(peer)
            var byte: UInt8 = 0
            XCTAssertEqual(Darwin.read(peer, &byte, 1), 0)
        }
    }
}
