import Foundation
import CoreGraphics
import ImageIO
import CryptoKit
import Darwin
import Dispatch
import os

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

/// Nearby Home rows start at utility priority. Sample visibility again as
/// bytes arrive so a row that entered the viewport needn't restart its work.
/// Native strip tiles inherit the row when their MainActor task is created.
final class ArtworkDemand: Sendable {
    @TaskLocal static var current: ArtworkDemand?
    private let visibility = OSAllocatedUnfairLock(initialState: false)
    var visible: Bool { visibility.withLock { $0 } }
    func setVisible(_ value: Bool) { visibility.withLock { $0 = value } }
}

/// One writer per public directory. While an atomic replacement is pending,
/// a second public size or pipeline can reuse the validated bytes. Disk-only
/// and header-bound requests never consult this buffer.
private final class ArtworkDiskWrites: Sendable {
    private struct WeakWriter: Sendable { weak var value: ArtworkDiskWrites? }
    private static let directories = OSAllocatedUnfairLock(initialState: [String: WeakWriter]())
    private static let jobLimit = 24
    private static let byteLimit = 32 * 1024 * 1024

    static func shared(for directory: URL) -> ArtworkDiskWrites {
        let key = directory.standardizedFileURL.path
        return directories.withLock { writers in
            if let writer = writers[key]?.value { return writer }
            writers = writers.filter { $0.value.value != nil }
            let writer = ArtworkDiskWrites()
            writers[key] = WeakWriter(value: writer)
            return writer
        }
    }

    private struct Write: Sendable {
        let file: URL
        let generation: UInt64
        let data: Data
        let beforeCommit: (@Sendable () async -> Void)?
    }

    private struct State: Sendable {
        var generation: UInt64 = 0
        var jobs: [Write] = [] // The first job owns the single writer.
        var bytes = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    // Admission and lookup never acquire this lock or wait for filesystem I/O.
    private let commitLock = NSLock()
    var generation: UInt64 { state.withLock { $0.generation } }
    var count: Int { state.withLock { $0.jobs.count } }

    func pending(_ file: URL, generation: UInt64) -> Data? {
        state.withLock { state in
            guard generation == state.generation else { return nil }
            return state.jobs.first { $0.generation == generation && $0.file == file }?.data
        }
    }

    func enqueue(_ data: Data, file: URL, generation: UInt64, beforeCommit: (@Sendable () async -> Void)?) {
        let start = state.withLock { state in
            // Persistence is best effort. Never block a decoder or spawn
            // another worker to absorb a burst of large downloads.
            guard !Task.isCancelled, generation == state.generation,
                  state.jobs.count < Self.jobLimit, data.count <= Self.byteLimit - state.bytes,
                  !state.jobs.contains(where: { $0.generation == generation && $0.file == file }) else { return false }
            state.jobs.append(Write(file: file, generation: generation, data: data, beforeCommit: beforeCommit))
            state.bytes += data.count
            return state.jobs.count == 1
        }
        if start { Task.detached(priority: .utility) { [self] in await drain() } }
    }

    func invalidate(clearing directory: URL?) {
        commitLock.withLock {
            state.withLock { state in
                state.generation &+= 1
                // A synchronous write can still be running. Count it until
                // it retires, and discard everything queued behind it.
                if let active = state.jobs.first {
                    state.jobs = [active]
                    state.bytes = active.data.count
                }
            }
            if let directory {
                try? FileManager.default.removeItem(at: directory)
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }
    }

    private func drain() async {
        var next = state.withLock { $0.jobs.first }
        while let job = next {
            if job.generation == generation { await persist(job) }
            next = state.withLock { state in
                state.bytes -= state.jobs.removeFirst().data.count
                return state.jobs.first
            }
        }
    }

    private func persist(_ job: Write) async {
        let temporary = job.file.deletingLastPathComponent().appendingPathComponent(".art-\(UUID())")
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: temporary) } }
        do { try job.data.write(to: temporary, options: .withoutOverwriting) }
        catch { return }
        await job.beforeCommit?()
        // Never suspend between checking the generation and replacing the
        // destination. A clear either removes this commit or precedes it.
        committed = commitLock.withLock {
            job.generation == generation && rename(temporary.path, job.file.path) == 0
        }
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
    private let writes: ArtworkDiskWrites?
    private let beforeDiskCommit: (@Sendable () async -> Void)?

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
    private static let idleLifetime: Duration = .seconds(20)
    private static let alternateByteLimit = 16 * 1024 * 1024
    private static let encodedByteLimit = 32 * 1024 * 1024
    private static let diskBudget = 500 * 1024 * 1024

