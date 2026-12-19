import Foundation
import CoreGraphics
import ImageIO
import CryptoKit

// MARK: - ImagePipeline
//
// Actor-based async image loader: URL -> downsampled CGImage. A memory NSCache
// (~150 MB cost limit) fronts an on-disk tier under Caches/fastio/images that
// keeps the original encoded bytes (sha256-named), trimmed to a 500 MB LRU
// budget in the background at launch. Identical URL+size requests coalesce
// onto one download and callers that go away cancel their wait. One shared
// URLSession (max 6 connections per host) serves every request.

/// NSCache holds class objects; wrap the CGImage. `@unchecked Sendable` lets it
/// cross the actor boundary (CGImage is immutable once created).
final class CGImageBox: NSObject, @unchecked Sendable {
    let image: CGImage
    let animation: CatalogAnimation?
    let cost: Int
    convenience init(_ image: CGImage) { self.init(image, animation: nil, encodedBytes: 0) }
    init(_ image: CGImage, animation: CatalogAnimation?, encodedBytes: Int = 0) {
        self.image = image
        self.animation = animation
        self.cost = image.bytesPerRow * image.height + encodedBytes
    }
}

actor ImagePipeline {
    static let shared = ImagePipeline()

    private let session: URLSession
    private let directory: URL

    /// On-disk tier path, shared by the size/clear rows in Advanced settings.
    nonisolated(unsafe) static var diskDirectoryOverride: URL?
    nonisolated static var diskDirectory: URL {
        if let diskDirectoryOverride { return diskDirectoryOverride }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("fastio/images", isDirectory: true)
    }

    private let memory = NSCache<NSString, CGImageBox>()
    private static let fallbackMaxPixel: CGFloat = 1024
    private static let diskBudget = 500 * 1024 * 1024

    private let byteLoads = ArtworkRequests<Data>()
    private let decodedLoads = ArtworkRequests<CGImageBox>()
    private var generation = 0
    private var didTrimDisk = false

    init(directory: URL = ImagePipeline.diskDirectory, session: URLSession? = nil) {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 6
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.urlCache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 0)
        self.session = session ?? URLSession(configuration: config)

        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        memory.totalCostLimit = 150 * 1024 * 1024
        memory.countLimit = 400
    }

    // MARK: Public API

    /// Empties the memory and disk tiers; the next request downloads again.
    func clearDiskCache() async {
        let previous = generation
        generation += 1
        memory.removeAllObjects()
        session.configuration.urlCache?.removeAllCachedResponses()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        await decodedLoads.cancel(generation: previous)
        await byteLoads.cancel(generation: previous)
    }

    func imageBox(for url: URL, targetSize: CGSize, scale: CGFloat) async -> CGImageBox? {
        guard !Task.isCancelled else { return nil }
        ensureTrimScheduled()
        let pixel = Self.pixelSize(for: targetSize, scale: scale)
        let sizedURL = ImageURLSizer.rewrite(url: url, pixelWidth: pixel)
        let key = Self.cacheKey(url: sizedURL, pixel: pixel)
        if let box = memory.object(forKey: key as NSString) { return box }

        let version = generation
        return await decodedLoads.run(key: key, generation: version) { [self] in
            guard let data = await encodedImage(at: sizedURL, generation: version), !Task.isCancelled,
                  let box = Self.decodeArtwork(data: data, maxPixel: pixel) else { return nil }
            return await cache(box, key: key, generation: version)
        }
    }

    /// Recommendation cards read the prewarmed encoded tier. Their views own
    /// decoded pixels, so leaving Home also releases the decoded copies.
    func diskArtwork(for url: URL, targetSize: CGSize, scale: CGFloat) -> CGImageBox? {
        guard !Task.isCancelled else { return nil }
        let file = directory.appendingPathComponent(Self.hash(url.absoluteString))
        guard let data = try? Data(contentsOf: file) else { return nil }
        return Self.decodeArtwork(data: data, maxPixel: Self.pixelSize(for: targetSize, scale: scale))
    }

    private func encodedImage(at url: URL, generation version: Int) async -> Data? {
        guard version == generation, !Task.isCancelled else { return nil }
        let file = directory.appendingPathComponent(Self.hash(url.absoluteString))
        return await byteLoads.run(key: url.absoluteString, generation: version) { [session, self] in
            if let data = try? Data(contentsOf: file), Self.isImage(data) { return data }
            guard let (data, response) = try? await session.data(from: url), !Task.isCancelled, !data.isEmpty else { return nil }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
            guard Self.isImage(data) else { return nil }
            return await save(data, file: file, generation: version)
        }
    }

    private static func isImage(_ bytes: Data) -> Bool {
        // A provider can answer 200 with an error document. Never keep that
        // response as the artwork, and recover such files saved by older builds.
        guard !bytes.isEmpty, let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return false }
        return CGImageSourceGetType(source) != nil && CGImageSourceGetCount(source) > 0
    }

    private func save(_ data: Data, file: URL, generation version: Int) -> Data? {
        guard generation == version, !Task.isCancelled else { return nil }
        try? data.write(to: file, options: .atomic)
        return data
    }

    private func cache(_ box: CGImageBox, key: String, generation version: Int) -> CGImageBox? {
        guard generation == version, !Task.isCancelled else { return nil }
        memory.setObject(box, forKey: key as NSString, cost: box.cost)
        return box
    }

    /// Decode bytes fetched outside the shared session (Pictorium, which needs
    /// an `x-api-key` header) through the same memory tier and downsampler.
    func imageBox(from data: Data, cacheKey: String, targetSize: CGSize, scale: CGFloat) -> CGImageBox? {
        let pixel = Self.pixelSize(for: targetSize, scale: scale)
        let key = "pictorium|\(cacheKey)|\(Int(pixel))"
        if let box = memory.object(forKey: key as NSString) { return box }
        guard let box = Self.decodeArtwork(data: data, maxPixel: pixel) else { return nil }
        memory.setObject(box, forKey: key as NSString, cost: box.cost)
        return box
    }

    /// Sequential and owned by the visible hero's task.
    func prefetch(urls: [URL], targetSize: CGSize, scale: CGFloat) async {
        for url in urls where url.scheme == "http" || url.scheme == "https" {
            guard !Task.isCancelled else { return }
            _ = await imageBox(for: url, targetSize: targetSize, scale: scale)
        }
    }

    private func ensureTrimScheduled() {
        guard !didTrimDisk else { return }
        didTrimDisk = true
        let dir = directory
        Task.detached(priority: .background) { ImagePipeline.trimDisk(at: dir) }
    }

    // MARK: Helpers

    static func decodeArtwork(data: Data, maxPixel: CGFloat) -> CGImageBox? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixel)
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard (2...500).contains(count), data.count <= 16 * 1024 * 1024,
              let type = CGImageSourceGetType(source) as String?,
              ["com.compuserve.gif", "public.png", "org.webmproject.webp"].contains(type) else { return CGImageBox(image) }
        let sequence = CatalogAnimation(data: data, count: count, pixel: min(768, Int(maxPixel)))
        return CGImageBox(image, animation: sequence, encodedBytes: data.count)
    }

    private static func pixelSize(for size: CGSize, scale: CGFloat) -> CGFloat {
        let factor = max(scale, 1)
        let longest = max(size.width, size.height) * factor
        guard longest > 1 else { return fallbackMaxPixel * factor }
        return min(max(longest.rounded(), 32), 4096)
    }

    private static func cacheKey(url: URL, pixel: CGFloat) -> String {
        "\(url.absoluteString)|\(Int(pixel))"
    }

    private static func hash(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func trimDisk(at directory: URL) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(URL, Date, Int)] = []
        var total = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let size = values?.fileSize ?? 0
            entries.append((url, values?.contentModificationDate ?? .distantPast, size))
            total += size
        }
        guard total > diskBudget else { return }
        entries.sort { $0.1 < $1.1 }
        for entry in entries {
            if total <= diskBudget { break }
            try? fm.removeItem(at: entry.0)
            total -= entry.2
        }
    }
}


