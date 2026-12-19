import CSceneDecode
import Darwin
import Foundation

/// Source identity only. Never retain a stream address, headers or provider credentials.
struct SeekAudioInput: Equatable, Sendable {
    let file: URL?
    let cacheKey: String?
    let size: Int64?

    init?(url: URL, cacheKey: String?) {
        if url.isFileURL {
            guard (url.host ?? "").isEmpty, url.path.hasPrefix("/"),
                  url.query == nil, url.fragment == nil else { return nil }
            self.file = url
            self.cacheKey = nil
            self.size = nil
            return
        }
        guard let cacheKey, cacheKey.utf8.count <= 192 else { return nil }
        let fields = cacheKey.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 3, (32...128).contains(fields[0].count), fields[0].allSatisfy(\.isHexDigit),
              fields[1] == "-" || (Int(fields[1]) ?? -1) >= 0,
              fields[2] == "-" || (Int64(fields[2]) ?? 0) > 0,
              fields[1] != "-" || fields[2] != "-" else { return nil }
        self.file = nil
        self.cacheKey = cacheKey
        self.size = Int64(fields[2])
    }
}

/// nvp's /stream handler returns a complete 206, a partial 206 or a 416
/// without touching the origin when the cache-only header is present. Fail
/// closed on a partial response, a changed file size, or any other endpoint.
struct SeekAudioRange: Sendable {
    static let blockSize = 256 * 1024
    static let maximumSize: Int64 = 1 << 44

    let url: URL
    let offset: Int64
    let length: Int
    let size: Int64?

    static func localPort(_ url: URL) -> Int? {
        guard let port = url.port, (1...65535).contains(port),
              url.absoluteString == "http://127.0.0.1:\(port)/stream" else { return nil }
        return port
    }

    init?(url: URL, offset: Int64, size: Int64?) {
        guard Self.localPort(url) != nil, offset >= 0, offset < (size ?? Self.maximumSize),
              (size ?? Self.maximumSize) <= Self.maximumSize else { return nil }
        self.url = url
        self.offset = offset
        self.size = size
        length = Int(min(Int64(Self.blockSize), (size ?? Self.maximumSize) - offset))
    }

    var request: URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.4)
        request.setValue("1", forHTTPHeaderField: "X-Nvp-Cache-Only")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
        return request
    }

    func validate(_ response: HTTPURLResponse) -> (size: Int64, count: Int)? {
        guard response.url == url, response.statusCode == 206,
              let raw = response.value(forHTTPHeaderField: "Content-Range"),
              let last = raw.split(separator: "/").last, let total = Int64(last),
              total > offset, total <= Self.maximumSize, size == nil || size == total else { return nil }
        let count = min(Int64(length), total - offset)
        guard response.value(forHTTPHeaderField: "Content-Length") == String(count),
              raw == "bytes \(offset)-\(offset + count - 1)/\(total)" else { return nil }
        return (total, Int(count))
    }
}

/// The snapshot and its proxy port must belong to this file on both sides
/// of a read. Tests can substitute an inert URL protocol and a fake owner.
struct SeekAudioCacheAccess: Sendable {
    let status: @Sendable (String) async -> (port: Int, ahead: Double)?
    var protocolClass: URLProtocol.Type? = nil

    static let live = SeekAudioCacheAccess(status: { await NvpDaemonClient.shared.seekAudioStatus(key: $0) })
}