    private enum Bytes: Sendable {
        case image(Data)
        case unavailable
        case rejected
    }

    // Limit the number of compressed bodies waiting to decode, separately
    // from ImageIO. Waiting on a slow host never claims a decode slot.
    private let visibleLoads = ArtworkRequests<CGImageBox>(parallelism: 12, prefetchLimit: 3)
    private let byteLoads = ArtworkRequests<Bytes>(parallelism: 12, prefetchLimit: 2)
    private let decodedLoads = ImagePipeline.decodeQueue()
    // Never join a network-capable request, or retain a decoded disk result.
    private let diskLoads = ArtworkRequests<CGImageBox>(parallelism: 3)
    private var generation = 0
    private var didTrimDisk = false

    /// At most one nearby decode. Leave room for a hero and a visible poster.
    static func decodeQueue() -> ArtworkRequests<CGImageBox> {
        ArtworkRequests<CGImageBox>(parallelism: 3, prefetchLimit: 1)
    }

    init(directory: URL = ImagePipeline.diskDirectory, session: URLSession? = nil, offlineOnly: Bool = false,
         beforeDiskCommit: (@Sendable () async -> Void)? = nil) {
        self.offlineOnly = offlineOnly
        // A caller-supplied session may carry private headers. Its responses
        // and the public encoded tier must not populate one another.
        self.usesPublicDisk = session?.configuration.httpAdditionalHeaders?.isEmpty ?? true
        self.writes = usesPublicDisk && !offlineOnly ? ArtworkDiskWrites.shared(for: directory) : nil
        self.beforeDiskCommit = beforeDiskCommit
        if let session {
            self.session = session
            self.httpCache = nil
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpMaximumConnectionsPerHost = 8
            config.requestCachePolicy = .returnCacheDataElseLoad
            config.timeoutIntervalForRequest = 12
            config.timeoutIntervalForResource = 30
            config.waitsForConnectivity = false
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
    var pendingDiskWrites: Int { writes?.count ?? 0 }

    /// Counts only, so tests can coordinate cancellation without waiting an
    /// arbitrary amount of time, or exposing the bytes of a private image.
    func waiterCounts(for url: URL, targetSize: CGSize, scale: CGFloat) async -> (visible: Int, encoded: Int) {
        let target = ArtworkTarget(size: targetSize, scale: scale)
        let sized = usesPublicDisk ? ImageURLSizer.rewrite(url: url, pixelWidth: CGFloat(target.width)) : url
        let version = generation
        let visible = await visibleLoads.waiterCount(for: Self.cacheKey(url: sized, target: target), generation: version)
        let encoded = await byteLoads.waiterCount(for: sized.absoluteString, generation: version)
        return (visible, encoded)
    }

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
        if value && suspended {
            let version = generation
            await visibleLoads.cancelPrefetch(generation: version)
            await byteLoads.cancelPrefetch(generation: version)
            await decodedLoads.cancelPrefetch(generation: version)
        }
    }

    func profileChanged() async {
        await reset(clearDisk: false)
    }

    func clearDiskCache() async {
        await reset(clearDisk: true)
    }

    private func reset(clearDisk: Bool) async {
        let previous = generation
        writes?.invalidate(clearing: clearDisk ? directory : nil)
        generation &+= 1
        diskEpoch &+= 1
        purgeDecoded(includingHTTPMemory: true)
        await diskLoads.advance(to: diskEpoch, suspended: suspended)
        await visibleLoads.cancel(generation: previous)
        await decodedLoads.cancel(generation: previous)
        await byteLoads.cancel(generation: previous)
    }

    func imageBox(for url: URL, targetSize: CGSize, scale: CGFloat,
                  demand: ArtworkDemand? = ArtworkDemand.current) async -> CGImageBox? {
        guard !Task.isCancelled else { return nil }
        let target = ArtworkTarget(size: targetSize, scale: scale)
        let sized = usesPublicDisk ? ImageURLSizer.rewrite(url: url, pixelWidth: CGFloat(target.width)) : url
        if offlineOnly {
            return await diskArtwork(for: sized, targetSize: targetSize, scale: scale)
        }
        let key = Self.cacheKey(url: sized, target: target)
        if let box = memory.value(for: key) { return box }
        if usesPublicDisk { ensureTrimScheduled() }

        let version = generation
        let epoch = decodedEpoch
        // Capture at admission, before a queued read can outlive a clear by
        // another pipeline sharing this public directory.
        let writeGeneration = writes?.generation
        let demand = usesPublicDisk ? demand : nil
        let nearby = demand?.visible == false
        guard !nearby || !suspended else { return nil }
        // Separate admission lets a foreground copy promote the existing
        // transfer or decode. Both inner queues still share the exact key.
        let admission = nearby ? "nearby|\(key)" : key
        let box = await visibleLoads.run(key: admission, generation: version,
                                          priority: nearby ? .utility : .userInitiated, prefetch: nearby) { [self] in
            await load(sized, target: target, key: key, generation: version, epoch: epoch,
                       writeGeneration: writeGeneration, demand: demand)
        }
        return version == generation && !Task.isCancelled ? box : nil
    }

    private func load(_ url: URL, target: ArtworkTarget, key: String,
                      generation version: Int, epoch: UInt64, writeGeneration: UInt64?,
                      demand: ArtworkDemand?) async -> CGImageBox? {
        guard generation == version, !Task.isCancelled else { return nil }
        // A previous load may have committed between the first lookup and
        // admission to the queue.
        if let hit = memory.value(for: key) { return hit }
        guard let bytes = await encodedImage(at: url, generation: version, writeGeneration: writeGeneration,
                                             prefetch: demand?.visible == false),
              version == generation, !Task.isCancelled else { return nil }
        if case .rejected = bytes { return nil }
        let nearby = demand?.visible == false
        guard !nearby || !suspended else { return nil }
        let folder = directory
        let publicDisk = usesPublicDisk
        return await decodedLoads.run(key: key, generation: version, large: target.large,
                                      priority: nearby ? .utility : .userInitiated, prefetch: nearby) { [self] in
            if let hit = await cachedImage(key, generation: version) { return hit }
            if case .image(let data) = bytes, let box = Self.decodeArtwork(data: data, target: target) {
                return await cache(box, key: key, generation: version, epoch: epoch, prefetch: demand?.visible == false)
            }
            guard publicDisk, !Task.isCancelled else { return nil }
            // An offline alternate must never replace the exact URL's bytes
            // or decoded cache entry when connectivity returns.
            return Self.localAlternate(for: url, target: target, directory: folder)
        }
    }

    /// Recommendations and playback read only encoded files. In particular,
    /// a concurrent ordinary request never lends these callers a network job.
    func diskArtwork(for url: URL, targetSize: CGSize, scale: CGFloat) async -> CGImageBox? {
        guard usesPublicDisk, !Task.isCancelled else { return nil }
        let target = ArtworkTarget(size: targetSize, scale: scale)
        let version = generation
        let epoch = diskEpoch
        let folder = directory
        let key = Self.cacheKey(url: url, target: target)
        let result = await diskLoads.run(key: key, generation: version, epoch: epoch,
                                         suspended: suspended, large: target.large) {
            Self.readArtwork(for: url, target: target, directory: folder)
        }
        guard !Task.isCancelled, version == generation, epoch == diskEpoch else { return nil }
        return result
    }

    private static func readArtwork(for url: URL, target: ArtworkTarget, directory: URL) -> CGImageBox? {
        guard !Task.isCancelled else { return nil }
        let file = directory.appendingPathComponent(Self.hash(url.absoluteString))
        if let data = Self.localBytes(at: file), !Task.isCancelled,
           let exact = Self.decodeArtwork(data: data, target: target) {
            return Task.isCancelled ? nil : exact
        }
        return Self.localAlternate(for: url, target: target, directory: directory)
    }

    private static func localAlternate(for url: URL, target: ArtworkTarget, directory: URL) -> CGImageBox? {
        for candidate in ImageURLSizer.localTMDBAlternates(for: url, pixelWidth: CGFloat(target.width)) {
            guard !Task.isCancelled else { return nil }
            let file = directory.appendingPathComponent(hash(candidate.absoluteString))
            guard let data = localBytes(at: file, limit: alternateByteLimit), !Task.isCancelled,
                  let box = decodeArtwork(data: data, target: target) else { continue }
            return Task.isCancelled ? nil : box
        }
        return nil
    }

    private static func localBytes(at file: URL, limit: Int = encodedByteLimit) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              (1...limit).contains(size.intValue),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              data.count <= limit else { return nil }
        return data
    }

