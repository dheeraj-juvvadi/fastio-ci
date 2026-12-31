import Foundation
import CryptoKit
import Darwin
import os

// MARK: - Persistent response cache
//
// Keyed by the exact request URL. JSON blobs carry their fetch date so callers
// can implement stale-while-revalidate and serve stale on error. Disk lives in
// ~/Library/Caches/fastio/http so Home renders immediately after launch.

public enum CacheKind: Sendable {
    case catalog
    case meta
    case streams
    case manifest
    case checkCached
    case requestLink
    case general

    // Catalogs and metadata are already kept as parsed items by the views.
    // Leave their encoded copies on disk, including for stale fallback.
    var keepsEncodedBytesInMemory: Bool {
        switch self {
        case .catalog, .meta: false
        default: true
        }
    }

    public var ttl: TimeInterval {
        switch self {
        case .catalog: return 6 * 3600
        case .meta: return 24 * 3600
        case .streams: return 3 * 60
        case .manifest: return 3600
        case .checkCached: return 3600
        case .requestLink: return 2 * 3600 + 15 * 60
        case .general: return 15 * 60
        }
    }
}

public struct CachedEntry: Sendable {
    public let data: Data
    public let fetchedAt: Date

    public init(data: Data, fetchedAt: Date) {
        self.data = data
        self.fetchedAt = fetchedAt
    }

    public func isFresh(ttl: TimeInterval) -> Bool {
        Date().timeIntervalSince(fetchedAt) < ttl
    }
}

