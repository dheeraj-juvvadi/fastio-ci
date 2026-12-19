import Foundation

/// Segments remain separate until all four intervals have been verified against
/// the same strong ETag and exact file length. Only then can a .part be published.
enum ParallelFileTransfer {
    static let minimumBytes: Int64 = 32 << 20
    struct Representation: Codable, Equatable { let total: Int64; let etag: String }

    static func folder(_ part: URL) -> URL { part.appendingPathExtension("ranges") }
    private static func size(_ file: URL) -> Int64 {
        (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    static func retainedBytes(_ part: URL) -> Int64 {
        let folder = folder(part)
        return (0..<4).reduce(0) { $0 + size(folder.appendingPathComponent(String($1))) }
    }

    static func strongETag(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count >= 2, raw.first == "\"", raw.last == "\"",
              raw.dropFirst().dropLast().utf8.allSatisfy({ $0 == 0x21 || (0x23...0x7e).contains($0) }) else { return nil }
        return raw
    }

    /// HEAD costs one slot and is used only for large files. Servers without
    /// stable validators and byte ranges take the normal single-GET path.
    private static func probe(_ url: URL, configuration: URLSessionConfiguration, slots: URL) async throws -> (URL, Representation)? {
        let slot = try await MediaConnectionSlot.acquire(in: slots, for: url)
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
            throw error
        }
        guard http.statusCode == 200, let final = http.url,
              ["http","https"].contains(final.scheme?.lowercased() ?? ""),
              http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true,
              (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
              let tag = strongETag(http.value(forHTTPHeaderField: "ETag")), http.expectedContentLength >= 4 else { return nil }
        return (final, Representation(total: http.expectedContentLength, etag: tag))
    }

    static func run(url: URL, destination: URL, expectedSize: Int64?, headers: [String: String],
                    configuration: URLSessionConfiguration, slots: URL, allowParallel: Bool,
                    minimum: Int64 = minimumBytes,
                    progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws -> Int64? {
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
                    // Siblings and their URLSessions have settled before discarding
                    // parts. Restart once at byte zero on the ordinary endpoint.
                    try Task.checkCancellation()
                }
            }
        }
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: area.path) { try FileManager.default.removeItem(at: area) }
        let one = DownloadStream(url: url, fileURL: destination, startOffset: size(destination),
                                 requestHeaders: headers, slotDirectory: slots, configuration: configuration, onProgress: progress)
        return try await withTaskCancellationHandler { try await one.run() } onCancel: { one.cancel() }
    }

    private static func ranges(url: URL, destination: URL, representation: Representation,
                               configuration: URLSessionConfiguration, slots: URL,
                               progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        let manager = FileManager.default, area = folder(destination)
        let manifest = area.appendingPathComponent("manifest.json")
        let previous = (try? Data(contentsOf: manifest)).flatMap { try? JSONDecoder().decode(Representation.self, from: $0) }
        if previous != representation, manager.fileExists(atPath: area.path) { try manager.removeItem(at: area) }
        try manager.createDirectory(at: area, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(representation).write(to: manifest, options: .atomic)
        let total = representation.total
        // Avoid overflow near Int64.max.
        let width = total / 4
        let counts = await SegmentProgress(total: total, publish: progress)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<4 {
                let lower = Int64(index) * width
                let upper = index == 3 ? total - 1 : lower + width - 1
                let length = upper - lower + 1
                let file = area.appendingPathComponent(String(index))
                group.addTask {
                    while true {
                        try Task.checkCancellation()
                        let existing = size(file)
                        guard existing <= length else { throw RangeTransferError.unsupported }
                        await counts.update(index, existing)
                        if existing == length { return }
                        let range = DownloadByteRange(lower: lower, upper: upper, total: total, etag: representation.etag)
                        let worker = DownloadStream(url: url, fileURL: file, startOffset: existing, range: range,
                                                    slotDirectory: slots, configuration: configuration) { received, _ in
                            counts.update(index, received)
                        }
                        do {
                            _ = try await withTaskCancellationHandler { try await worker.run() } onCancel: { worker.cancel() }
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
        try Task.checkCancellation()
        let merged = area.appendingPathComponent("assembling")
        if manager.fileExists(atPath: merged.path) { try manager.removeItem(at: merged) }
        guard manager.createFile(atPath: merged.path, contents: nil) else { throw DownloadError.message("Could not assemble the downloaded file.") }
        defer { try? manager.removeItem(at: merged) }
        let out = try FileHandle(forWritingTo: merged)
        do {
            for index in 0..<4 {
                let file = area.appendingPathComponent(String(index))
                guard size(file) == (index == 3 ? total - 3 * width : width) else { throw RangeTransferError.unsupported }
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
}

@MainActor private final class SegmentProgress {
    var values = [Int64](repeating: 0, count: 4)
    let total: Int64
    let publish: @MainActor (Int64, Int64?) -> Void
    init(total: Int64, publish: @escaping @MainActor (Int64, Int64?) -> Void) { self.total = total; self.publish = publish }
    func update(_ index: Int, _ bytes: Int64) {
        values[index] = max(values[index], bytes)
        publish(values.reduce(0, +), total)
    }
}