    private func encodedImage(at url: URL, generation version: Int, writeGeneration: UInt64?,
                              prefetch: Bool) async -> Bytes? {
        guard version == generation, writeGeneration == writes?.generation,
              !Task.isCancelled, !prefetch || !suspended else { return nil }
        let publicDisk = usesPublicDisk
        let folder = directory
        let transfer = ArtworkTransfer(limit: Self.encodedByteLimit, visible: !prefetch)
        return await byteLoads.run(key: url.absoluteString, generation: version,
                                   priority: prefetch ? .utility : .userInitiated, prefetch: prefetch,
                                   visibilityChanged: { transfer.setVisible($0) }) { [session, writes, beforeDiskCommit] in
            let file = folder.appendingPathComponent(Self.hash(url.absoluteString))
            if let writeGeneration, let data = writes?.pending(file, generation: writeGeneration) {
                return .image(data)
            }
            if publicDisk, let data = Self.localBytes(at: file), Self.isImage(data) {
                return .image(data)
            }
            guard !Task.isCancelled else { return nil }
            do {
                var request = URLRequest(url: url, timeoutInterval: 12)
                HTTP.prepareForMultiplexing(&request)
                let publicAsset = ImageURLSizer.isPublicTMDBAsset(url)
                if publicAsset { request.httpShouldHandleCookies = false }
                let (data, response) = try await transfer.load(request, using: session)
                guard !Task.isCancelled else { return nil }
                if publicAsset && response.url != url { return .rejected }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    switch http.statusCode {
                    case 404, 410, 429, 500...599: return .unavailable
                    default: return .rejected
                    }
                }
                guard Self.isImage(data) else { return .unavailable }
                if let writeGeneration {
                    writes?.enqueue(data, file: file, generation: writeGeneration, beforeCommit: beforeDiskCommit)
                }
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
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard !bytes.isEmpty, let source = CGImageSourceCreateWithData(bytes as CFData, options) else { return false }
        return CGImageSourceGetType(source) != nil && CGImageSourceGetCount(source) > 0
    }

    private func cache(_ box: CGImageBox, key: String, generation version: Int, epoch: UInt64,
                       prefetch: Bool = false) -> CGImageBox? {
        guard generation == version, !Task.isCancelled else { return nil }
        guard decodedEpoch == epoch, !suspended else { return box }
        memory.insert(box, for: key, prefetch: prefetch)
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
    func imageBox(from data: Data, cacheKey: String, targetSize: CGSize, scale: CGFloat) async -> CGImageBox? {
        guard !Task.isCancelled, !data.isEmpty, data.count <= Self.encodedByteLimit else { return nil }
        let target = ArtworkTarget(size: targetSize, scale: scale)
        let version = generation
        let epoch = decodedEpoch
        let key = await Self.preparePrivateKey(cacheKey, data: data, target: target)
        guard version == generation, !Task.isCancelled else { return nil }
        if let box = memory.value(for: key) { return box }
        let box = await decodedLoads.run(key: key, generation: version, large: target.large,
                                         priority: .userInitiated) { [self] in
            if let hit = await cachedImage(key, generation: version) { return hit }
            guard !Task.isCancelled, let decoded = Self.decodeArtwork(data: data, target: target) else { return nil }
            return await cache(decoded, key: key, generation: version, epoch: epoch)
        }
        return version == generation && !Task.isCancelled ? box : nil
    }

    private func cachedImage(_ key: String, generation version: Int) -> CGImageBox? {
        version == generation ? memory.value(for: key) : nil
    }

    // Retain the original synchronous API for code already isolated to this
    // actor. View requests use the async overload and the shared decode queue.
    @available(*, noasync, message: "Use the asynchronous artwork loader from a task.")
    func imageBox(from data: Data, cacheKey: String, targetSize: CGSize, scale: CGFloat) -> CGImageBox? {
        guard !Task.isCancelled, !data.isEmpty, data.count <= Self.encodedByteLimit else { return nil }
        let target = ArtworkTarget(size: targetSize, scale: scale)
        let key = Self.privateKey(cacheKey, data: data, target: target)
        if let hit = memory.value(for: key) { return hit }
        guard let decoded = Self.decodeArtwork(data: data, target: target) else { return nil }
        return cache(decoded, key: key, generation: generation, epoch: decodedEpoch)
    }

    @concurrent private static func preparePrivateKey(_ key: String, data: Data, target: ArtworkTarget) async -> String {
        privateKey(key, data: data, target: target)
    }

    private static func privateKey(_ key: String, data: Data, target: ArtworkTarget) -> String {
        "private|\(hash(key))|\(target.key)|\(SHA256.hash(data: data))"
    }

    /// The next hero only needs warm encoded bytes. No invisible slide
    /// should evict the one decoded backdrop on screen.
    func prefetch(urls: [URL], targetSize: CGSize, scale: CGFloat) async {
        guard !offlineOnly, usesPublicDisk, !suspended, !Task.isCancelled else { return }
        ensureTrimScheduled()
        let version = generation
        let writeGeneration = writes?.generation
        let target = ArtworkTarget(size: targetSize, scale: scale)
        var seen = Set<URL>()
        await withTaskGroup(of: Void.self) { group in
            var active = 0
            for url in urls where url.scheme == "http" || url.scheme == "https" {
                guard !Task.isCancelled, version == generation, !suspended else { group.cancelAll(); return }
                let sized = ImageURLSizer.rewrite(url: url, pixelWidth: CGFloat(target.width))
                guard seen.insert(sized).inserted, !memory.contains(Self.cacheKey(url: sized, target: target)) else {
                    continue
                }
                if active == 2 { await group.next() } else { active += 1 }
                group.addTask(priority: .utility) { [self] in
                    _ = await encodedImage(at: sized, generation: version, writeGeneration: writeGeneration, prefetch: true)
                }
            }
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
        guard maxPixel.isFinite, maxPixel >= 1 else { return nil }
        let edge = min(4096, maxPixel.rounded(.down))
        return decodeArtwork(data: data, target: ArtworkTarget(size: CGSize(width: edge, height: edge), scale: 1))
    }

    private static func decodeArtwork(data: Data, target: ArtworkTarget) -> CGImageBox? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool { decodeThumbnail(data: data, target: target) }
    }

    private static func decodeThumbnail(data: Data, target: ArtworkTarget) -> CGImageBox? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let maxPixel = CGFloat(target.maxPixel(for: source))
        if let image = NativeSizeArtwork.decode(source, maxPixel: maxPixel) { return CGImageBox(image) }
        guard !Task.isCancelled else { return nil }
        // Disable caching on the source above, and eagerly decode just the
        // thumbnail here so the first display never has to decompress it.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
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

    private static func cacheKey(url: URL, target: ArtworkTarget) -> String {
        "\(url.absoluteString)|\(target.key)"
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

        let resourceKeys = Set(keys)
        var entries: [(URL, Date, Int)] = []
        entries.reserveCapacity(urls.count)
        var total = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: resourceKeys)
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
    private struct Demand: Equatable {
        let priority: TaskPriority
        let prefetch: Bool

        func outranks(_ other: Demand) -> Bool {
            if prefetch != other.prefetch { return !prefetch }
            return priority.rawValue > other.priority.rawValue
        }
    }

    private struct Waiter {
        let demand: Demand
        let continuation: CheckedContinuation<Value?, Never>
    }

    private struct Job {
        let id: UInt64
        var task: Task<Void, Never>?
        var demand: Demand
        let visibilityChanged: (@Sendable (Bool) -> Void)?
        var waiters: [UInt64: Waiter]
    }

    private struct Pending {
        let key: Key
        let id: UInt64
        var demand: Demand
        let large: Bool
        let operation: @Sendable () async -> Value?
    }

    private var jobs: [Key: Job] = [:]
    private let parallelism: Int?
    private let prefetchLimit: Int
    private var serial: UInt64 = 0
    private var epoch: UInt64 = 0
    private var suspended = false
    private var limit: Int
    private var running = 0
    private var prefetchRunning = 0
    private var largeRunning = false
    private var pending: [Pending] = []

    init(parallelism: Int? = nil) {
        self.init(parallelism: parallelism, prefetchLimit: 2)
    }

    init(parallelism: Int?, prefetchLimit: Int) {
        self.parallelism = parallelism.map { max(1, $0) }
        self.prefetchLimit = max(1, prefetchLimit)
        limit = self.parallelism ?? Int.max
    }

    func run(key value: String, generation: Int, epoch: UInt64 = 0, suspended: Bool = false,
             large: Bool = false, operation: @escaping @Sendable () async -> Value?) async -> Value? {
        await run(key: value, generation: generation, epoch: epoch, suspended: suspended, large: large,
                  priority: Task.currentPriority, operation: operation)
    }

    func run(key value: String, generation: Int, epoch: UInt64 = 0, suspended: Bool = false,
             large: Bool = false, priority: TaskPriority, prefetch: Bool = false,
             visibilityChanged: (@Sendable (Bool) -> Void)? = nil,
             operation: @escaping @Sendable () async -> Value?) async -> Value? {
        if parallelism != nil {
            // Actor hops may arrive out of order on a hide, show or profile change.
            advance(to: epoch, suspended: suspended)
            guard epoch == self.epoch else { return nil }
        }
        let key = Key(value: value, generation: generation)
        serial &+= 1
        let waiter = serial
        let demand = Demand(priority: priority, prefetch: prefetch)
        let result: Value? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                let member = Waiter(demand: demand, continuation: continuation)
                if let existing = jobs[key]?.demand {
                    jobs[key]?.waiters[waiter] = member
                    if demand.outranks(existing) { updateDemand(for: key, to: demand) }
                    return
                }
                jobs[key] = Job(id: waiter, task: nil, demand: demand,
                                visibilityChanged: visibilityChanged, waiters: [waiter: member])
                enqueue(Pending(key: key, id: waiter, demand: demand, large: large, operation: operation))
            }
        } onCancel: {
            Task { await self.leave(key, waiter: waiter) }
        }
        return Task.isCancelled ? nil : result
    }