// Each waiter can leave immediately while other views keep sharing the same
// operation. A cancelled generation's late completion cannot evict its successor.
private actor ArtworkRequests<Value: Sendable> {
    private struct Key: Hashable { let value: String; let generation: Int }
    private struct Job {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Value?, Never>]
    }
    private var jobs: [Key: Job] = [:]

    func run(key value: String, generation: Int, operation: @escaping @Sendable () async -> Value?) async -> Value? {
        let key = Key(value: value, generation: generation)
        let waiter = UUID()
        let result: Value? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                if jobs[key] != nil {
                    jobs[key]?.waiters[waiter] = continuation
                    return
                }
                let id = UUID()
                let task = Task {
                    let result = await operation()
                    guard jobs[key]?.id == id, let job = jobs.removeValue(forKey: key) else { return }
                    for waiting in job.waiters.values { waiting.resume(returning: result) }
                }
                jobs[key] = Job(id: id, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { await self.leave(key, waiter: waiter) }
        }
        return Task.isCancelled ? nil : result
    }

    private func leave(_ key: Key, waiter: UUID) {
        guard let continuation = jobs[key]?.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: nil)
        if jobs[key]?.waiters.isEmpty == true { jobs.removeValue(forKey: key)?.task.cancel() }
    }

    func cancel(generation: Int) {
        for key in Array(jobs.keys) where key.generation == generation {
            guard let job = jobs.removeValue(forKey: key) else { continue }
            job.task.cancel()
            for waiting in job.waiters.values { waiting.resume(returning: nil) }
        }
    }
}
