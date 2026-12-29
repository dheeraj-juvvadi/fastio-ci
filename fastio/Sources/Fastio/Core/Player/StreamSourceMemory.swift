import Foundation
import Darwin
import os

/// One pending snapshot per destination. Encoding and atomic replacement
/// happen on the same ordered queue Settings drains on app termination.
/// A write already in progress finishes before a newer snapshot or deletion.
final class PlaybackCacheWriter: Sendable {
    private typealias Operation = @Sendable () -> Void
    private let pending = OSAllocatedUnfairLock(initialState: [URL: Operation]())

    func write<Value: Encodable & Sendable>(_ value: Value, to file: URL) {
        schedule(file) {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    func removeProfileFile(_ file: URL) async {
        schedule(file) {
            try? FileManager.default.removeItem(at: file)
            _ = rmdir(file.deletingLastPathComponent().path)
        }
        await flush()
    }

    private func schedule(_ file: URL, operation: @escaping Operation) {
        pending.withLock { jobs in
            guard jobs.updateValue(operation, forKey: file) == nil else { return }
            PersistenceWriter.shared.enqueue { [self] in
                let job = pending.withLock { $0.removeValue(forKey: file) }
                job?()
            }
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            PersistenceWriter.shared.enqueue { continuation.resume() }
        }
    }
}

struct RememberedStreamSource: Codable, Equatable, Sendable {
    let itemID: String
    let mediaType: String
    let season: Int?
    let episode: Int?
    let addonID: UUID?
    let addonManifest: String
    let addonName: String
    var stream: Stream
    var rememberedAt: Date
    var linkAt: Date?
    var fingerprint: StreamSourceFingerprint? = nil
    var lastUsedAt: Date? = nil
    var videoID: String? = nil

    func matches(_ candidate: Stream) -> Bool {
        if let hash = stream.infoHash, !hash.isEmpty, let other = candidate.infoHash, !other.isEmpty {
            guard let normalized = ResolvedPlaybackFile.normalizedHash(hash),
                  ResolvedPlaybackFile.normalizedHash(other) == normalized,
                  candidate.debridFileIdx == stream.debridFileIdx,
                  candidate.exactSizeBytes == stream.exactSizeBytes else { return false }
            if stream.debridFileIdx != nil { return true }
            // Same-sized pack members are common. Require the actual filename
            // or an identical transport when both addon indices are absent.
            if let filename = stream.behaviorHints?.filename?.trimmingCharacters(in: .whitespacesAndNewlines),
               !filename.isEmpty {
                return candidate.behaviorHints?.filename?.trimmingCharacters(in: .whitespacesAndNewlines) == filename
            }
            guard let link = QuickStart.linkURL(stream) else { return false }
            return QuickStart.linkURL(candidate) == link
        }
        if releaseFingerprint.matches(StreamSourceFingerprint(stream: candidate)) { return true }
        return stream.url.map { !$0.isEmpty && candidate.url == $0 } ?? false
    }
}

actor StreamSourceMemory {
    // The app drains PersistenceWriter on shutdown. Standalone stores retain
    // the existing guarantee that an awaited remember survives an immediate reload.
    static let shared = StreamSourceMemory(waitForCommit: false)
    static let didRemember = Notification.Name("Fastio.StreamSourceMemory.didRemember")

    struct Change: Sendable {
        let itemID: String
        let mediaType: String
        let profileID: UUID
    }
    private let lifetime: TimeInterval = 180 * 24 * 3600
    private var loaded: Set<UUID> = []
    private var profiles: [UUID: [RememberedStreamSource]] = [:]
    /// Deleted profiles: a late `remember` (a playback confirmed after the
    /// deletion) never recreates their file, and lookups answer nothing.
    private var removed: Set<UUID> = []
    private let directory: URL
    private let now: @Sendable () -> Date
    private let writer = PlaybackCacheWriter()
    private let waitForCommit: Bool

    init(directory: URL = StoreLocation.directory, waitForCommit: Bool = true,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.waitForCommit = waitForCommit
        self.now = now
    }

    func remember(_ scored: ScoredStream, item: MediaItem, video: Video?, profileID: UUID,
                  linkMintedAt: Date? = nil, hasOriginalVideoID: Bool = true) async {
        guard let manifest = scored.addonBase, !removed.contains(profileID) else { return }
        load(profileID)
        let date = now()
        var entries = (profiles[profileID] ?? []).filter { date.timeIntervalSince($0.rememberedAt) < lifetime }
        entries.removeAll { $0.itemID == item.id && $0.mediaType == item.type.rawValue }
        entries.insert(RememberedStreamSource(itemID: item.id, mediaType: item.type.rawValue,
            season: video?.season, episode: video?.episode, addonID: scored.addonID,
            addonManifest: manifest, addonName: scored.addonName, stream: scored.stream,
            rememberedAt: date, linkAt: scored.stream.url == nil ? nil : (linkMintedAt ?? date),
            fingerprint: StreamSourceFingerprint(stream: scored.stream), lastUsedAt: date, videoID: hasOriginalVideoID ? video?.id : nil), at: 0)
        let snapshot = Array(entries.prefix(200))
        profiles[profileID] = snapshot
        writer.write(snapshot, to: file(profileID))
        NotificationCenter.default.post(name: Self.didRemember,
            object: Change(itemID: item.id, mediaType: item.type.rawValue, profileID: profileID))
        if waitForCommit { await writer.flush() }
    }

    /// Keep the legacy in-memory LRU behavior. A confirmed play persists the
    /// accumulated order. Reading or expiring a row never rewrites the profile.
    func source(itemID: String, mediaType: String, profileID: UUID) -> RememberedStreamSource? {
        guard let index = selectedIndex(itemID: itemID, mediaType: mediaType, profileID: profileID),
              var entry = profiles[profileID]?[index] else { return nil }
        entry.lastUsedAt = now()
        profiles[profileID]?.remove(at: index)
        profiles[profileID]?.insert(entry, at: 0)
        return entry
    }

    /// A display lookup that leaves the source's last-used time and disk record alone.
    func selectedSource(itemID: String, mediaType: String, profileID: UUID) -> RememberedStreamSource? {
        guard let index = selectedIndex(itemID: itemID, mediaType: mediaType, profileID: profileID) else { return nil }
        return profiles[profileID]?[index]
    }

    private func selectedIndex(itemID: String, mediaType: String, profileID: UUID) -> Int? {
        guard !removed.contains(profileID) else { return nil }
        load(profileID)
        let date = now()
        return profiles[profileID]?.firstIndex {
            $0.itemID == itemID && $0.mediaType == mediaType && date.timeIntervalSince($0.rememberedAt) < lifetime
        }
    }

    /// The profile was deleted: forget its remembered sources (they can hold
    /// stream links) in memory and on disk. Only this store's own file is
    /// removed; `rmdir` leaves the folder if anything else is still in it.
    func profileRemoved(_ profileID: UUID) async {
        removed.insert(profileID)
        loaded.insert(profileID)
        profiles[profileID] = nil
        await writer.removeProfileFile(file(profileID))
    }

    func flush() async { await writer.flush() }

    private func file(_ profileID: UUID) -> URL {
        directory.appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
            .appendingPathComponent("stream-sources.json")
    }

    private func load(_ profileID: UUID) {
        guard loaded.insert(profileID).inserted else { return }
        guard let data = try? Data(contentsOf: file(profileID)),
              let entries = try? JSONDecoder().decode([RememberedStreamSource].self, from: data) else { return }
        let date = now()
        profiles[profileID] = Array(entries.filter {
            date.timeIntervalSince($0.rememberedAt) < lifetime
        }.sorted { ($0.lastUsedAt ?? $0.rememberedAt) > ($1.lastUsedAt ?? $1.rememberedAt) }.prefix(200))
    }
}
