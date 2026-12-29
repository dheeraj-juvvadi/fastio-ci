import Foundation
import OSLog
import os

/// Use monotonic time so clock corrections cannot suppress progress.
/// A terminal sample is always eligible, including a sub-second transfer.
struct DownloadProgressGate: Sendable {
    private var last: (time: TimeInterval, received: Int64, total: Int64?)?

    mutating func admit(received: Int64, total: Int64?, final: Bool = false,
                        at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard now.isFinite, received >= 0 else { return false }
        if let last {
            guard received != last.received || total != last.total else { return false }
            guard final || received == total || now - last.time >= 1 else { return false }
        }
        last = (now, received, total)
        return true
    }
}

struct DownloadByteRange: Sendable {
    let lower: Int64
    let upper: Int64
    let total: Int64
    let etag: String
    var length: Int64 { upper - lower + 1 }
}

enum RangeTransferError: Error { case unsupported, yielded }

/// Writes one HTTP response to its own file. Bounded segments validate their
/// exact byte interval and strong representation validator before any write.
final class DownloadStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let log = Logger(subsystem: "com.fastio", category: "DownloadStream")
    private let url: URL
    private let fileURL: URL
    private let startOffset: Int64
    private let range: DownloadByteRange?
    private let slotDirectory: URL?
    private var lease: MediaConnectionSlot?
    private var preemption: DispatchSourceFileSystemObject?
    private lazy var closeDeadline = DownloadCloseDeadline(queue: queue)
    private var terminal: Result<Int64?, Error>?
    private var resumeTag: String?
    private var validatorURL: URL { fileURL.appendingPathExtension("etag") }
    private let requestHeaders: [String: String]
    private let onProgress: @MainActor (Int64, Int64?) -> Void
    private let configuration: URLSessionConfiguration
    private let queue = OperationQueue()
    private var session: URLSession?
    private var handle: FileHandle?
    private var received: Int64
    private var expectedTotal: Int64?
    private var continuation: CheckedContinuation<Int64?, Error>?
    private var finished = false
    private let lifecycle = OSAllocatedUnfairLock(initialState: (started: false, cancelled: false))
    private var cancelled: Bool { lifecycle.withLock { $0.cancelled } }
    private var responseLimit: Int64?

    init(url: URL, fileURL: URL, startOffset: Int64,
         requestHeaders: [String: String] = [:], range: DownloadByteRange? = nil, slotDirectory: URL? = nil,
         configuration: URLSessionConfiguration = .default,
         onProgress: @escaping @MainActor (Int64, Int64?) -> Void) {
        self.url = url
        self.fileURL = fileURL
        self.startOffset = startOffset
        self.requestHeaders = requestHeaders
        self.range = range
        self.slotDirectory = slotDirectory
        self.received = startOffset
        self.configuration = configuration
        self.onProgress = onProgress
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
    }

    @discardableResult
    func run() async throws -> Int64? {
        let first = lifecycle.withLock { state in
            guard !state.started else { return false }
            state.started = true
            return true
        }
        guard first else { throw DownloadError.message("This transfer has already started.") }
        return try await withTaskCancellationHandler {
            try await transfer()
        } onCancel: { self.cancel() }
    }

    private func transfer() async throws -> Int64? {
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard startOffset >= 0 else { throw DownloadError.message("Invalid download offset.") }
        if let range {
            guard range.lower >= 0, range.upper >= range.lower, range.upper < range.total,
                  startOffset <= range.upper - range.lower,
                  ParallelFileTransfer.strongETag(range.etag) != nil else { throw RangeTransferError.unsupported }
        }
        let lease: MediaConnectionSlot?
        if let slotDirectory {
            lease = try await MediaConnectionSlot.acquireForDownload(in: slotDirectory, for: url) { self.cancelled }
        } else { lease = nil }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int64?, Error>) in
            // The serial delegate queue owns the session, handle and
            // continuation. The cancellation flag also covers slot waits.
            queue.addOperation { [weak self] in
                guard let self else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.lease = lease
                self.continuation = continuation
                guard !self.cancelled else {
                    self.finish(.failure(CancellationError()), responseComplete: true)
                    return
                }
                let configuration = self.configuration.copy() as? URLSessionConfiguration
                    ?? self.configuration
                configuration.httpMaximumConnectionsPerHost = 1
                configuration.urlCache = nil
                configuration.timeoutIntervalForRequest = 30
                configuration.timeoutIntervalForResource = 60 * 60 * 24
                configuration.waitsForConnectivity = true
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: self.queue)
                self.session = session
                var request = URLRequest(url: self.url)
                request.timeoutInterval = 30
                request.setValue("fastio/0.1 (macOS)", forHTTPHeaderField: "User-Agent")
                for (key, value) in Self.sanitizedHeaders(self.requestHeaders) {
                    request.setValue(value, forHTTPHeaderField: key)
                }
                // These headers belong to the transfer, never the addon.
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                if self.slotDirectory != nil { request.setValue("close", forHTTPHeaderField: "Connection") }
                if let range = self.range {
                    request.setValue("bytes=\(range.lower + self.startOffset)-\(range.upper)", forHTTPHeaderField: "Range")
                    request.setValue(range.etag, forHTTPHeaderField: "If-Range")
                } else if self.startOffset > 0 {
                    request.setValue("bytes=\(self.startOffset)-", forHTTPHeaderField: "Range")
                    self.resumeTag = ParallelFileTransfer.strongETag(try? String(contentsOf: self.validatorURL, encoding: .utf8))
                    if let tag = self.resumeTag { request.setValue(tag, forHTTPHeaderField: "If-Range") }
                }
                if self.range != nil {
                    self.preemption = lease?.watchForPreemption { [weak self] in self?.yieldToPlayer() }
                }
                session.dataTask(with: request).resume()
            }
        }
    }

    private func yieldToPlayer() {
        queue.addOperation { [weak self] in
            guard let self, !self.finished else { return }
            self.finish(.failure(RangeTransferError.yielded))
        }
    }

    static func sanitizedHeaders(_ headers: [String: String]) -> [String: String] {
        let blocked = Set(["range", "if-range", "accept-encoding", "host", "content-length", "connection", "transfer-encoding"])
        let tokenCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~")
        var result: [String: String] = [:]
        for (rawKey, rawValue) in headers {
            let key = rawKey.trimmingCharacters(in: .whitespaces)
            let value = rawValue.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !value.isEmpty, !blocked.contains(key.lowercased()),
                  key.unicodeScalars.allSatisfy({ tokenCharacters.contains($0) }),
                  !value.contains("\r"), !value.contains("\n") else { continue }
            result[key] = value
        }
        return result
    }

    func cancel() {
        let first = lifecycle.withLock { state in
            guard !state.cancelled else { return false }
            state.cancelled = true
            return true
        }
        guard first else { return }
        queue.addOperation { [weak self] in
            guard let self else { return }
            if self.continuation != nil {
                self.finish(.failure(CancellationError()))
            }
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard !finished, range == nil, let origin = task.originalRequest?.url, let next = request.url,
              ["http","https"].contains(next.scheme?.lowercased() ?? ""),
              !(origin.scheme == "https" && next.scheme == "http") else {
            completionHandler(nil)
            return
        }
        var nextRequest = request
        if origin.scheme != next.scheme || origin.host?.lowercased() != next.host?.lowercased() || origin.port != next.port {
            for key in requestHeaders.keys { nextRequest.setValue(nil, forHTTPHeaderField: key) }
        }
        completionHandler(nextRequest)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !finished, !cancelled else { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(DownloadError.message("The server returned an unreadable response.")))
            completionHandler(.cancel)
            return
        }
        if let bound = self.range {
            if http.statusCode == 200 || (300...399).contains(http.statusCode) || http.statusCode == 412 || http.statusCode == 416 {
                finish(.failure(RangeTransferError.unsupported)); completionHandler(.cancel); return
            }
            if http.statusCode == 206 {
                guard let delivered = Self.range(from: http), delivered.start == bound.lower + startOffset,
                      delivered.end == bound.upper, delivered.total == bound.total,
                      http.value(forHTTPHeaderField: "ETag") == bound.etag,
                      (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
                      http.expectedContentLength < 0 || http.expectedContentLength == delivered.end - delivered.start + 1 else {
                    finish(.failure(RangeTransferError.unsupported)); completionHandler(.cancel); return
                }
                expectedTotal = bound.upper - bound.lower + 1
                guard openHandle(offset: startOffset) else { completionHandler(.cancel); return }
                report(); completionHandler(.allow); return
            }
        }
        if (http.statusCode == 200 || http.statusCode == 206),
           (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() != "identity" {
            finish(.failure(DownloadError.message("The server changed the file encoding. Choose a different source.")))
            completionHandler(.cancel)
            return
        }
        switch http.statusCode {
        case 206:
            if let tag = resumeTag, http.value(forHTTPHeaderField: "ETag") != tag {
                finish(.failure(DownloadError.message("The saved file version changed. Restart this download to avoid mixing versions.")))
                completionHandler(.cancel)
                return
            }
            guard let range = Self.range(from: http), range.start == startOffset,
                  http.expectedContentLength < 0 || http.expectedContentLength == range.end - range.start + 1 else {
                finish(.failure(DownloadError.message("The server returned the wrong byte range. Choose a source again to restart safely.")))
                completionHandler(.cancel)
                return
            }
            expectedTotal = range.total
            responseLimit = range.end + 1
            guard openHandle(offset: startOffset) else { completionHandler(.cancel); return }
            saveValidator(http)
            report()
            completionHandler(.allow)
        case 200:
            // Range ignored: this server always sends the whole file, so a
            // partial download must restart instead of appending duplicates.
            if startOffset > 0 {
                received = 0
            }
            expectedTotal = http.expectedContentLength > 0 ? http.expectedContentLength : nil
            guard openHandle(offset: 0) else { completionHandler(.cancel); return }
            saveValidator(http)
            report()
            completionHandler(.allow)
        case 416:
            let tag = http.value(forHTTPHeaderField: "ETag")
            if let total = Self.unsatisfiedRangeLength(http.value(forHTTPHeaderField: "Content-Range")),
               total > 0, startOffset >= total, fileSize() == startOffset,
               resumeTag == nil || tag == nil || tag == resumeTag {
                expectedTotal = total
                finish(.success(()))
            } else {
                finish(.failure(DownloadError.http(416)))
            }
            completionHandler(.cancel)
        default:
            var failure = DownloadError.http(http.statusCode)
            if let delay = Self.backoff(http) {
                failure.retryAfter = delay
                if let slotDirectory, let key = MediaCooldown.hostKey(http.url ?? url) {
                    MediaCooldown.record(in: slotDirectory, key: key, seconds: delay)
                    MediaCooldown.record(in: slotDirectory, key: "download-queue", seconds: delay)
                }
            }
            finish(.failure(failure))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished, !cancelled, let handle else { return }
        do {
            if range != nil, let expectedTotal, Int64(data.count) > expectedTotal - received {
                finish(.failure(RangeTransferError.unsupported)); return
            }
            if let responseLimit, Int64(data.count) > responseLimit - received {
                finish(.failure(DownloadError.message("The server sent bytes outside the requested range.")))
                return
            }
            try handle.write(contentsOf: data)
            received += Int64(data.count)
            report()
        } catch {
            finish(.failure(DownloadError.message("Could not write to ~/Movies/Fastio: \(error.localizedDescription)")))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // An error can complete the task before the session closes.
        // Only a complete HTTP response skips the interruption grace.
        guard !finished else { return }
        if cancelled || (error as? URLError)?.code == .cancelled {
            finish(.failure(CancellationError()))
        } else if let error {
            finish(.failure(error))
        } else if (range != nil && received != expectedTotal) || (responseLimit != nil && received != responseLimit) {
            finish(.failure(DownloadError.message("The range ended early. Resume to continue.")), responseComplete: true)
        } else {
            finish(.success(()), responseComplete: true)
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        self.session = nil
        guard finished else {
            finish(.failure(error ?? URLError(.cancelled)))
            return
        }
        closeDeadline.confirm()
    }

    private func releaseSlot(interrupted: Bool = false) {
        if interrupted { lease?.retireAfterInterruption() }
        closeHandle()
        lease = nil
        guard let terminal, let continuation else { return }
        self.continuation = nil
        continuation.resume(with: terminal)
    }

    // MARK: File handling

    private func saveValidator(_ response: HTTPURLResponse) {
        if let tag = ParallelFileTransfer.strongETag(response.value(forHTTPHeaderField: "ETag")) {
            try? Data(tag.utf8).write(to: validatorURL, options: .atomic)
        } else if FileManager.default.fileExists(atPath: validatorURL.path) {
            try? FileManager.default.removeItem(at: validatorURL)
        }
    }

    private func openHandle(offset: Int64) -> Bool {
        do {
            let manager = FileManager.default
            try manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: fileURL.path) {
                guard offset == 0 else { throw DownloadError.message("The partial file is missing. Restart this download.") }
                guard manager.createFile(atPath: fileURL.path, contents: nil) else {
                    throw DownloadError.message("Could not create the destination file.")
                }
            }
            let opened = try FileHandle(forWritingTo: fileURL)
            handle = opened
            if offset == 0 { try opened.truncate(atOffset: 0) }
            else if fileSize() != offset { throw DownloadError.message("The partial file changed. Restart this download.") }
            try opened.seek(toOffset: UInt64(offset))
            return true
        } catch {
            finish(.failure(DownloadError.message("Could not open the destination file: \(error.localizedDescription)")))
            return false
        }
    }

    private func closeHandle() {
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
    }

    private func fileSize() -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private var reports = DownloadProgressGate()
    private func report(final: Bool = false) {
        guard reports.admit(received: received, total: expectedTotal, final: final) else { return }
        let received = received
        let total = expectedTotal
        Task { @MainActor [onProgress] in onProgress(received, total) }
    }

    private func finish(_ result: Result<Void, Error>, responseComplete: Bool = false) {
        guard !finished else { return }
        finished = true
        if case .success = result, handle != nil { report(final: true) }
        preemption?.cancel()
        preemption = nil
        terminal = result.map { expectedTotal }
        guard let session else { releaseSlot(interrupted: !responseComplete); return }
        if responseComplete {
            session.finishTasksAndInvalidate()
            releaseSlot()
            return
        }
        closeDeadline.wait { [self] fallback in
            if fallback {
                Self.log.warning("URLSession close callback missing; retiring download slot")
            }
            releaseSlot(interrupted: true)
        }
        session.invalidateAndCancel()
    }

    static func backoff(_ http: HTTPURLResponse) -> Double? {
        let value = http.value(forHTTPHeaderField: "Retry-After")
        guard http.statusCode == 429 || (http.statusCode == 503 && value != nil) else { return nil }
        if let value {
            if let seconds = Double(value), seconds.isFinite, seconds >= 0 { return min(Date.distantFuture.timeIntervalSinceNow, max(1, seconds)) }
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0)
            format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = format.date(from: value) { return max(1, date.timeIntervalSinceNow) }
        }
        return 300
    }

    private static func range(from response: HTTPURLResponse) -> (start: Int64, end: Int64, total: Int64)? {
        guard let raw = response.value(forHTTPHeaderField: "Content-Range")?.trimmingCharacters(in: .whitespaces),
              raw.lowercased().hasPrefix("bytes ") else { return nil }
        func number(_ digits: Substring) -> Int64? {
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int64(digits)
        }
        let pieces = raw.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count == 2, let total = number(pieces[1]), total > 0 else { return nil }
        let bounds = pieces[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = number(bounds[0]), let end = number(bounds[1]),
              start >= 0, end >= start, end < total else { return nil }
        return (start, end, total)
    }

    static func unsatisfiedRangeLength(_ header: String?) -> Int64? {
        guard let value = header?.trimmingCharacters(in: .whitespaces),
              value.lowercased().hasPrefix("bytes */") else { return nil }
        let length = value.dropFirst("bytes */".count)
        guard !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(length)
    }
}

/// Owned by the serial URLSession delegate queue. Only the first close signal
/// or deadline can consume the release closure.
final class DownloadCloseDeadline: @unchecked Sendable {
    private let queue: OperationQueue
    private let cap: DispatchTimeInterval
    private var release: (@Sendable (Bool) -> Void)?

    init(queue: OperationQueue, cap: DispatchTimeInterval = .milliseconds(250)) {
        self.queue = queue
        self.cap = cap
    }

    func wait(release: @escaping @Sendable (Bool) -> Void) {
        self.release = release
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + cap) { [weak self] in
            guard let self else { return }
            queue.addOperation { self.complete(fallback: true) }
        }
    }

    func confirm() {
        complete(fallback: false)
    }

    private func complete(fallback: Bool) {
        let release = self.release
        self.release = nil
        release?(fallback)
    }
}

struct DownloadError: LocalizedError {
    let message: String
    /// HTTP status when the failure came from the server, so callers can tell
    /// an expired link from a transient error.
    var status: Int?
    var retryAfter: TimeInterval?

    var errorDescription: String? { message }

    /// The provider or CDN rejected the link itself (expired, revoked, out of
    /// range). A torrent download re-mints once for these.
    var isExpiredLink: Bool {
        guard let status else { return false }
        return [401, 403, 404, 410, 416].contains(status)
    }

    static func message(_ text: String) -> DownloadError { DownloadError(message: text) }

    static func http(_ status: Int) -> DownloadError {
        let text = isExpiredStatus(status)
            ? "This download link has expired."
            : "The server responded with HTTP \(status)."
        return DownloadError(message: text, status: status)
    }

    private static func isExpiredStatus(_ status: Int) -> Bool {
        [401, 403, 404, 410, 416].contains(status)
    }
}
