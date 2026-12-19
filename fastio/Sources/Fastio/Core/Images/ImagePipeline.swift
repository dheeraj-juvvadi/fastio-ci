import Foundation
import CoreGraphics
import ImageIO
import CryptoKit

// MARK: - ImagePipeline
//
// The image directory holds original encoded bytes. Its only address is the
// digest of the full URL. Public TMDB alternatives are read by known key,
// never discovered by scanning the directory or downloading another size.
// Decoded cost includes held animation bytes as well as the first frame.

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
    private static let usesFixtureImages =
        SnapshotHarness.isActive || IsolatedRun.isActive || NSClassFromString("XCTestCase") != nil
    private static let fixtureDirectory = (IsolatedRun.directory ??
        FileManager.default.temporaryDirectory.appendingPathComponent("fastio-\(UUID())", isDirectory: true))
        .appendingPathComponent("images", isDirectory: true)
    static let shared = ImagePipeline(offlineOnly: usesFixtureImages)

    private let session: URLSession
    private let httpCache: URLCache?
    private let directory: URL

    /// On-disk tier path, shared by the size/clear rows in Advanced settings.
    nonisolated(unsafe) static var diskDirectoryOverride: URL?
    nonisolated static var diskDirectory: URL {
        if let diskDirectoryOverride { return diskDirectoryOverride }
        if usesFixtureImages { return fixtureDirectory }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("fastio/images", isDirectory: true)
    }

    private var memory = DecodedArtworkCache()
    private var decodedEpoch: UInt64 = 0
    /// A decoded-memory purge never invalidates a visible, uncached read.
    private var diskEpoch: UInt64 = 0
    private var suspended = false
    private var expiry: Task<Void, Never>?
    private var pressure: (any DispatchSourceMemoryPressure)?
    private let offlineOnly: Bool
    private let usesPublicDisk: Bool
    private static let idleLifetime: Duration = .seconds(2)
    private static let alternateByteLimit = 16 * 1024 * 1024
    private static let fallbackMaxPixel: CGFloat = 1024
    private static let diskBudget = 500 * 1024 * 1024

    private enum Bytes: Sendable {
        case image(Data)
        case unavailable
        case rejected
    }

    private let byteLoads = ArtworkRequests<Bytes>()
    private let decodedLoads = ArtworkRequests<CGImageBox>()
    // Never join a network-capable request, or retain a decoded disk result.
    private let diskLoads = ArtworkRequests<CGImageBox>(parallelism: 3)
    private var generation = 0
    private var didTrimDisk = false

    init(directory: URL = ImagePipeline.diskDirectory, session: URLSession? = nil, offlineOnly: Bool = false) {
        self.offlineOnly = offlineOnly
        // A caller-supplied session may carry private headers. Its responses
        // and the public encoded tier must not populate one another.
        self.usesPublicDisk = session?.configuration.httpAdditionalHeaders?.isEmpty ?? true
        if let session {
            self.session = session
            self.httpCache = nil
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpMaximumConnectionsPerHost = 4
            config.requestCachePolicy = .returnCacheDataElseLoad
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 60
            config.urlCredentialStorage = nil
            let cache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 0)
            config.urlCache = cache
            self.httpCache = cache
            self.session = URLSession(configuration: config)
        }

        self.directory = directory
        if usesPublicDisk && !offlineOnly {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    // MARK: Public API

    var decodedUsage: DecodedArtworkCache.Usage { memory.usage }

    /// Prevent a late decode from silently re-filling a purged pool. A caller
    /// still on screen may use that image without the cache retaining it.
    func purgeDecoded(includingHTTPMemory: Bool = false) {
        decodedEpoch &+= 1
        expiry?.cancel()
        expiry = nil
        memory.removeAll()
        if includingHTTPMemory { httpCache?.removeAllCachedResponses() }
    }

    func setBrowseSuspended(_ value: Bool) async {
        guard !Task.isCancelled, value != suspended else { return }
        suspended = value
        if value {
            purgeDecoded(includingHTTPMemory: true)
            diskEpoch &+= 1
        }
        // A returning shelf can ask for artwork before the resume reaches
        // this actor. Expand capacity without cancelling that same read.
        await diskLoads.advance(to: diskEpoch, suspended: value)
    }

    func profileChanged() async {
        await reset(clearDisk: false)
    }

    func clearDiskCache() async {
        await reset(clearDisk: true)
    }

    private func reset(clearDisk: Bool) async {
        let previous = generation
        generation &+= 1
        diskEpoch &+= 1
        purgeDecoded(includingHTTPMemory: true)
        if clearDisk && usesPublicDisk && !offlineOnly {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        await diskLoads.advance(to: diskEpoch, suspended: suspended)
        await decodedLoads.cancel(generation: previous)
        await byteLoads.cancel(generation: previous)
    }

    func imageBox(for url: URL, targetSize: CGSize, scale: CGFloat) async -> CGImageBox? {
        guard !Task.isCancelled else { return nil }
        let pixel = Self.pixelSize(for: targetSize, scale: scale)
        let sizedURL = usesPublicDisk ? ImageURLSizer.rewrite(url: url, pixelWidth: pixel) : url
        if offlineOnly {
            return await diskArtwork(for: sizedURL, targetSize: targetSize, scale: scale)
        }
        if usesPublicDisk { ensureTrimScheduled() }
        let key = Self.cacheKey(url: sizedURL, pixel: pixel)
        if let box = memory.value(for: key) { return box }

        let version = generation
        let epoch = decodedEpoch
        let directory = directory
        let publicDisk = usesPublicDisk
        let box = await decodedLoads.run(key: key, generation: version) { [self] in
            guard let bytes = await encodedImage(at: sizedURL, generation: version), !Task.isCancelled else { return nil }
            switch bytes {
            case .image(let data):
                if let decoded = Self.decodeArtwork(data: data, maxPixel: pixel) {
                    return await cache(decoded, key: key, generation: version, epoch: epoch)
                }
            case .rejected: return nil
            case .unavailable: break
            }
            guard publicDisk else { return nil }
            // An offline thumbnail must never poison the original URL's
            // decoded or encoded identity when connectivity returns.
            return Self.localAlternate(for: sizedURL, pixel: pixel, directory: directory)
        }
        return version == generation && !Task.isCancelled ? box : nil
    }

    /// Recommendations and playback read only encoded files. In particular,
    /// a concurrent ordinary request never lends these callers a network job.
    func diskArtwork(for url: URL, targetSize: CGSize, scale: CGFloat) async -> CGImageBox? {
        guard usesPublicDisk, !Task.isCancelled else { return nil }
        let pixel = Self.pixelSize(for: targetSize, scale: scale)
        let version = generation
        let epoch = diskEpoch
        let folder = directory
        let key = Self.cacheKey(url: url, pixel: pixel)
        let result = await diskLoads.run(key: key, generation: version, epoch: epoch,
                                         suspended: suspended, large: pixel > Self.fallbackMaxPixel) {
            Self.readArtwork(for: url, pixel: pixel, directory: folder)
        }
        guard !Task.isCancelled, version == generation, epoch == diskEpoch else { return nil }
        return result
    }

    private static func readArtwork(for url: URL, pixel: CGFloat, directory: URL) -> CGImageBox? {
        guard !Task.isCancelled else { return nil }
        let file = directory.appendingPathComponent(Self.hash(url.absoluteString))
        if let data = Self.localBytes(at: file), !Task.isCancelled,
           let exact = Self.decodeArtwork(data: data, maxPixel: pixel) {
            return Task.isCancelled ? nil : exact
        }
        return Self.localAlternate(for: url, pixel: pixel, directory: directory)
    }

    private static func localAlternate(for url: URL, pixel: CGFloat, directory: URL) -> CGImageBox? {
        for candidate in ImageURLSizer.localTMDBAlternates(for: url, pixelWidth: pixel) {
            guard !Task.isCancelled else { return nil }
            let file = directory.appendingPathComponent(hash(candidate.absoluteString))
            guard let data = localBytes(at: file, limit: alternateByteLimit), !Task.isCancelled,
                  let box = decodeArtwork(data: data, maxPixel: pixel) else { continue }
            return Task.isCancelled ? nil : box
        }
        return nil
    }

    private static func localBytes(at file: URL, limit: Int = Int.max) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              (1...limit).contains(size.intValue),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              data.count <= limit else { return nil }
        return data
    }

    private func encodedImage(at url: URL, generation version: Int) async -> Bytes? {
        guard version == generation, !Task.isCancelled else { return nil }
        let file = directory.appendingPathComponent(Self.hash(url.absoluteString))
        let publicDisk = usesPublicDisk
        return await byteLoads.run(key: url.absoluteString, generation: version) { [session, self] in
            if publicDisk, let data = Self.localBytes(at: file), Self.isImage(data) {
                return .image(data)
            }
            guard !Task.isCancelled else { return nil }
            do {
                var request = URLRequest(url: url)
                let publicAsset = ImageURLSizer.isPublicTMDBAsset(url)
                if publicAsset { request.httpShouldHandleCookies = false }
                let (data, response) = try await session.data(for: request)
                guard !Task.isCancelled else { return nil }
                if publicAsset && response.url != url { return .rejected }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    switch http.statusCode {
                    case 404, 410, 429, 500...599: return .unavailable
                    default: return .rejected
                    }
                }
                guard Self.isImage(data) else { return .unavailable }
                if publicDisk { await save(data, file: file, generation: version) }
                return .image(data)
            } catch let error as URLError {
                switch error.code {
                case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                     .cannotConnectToHost, .dnsLookupFailed, .resourceUnavailable, .dataNotAllowed:
                    return .unavailable
                default: return .rejected
                }
            } catch { return .rejected }
        }
    }

    private static func isImage(_ bytes: Data) -> Bool {
        // A provider can answer 200 with an error document. Never keep that
        // response as the artwork, and recover such files saved by older builds.
        guard !bytes.isEmpty, let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return false }
        return CGImageSourceGetType(source) != nil && CGImageSourceGetCount(source) > 0
    }

    private func save(_ data: Data, file: URL, generation version: Int) {
        guard generation == version, !Task.isCancelled else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func cache(_ box: CGImageBox, key: String, generation version: Int, epoch: UInt64) -> CGImageBox? {
        guard generation == version, !Task.isCancelled else { return nil }
        guard decodedEpoch == epoch, !suspended else { return box }
        memory.insert(box, for: key)
        scheduleExpiry()
        observeMemoryPressure()
        return box
    }

    /// One short-lived task per cache, not one timer per image. Visible
    /// views own their own references and stay on screen during eviction.
    private func scheduleExpiry() {
        guard expiry == nil, memory.usage.count > 0 else { return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: Self.idleLifetime) } catch { return }
            guard !Task.isCancelled, let self else { return }
            await self.expireIdleImages()
        }
    }

    private func expireIdleImages() {
        expiry = nil
        memory.expire(before: ContinuousClock.now - Self.idleLifetime)
        scheduleExpiry()
    }

    private func observeMemoryPressure() {
        guard pressure == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in Task { await self?.purgeDecoded(includingHTTPMemory: true) } }
        pressure = source
        source.activate()
    }

    /// Authenticated and custom posters are never read from the public disk
    /// tier. Identical caller keys cannot substitute different response bytes.
    func imageBox(from data: Data, cacheKey: String, targetSize: CGSize, scale: CGFloat) -> CGImageBox? {
        guard !Task.isCancelled else { return nil }
        let pixel = Self.pixelSize(for: targetSize, scale: scale)
        let key = "private|\(Self.hash(cacheKey))|\(Int(pixel))|\(SHA256.hash(data: data))"
        if let box = memory.value(for: key) { return box }
        guard let box = Self.decodeArtwork(data: data, maxPixel: pixel) else { return nil }
        return cache(box, key: key, generation: generation, epoch: decodedEpoch)
    }

    /// The next hero only needs warm encoded bytes. No invisible slide
    /// should evict the one decoded backdrop on screen.
    func prefetch(urls: [URL], targetSize: CGSize, scale: CGFloat) async {
        guard !offlineOnly, usesPublicDisk, !suspended else { return }
        ensureTrimScheduled()
        let version = generation
        let pixel = Self.pixelSize(for: targetSize, scale: scale)
        for url in urls where url.scheme == "http" || url.scheme == "https" {
            guard !Task.isCancelled, version == generation, !suspended else { return }
            let sized = ImageURLSizer.rewrite(url: url, pixelWidth: pixel)
            _ = await encodedImage(at: sized, generation: version)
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
        guard maxPixel.isFinite, maxPixel > 0 else { return nil }
        return autoreleasepool { decodeThumbnail(data: data, maxPixel: min(4096, maxPixel)) }
    }

    private static func decodeThumbnail(data: Data, maxPixel: CGFloat) -> CGImageBox? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return nil
        }
        if let image = NativeSizeArtwork.decode(source, maxPixel: maxPixel) { return CGImageBox(image) }
        guard !Task.isCancelled else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixel)
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // Keep the eagerly decoded thumbnail, but do not let ImageIO retain
        // an extra decoded source for each size used across multiple rows.
        CGImageSourceRemoveCacheAtIndex(source, 0)
        let count = CGImageSourceGetCount(source)
        guard (2...500).contains(count), data.count <= 16 * 1024 * 1024,
              let type = CGImageSourceGetType(source) as String?,
              ["com.compuserve.gif", "public.png", "org.webmproject.webp"].contains(type) else { return CGImageBox(image) }
        let sequence = CatalogAnimation(data: data, count: count, pixel: min(768, Int(maxPixel)))
        return CGImageBox(image, animation: sequence, encodedBytes: data.count)
    }

    private static func pixelSize(for size: CGSize, scale: CGFloat) -> CGFloat {
        let factor = scale.isFinite ? min(8, max(scale, 1)) : 1
        let longest = max(size.width, size.height) * factor
        guard longest.isFinite, longest > 1 else { return min(4096, fallbackMaxPixel * factor) }
        return min(max(longest.rounded(), 32), 4096)
    }

    private static func cacheKey(url: URL, pixel: CGFloat) -> String {
        "\(url.absoluteString)|\(Int(pixel))"
    }

    private static let hex = Array("0123456789abcdef".utf8)

    private static func hash(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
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
actor ArtworkRequests<Value: Sendable> {
    private struct Key: Hashable { let value: String; let generation: Int }
    private struct Job {
        let id: UUID
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Value?, Never>]
    }
    private struct Pending {
        let key: Key
        let id: UUID
        let priority: TaskPriority
        let large: Bool
        let operation: @Sendable () async -> Value?
    }
    private var jobs: [Key: Job] = [:]
    private let parallelism: Int?
    private var epoch: UInt64 = 0
    private var suspended = false
    private var limit = 0
    private var running = 0
    private var largeRunning = false
    private var pending: [Pending] = []

    /// Ordinary byte and decode requests use the original immediate path.
    /// Only a bounded collection queues work, without a Task per queued key.
    init(parallelism: Int? = nil) {
        self.parallelism = parallelism.map { max(1, $0) }
        limit = self.parallelism ?? 0
    }

    func run(key value: String, generation: Int, epoch: UInt64 = 0, suspended: Bool = false,
             large: Bool = false, operation: @escaping @Sendable () async -> Value?) async -> Value? {
        if parallelism != nil {
            // Actor hops may arrive out of order on a hide, show or profile change.
            advance(to: epoch, suspended: suspended)
            guard epoch == self.epoch else { return nil }
        }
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
                if parallelism != nil {
                    jobs[key] = Job(id: id, task: nil, waiters: [waiter: continuation])
                    let priority = Task.currentPriority
                    let work = Pending(key: key, id: id, priority: priority, large: large, operation: operation)
                    // Preserve arrival order for equal priorities. An expensive
                    // backdrop must leave room for the visible logos and posters.
                    let slot = pending.firstIndex { $0.priority.rawValue < priority.rawValue } ?? pending.endIndex
                    pending.insert(work, at: slot)
                    startAvailable()
                    return
                }
                let task = Task {
                    let result = await operation()
                    finish(key, id: id, result: result)
                }
                jobs[key] = Job(id: id, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { await self.leave(key, waiter: waiter) }
        }
        return Task.isCancelled ? nil : result
    }

    private func startAvailable() {
        while running < limit, let slot = pending.firstIndex(where: { !$0.large || !largeRunning }) {
            let work = pending.remove(at: slot)
            running += 1
            if work.large { largeRunning = true }
            let priority = suspended ? TaskPriority.utility : work.priority
            jobs[work.key]?.task = Task.detached(priority: priority) { [weak self] in
                let value = Task.isCancelled ? nil : await work.operation()
                await self?.completed(work, result: value)
            }
        }
    }

    private func completed(_ work: Pending, result: Value?) {
        // ImageIO can finish a synchronous decode after cancellation. Its
        // slot remains occupied until then, including across epoch changes.
        running -= 1
        if work.large { largeRunning = false }
        finish(work.key, id: work.id, result: result)
        startAvailable()
    }

    private func finish(_ key: Key, id: UUID, result: Value?) {
        guard jobs[key]?.id == id, let job = jobs.removeValue(forKey: key) else { return }
        for waiting in job.waiters.values { waiting.resume(returning: result) }
    }

    private func leave(_ key: Key, waiter: UUID) {
        guard let continuation = jobs[key]?.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: nil)
        guard jobs[key]?.waiters.isEmpty == true, let job = jobs.removeValue(forKey: key) else { return }
        if let task = job.task { task.cancel() }
        else { pending.removeAll { $0.id == job.id } }
    }

    func advance(to next: UInt64, suspended: Bool) {
        guard let parallelism, next >= epoch else { return }
        if next == epoch {
            // A hide always advances the epoch. A late pre-resume request
            // cannot reduce capacity again after this generation resumed.
            if self.suspended && !suspended {
                self.suspended = false
                limit = parallelism
                startAvailable()
            }
            return
        }
        epoch = next
        self.suspended = suspended
        limit = suspended ? 1 : parallelism
        pending.removeAll()
        for job in jobs.values {
            job.task?.cancel()
            for waiting in job.waiters.values { waiting.resume(returning: nil) }
        }
        jobs.removeAll()
    }

    func cancel(generation: Int) {
        if parallelism != nil { pending.removeAll { $0.key.generation == generation } }
        for key in Array(jobs.keys) where key.generation == generation {
            guard let job = jobs.removeValue(forKey: key) else { continue }
            job.task?.cancel()
            for waiting in job.waiters.values { waiting.resume(returning: nil) }
        }
    }
}
