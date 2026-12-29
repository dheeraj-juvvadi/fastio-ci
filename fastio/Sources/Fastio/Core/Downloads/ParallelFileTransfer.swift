import Foundation

/// Segments remain separate until all four intervals have been verified against
/// the same strong ETag and exact file length. Only then can a .part be published.
enum ParallelFileTransfer {
    static let minimumBytes: Int64 = 32 << 20
    struct Representation: Codable, Equatable, Sendable {
        let total: Int64
        let etag: String

        var ranges: [DownloadByteRange] {
            let count = MediaConnectionSlot.capacity
            guard total >= Int64(count), ParallelFileTransfer.strongETag(etag) != nil else { return [] }
            let width = total / Int64(count)
            return (0..<count).map { index in
                let lower = Int64(index) * width
                let upper = index == count - 1 ? total - 1 : lower + width - 1
                return DownloadByteRange(lower: lower, upper: upper, total: total, etag: etag)
            }
        }
    }

    static func folder(_ part: URL) -> URL { part.appendingPathExtension("ranges") }
    private static func size(_ file: URL) -> Int64 {
        // A yielded range reuses this URL after the stream has flushed.
        // Re-read the committed length without URL resource-value caching.
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func retainedBytes(_ part: URL) -> Int64 {
        let folder = folder(part)
        return (0..<MediaConnectionSlot.capacity).reduce(Int64(0)) { bytes, index in
            let (next, overflow) = bytes.addingReportingOverflow(size(folder.appendingPathComponent(String(index))))
            return overflow ? .max : next
        }
    }

    static func strongETag(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count >= 2, raw.first == "\"", raw.last == "\"",
              raw.dropFirst().dropLast().utf8.allSatisfy({ $0 == 0x21 || (0x23...0x7e).contains($0) }) else { return nil }
        return raw
    }

    /// HEAD costs one slot and is used only for large files. Servers without
    /// stable validators and byte ranges take the normal single-GET path.
    private static func probe(_ url: URL, configuration: URLSessionConfiguration, slots: URL) async throws -> (URL, Representation)? {
        let slot = try await MediaConnectionSlot.acquireForDownload(in: slots, for: url)
        defer { withExtendedLifetime(slot) {} }
        try Task.checkCancellation()
        let config = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 1
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("close", forHTTPHeaderField: "Connection")
        let response: URLResponse
        do {
            response = try await session.data(for: request).1
            session.finishTasksAndInvalidate()
        } catch {
            session.invalidateAndCancel()
            slot.retireAfterInterruption()
            throw error
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { return nil }
        if let delay = DownloadStream.backoff(http) {
            var error = DownloadError.http(http.statusCode)
            error.retryAfter = delay
            if let key = MediaCooldown.hostKey(http.url ?? url) { MediaCooldown.record(in: slots, key: key, seconds: delay) }
            MediaCooldown.record(in: slots, key: "download-queue", seconds: delay)
            throw error
        }
        guard http.statusCode == 200, let final = http.url,
              ["http","https"].contains(final.scheme?.lowercased() ?? ""),
              http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased()
                .split(separator: ",").contains(where: { String($0).trimmingCharacters(in: .whitespaces) == "bytes" }) == true,
              (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
              let tag = strongETag(http.value(forHTTPHeaderField: "ETag")),
              http.expectedContentLength >= Int64(MediaConnectionSlot.capacity) else { return nil }
        return (final, Representation(total: http.expectedContentLength, etag: tag))
    }

    static func run(url: URL, destination: URL, expectedSize: Int64?, headers: [String: String],
                    configuration: URLSessionConfiguration, slots: URL, allowParallel: Bool,
                    minimum: Int64 = minimumBytes,
                    progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws -> Int64? {
        try Task.checkCancellation()
        let area = folder(destination)
        let queueDelay = MediaCooldown.remaining(in: slots, key: "download-queue")
        if queueDelay > 0 {
            var error = DownloadError.http(429); error.retryAfter = queueDelay; throw error
        }
        let partsExist = FileManager.default.fileExists(atPath: area.path)
        // A legacy contiguous partial already has a usable single-stream resume.
        if allowParallel, headers.isEmpty, size(destination) == 0,
           expectedSize == nil || (expectedSize ?? 0) >= minimum || partsExist {
            let probeResult: (URL, Representation)?
            do { probeResult = try await probe(url, configuration: configuration, slots: slots) }
            catch let error as DownloadError { throw error }
            catch { try Task.checkCancellation(); probeResult = nil }
            if let (finalURL, representation) = probeResult, representation.total >= minimum {
                do {
                    try await ranges(url: finalURL, destination: destination, representation: representation,
                                     configuration: configuration, slots: slots, progress: progress)
                    return representation.total
                } catch RangeTransferError.unsupported {
                    // The ranges cannot be combined. Restart once at byte
                    // zero after all siblings have settled.
                    try Task.checkCancellation()
                    try FileManager.default.removeItem(at: area)
                }
            }
        }
        try Task.checkCancellation()
        let one = DownloadStream(url: url, fileURL: destination, startOffset: size(destination),
                                 requestHeaders: headers, slotDirectory: slots, configuration: configuration, onProgress: progress)
        // A temporary probe failure or unavailable helper must not discard
        // resumable segments before the single stream has made progress.
        defer {
            if partsExist, size(destination) > 0 { try? FileManager.default.removeItem(at: area) }
        }
        let total = try await one.run()
        try Task.checkCancellation()
        return total
    }

    private static func ranges(url: URL, destination: URL, representation: Representation,
                               configuration: URLSessionConfiguration, slots: URL,
                               progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        let manager = FileManager.default, area = folder(destination)
        try Task.checkCancellation()
        let manifest = area.appendingPathComponent("manifest.json")
        let previous = (try? Data(contentsOf: manifest)).flatMap { try? JSONDecoder().decode(Representation.self, from: $0) }
        if previous != representation, manager.fileExists(atPath: area.path) { try manager.removeItem(at: area) }
        try manager.createDirectory(at: area, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(representation).write(to: manifest, options: .atomic)
        let total = representation.total
        let spans = representation.ranges
        let initial = spans.indices.map { size(area.appendingPathComponent(String($0))) }
        guard !spans.isEmpty, spans.indices.allSatisfy({ initial[$0] <= spans[$0].length }) else {
            throw RangeTransferError.unsupported
        }
        let counts = await SegmentProgress(total: total, initial: initial, publish: progress)
        do {
            try await downloadRanges(spans, url: url, area: area, configuration: configuration, slots: slots, counts: counts)
        } catch {
            await counts.close()
            throw error
        }
        await counts.close()
        try Task.checkCancellation()
        let merged = area.appendingPathComponent("assembling")
        if manager.fileExists(atPath: merged.path) { try manager.removeItem(at: merged) }
        guard manager.createFile(atPath: merged.path, contents: nil) else { throw DownloadError.message("Could not assemble the downloaded file.") }
        defer { try? manager.removeItem(at: merged) }
        let out = try FileHandle(forWritingTo: merged)
        do {
            for index in spans.indices {
                let file = area.appendingPathComponent(String(index))
                guard size(file) == spans[index].length else { throw RangeTransferError.unsupported }
                let input = try FileHandle(forReadingFrom: file)
                defer { try? input.close() }
                while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                    try Task.checkCancellation()
                    try out.write(contentsOf: chunk)
                }
            }
            try out.close()
        } catch { try? out.close(); throw error }
        guard size(merged) == total else { throw DownloadError.message("The downloaded ranges do not match the file length.") }
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        try manager.moveItem(at: merged, to: destination)
        try? manager.removeItem(at: area)
    }

    private static func downloadRanges(_ spans: [DownloadByteRange], url: URL, area: URL,
                                       configuration: URLSessionConfiguration, slots: URL,
                                       counts: SegmentProgress) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, range) in spans.enumerated() {
                let length = range.length
                let file = area.appendingPathComponent(String(index))
                group.addTask {
                    while true {
                        try Task.checkCancellation()
                        let existing = size(file)
                        guard existing <= length else { throw RangeTransferError.unsupported }
                        await counts.update(index, existing)
                        if existing == length { return }
                        let worker = DownloadStream(url: url, fileURL: file, startOffset: existing, range: range,
                                                    slotDirectory: slots, configuration: configuration) { received, _ in
                            counts.update(index, received)
                        }
                        do {
                            try await worker.run()
                            try Task.checkCancellation()
                            await counts.update(index, length)
                            return
                        } catch RangeTransferError.yielded {
                            // The next acquisition yields to playback while it
                            // owns the waiter lock. Read the committed file size again.
                            continue
                        }
                    }
                }
            }
            for try await _ in group {}
        }
    }
}

@MainActor final class SegmentProgress {
    private var values: [Int64]
    private let total: Int64
    private var publish: (@MainActor (Int64, Int64?) -> Void)?
    private var reports = DownloadProgressGate()

    init(total: Int64, initial: [Int64], publish: @escaping @MainActor (Int64, Int64?) -> Void) {
        self.total = total
        self.values = initial
        self.publish = publish
    }

    func update(_ index: Int, _ bytes: Int64, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let publish, values.indices.contains(index), bytes >= 0 else { return }
        values[index] = max(values[index], bytes)
        let received = values.reduce(0, +)
        if reports.admit(received: received, total: total, at: now) { publish(received, total) }
    }

    func close() { publish = nil }
}
