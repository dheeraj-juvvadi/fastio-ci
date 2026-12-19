import Foundation

/// A scoped, expiring piece of evidence, never a download URL, an addon
/// manifest, credentials or a way to add a torrent. Addon badges by themselves
/// are insufficient. TorBoxClient.checkCached stores "1" only for returned hashes.
struct EpisodeAutomationSource: Equatable, Sendable {
    let key: EpisodeAutomationKey
    let hash: String
    let quality: Int
    let bytes: Int64?
    let checkedAt: Date

    static func normalizedHash(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.utf8.count == 40 || value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              value.contains(where: { $0 != "0" }) else { return nil }
        return value.lowercased()
    }

    static func resolution(_ label: String?) -> Int? {
        guard let label, label.utf8.count <= 4096 else { return nil }
        let tokens = StreamTitleParser.tokens(in: label)
        guard tokens.isDisjoint(with: ["cam", "hdcam", "telesync", "sample", "trailer", "extras", "upscaled", "upscale"]) else {
            return nil
        }
        // Ambiguous labels cannot establish either end of an upgrade.
        var heights = Set<Int>()
        for token in tokens {
            switch token {
            case "480p": heights.insert(480)
            case "720p": heights.insert(720)
            case "1080p", "fhd": heights.insert(1080)
            case "1440p": heights.insert(1440)
            case "2160p", "4k", "uhd": heights.insert(2160)
            default: break
            }
        }
        return heights.count == 1 ? heights.first : nil
    }

    static func matches(_ name: String, key: EpisodeAutomationKey) -> Bool {
        guard name.utf8.count <= 2048, !DebridFilePicker.isSample(name),
              let tag = DebridFilePicker.episodeTag(in: name), !tag.combined else { return false }
        return tag.season == key.season && tag.episode == key.episode
    }

    static func verified(_ fact: CachedEntry?, now: Date) -> Bool {
        guard let fact, fact.data == Data([0x31]) else { return false }
        return (0..<CacheKind.checkCached.ttl).contains(now.timeIntervalSince(fact.fetchedAt))
    }

    init?(key: EpisodeAutomationKey, row: ScoredStream, fact: CachedEntry?, now: Date,
          selection: StreamSelectionSettings, enabledAddons: Set<UUID>) {
        let stream = row.stream
        guard row.providerKind == .addon, let addon = row.addonID, enabledAddons.contains(addon),
              let hash = Self.normalizedHash(stream.infoHash), let fact, Self.verified(fact, now: now),
              stream.availability == .cached, stream.siloSelection == nil,
              let name = stream.behaviorHints?.filename,
              DebridFilePicker.isVideo(name), Self.matches(name, key: key),
              let height = Self.resolution(name), Self.resolution(stream.hintText) == height,
              selection.includesForAutoplay(row),
              stream.behaviorHints?.videoSize.map({ $0 > 0 }) ?? true else { return nil }
        self.key = key
        self.hash = hash
        self.quality = height
        self.bytes = stream.exactSizeBytes
        self.checkedAt = fact.fetchedAt
    }
}

struct EpisodeAutomationCopy: Identifiable, Equatable, Sendable {
    var id: EpisodeAutomationKey { source.key }
    let title: String
    let original: UUID
    let from: Int
    let source: EpisodeAutomationSource
    var detail: String { "\(id.code) · \(from)p → \(source.quality)p" }

    /// Only annotate the new queue row. Retaining the catalogue key makes
    /// future reviews compare against this copy too. Never duplicate the
    /// original source URL, headers, partial file, playback state or locator.
    func applyMetadata(to item: inout DownloadItem, downloads: [DownloadItem]) -> Bool {
        guard item.id != original, item.state == .queued, item.bytesReceived == 0,
              item.cloudFile?.kind == .torrent, item.cloudAccount?.isEmpty == false,
              item.infoHash?.lowercased() == source.hash, item.sourceURL.isEmpty, item.requestHeaders.isEmpty,
              let saved = downloads.first(where: { $0.id == original }), saved.state == .completed,
              saved.fileName != item.fileName, EpisodeAutomationKey(saved) == id,
              EpisodeAutomationSource.resolution(saved.subtitle) == from, source.quality > from,
              !downloads.contains(where: { $0.state == .queued || $0.state == .downloading }) else { return false }
        item.episodeUpgradeOf = saved.id
        item.title = saved.title
        item.subtitle = "\(id.code) · \(source.quality)p"
        item.itemID = saved.itemID
        item.mediaType = saved.mediaType
        item.season = saved.season
        item.episode = saved.episode
        item.poster = saved.poster
        return true
    }
}

enum EpisodeAutomationQueue {
    /// Re-evaluate both FIFO lanes every time the offline pump runs. A
    /// cooldown, retry, playback pause or explicit resume may otherwise put
    /// a previously approved copy ahead of a newer ordinary download.
    static func nextQueued(in items: [DownloadItem]) -> DownloadItem? {
        var firstCopy: DownloadItem?
        for item in items where item.state == .queued {
            if item.episodeUpgradeOf == nil { return item }
            if firstCopy == nil { firstCopy = item }
        }
        return firstCopy
    }

