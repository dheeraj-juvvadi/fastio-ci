import Foundation
import CryptoKit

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
        Task.detached(priority: .utility) {
            guard let directory = cache.directory else { return }
            ResponseCache.trimDisk(directory: directory, cap: ResponseCache.diskCap)
        }
        return cache
    }()

    private static let diskCap: Int64 = 200 * 1024 * 1024

    private struct DiskEntry: Codable {
        let key: String
        let fetchedAt: Date
        let data: Data
    }

    private var memory: [String: CachedEntry] = [:]
    private var memoryOnly: Set<String> = []
    private var negatives: [String: Date] = [:]
    private let maxMemoryEntries = 512
    private let maxMemoryBytes = 32 * 1024 * 1024
    private var memoryBytes = 0
    private var memoryBytesForTests: Int?
    private let negativeTTL: TimeInterval = 3 * 60

    nonisolated private var directory: URL? {
        Self.diskDirectory
    }

    /// On-disk tier path, shared by the size/clear rows in Advanced settings.
    nonisolated(unsafe) static var diskDirectoryOverride: URL?
    nonisolated static var diskDirectory: URL? {
        if let diskDirectoryOverride { return diskDirectoryOverride }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("fastio/http", isDirectory: true)
    }

    public func lookup(_ key: String, retainInMemory: Bool = true) -> CachedEntry? {
        if let entry = memory[key] { return entry }
        guard let entry = readDisk(key) else { return nil }
        if retainInMemory {
            memory[key] = entry
            memoryBytes += entry.data.count
            trim()
        }
        return entry
    }

    public func store(_ key: String, data: Data, retainInMemory: Bool = true) {
        let entry = CachedEntry(data: data, fetchedAt: Date())
        let saved = writeDisk(key: key, entry: entry)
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
        guard let directory else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }

    private func readDisk(_ key: String) -> CachedEntry? {
        guard let url = fileURL(key),
              let data = try? Data(contentsOf: url),
              let disk = try? JSONDecoder().decode(DiskEntry.self, from: data),
              disk.key == key else { return nil }
        return CachedEntry(data: disk.data, fetchedAt: disk.fetchedAt)
    }

    private func writeDisk(key: String, entry: CachedEntry) -> Bool {
        guard let directory, let url = fileURL(key) else { return false }
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let disk = DiskEntry(key: key, fetchedAt: entry.fetchedAt, data: entry.data)
            let data = try JSONEncoder().encode(disk)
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

    // MARK: Disk cap

    /// Runs off the actor at launch: drops the oldest files by modification
    /// date until the directory is back under `diskCap` (200 MB).
    private static func trimDisk(directory: URL, cap: Int64) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, date: Date, size: Int64)] = []
        var total: Int64 = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  let date = values.contentModificationDate else { continue }
            let size = Int64(values.fileSize ?? 0)
            entries.append((url, date, size))
            total += size
        }
        guard total > cap else { return }

        for entry in entries.sorted(by: { $0.date < $1.date }) {
            guard total > cap else { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                total -= entry.size
            }
        }
    }
}
