import Foundation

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
            return candidate.infoHash?.lowercased() == hash.lowercased()
                && candidate.debridFileIdx == stream.debridFileIdx && candidate.sizeBytes == stream.sizeBytes
        }
        if releaseFingerprint.matches(StreamSourceFingerprint(stream: candidate)) { return true }
        return stream.url.map { !$0.isEmpty && candidate.url == $0 } ?? false
    }
}

actor StreamSourceMemory {
    static let shared = StreamSourceMemory()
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

    init(directory: URL = StoreLocation.directory, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
    }

    func remember(_ scored: ScoredStream, item: MediaItem, video: Video?, profileID: UUID,
                  linkMintedAt: Date? = nil, hasOriginalVideoID: Bool = true) {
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
        profiles[profileID] = Array(entries.prefix(200))
        persist(profileID)
        NotificationCenter.default.post(name: Self.didRemember,
            object: Change(itemID: item.id, mediaType: item.type.rawValue, profileID: profileID))
    }

    func source(itemID: String, mediaType: String, profileID: UUID) -> RememberedStreamSource? {
        guard !removed.contains(profileID) else { return nil }
        load(profileID)
        let date = now()
        let stored = profiles[profileID] ?? []
        var entries = stored.filter { date.timeIntervalSince($0.rememberedAt) < lifetime }
        guard let index = entries.firstIndex(where: { $0.itemID == itemID && $0.mediaType == mediaType }) else {
            if stored.count != entries.count { profiles[profileID] = entries; persist(profileID) }
            return nil
        }
        var entry = entries.remove(at: index)
        entry.lastUsedAt = date
        entries.insert(entry, at: 0)
        profiles[profileID] = entries
        persist(profileID)
        return entry
    }

    /// A display lookup that leaves the source's last-used time and disk record alone.
    func selectedSource(itemID: String, mediaType: String, profileID: UUID) -> RememberedStreamSource? {
        guard !removed.contains(profileID) else { return nil }
        load(profileID)
        let date = now()
        return profiles[profileID]?.first {
            $0.itemID == itemID && $0.mediaType == mediaType && date.timeIntervalSince($0.rememberedAt) < lifetime
        }
    }

    /// The profile was deleted: forget its remembered sources (they can hold
    /// stream links) in memory and on disk. Only this store's own file is
    /// removed; `rmdir` leaves the folder if anything else is still in it.
    func profileRemoved(_ profileID: UUID) {
        removed.insert(profileID)
        loaded.insert(profileID)
        profiles[profileID] = nil
        let target = file(profileID)
        try? FileManager.default.removeItem(at: target)
        _ = rmdir(target.deletingLastPathComponent().path)
    }

    private func file(_ profileID: UUID) -> URL {
        directory.appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
            .appendingPathComponent("stream-sources.json")
    }

    private func load(_ profileID: UUID) {
        guard loaded.insert(profileID).inserted else { return }
        guard let data = try? Data(contentsOf: file(profileID)),
              let entries = try? JSONDecoder().decode([RememberedStreamSource].self, from: data) else { return }
        profiles[profileID] = Array(entries.filter {
            now().timeIntervalSince($0.rememberedAt) < lifetime
        }.sorted { ($0.lastUsedAt ?? $0.rememberedAt) > ($1.lastUsedAt ?? $1.rememberedAt) }.prefix(200))
    }

    private func persist(_ profileID: UUID) {
        let target = file(profileID)
        guard let data = try? JSONEncoder().encode(profiles[profileID] ?? []) else { return }
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: target, options: .atomic)
    }
}