/// Runs FFmpeg's synchronous random reads on a dedicated background
/// queue. Only the current block is held. The serial URLSession delegate
/// rejects unbounded bodies before accepting any data. Cancellation signals
/// the wait directly and also interrupts the demuxer between packets.
final class SeekAudioReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let queue = DispatchQueue(label: "Fastio.SeekAudio.reader", qos: .background)
    private static let maxBlocks = 48
    private let file: URL?
    private let cache: URL?
    private let protocolClass: URLProtocol.Type?
    private var size: Int64?
    private var descriptor: Int32 = -1
    private var block = Data()
    private var firstByte: Int64 = -1
    private var remaining = SeekAudioReader.maxBlocks
    private var deadline = DispatchTime.distantFuture
    private var session: URLSession?

    private final class Transfer {
        let range: SeekAudioRange
        let task: URLSessionDataTask
        let done = DispatchSemaphore(value: 0)
        var header: (size: Int64, count: Int)?
        var data = Data()
        var accepted = false

        init(_ range: SeekAudioRange, task: URLSessionDataTask) {
            self.range = range
            self.task = task
        }
    }

    private let lock = NSLock()
    private var cancelled = false
    private var transfer: Transfer?

    private init(file: URL?, cache: URL?, size: Int64?, protocolClass: URLProtocol.Type? = nil) {
        self.protocolClass = protocolClass
        self.file = file
        self.cache = cache
        self.size = size
    }

    static func read(_ input: SeekAudioInput, track: Int32, start: Double,
                     access: SeekAudioCacheAccess = .live) async -> Data? {
        guard !Task.isCancelled, track > 0, start.isFinite, start >= 0 else { return nil }
        if let file = input.file {
            return await SeekAudioReader(file: file, cache: nil, size: nil).decode(track: track, start: start)
        }
        guard let key = input.cacheKey, let before = await access.status(key),
              (1...65535).contains(before.port), before.ahead.isFinite, before.ahead >= 8,
              let proxy = URL(string: "http://127.0.0.1:\(before.port)/stream"), !Task.isCancelled else { return nil }
        let reader = SeekAudioReader(file: nil, cache: proxy, size: input.size, protocolClass: access.protocolClass)
        guard let data = await reader.decode(track: track, start: start), !Task.isCancelled,
              let after = await access.status(key), after.port == before.port,
              after.ahead.isFinite, after.ahead >= 8, !Task.isCancelled else { return nil }
        return data
    }

    private func decode(track: Int32, start: Double) async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.queue.async { [self] in
                    continuation.resume(returning: decodeOnQueue(track: track, start: start))
                }
            }
        } onCancel: { self.cancel() }
    }

    private func decodeOnQueue(track: Int32, start: Double) -> Data? {
        deadline = .now() + .milliseconds(1500)
        defer {
            if descriptor >= 0 { Darwin.close(descriptor) }
            session?.invalidateAndCancel()
            session = nil
        }
        guard !stopped else { return nil }
        if let file {
            guard let values = try? file.resourceValues(forKeys: [
                .volumeIsLocalKey, .isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey
            ]), values.volumeIsLocal == true, values.isRegularFile == true,
                  values.isSymbolicLink != true, values.isUbiquitousItem != true else { return nil }
            // Opening a File Provider placeholder may itself download data.
            // Reject dataless files before opening and recheck on the descriptor.
            var local = stat()
            guard lstat(file.path, &local) == 0, local.st_mode & S_IFMT == S_IFREG,
                  local.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            descriptor = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            var info = stat()
            guard descriptor >= 0, fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_flags & UInt32(SF_DATALESS) == 0, info.st_dev == local.st_dev, info.st_ino == local.st_ino,
                  info.st_size >= 12, info.st_size <= SeekAudioRange.maximumSize else { return nil }
            size = info.st_size
        } else {
            guard cache != nil else { return nil }
            let config = URLSessionConfiguration.ephemeral
            if let protocolClass { config.protocolClasses = [protocolClass] }
            config.httpMaximumConnectionsPerHost = 1
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                                "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
            session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        }
        guard loadBlock(at: 0), let size, !stopped else { return nil }
        var rate: Int32 = 0
        var raw = Data(count: 3 * 48000 * 2)
        let samples: Int32 = raw.withUnsafeMutableBytes { bytes in
            seek_audio_decode(Unmanaged.passUnretained(self).toOpaque(), { opaque, offset, buffer, count in
                guard let opaque, let buffer, count > 0 else { return 0 }
                let reader = Unmanaged<SeekAudioReader>.fromOpaque(opaque).takeUnretainedValue()
                return reader.copyBytes(at: offset, into: buffer, count: Int(count)) ? count : 0
            }, { opaque in
                guard let opaque else { return 1 }
                return Unmanaged<SeekAudioReader>.fromOpaque(opaque).takeUnretainedValue().stopped ? 1 : 0
            }, size, track, start, bytes.bindMemory(to: Int16.self).baseAddress, Int32(bytes.count / 2), &rate)
        }
        guard !stopped, (8000...48000).contains(rate), samples == rate * 3 else { return nil }
        raw.count = Int(samples) * 2
        return Self.wave(raw, rate: Int(rate))
    }

    /// PCM16 mono on the supported little-endian Mac architectures.
    static func wave(_ pcm: Data, rate: Int) -> Data? {
        guard (8000...48000).contains(rate), pcm.count == 3 * rate * 2 else { return nil }
        var wave = Data(capacity: 44 + pcm.count)
        func append<T: FixedWidthInteger>(_ number: T) {
            withUnsafeBytes(of: number.littleEndian) { wave.append(contentsOf: $0) }
        }
        wave.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + pcm.count))
        wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(rate))
        append(UInt32(2 * rate))
        append(UInt16(2))
        append(UInt16(16))
        wave.append(contentsOf: "data".utf8)
        append(UInt32(pcm.count))
        wave.append(pcm)
        return wave
    }

    private var stopped: Bool {
        DispatchTime.now() >= deadline || lock.withLock { cancelled }
    }

    private func cancel() {
        let active = lock.withLock {
            cancelled = true
            return transfer
        }
        active?.task.cancel()
        active?.done.signal()
    }

    private func copyBytes(at offset: Int64, into buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Bool {
        guard let size, offset >= 0, offset < size, count > 0, count <= size - offset else { return false }
        var copied = 0
        while copied < count {
            guard !stopped else { return false }
            let current = offset + Int64(copied)
            if current < firstByte || current >= firstByte + Int64(block.count) {
                guard loadBlock(at: current) else { return false }
            }
            let index = Int(current - firstByte)
            let amount = min(count - copied, block.count - index)
            guard amount > 0 else { return false }
            block.copyBytes(to: buffer.advanced(by: copied), from: index..<(index + amount))
            copied += amount
        }
        return true
    }

    private func loadBlock(at offset: Int64) -> Bool {
        guard remaining > 0, !stopped else { return false }
        remaining -= 1
        let width = Int64(SeekAudioRange.blockSize)
        firstByte = offset / width * width
        if let cache, let session, let range = SeekAudioRange(url: cache, offset: firstByte, size: size) {
            let current = Transfer(range, task: session.dataTask(with: range.request))
            let ready = lock.withLock {
                guard !cancelled else { return false }
                transfer = current
                return true
            }
            guard ready else { current.task.cancel(); return false }
            current.task.resume()
            let finished = current.done.wait(timeout: min(deadline, .now() + .milliseconds(450))) == .success
            let ok = lock.withLock {
                transfer = nil
                guard finished, !cancelled, current.accepted, let header = current.header,
                      current.data.count == header.count else { return false }
                size = header.size
                block = current.data
                return true
            }
            if !ok { current.task.cancel() }
            return ok
        }
        guard descriptor >= 0, let size, firstByte < size else { return false }
        let amount = Int(min(width, size - firstByte))
        block.count = amount
        let read = block.withUnsafeMutableBytes { [descriptor, firstByte] (bytes: UnsafeMutableRawBufferPointer) -> Int in
            guard let destination = bytes.baseAddress else { return -1 }
            return Darwin.pread(descriptor, destination, amount, firstByte)
        }
        return read == amount
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let valid = lock.withLock {
            guard !cancelled, let transfer, transfer.task === dataTask, let http = response as? HTTPURLResponse,
                  let header = transfer.range.validate(http) else { return false }
            transfer.header = header
            return true
        }
        completionHandler(valid ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let valid = lock.withLock {
            guard !cancelled, let transfer, transfer.task === dataTask, let header = transfer.header,
                  data.count <= header.count - transfer.data.count else { return false }
            transfer.data.append(data)
            return true
        }
        if !valid { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock {
            guard let transfer, transfer.task === task else { return }
            transfer.accepted = error == nil
            transfer.done.signal()
        }
    }
}
