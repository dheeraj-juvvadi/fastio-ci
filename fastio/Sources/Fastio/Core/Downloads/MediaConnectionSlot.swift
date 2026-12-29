import Darwin
import Foundation

/// Same four lock files as nvp. The files contain no URLs. Closing a descriptor
/// releases its slot even if Fastio or the helper crashes.
final class MediaConnectionSlot: @unchecked Sendable {
    static let capacity = 4
    let number: Int
    private let fd: Int32
    let directory: URL
    private init(fd: Int32, number: Int, directory: URL) {
        self.fd = fd; self.number = number; self.directory = directory
    }
    deinit { Darwin.close(fd) }

    // The origin can still be unwinding a cancelled request after URLSession
    // has torn it down locally. In a paced-origin trace, 50 ms still left
    // 13 ms of overlap. Leave extra margin for origin scheduling.
    func retireAfterInterruption() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(90)) { [self] in
            withExtendedLifetime(self) {}
        }
    }

    static var sharedDirectory: URL { StoreLocation.directory.appendingPathComponent("media-transfer-slots", isDirectory: true) }

    static func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// The shared lock marks this lease as a resumable download. nvp writes
    /// to this vnode to wake only the selected transfer, across processes.
    func watchForPreemption(_ handler: @escaping @Sendable () -> Void) -> DispatchSourceFileSystemObject? {
        let path = directory.appendingPathComponent("preempt-\(number)").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write,
                                                                queue: .global(qos: .utility))
        source.setEventHandler(handler: handler)
        source.setCancelHandler { [self] in
            Darwin.close(fd)
            // Remove the resumable marker before the slot can be reused.
            withExtendedLifetime(self) {}
        }
        source.setRegistrationHandler {
            // A requester can probe only after the vnode is being watched.
            // A transient probe lock is released without doing I/O.
            _ = flock(fd, LOCK_SH)
        }
        source.activate()
        return source
    }

    static func acquire(in directory: URL, for url: URL? = nil) async throws -> MediaConnectionSlot {
        try await acquire(in: directory, for: url, download: false, cancelled: { false })
    }

    static func acquireForDownload(in directory: URL, for url: URL,
                                   cancelled: @Sendable () -> Bool = { false }) async throws -> MediaConnectionSlot {
        try await acquire(in: directory, for: url, download: true, cancelled: cancelled)
    }

    private static func acquire(in directory: URL, for url: URL?, download: Bool,
                                cancelled: @Sendable () -> Bool) async throws -> MediaConnectionSlot {
        try Task.checkCancellation()
        if cancelled() { throw CancellationError() }
        try createDirectory(directory)
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if cancelled() { throw CancellationError() }
            let hostDelay = url.flatMap(MediaCooldown.hostKey).map { MediaCooldown.remaining(in: directory, key: $0) } ?? 0
            let queueDelay = download ? MediaCooldown.remaining(in: directory, key: "download-queue") : 0
            if max(hostDelay, queueDelay) > 0 {
                var error = DownloadError.http(429)
                error.retryAfter = max(hostDelay, queueDelay)
                throw error
            }
            if let slot = try tryAcquire(in: directory) {
                try Task.checkCancellation()
                if cancelled() { throw CancellationError() }
                return slot
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw DownloadError.message("Other media transfers are busy. Resume this download when a connection is free.")
    }

    private static func tryAcquire(in directory: URL) throws -> MediaConnectionSlot? {
        let waiter = open(directory.appendingPathComponent("playback-waiting").path,
                          O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard waiter >= 0 else { throw DownloadError.message("Could not open the shared transfer budget.") }
        defer { Darwin.close(waiter) }
        guard try lock(waiter, mode: LOCK_SH) else { return nil }
        for number in (0..<capacity).reversed() {
            let fd = open(directory.appendingPathComponent("slot-\(number)").path,
                          O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw DownloadError.message("Could not open the shared transfer budget.") }
            do {
                if try lock(fd, mode: LOCK_EX) {
                    return MediaConnectionSlot(fd: fd, number: number, directory: directory)
                }
            } catch {
                Darwin.close(fd)
                throw error
            }
            Darwin.close(fd)
        }
        return nil
    }

    private static func lock(_ fd: Int32, mode: Int32) throws -> Bool {
        if flock(fd, mode | LOCK_NB) == 0 { return true }
        if errno == EWOULDBLOCK || errno == EINTR { return false }
        throw DownloadError.message("Could not coordinate media transfers.")
    }
}

/// Host cooldowns apply to playback and downloads; the download queue also
/// defers other queued files so a season pack never runs through a 429.
enum MediaCooldown {
    static func hostKey(_ url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let hash = host.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return "retry-" + String(hash, radix: 16)
    }
    static func remaining(in directory: URL, key: String) -> Double {
        let fd = open(directory.appendingPathComponent(key).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return 0 }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_SH) == 0 else { return 0 }
        return max(0, timestamp(fd) - Date().timeIntervalSince1970)
    }
    static func record(in directory: URL, key: String, seconds: Double) {
        guard seconds > 0, seconds.isFinite, (try? MediaConnectionSlot.createDirectory(directory)) != nil else { return }
        let fd = open(directory.appendingPathComponent(key).path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return }
        let expiry = min(Date.distantFuture.timeIntervalSince1970, Date().timeIntervalSince1970 + seconds).rounded(.up)
        guard expiry > timestamp(fd) else { return }
        let value = Array(String(Int64(expiry)).utf8)
        _ = value.withUnsafeBytes { bytes in pwrite(fd, bytes.baseAddress, bytes.count, 0) }
        _ = ftruncate(fd, off_t(value.count))
    }
    private static func timestamp(_ fd: Int32) -> Double {
        var bytes = [UInt8](repeating: 0, count: 24)
        let n = pread(fd, &bytes, bytes.count, 0)
        return n > 0 ? Double(String(decoding: bytes.prefix(n), as: UTF8.self)) ?? 0 : 0
    }
}