    func waiterCount(for value: String, generation: Int) -> Int {
        jobs[Key(value: value, generation: generation)]?.waiters.count ?? 0
    }

    // A visible tile joining a queued prefetch inherits its existing operation,
    // but no longer waits in the prefetch lane. If it leaves, restore the
    // priority of the remaining callers. Equal priorities retain FIFO order.
    private func updateDemand(for key: Key, to demand: Demand) {
        guard let job = jobs[key], demand != job.demand else { return }
        jobs[key]?.demand = demand
        if demand.prefetch != job.demand.prefetch { job.visibilityChanged?(!demand.prefetch) }
        guard job.task == nil, let slot = pending.firstIndex(where: { $0.id == job.id }) else { return }
        var work = pending.remove(at: slot)
        work.demand = demand
        enqueue(work)
    }

    private func enqueue(_ work: Pending) {
        let slot = pending.firstIndex {
            work.demand.outranks($0.demand) || (work.demand == $0.demand && work.id < $0.id)
        } ?? pending.endIndex
        pending.insert(work, at: slot)
        startAvailable()
    }

    private func startAvailable() {
        while running < limit, let slot = pending.firstIndex(where: {
            (!$0.large || !largeRunning) && (!$0.demand.prefetch || prefetchRunning < prefetchLimit)
        }) {
            let work = pending.remove(at: slot)
            running += 1
            if work.large { largeRunning = true }
            if work.demand.prefetch { prefetchRunning += 1 }
            let priority = suspended ? TaskPriority.utility : work.demand.priority
            jobs[work.key]?.task = Task.detached(priority: priority) { [weak self] in
                let value = Task.isCancelled ? nil : await work.operation()
                await self?.completed(work, result: value)
            }
        }
    }

