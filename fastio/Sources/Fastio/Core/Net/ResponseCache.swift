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
    private struct DiskEntry<Bytes: Codable>: Codable {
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
    private struct SkipBody: Codable {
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

    private var memory: [String: DiskEntry<Data>] = [:]
    private var memoryOnly: Set<String> = []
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
    init() { fixedDirectory = nil }
    init(directory: URL) { fixedDirectory = directory }
    nonisolated private var directory: URL? { fixedDirectory ?? Self.diskDirectory }

    /// On-disk tier path, shared by the size/clear rows in Advanced settings.
    private static let overrideLock = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
    nonisolated static var diskDirectoryOverride: URL? {
        get { overrideLock.withLock { $0 } }
        set { overrideLock.withLock { $0 = newValue } }
    }
    nonisolated static var diskDirectory: URL? {
        if let diskDirectoryOverride { return diskDirectoryOverride }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("fastio/http", isDirectory: true)
    }

    public func lookup(_ key: String, retainInMemory: Bool = true) -> CachedEntry? {
        let resident = memory[key]
        guard let entry = resident ?? readDisk(key), entry.disposition(at: Date()) == .current else {
            if resident != nil { removeMemoryEntry(key) }
            return nil
        }
        activeDuringTrim?.insert(key)
        if resident == nil && retainInMemory {
            memory[key] = entry
            memoryBytes += entry.data.count
            trim()
        }
        return CachedEntry(data: entry.data, fetchedAt: entry.fetchedAt)
    }

    public func store(_ key: String, data: Data, retainInMemory: Bool = true) {
        let now = Date()
        let entry = DiskEntry(schemaVersion: Self.diskSchemaVersion, expiresAt: Self.expiry(for: key, fetchedAt: now),
                              key: key, fetchedAt: now, data: data)
        activeDuringTrim?.insert(key)
        let saved = writeDisk(entry)
        removeMemoryEntry(key)
        if retainInMemory || !saved {
            memory[key] = entry
            memoryBytes += data.count
            if !saved { memoryOnly.insert(key) }
            trim()
        }
        negatives[key] = nil
    }

    /// While browsing is suspended, discard only responses we saved to disk.
    /// If a write failed the in-memory entry is the only copy.
    func evictMemory() {
        for key in memory.keys where !memoryOnly.contains(key) {
            removeMemoryEntry(key)
        }
    }

    private func removeMemoryEntry(_ key: String) {
        if let entry = memory.removeValue(forKey: key) { memoryBytes -= entry.data.count }
        memoryOnly.remove(key)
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
        if let url = fileURL(key) { try? FileManager.default.removeItem(at: url) }
    }

    /// Drops every in-memory and on-disk response. Stream lists and metadata
    /// are fetched again on the next request.
    public func clearAll() {
        memory.removeAll()
        memoryOnly.removeAll()
        memoryBytes = 0
        negatives.removeAll()
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        TitleIndex.shared.clear()
    }

    // MARK: Disk

    private func fileURL(_ key: String) -> URL? {
        directory?.appendingPathComponent(Self.filename(for: key))
    }

    private static func filename(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }

    private func readDisk(_ key: String) -> DiskEntry<Data>? {
        guard let url = fileURL(key), let stamp = Stamp(url), stamp.size <= Self.diskCap,
              let data = try? Data(contentsOf: url),
              let disk = try? JSONDecoder().decode(DiskEntry<Data>.self, from: data),
              disk.key == key else { return nil }
        return disk
    }

    private func writeDisk(_ entry: DiskEntry<Data>) -> Bool {
        guard let directory, let url = fileURL(entry.key), entry.data.count <= Self.diskCap else { return false }
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(entry)
            guard data.count <= Self.diskCap else { return false }
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func trim() {
        let limit = memoryBytesForTests ?? maxMemoryBytes
        while memory.count > maxMemoryEntries || memoryBytes > limit {
            guard let oldest = memory.min(by: { $0.value.fetchedAt < $1.value.fetchedAt }) else {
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

    func resetForTests() {
        memory.removeAll()
        memoryOnly.removeAll()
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
            activeDuringTrim = Set(memory.keys)
        }
        defer { if cap != nil { activeDuringTrim = nil } }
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
            // Writes replace the file atomically. Recheck identity on the
            // writer's actor with no suspension between checking and unlink.
            guard Self.isDirectory(directory), Stamp(entry.url) == entry.stamp,
                  !memoryOnly.contains(entry.key), Darwin.unlink(entry.url.path) == 0 else { continue }
            if entry.obsolete {
                if memory[entry.key]?.fetchedAt == entry.fetchedAt { removeMemoryEntry(entry.key) }
            } else { excess -= entry.stamp.size }
            count += 1
        }
        return count
    }
}