    /// Queue at most one improvement per episode. Highest resolution wins.
    /// A larger file, an unknown baseline or another encode at the same
    /// resolution can never make a copy eligible.
    static func copies(downloads: [DownloadItem], sources: [EpisodeAutomationSource],
                       enabled: Bool, now: Date) -> [EpisodeAutomationCopy] {
        guard enabled, !sources.isEmpty else { return [] }
        var completed: [EpisodeAutomationKey: (id: UUID, title: String, height: Int)] = [:]
        var blocked = Set<EpisodeAutomationKey>()
        struct Member: Hashable {
            let hash: String
            let season: Int
            let episode: Int
        }
        var unassigned = Set<String>()
        var existing = Set<Member>()
        for item in downloads {
            let hash = EpisodeAutomationSource.normalizedHash(item.infoHash)
            guard let key = EpisodeAutomationKey(item) else {
                // Legacy Cloud rows have no catalogue identity. A standalone
                // file tag identifies the member, not every episode in a pack.
                if let hash {
                    if let tag = DebridFilePicker.episodeTag(in: item.fileName), !tag.combined {
                        existing.insert(Member(hash: hash, season: tag.season, episode: tag.episode))
                    } else { unassigned.insert(hash) }
                }
                continue
            }
            if let hash { existing.insert(Member(hash: hash, season: key.season, episode: key.episode)) }
            guard item.state == .completed, item.bytesReceived > 0,
                  item.bytesTotal.map({ $0 == item.bytesReceived }) ?? true,
                  let quality = EpisodeAutomationSource.resolution(item.subtitle) else {
                blocked.insert(key)
                continue
            }
            if let previous = completed[key], previous.height >= quality { continue }
            completed[key] = (item.id, item.title, quality)
        }
        var best: [EpisodeAutomationKey: EpisodeAutomationCopy] = [:]
        for source in sources {
            let key = source.key
            guard let old = completed[key], !blocked.contains(key),
                  !unassigned.contains(source.hash),
                  !existing.contains(Member(hash: source.hash, season: key.season, episode: key.episode)),
                  (0..<CacheKind.checkCached.ttl).contains(now.timeIntervalSince(source.checkedAt)),
                  source.quality > old.height else { continue }
            if let other = best[key]?.source {
                if other.quality > source.quality { continue }
                if other.quality == source.quality && other.hash <= source.hash { continue }
            }
            best[key] = .init(title: old.title, original: old.id, from: old.height, source: source)
        }
        return best.values.sorted {
            if $0.source.checkedAt != $1.source.checkedAt { return $0.source.checkedAt < $1.source.checkedAt }
            return ($0.id.show, $0.id.season, $0.id.episode) < ($1.id.show, $1.id.season, $1.id.episode)
        }
    }

    /// Cloud's queue and lane counts describe provider work only. Local review
    /// blocks must never take a slot or jump ahead of a real transfer.
    enum Hold: String, Equatable, Sendable {
        case playback = "Wait for playback to finish."
        case local = "Waiting for downloads on this Mac."
        case cloud = "Waiting for cloud downloads."
        case refresh = "Refresh Cloud to check the queue."
        case absent = "This copy isn’t in your cloud. Review the episode in Sources."
    }

    static func hold(board: CloudBoard, downloads: [DownloadItem], activeID: UUID?,
                     playing: Bool, now: Date) -> Hold? {
        if playing { return .playback }
        if activeID != nil || downloads.contains(where: { $0.state == .queued || $0.state == .downloading }) {
            return .local
        }
        guard (0..<120).contains(now.timeIntervalSince(board.sampledAt)),
              let capacity = board.slots.capacity, capacity > 0, let account = board.extras.plan,
              let plan = account.plan, [1, 2, 3].contains(plan), account.expiry.map({ $0 > now }) ?? true,
              !board.slots.incomplete, board.extras.queueFailures.isEmpty, !board.extras.transfersFailed else {
            return .refresh
        }
        guard board.slots.used < capacity, board.slots.queue.isEmpty, board.extras.queued.isEmpty,
              board.activeTransferIDs.isEmpty,
              !board.jobs.contains(where: { job in
                  job.item.kind.provider == .torbox && (job.phase == .queued || job.phase == .checking
                      || job.phase == .downloading || job.phase == .stalled || (job.occupiesSlot && !job.item.ready))
              }) else { return .cloud }
        return nil
    }

    struct File: Equatable, Sendable {
        let jobID: String
        let fileID: String
        let bytes: Int64
    }

    /// Require a single ready account file, even when the public cache has
    /// the hash. Never translate an addon file index into a provider file id.
    static func ownedFile(_ copy: EpisodeAutomationCopy, board: CloudBoard, now: Date) -> File? {
        var match: File?
        for job in board.jobs where job.item.kind == .torrent {
            let item = job.item
            guard item.hash?.lowercased() == copy.source.hash,
                  item.remoteID != nil, item.ready, !item.activity.inQueue, !item.activity.airlocked,
                  item.activity.present != false, item.activity.finished != false,
                  item.activity.expires.map({ $0 > now }) ?? true else { continue }
            for file in job.downloadable {
                guard item.canPlay(file), let rawID = file.providerID, let id = Int(rawID),
                      id >= 0, String(id) == rawID, let size = file.size, size > 0,
                      EpisodeAutomationSource.matches(file.path ?? file.name, key: copy.id),
                      !file.infected, !file.isSample else { continue }
                guard match == nil, copy.source.bytes.map({ $0 == size }) ?? true,
                      EpisodeAutomationSource.matches(file.name, key: copy.id),
                      EpisodeAutomationSource.resolution(file.name) == copy.source.quality else { return nil }
                match = File(jobID: job.id, fileID: file.id, bytes: size)
            }
        }
        return match
    }
}