    private func completed(_ work: Pending, result: Value?) {
        // A synchronous ImageIO call can outlive cancellation. Keep counting
        // its slot until it actually returns, including across epoch changes.
        running -= 1
        if work.large { largeRunning = false }
        if work.demand.prefetch { prefetchRunning -= 1 }
        if jobs[work.key]?.id == work.id, let job = jobs.removeValue(forKey: work.key) {
            for member in job.waiters.values { member.continuation.resume(returning: result) }
        }
        startAvailable()
    }

    private func leave(_ key: Key, waiter: UInt64) {
        guard let member = jobs[key]?.waiters.removeValue(forKey: waiter) else { return }
        member.continuation.resume(returning: nil)
        guard jobs[key]?.waiters.isEmpty == true else {
            if member.demand == jobs[key]?.demand,
               let next = jobs[key]?.waiters.values.max(by: { $1.demand.outranks($0.demand) }) {
                updateDemand(for: key, to: next.demand)
            }
            return
        }
        guard let job = jobs.removeValue(forKey: key) else { return }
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
            for member in job.waiters.values { member.continuation.resume(returning: nil) }
        }
        jobs.removeAll()
    }

    func cancel(generation: Int) {
        pending.removeAll { $0.key.generation == generation }
        for key in Array(jobs.keys) where key.generation == generation {
            guard let job = jobs.removeValue(forKey: key) else { continue }
            job.task?.cancel()
            for member in job.waiters.values { member.continuation.resume(returning: nil) }
        }
    }

    func cancelPrefetch(generation: Int) {
        for key in Array(jobs.keys) where key.generation == generation {
            guard let waiters = jobs[key]?.waiters else { continue }
            for (id, member) in waiters where member.demand.prefetch { leave(key, waiter: id) }
        }
    }
}
