import Darwin
import Foundation

/// Blocking I/O runs on the presence worker's private serial queue.
final class DiscordIPC {
    enum Failure: Error { case disconnected, rejected, invalidPacket }
    private let fd: Int32
    private static let frameLimit = 64 * 1024

    private init(_ fd: Int32) { self.fd = fd }
    deinit { Darwin.close(fd) }

    static var candidates: [String] {
        let paths = [ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"], NSTemporaryDirectory(), "/tmp"].compactMap { $0 }
        return paths.flatMap { dir in (0...9).map { URL(fileURLWithPath: dir).appendingPathComponent("discord-ipc-\($0)").path } }
    }

    static func open(paths: [String], clientID: String) throws -> DiscordIPC {
        for path in paths {
            var details = stat()
            guard lstat(path, &details) == 0, details.st_mode & S_IFMT == S_IFSOCK, details.st_uid == geteuid() else { continue }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { continue }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            let ipc = DiscordIPC(fd)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var timeout = timeval(tv_sec: 1, tv_usec: 0), one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            var uid = uid_t(0), gid = gid_t(0)
            guard result == 0, getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { continue }
            do {
                try ipc.write(opcode: 0, body: ["v": 1, "client_id": clientID])
                let response = try ipc.nextMessage()
                guard response["evt"] as? String == "READY" else { throw Failure.rejected }
                return ipc
            } catch Failure.rejected { throw Failure.rejected }
            catch { continue }
        }
        throw Failure.disconnected
    }

    func publish(_ activity: DiscordWatchActivity?) throws {
        let nonce = UUID().uuidString
        let args: [String: Any] = ["pid": getpid(), "activity": activity?.json as Any? ?? NSNull()]
        try write(opcode: 1, body: ["cmd": "SET_ACTIVITY", "args": args, "nonce": nonce])
        for _ in 0..<8 {
            let reply = try nextMessage()
            guard reply["nonce"] as? String == nonce else { continue }
            guard reply["evt"] as? String != "ERROR", reply["cmd"] as? String == "SET_ACTIVITY" else { throw Failure.rejected }
            return
        }
        throw Failure.invalidPacket
    }

    /// Service a pending ping or detect a dead peer even during a long,
    /// uninterrupted film with no new title or pause events to send.
    func maintain() throws {
        var marker: UInt8 = 0
        let available = recv(fd, &marker, 1, MSG_PEEK | MSG_DONTWAIT)
        if available < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return }
        guard available > 0 else { throw Failure.disconnected }
        let (op, data) = try readFrame()
        if op == 3 { try writeFrame(4, data) }
        else if op == 2 { throw Failure.disconnected }
    }

    private func nextMessage() throws -> [String: Any] {
        for _ in 0..<8 {
            let (op, data) = try readFrame()
            if op == 3 { try writeFrame(4, data); continue }
            guard op == 1, let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidPacket }
            return body
        }
        throw Failure.invalidPacket
    }

    private func write(opcode: UInt32, body: [String: Any]) throws {
        try writeFrame(opcode, JSONSerialization.data(withJSONObject: body))
    }

    private func writeFrame(_ opcode: UInt32, _ payload: Data) throws {
        guard payload.count <= Self.frameLimit else { throw Failure.invalidPacket }
        var frame = Data()
        withUnsafeBytes(of: opcode.littleEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        try frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure.disconnected }
                offset += n
            }
        }
    }

    private func readFrame() throws -> (UInt32, Data) {
        let header = try readBytes(8)
        let (op, length) = header.withUnsafeBytes {
            (UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)),
             UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
        }
        guard length <= Self.frameLimit else { throw Failure.invalidPacket }
        return (op, try readBytes(Int(length)))
    }

    private func readBytes(_ count: Int) throws -> Data {
        var value = Data(count: count)
        try value.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                let n = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure.disconnected }
                offset += n
            }
        }
        return value
    }
}
