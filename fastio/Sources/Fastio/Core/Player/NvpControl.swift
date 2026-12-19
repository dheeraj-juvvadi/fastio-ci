import Foundation
import Darwin

// MARK: - nvp control client
//
// nvp exposes a line-based Unix socket (`prefetch <t>`, `seek <t>`, `stats`).
// The app uses it for hover prefetch (A1), snapped far seeks (X2) and the
// future URL swap (M4). Every verb is capability-gated: a missing socket, a
// dead listener or an `err op` reply disables that verb for the session and
// the caller simply proceeds without it.

actor NvpControl {
    static let shared = NvpControl()

    private var socketPath: String?
    private var alive: Bool?
    private var unavailableOps: Set<String> = []
    private let queue = DispatchQueue(label: "com.fastio.nvp-control", qos: .utility)

    private init() {}

    func attach(socketPath: String) {
        self.socketPath = socketPath
        alive = nil
        unavailableOps.removeAll()
    }

    func detach(socketPath: String? = nil) {
        if let socketPath, self.socketPath != socketPath { return }
        self.socketPath = nil
        alive = nil
        unavailableOps.removeAll()
    }

    /// `prefetch <seconds>` — returns the byte offset nvp started at, or nil
    /// when the verb is unavailable.
    @discardableResult
    func prefetch(seconds: Double) async -> Int? {
        guard let reply = await call("prefetch", value: seconds, op: "prefetch") else { return nil }
        let parts = reply.split(separator: " ")
        guard parts.first == "prefetch", parts.count >= 2 else { return nil }
        return Int(parts[1])
    }

    /// `seek <seconds>` — nvp snaps to the cue it prefetched and returns the
    /// snapped media time plus start byte. nil means "do a normal seek".
    func snapSeek(seconds: Double) async -> (time: Double, start: Int)? {
        guard let reply = await call("seek", value: seconds, op: "seek") else { return nil }
        let parts = reply.split(separator: " ")
        guard parts.first == "seek", parts.count >= 3,
              let time = Double(parts[1]), let start = Int(parts[2]) else { return nil }
        return (time, start)
    }

    /// Future M4 op: replace the active URL under the same cache. No-op until
    /// nvp implements `url`; the reply `err op` disables it for the session.
    @discardableResult
    func swapURL(_ url: String) async -> Bool {
        guard !unavailableOps.contains("url") else { return false }
        guard let reply = await rawCall("url \(url)") else { return false }
        if reply == "err op" {
            unavailableOps.insert("url")
            return false
        }
        return reply.hasPrefix("url ")
    }

    /// Future X5/M5 op: prefetch another title's head into the cold tier.
    /// No-op until nvp implements `prefetch-url`.
    @discardableResult
    func prefetchURL(_ url: String, seconds: Double) async -> Bool {
        guard !unavailableOps.contains("prefetch-url") else { return false }
        guard let reply = await rawCall("prefetch-url \(seconds) \(url)") else { return false }
        if reply == "err op" {
            unavailableOps.insert("prefetch-url")
            return false
        }
        return reply.hasPrefix("prefetch-url ")
    }

    // MARK: Transport

    private func call(_ verb: String, value: Double, op: String) async -> String? {
        guard await isAlive(), !unavailableOps.contains(op) else { return nil }
        guard let reply = await rawCall("\(verb) \(value)") else { return nil }
        if reply == "err op" {
            unavailableOps.insert(op)
            return nil
        }
        return reply
    }

    private func isAlive() async -> Bool {
        if alive == true { return true }
        // The socket appears a moment after playback starts, so a failed probe
        // is not cached: the next prefetch/seek retries instead of disabling
        // control for the rest of the session.
        guard let reply = await rawCall("stats"), reply.hasPrefix("stats ") else {
            return false
        }
        alive = true
        return true
    }

    private func rawCall(_ line: String) async -> String? {
        guard let path = socketPath else { return nil }
        let queue = self.queue
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            queue.async {
                continuation.resume(returning: Self.roundTrip(path: path, line: line))
            }
        }
    }

    private nonisolated static func roundTrip(path: String, line: String) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: pathBytes)
        }

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        let out = Array((line + "\n").utf8)
        var sent = 0
        while sent < out.count {
            let written = out[sent...].withUnsafeBytes { buffer in
                Darwin.write(fd, buffer.baseAddress, buffer.count)
            }
            guard written > 0 else { return nil }
            sent += written
        }

        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while reply.count < 4096 {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            guard count > 0 else { break }
            reply.append(contentsOf: buffer[0..<count])
            if reply.contains(0x0A) { break }
        }
        return String(data: reply, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
