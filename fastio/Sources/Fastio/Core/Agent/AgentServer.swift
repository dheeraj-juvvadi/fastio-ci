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
    private var owner: (dev_t, ino_t)?
    private var accepting = false

    init(url: URL, handler: @escaping Handler) {
        self.url = url
        self.handler = handler
    }

    enum StartError: Error { case pathTooLong, inUse, system(Int32) }

    func start() throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard source == nil else { throw StartError.inUse }
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard folder >= 0 else { throw StartError.system(errno) }
        defer { close(folder) }
        var directoryInfo = stat()
        guard fstat(folder, &directoryInfo) == 0, directoryInfo.st_uid == geteuid(),
              fchmod(folder, 0o700) == 0 else { throw StartError.system(EACCES) }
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
        var old = stat()
        if lstat(url.path, &old) == 0 {
            let fileType = old.st_mode & S_IFMT
            guard old.st_uid == geteuid(), old.st_nlink == 1,
                  fileType == S_IFSOCK || (fileType == S_IFREG && old.st_size == 0)
            else { throw StartError.inUse }
            if fileType == S_IFSOCK {
                let probe = socket(AF_UNIX, SOCK_STREAM, 0)
                guard probe >= 0 else { throw StartError.system(errno) }
                defer { close(probe) }
                guard fcntl(probe, F_SETFL, O_NONBLOCK) == 0,
                      withAddress({ connect(probe, $0, $1) }) < 0, errno == ECONNREFUSED
                else { throw StartError.inUse }
            }
            guard Self.matches(url, old.st_dev, old.st_ino), unlink(url.path) == 0 else { throw StartError.inUse }
        } else if errno != ENOENT { throw StartError.system(errno) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.system(errno) }
        // Bind inside the private directory. A process-wide umask would
        // race unrelated application file writes.
        let bound = withAddress { bind(fd, $0, $1) }
        var socketInfo = stat()
        guard bound == 0, lstat(url.path, &socketInfo) == 0, socketInfo.st_uid == geteuid(),
              socketInfo.st_mode & S_IFMT == S_IFSOCK else {
            let code = errno
            close(fd)
            throw StartError.system(code)
        }
        guard fchmodat(folder, url.lastPathComponent, 0o600, AT_SYMLINK_NOFOLLOW) == 0,
              Self.matches(url, socketInfo.st_dev, socketInfo.st_ino),
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0, listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            if Self.matches(url, socketInfo.st_dev, socketInfo.st_ino) { unlink(url.path) }
            throw StartError.system(code)
        }
        owner = (socketInfo.st_dev, socketInfo.st_ino)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept(fd) }
        source.setCancelHandler { close(fd) }
        self.source = source
        lock.withLock { accepting = true }
        source.resume()
    }

    private static func matches(_ url: URL, _ device: dev_t, _ inode: ino_t) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_dev == device && info.st_ino == inode
    }

    func stop() {
        guard let source else { return }
        self.source = nil
        source.cancel()
        if let owner, Self.matches(url, owner.0, owner.1) { unlink(url.path) }
        owner = nil
        // Hold the registration lock through shutdown so a closed descriptor
        // cannot be reused by an unrelated media connection in between.
        lock.withLock {
            accepting = false
            for fd in clients { shutdown(fd, SHUT_RDWR) }
        }
    }

    private func accept(_ listener: Int32) {
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { return }
        var uid = uid_t(0), gid = gid_t(0)
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { close(fd); return }
        guard slots.wait(timeout: .now()) == .success else { close(fd); return }
        guard fcntl(fd, F_SETFL, 0) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            close(fd); slots.signal(); return
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let registered = lock.withLock { accepting && clients.insert(fd).inserted }
        guard registered else { close(fd); slots.signal(); return }
        DispatchQueue.global(qos: .utility).async { [self] in
            serve(fd)
            lock.lock(); clients.remove(fd); lock.unlock()
            close(fd)
            slots.signal()
        }
    }

    private func serve(_ fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        var remaining = 128
        while true {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return }
            buffer.append(contentsOf: chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard !line.isEmpty else { continue }
                guard line.count <= AgentProtocol.maximumRequestBytes else {
                    _ = send(AgentReply.failure(id: "", AgentError(code: .badRequest, message: "The request is too large.")), to: fd)
                    return
                }
                guard send(reply(line), to: fd) else { return }
                remaining -= 1
                if remaining == 0 { return }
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
