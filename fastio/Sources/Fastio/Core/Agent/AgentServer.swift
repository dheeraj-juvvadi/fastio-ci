import Foundation
import Darwin

// MARK: - Socket
//
// Owned by the app, reachable only by the same macOS user: the folder is 0700,
// the socket 0600, and every connection's peer uid is checked as well. It is
// never created while access is off for the active profile.

final class AgentServer: @unchecked Sendable {
    typealias Handler = @Sendable (Data) async -> Data

    private let url: URL
    private let handler: Handler
    private let queue = DispatchQueue(label: "fastio.agent.accept")
    private let slots = DispatchSemaphore(value: 8)
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var source: DispatchSourceRead?
    private var clients = Set<Int32>()

    init(url: URL, handler: @escaping Handler) {
        self.url = url
        self.handler = handler
    }

    enum StartError: Error { case pathTooLong, inUse, system(Int32) }

    func start() throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // An existing folder keeps its old mode unless it is set again.
        guard chmod(directory.path, 0o700) == 0 else { throw StartError.system(errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard url.path.utf8.count < capacity else { throw StartError.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: url.path.utf8)
        }
        func withAddress(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
        }
        // A live listener means another Fastio owns the interface; a dead file is
        // left over from a crash.
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        let live = probe >= 0 && withAddress { connect(probe, $0, $1) } == 0
        if probe >= 0 { close(probe) }
        guard !live else { throw StartError.inUse }
        unlink(url.path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.system(errno) }
        let previous = umask(0o177)
        let bound = withAddress { bind(fd, $0, $1) }
        umask(previous)
        guard bound == 0, chmod(url.path, 0o600) == 0, listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw StartError.system(code)
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept() }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
    }

    func stop() {
        guard let source else { return }
        self.source = nil
        source.cancel()
        unlink(url.path)
        lock.lock()
        let open = clients
        lock.unlock()
        // Wakes blocked reads; each connection closes its own descriptor.
        for fd in open { shutdown(fd, SHUT_RDWR) }
    }

    private func accept() {
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { return }
        var uid = uid_t(0), gid = gid_t(0)
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { close(fd); return }
        guard slots.wait(timeout: .now()) == .success else { close(fd); return }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        lock.lock(); clients.insert(fd); lock.unlock()
        Thread.detachNewThread { [self] in
            serve(fd)
            lock.lock(); clients.remove(fd); lock.unlock()
            close(fd)
            slots.signal()
        }
    }

    private func serve(_ fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return }
            buffer.append(contentsOf: chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard !line.isEmpty else { continue }
                guard send(reply(line), to: fd) else { return }
            }
            guard buffer.count <= AgentProtocol.maximumRequestBytes else {
                _ = send(AgentReply.failure(id: "", AgentError(code: .badRequest, message: "The request is too large.")), to: fd)
                return
            }
        }
    }

    private func reply(_ line: Data) -> Data {
        let done = DispatchSemaphore(value: 0)
        let box = ReplyBox()
        Task { [handler] in
            box.data = await handler(line)
            done.signal()
        }
        done.wait()
        return box.data
    }

    private func send(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    private final class ReplyBox: @unchecked Sendable { var data = Data() }
}