public actor ResponseCache {
    public static let shared: ResponseCache = {
        let cache = ResponseCache()
        if let directory = cache.directory {
            Task.detached(priority: .utility) {
                await cache.maintain(directory: directory, now: Date(), cap: ResponseCache.diskCap)
            }
        }
        return cache
    }()

    private static let diskCap: Int64 = 200 * 1024 * 1024

    static let diskSchemaVersion = 1

    // The original, untagged envelope is compatible with v1. A hard expiry
    // is separate from freshness: addons can still serve stale data offline.
    private struct DiskEntry<Bytes: Codable & Sendable>: Codable, Sendable {
        let schemaVersion: Int?
        let expiresAt: Date?
        let key: String
        let fetchedAt: Date
        let data: Bytes

        func disposition(at now: Date) -> Disposition {
            let schema = schemaVersion ?? 1
            let namespace = ResponseCache.namespaceVersion(key)
            // A downgrade must leave data from the newer app alone.
            if schema > ResponseCache.diskSchemaVersion || namespace > 1 { return .future }
            if schema < ResponseCache.diskSchemaVersion || namespace < 1 { return .obsolete }
            let expiry = expiresAt ?? ResponseCache.expiry(for: key, fetchedAt: fetchedAt)
            return now >= expiry ? .obsolete : .current
        }
    }

    // The maintenance pass never base64-decodes the body of a response.
    private struct SkipBody: Codable, Sendable {
        init(from decoder: Decoder) {}
    }

    private enum Disposition { case current, obsolete, future }

    private static func namespaceVersion(_ key: String) -> Int {
        // Only Fastio-owned key prefixes are versioned. An addon URL can
        // legitimately contain "/v0/" or "tmdb:v0:" anywhere in it.
        let prefixes: [(String, Character)] = [("tmdb:v", ":"), ("scene-v", "/"), ("timeline-v", "/")]
        for (prefix, separator) in prefixes where key.hasPrefix(prefix) {
            let suffix = key.dropFirst(prefix.count)
            let digits = suffix.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, suffix.dropFirst(digits.count).first == separator else { return 1 }
            return Int(digits) ?? Int.max
        }
        return 1
    }

    private static func expiry(for key: String, fetchedAt: Date) -> Date {
        let lifetime: TimeInterval
        if key.hasPrefix("scene-v1/") || key.hasPrefix("timeline-v1/") { lifetime = 86_400 }
        else if key.hasPrefix("torbox:cached:") { lifetime = CacheKind.checkCached.ttl }
        else if key.hasPrefix("torbox:requestdl:") { lifetime = CacheKind.requestLink.ttl }
        else if key.hasPrefix("title-ratings/") { lifetime = CacheKind.meta.ttl }
        else if isStreamListing(key) { lifetime = CacheKind.streams.ttl }
        // Catalogs, metadata and For You artwork are useful offline beyond
        // their ordinary refresh interval. Keep a bounded fallback window.
        else { lifetime = 30 * 86_400 }
        return fetchedAt.addingTimeInterval(lifetime)
    }

    private static func isStreamListing(_ key: String) -> Bool {
        guard key.contains("/stream/"), let url = URLComponents(string: key),
              url.scheme == "https" || url.scheme == "http", url.host != nil else { return false }
        let tail = url.percentEncodedPath.split(separator: "/").suffix(3)
        guard tail.count == 3, tail.first == "stream", tail.last?.hasSuffix(".json") == true,
              let type = tail.dropFirst().first else { return false }
        return MediaType(rawValue: String(type)) != nil
    }

    // A generation is an identity, not a timestamp. Reads, writes and resident
    // entries hold it only as long as they need to notice a replacement.
    private final class Generation: Sendable {}

    private struct Response: Sendable {
        let entry: DiskEntry<Data>
        let generation: Generation
    }

    private var memory: [String: Response] = [:]
    private var memoryEpoch: UInt64 = 0
    private var accessClock: UInt64 = 0
    private var lastAccess: [String: UInt64] = [:]
    private var reads: [String: (generation: Generation, task: Task<DiskEntry<Data>?, Never>)] = [:]
    // Includes disk-only reads made during the launch scan. Do not evict
    // these to meet the size budget while the app is using them.
    private var activeDuringTrim: Set<String>?
    private var negatives: [String: Date] = [:]
    private let maxMemoryEntries = 512
    private let maxMemoryBytes = 32 * 1024 * 1024
    private var memoryBytes = 0
    private var memoryBytesForTests: Int?
    private let negativeTTL: TimeInterval = 3 * 60

    private let fixedDirectory: URL?
    private let waitForDisk: Bool
    private let beforeDiskCommit: (@Sendable () async -> Void)?
    private var boundWriter: (directory: URL?, writer: DiskWrites)?

    init() {
        fixedDirectory = nil
        waitForDisk = false
        beforeDiskCommit = nil
    }

    // Existing explicit-directory callers inspect the envelope as soon as
    // store returns. They can await persistence without occupying the actor.
    init(directory: URL) {
        self.init(directory: directory, waitForDisk: true)
    }

    init(directory: URL, waitForDisk: Bool = false, beforeDiskCommit: (@Sendable () async -> Void)? = nil) {
        fixedDirectory = directory
        self.waitForDisk = waitForDisk
        self.beforeDiskCommit = beforeDiskCommit
    }

    nonisolated private var directory: URL? { fixedDirectory ?? Self.diskDirectory }

    private var writes: DiskWrites {
        let directory = self.directory
        if let boundWriter, boundWriter.directory == directory { return boundWriter.writer }
        let writer = DiskWrites.shared(for: directory)
        boundWriter = (directory, writer)
        return writer
    }

    /// On-disk tier path, shared by the size/clear rows in Advanced settings.
    private static let overrideLock = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
    nonisolated static var diskDirectoryOverride: URL? {
        get { overrideLock.withLock { $0 } }
        set { overrideLock.withLock { $0 = newValue } }
    }
    private static let defaultDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("fastio/http", isDirectory: true)
    nonisolated static var diskDirectory: URL? { diskDirectoryOverride ?? defaultDirectory }

    public func lookup(_ key: String, retainInMemory: Bool = true) async -> CachedEntry? {
        let writer = writes
        let epoch = memoryEpoch
        while true {
            let response: Response
            if let resident = memory[key], writer.isCurrent(key, resident.generation) {
                response = resident
            } else {
                removeMemoryEntry(key)
                switch writer.source(for: key) {
                case .pending(let pending):
                    response = pending
                case .disk(let generation):
                    guard let directory = boundWriter?.directory else { return nil }
                    activeDuringTrim?.insert(key)
                    let entry = await readDisk(key, in: directory, generation: generation)
                    guard self.directory == directory, boundWriter?.writer === writer else { return nil }
                    // A store, clear or prune can run while the file is decoded.
                    guard writer.isCurrent(key, generation) else { continue }
                    guard let entry else { return nil }
                    response = Response(entry: entry, generation: generation)
                case .missing:
                    return nil
                }
            }
            let entry = response.entry
            guard entry.disposition(at: Date()) == .current else {
                removeMemoryEntry(key)
                return nil
            }
            activeDuringTrim?.insert(key)
            accessClock &+= 1
            // A decode that started before suspension can serve its caller
            // without refilling the memory the app just released.
            if memory[key] != nil || (retainInMemory && memoryEpoch == epoch) {
                remember(response, access: accessClock)
            }
            return CachedEntry(data: entry.data, fetchedAt: entry.fetchedAt)
        }
    }

    public func store(_ key: String, data: Data, retainInMemory: Bool = true) async {
        let now = Date()
        let entry = DiskEntry(schemaVersion: Self.diskSchemaVersion, expiresAt: Self.expiry(for: key, fetchedAt: now),
                              key: key, fetchedAt: now, data: data)
        activeDuringTrim?.insert(key)
        accessClock &+= 1
        let writer = writes
        let response = Response(entry: entry, generation: Generation())
        let queued = writer.enqueue(response, owner: self, access: accessClock, beforeCommit: beforeDiskCommit)
        removeMemoryEntry(key)
        if retainInMemory || !queued { remember(response, access: accessClock) }
        negatives[key] = nil
        if queued && waitForDisk { await writer.flush() }
    }

    private func remember(_ response: Response, access: UInt64) {
        let key = response.entry.key
        if memory[key] == nil {
            memory[key] = response
            memoryBytes += response.entry.data.count
        }
        lastAccess[key] = access
        trim()
    }

    private func writeFailed(_ response: Response, writer: DiskWrites, access: UInt64) {
        let key = response.entry.key
        guard boundWriter?.writer === writer, writer.isCurrent(key, response.generation), memory[key] == nil else { return }
        remember(response, access: access)
    }

    /// While browsing is suspended, discard only responses we saved to disk.
    /// Both pending writes and failures still depend on their in-memory copy.
    func evictMemory() {
        memoryEpoch &+= 1
        let writer = writes
        for (key, response) in memory where !writer.memoryOnly(key, response.generation) {
            removeMemoryEntry(key)
        }
    }

    private func removeMemoryEntry(_ key: String) {
        if let response = memory.removeValue(forKey: key) { memoryBytes -= response.entry.data.count }
        lastAccess[key] = nil
    }

    /// Short negative cache so one dead addon is not retried on every open.
    public func markFailure(_ key: String) {
        negatives[key] = Date()
    }

    public func isNegative(_ key: String) -> Bool {
        guard let at = negatives[key] else { return false }
        if Date().timeIntervalSince(at) < negativeTTL { return true }
        negatives[key] = nil
        return false
    }

    public func clearNegative(_ key: String) {
        negatives[key] = nil
    }

    public func invalidate(_ key: String) {
        removeMemoryEntry(key)
        negatives[key] = nil
        writes.invalidate(key)
    }

    /// Drops every in-memory and on-disk response. Stream lists and metadata
    /// are fetched again on the next request.
    public func clearAll() {
        memoryEpoch &+= 1
        memory.removeAll()
        lastAccess.removeAll()
        memoryBytes = 0
        negatives.removeAll()
        writes.clear()
        TitleIndex.shared.clear()
    }

    // MARK: Disk

    private static func filename(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }

    // Concurrent cold misses for a key share one decode. A new generation
    // must never join an older read that's still finishing.
    private func readDisk(_ key: String, in directory: URL, generation: Generation) async -> DiskEntry<Data>? {
        if let read = reads[key], read.generation === generation { return await read.task.value }
        let task = Task.detached { Self.decodeFile(key, in: directory) }
        reads[key] = (generation, task)
        let entry = await task.value
        if reads[key]?.generation === generation { reads[key] = nil }
        return entry
    }

    private static func decodeFile(_ key: String, in directory: URL) -> DiskEntry<Data>? {
        let url = directory.appendingPathComponent(filename(for: key))
        guard isDirectory(directory), let stamp = Stamp(url), stamp.size <= diskCap,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let disk = try? JSONDecoder().decode(DiskEntry<Data>.self, from: data),
              disk.key == key else { return nil }
        return disk
    }

    // One utility task per directory, including across short-lived SceneArchives.
    // Admission and RAM hits never take the filesystem commit lock.
    private final class DiskWrites: Sendable {
        private struct WeakWriter: Sendable { weak var value: DiskWrites? }
        private static let directories = OSAllocatedUnfairLock(initialState: [String: WeakWriter]())
        private static let entryLimit = 64
        private static let byteLimit = 24 * 1024 * 1024

        static func shared(for directory: URL?) -> DiskWrites {
            guard let directory else { return DiskWrites(directory: nil) }
            let key = directory.standardizedFileURL.path
            if let writer = directories.withLock({ $0[key]?.value }) { return writer }
            let writer = DiskWrites(directory: directory)
            return directories.withLock { writers in
                if let existing = writers[key]?.value { return existing }
                writers = writers.filter { $0.value.value != nil }
                writers[key] = WeakWriter(value: writer)
                return writer
            }
        }

        enum Source: Sendable {
            case pending(Response)
            case disk(Generation)
            case missing
        }

        private struct PendingWrite: Sendable {
            let response: Response
            let sequence: UInt64
            weak var owner: ResponseCache?
            let access: UInt64
            let beforeCommit: (@Sendable () async -> Void)?
        }

        // The registry doesn't retain payloads or keep tombstones for every
        // URL ever visited. A reader holds its generation through disk decode.
        private struct Binding: Sendable {
            weak var generation: Generation?
            var saved: Bool
        }

        private struct State: Sendable {
            var bindings: [String: Binding] = [:]
            var pendingWrites: [String: PendingWrite] = [:]
            var queue: [String] = []
            var active: PendingWrite?
            var bytes = 0
            var running = false
            var sequence: UInt64 = 0
            var flushes: [(through: UInt64, done: CheckedContinuation<Void, Never>)] = []
            var changes = 0

            mutating func bind(_ key: String, _ generation: Generation, saved: Bool) {
                changes += 1
                if changes == 256 {
                    bindings = bindings.filter { $0.value.generation != nil }
                    changes = 0
                }
                bindings[key] = Binding(generation: generation, saved: saved)
            }

            mutating func discard(_ key: String) {
                // A superseded active job still occupies its budget until it
                // releases its staged bytes, even after invalidation or clear.
                if let old = pendingWrites.removeValue(forKey: key),
                   old.response.generation !== active?.response.generation {
                    queue.removeAll { $0 == key }
                    bytes -= old.response.entry.data.count
                }
                bindings[key] = nil
            }
        }

        private let directory: URL?
        private let blockedAtOpen: Bool
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let commitLock = NSLock()

        private init(directory: URL?) {
            self.directory = directory
            // Detect a regular file in place of the directory once, before
            // admitting disk-only entries. A missing directory is creatable.
            blockedAtOpen = Self.blocked(directory)
        }

        private static func blocked(_ directory: URL?) -> Bool {
            guard let directory else { return true }
            var info = stat()
            return lstat(directory.path, &info) == 0 && info.st_mode & S_IFMT != S_IFDIR
        }

        func source(for key: String) -> Source {
            state.withLock { state in
                if let job = state.pendingWrites[key] { return .pending(job.response) }
                if let binding = state.bindings[key], let generation = binding.generation {
                    return binding.saved ? .disk(generation) : .missing
                }
                let generation = Generation()
                state.bind(key, generation, saved: true)
                return .disk(generation)
            }
        }

        func isCurrent(_ key: String, _ generation: Generation) -> Bool {
            state.withLock { $0.bindings[key]?.generation === generation }
        }

        func memoryOnly(_ key: String, _ generation: Generation) -> Bool {
            state.withLock { state in
                guard let binding = state.bindings[key] else { return false }
                return binding.generation === generation && !binding.saved
            }
        }

        func enqueue(_ response: Response, owner: ResponseCache, access: UInt64,
                     beforeCommit: (@Sendable () async -> Void)?) -> Bool {
            let key = response.entry.key, size = response.entry.data.count
            let available = !blockedAtOpen || !Self.blocked(directory)
            return state.withLock { state in
                state.discard(key)
                state.bind(key, response.generation, saved: false)
                guard available, state.queue.count + (state.active == nil ? 0 : 1) < Self.entryLimit,
                      size <= Self.byteLimit - state.bytes else { return false }
                state.sequence &+= 1
                state.pendingWrites[key] = PendingWrite(response: response, sequence: state.sequence, owner: owner,
                                                       access: access, beforeCommit: beforeCommit)
                state.queue.append(key)
                state.bytes += size
                if !state.running {
                    state.running = true
                    Task.detached(priority: .utility) { [self] in await drain() }
                }
                return true
            }
        }

        func flush() async {
            // A busy directory needn't become idle. Only wait for work
            // admitted through this point, including any cancelled active job.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                state.withLock { state in
                    if state.running { state.flushes.append((state.sequence, done)) }
                    else { done.resume() }
                }
            }
        }

        private func next() -> PendingWrite? {
            state.withLock { state in
                if state.queue.isEmpty {
                    state.running = false
                } else {
                    let key = state.queue.removeFirst()
                    state.active = state.pendingWrites[key]
                }
                while let first = state.flushes.first {
                    if let active = state.active, active.sequence <= first.through { break }
                    state.flushes.removeFirst().done.resume()
                }
                return state.active
            }
        }

        private func drain() async {
            while let job = next() {
                let response = job.response, key = response.entry.key
                let saved = await persist(job)
                if !saved, isCurrent(key, response.generation) {
                    // Keep the pending copy visible until the actor has taken
                    // ownership of a failed disk-only response.
                    await job.owner?.writeFailed(response, writer: self, access: job.access)
                }
                state.withLock { state in
                    state.bytes -= response.entry.data.count
                    state.active = nil
                    guard state.pendingWrites[key]?.response.generation === response.generation else { return }
                    state.bindings[key]?.saved = saved
                    state.pendingWrites[key] = nil
                }
            }
        }

        private func persist(_ job: PendingWrite) async -> Bool {
            let entry = job.response.entry, generation = job.response.generation
            guard let directory, isCurrent(entry.key, generation),
                  let bytes = try? JSONEncoder().encode(entry), bytes.count <= ResponseCache.diskCap else { return false }
            if !ResponseCache.isDirectory(directory) {
                let created = commitLock.withLock {
                    guard isCurrent(entry.key, generation) else { return false }
                    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    return ResponseCache.isDirectory(directory)
                }
                guard created else { return false }
            }
            let file = directory.appendingPathComponent(ResponseCache.filename(for: entry.key))
            let temporary = directory.appendingPathComponent(".response-\(UUID())")
            var committed = false
            defer { if !committed { try? FileManager.default.removeItem(at: temporary) } }
            do { try bytes.write(to: temporary, options: .withoutOverwriting) }
            catch { return false }
            await job.beforeCommit?()
            committed = commitLock.withLock {
                isCurrent(entry.key, generation) && Darwin.rename(temporary.path, file.path) == 0
            }
            return committed
        }

        func invalidate(_ key: String) {
            commitLock.withLock {
                if let url = directory?.appendingPathComponent(ResponseCache.filename(for: key)) {
                    try? FileManager.default.removeItem(at: url)
                }
                state.withLock { $0.discard(key) }
            }
        }

        func clear() {
            commitLock.withLock {
                if let directory { try? FileManager.default.removeItem(at: directory) }
                state.withLock { state in
                    state.bindings.removeAll()
                    state.pendingWrites.removeAll()
                    state.queue.removeAll()
                    state.bytes = state.active?.response.entry.data.count ?? 0
                }
            }
        }

        func removeIfUnchanged(_ candidate: Candidate) -> Bool {
            commitLock.withLock {
                guard let directory, ResponseCache.isDirectory(directory), Stamp(candidate.url) == candidate.stamp,
                      state.withLock({ state in
                          guard let binding = state.bindings[candidate.key] else { return true }
                          return binding.generation == nil || binding.saved
                      }), Darwin.unlink(candidate.url.path) == 0 else { return false }
                state.withLock { state in
                    // A replacement may have been enqueued during unlink.
                    if state.bindings[candidate.key]?.saved == true { state.bindings[candidate.key] = nil }
                }
                return true
            }
        }
    }

    private func trim() {
        let limit = memoryBytesForTests ?? maxMemoryBytes
        while memory.count > maxMemoryEntries || memoryBytes > limit {
            guard let oldest = lastAccess.min(by: { $0.value < $1.value }) else {
                break
            }
            removeMemoryEntry(oldest.key)
        }
    }

    /// Test hooks: a tiny cap keeps the eviction test allocation-free.
    func setMemoryLimitForTests(_ bytes: Int) {
        memoryBytesForTests = max(1, bytes)
        trim()
    }

    var memoryBytesCountForTests: Int { memoryBytes }
    var memoryEntryCountForTests: Int { memory.count }

    func isResidentForTests(_ key: String) -> Bool { memory[key] != nil }

    func flushDiskWrites() async { await writes.flush() }

    func resetForTests() async {
        await flushDiskWrites()
        memoryEpoch &+= 1
        memory.removeAll()
        lastAccess.removeAll()
        accessClock = 0
        negatives.removeAll()
        memoryBytes = 0
        memoryBytesForTests = nil
    }

    // MARK: Disk maintenance

    /// Settings removes obsolete entries only. At launch we also enforce
    /// the size budget, oldest first, excluding active responses.
    @discardableResult
    func pruneDisk(now: Date = Date(), cap: Int64? = nil) async -> Int {
        guard let directory else { return 0 }
        return await maintain(directory: directory, now: now, cap: cap)
    }

    private struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let modified: Int
        let nanoseconds: Int
        let size: Int64

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_flags & UInt32(SF_DATALESS) == 0, info.st_nlink == 1 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            modified = Int(info.st_mtimespec.tv_sec)
            nanoseconds = Int(info.st_mtimespec.tv_nsec)
            size = info.st_size
        }
    }

    private struct Candidate: Sendable {
        let url: URL
        let stamp: Stamp
        let key: String
        let fetchedAt: Date
        let obsolete: Bool
    }

    private struct Scan: Sendable {
        var candidates: [Candidate] = []
        var excessBytes: Int64 = 0
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    private static func candidate(at url: URL, now: Date, decoder: JSONDecoder) -> Candidate? {
        let name = url.lastPathComponent
        guard name.utf8.count == 69, name.hasSuffix(".json"), name.prefix(64).allSatisfy(\.isHexDigit),
              let stamp = Stamp(url), stamp.size > 0, stamp.size <= diskCap,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let header = try? decoder.decode(DiskEntry<SkipBody>.self, from: data),
              filename(for: header.key) == name else { return nil }
        let disposition = header.disposition(at: now)
        guard disposition != .future else { return nil }
        return Candidate(url: url, stamp: stamp, key: header.key, fetchedAt: header.fetchedAt,
                         obsolete: disposition == .obsolete)
    }

    @concurrent private static func scan(_ directory: URL, now: Date, cap: Int64?) async -> Scan {
        guard isDirectory(directory), let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return Scan() }
        let decoder = JSONDecoder()
        var scan = Scan(), current: [Candidate] = []
        var total: Int64 = 0
        for url in files {
            if Task.isCancelled { return Scan() }
            let entry = autoreleasepool { candidate(at: url, now: now, decoder: decoder) }
            guard let entry else { continue }
            if entry.obsolete { scan.candidates.append(entry) }
            else if cap != nil {
                total += entry.stamp.size
                current.append(entry)
            }
        }
        if let cap, total > max(0, cap) {
            scan.excessBytes = total - max(0, cap)
            current.sort {
                ($0.stamp.modified, $0.stamp.nanoseconds) < ($1.stamp.modified, $1.stamp.nanoseconds)
            }
            scan.candidates.append(contentsOf: current)
        }
        return scan
    }

    @discardableResult
    private func maintain(directory: URL, now: Date, cap: Int64?) async -> Int {
        if cap != nil {
            guard activeDuringTrim == nil else { return 0 }
            activeDuringTrim = Set(memory.keys).union(reads.keys)
        }
        defer { if cap != nil { activeDuringTrim = nil } }
        let writer = DiskWrites.shared(for: directory)
        await writer.flush()
        guard !Task.isCancelled, self.directory == directory else { return 0 }
        let scan = await Self.scan(directory, now: now, cap: cap)
        var excess = scan.excessBytes
        var count = 0
        for (index, entry) in scan.candidates.enumerated() {
            if index.isMultiple(of: 16) { await Task.yield() }
            guard !Task.isCancelled, self.directory == directory else { break }
            if !entry.obsolete {
                guard excess > 0 else { break }
                guard entry.fetchedAt < now, activeDuringTrim?.contains(entry.key) != true else { continue }
            }
            // Recheck identity and unlink under the same lock as replacement.
            guard writer.removeIfUnchanged(entry) else { continue }
            if entry.obsolete {
                if memory[entry.key]?.entry.fetchedAt == entry.fetchedAt { removeMemoryEntry(entry.key) }
            } else { excess -= entry.stamp.size }
            count += 1
        }
        return count
    }
}
