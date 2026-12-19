import Foundation

/// Unknown sizes stay unknown, including in group and cleanup summaries.
struct CloudByteTotal: Sendable {
    private(set) var bytes: Int64? = 0
    mutating func add(_ value: Int64?) {
        guard let value, let subtotal = bytes, value >= 0, value <= Int64.max - subtotal else {
            bytes = nil
            return
        }
        bytes = subtotal + value
    }
}

enum CloudSegment: String, CaseIterable, Sendable {
    case all = "All", films = "Films", shows = "Shows", active = "Active"
}

enum CloudGroup: String, CaseIterable, Sendable {
    case active = "Active", films = "Films", shows = "Shows", files = "Other files"
}

struct CloudQuery: Equatable, Sendable {
    var segment: CloudSegment = .all
    var provider: LibraryCloudProvider?
    var kind: LibraryCloudKind?
    var text = ""
}

/// Lists, lookup tables and inspector selections share an immutable job.
final class CloudJob: Identifiable, Sendable {
    let id: String
    let item: LibraryCloudItem
    let media: CloudProfileIndex.Match
    let title: String
    let facts: String
    let phase: CloudPhase
    let group: CloudGroup
    let size: Int64?
    let sizeLabel: String?
    let fileIndex: [String: LibraryCloudFile]
    let preferredFileID: String?
    let downloadable: [LibraryCloudFile]
    let downloadIDs: Set<String>
    let tagLabel: String?
    let isMutable: Bool
    let occupiesSlot: Bool
    let status: String

    init(item: LibraryCloudItem, profile: CloudProfileIndex) {
        self.item = item
        id = item.id
        let release = CloudRelease(item.name)
        let videos = item.files.filter { $0.isVideo && !$0.isSample }
        let match = profile.match(item, release: release, videos: videos)
        media = match
        let episode = videos.count == 1 ? DebridFilePicker.episodeTag(in: videos[0].path ?? videos[0].name) : nil
        let season = match.season.map { number -> String in
            if let episode, !episode.combined, episode.season == number {
                return String(format: "S%02d E%02d", number, episode.episode)
            }
            return String(format: "S%02d", number)
        }
        title = [match.title, season].compactMap { $0 }.joined(separator: " · ")
        facts = [match.year.map(String.init), match.runtime, release.resolution].compactMap { $0 }.joined(separator: "  ")
        let state = item.phase
        phase = state
        occupiesSlot = item.occupiesSlot
        if item.occupiesSlot || state == .queued || state.needsAttention || state.running {
            group = .active
        } else if match.show { group = .shows }
        else if !videos.isEmpty || release.year != nil { group = .films }
        else { group = .files }
        let bytes = item.knownSize
        size = bytes
        sizeLabel = bytes.map(DownloadFormat.bytes)
        fileIndex = Dictionary(item.files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let playable = videos.filter { item.canPlay($0) }
        preferredFileID = playable.count == 1 ? playable.first?.id : (item.files.count == 1 ? item.files[0].id : nil)
        let downloads = item.downloadable
        downloadable = downloads
        downloadIDs = Set(downloads.map(\.id))
        tagLabel = item.activity.tags.flatMap { $0.isEmpty ? nil : $0.joined(separator: ", ") }
        isMutable = item.remoteID != nil && (item.activity.created != nil || item.hash?.isEmpty == false)
        switch state {
        case .downloading:
            let percent = item.activity.fraction.map(CloudText.percent)
            let speed = item.activity.speed.map { DownloadFormat.bytes($0) + "/s" }
            let facts = [percent, speed].compactMap { $0 }
            status = facts.isEmpty ? state.rawValue : facts.joined(separator: " · ")
        case .stalled:
            status = item.activity.seeds.map { "\($0) \($0 == 1 ? "seed" : "seeds")" } ?? state.rawValue
        case .ready: status = match.watched == nil ? state.rawValue : "Watched"
        default: status = state.rawValue
        }
    }
}

enum CloudText {
    static func percent(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "Unknown" }
        return "\(Int((min(1, max(0, fraction)) * 100).rounded()))%"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 && seconds < 1e12 else { return "Unknown" }
        let value = Int(seconds)
        if value >= 86400 { return "\(value / 86400)d" }
        if value >= 3600 { return "\(value / 3600)h" + (value / 60 % 60 == 0 ? "" : " \(value / 60 % 60)m") }
        if value >= 60 { return "\(value / 60)m" }
        return "<1m"
    }

    static func time(_ date: Date) -> String {
        let clock = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", clock.hour ?? 0, clock.minute ?? 0)
    }

    static func transferBytes(_ size: Int64?, _ progress: Double?) -> Int64? {
        guard let size, size >= 0, let progress, progress.isFinite, (0...1).contains(progress) else { return nil }
        if progress == 1 { return size }
        return Int64(Double(size) * progress)
    }
}

struct CloudRows: Sendable {
    struct Section: Identifiable, Sendable {
        var id: CloudGroup
        var jobs: [CloudJob]
        var size: Int64?
    }
    var sections: [Section] = []
    var ids: [String] = []
    var offsets: [String: Int] = [:]
    var counts: [CloudSegment: Int] = [:]

    init() {}
    init(jobs: [CloudJob], query: CloudQuery) {
        var groups: [CloudGroup: [CloudJob]] = [:]
        var sizes: [CloudGroup: CloudByteTotal] = [:]
        let search = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        for job in jobs {
            if Task.isCancelled { return }
            guard query.provider == nil || job.item.kind.provider == query.provider,
                  query.kind == nil || job.item.kind == query.kind else { continue }
            if !search.isEmpty, !job.title.localizedCaseInsensitiveContains(search),
               !job.item.matches(provider: nil, type: nil, search: search),
               job.item.activity.tags?.contains(where: { $0.localizedCaseInsensitiveContains(search) }) != true {
                continue
            }
            counts[.all, default: 0] += 1
            let category: CloudSegment?
            switch job.group {
            case .active: category = .active
            case .films: category = .films
            case .shows: category = .shows
            case .files: category = nil
            }
            if let category { counts[category, default: 0] += 1 }
            guard query.segment == .all || category == query.segment else { continue }
            groups[job.group, default: []].append(job)
            sizes[job.group, default: .init()].add(job.size)
        }
        for group in CloudGroup.allCases {
            guard let rows = groups[group] else { continue }
            sections.append(.init(id: group, jobs: rows, size: sizes[group]?.bytes))
            for row in rows {
                offsets[row.id] = ids.count
                ids.append(row.id)
            }
        }
    }

    func stepped(_ selected: String?, by delta: Int) -> String? {
        guard let first = ids.first else { return nil }
        guard let selected, let offset = offsets[selected] else { return first }
        let next = offset + min(ids.count, max(-ids.count, delta))
        return ids[min(ids.count - 1, max(0, next))]
    }
}

enum CloudPanel: Hashable, Sendable {
    case item, doctor, tidy, send
}

struct CloudSelection: Equatable, Sendable {
    var id: String?
    var fileID: String?
    var panel: CloudPanel = .item

    mutating func pick(_ job: CloudJob) {
        if id != job.id { fileID = job.preferredFileID }
        id = job.id
        panel = .item
    }

    mutating func reconcile(rows: CloudRows, jobs: [String: CloudJob]) {
        if let id, rows.offsets[id] != nil, let job = jobs[id] {
            if fileID.flatMap({ job.fileIndex[$0] }) == nil { fileID = job.preferredFileID }
            return
        }
        id = rows.ids.first
        fileID = id.flatMap { jobs[$0]?.preferredFileID }
        if panel == .send { panel = .item }
    }
}

struct CloudBoard: Sendable {
    var jobs: [CloudJob] = []
    var byID: [String: CloudJob] = [:]
    var all = CloudRows()
    var slots = CloudSlotPlan()
    var tidy = CloudTidy()
    var extras = CloudExtras()
    var failures: [LibraryCloudKind] = []
    var stored = 0
    var storedSize: Int64?
    var issueIDs: [String] = []
    var sizesByTransfer: [String: Int64] = [:]
    var links: [String: [String: CloudTransfer]] = [:]
    var activeTransferIDs = Set<String>()
    var linkCount = 0
    var failedTransferCount = 0
    var liveIDs: [String] = []
    var sampledAt: Date = .distantPast
    var issueCount: Int {
        let accountProblem: Int
        switch extras.account {
        case .unavailable, .unauthorized: accountProblem = 1
        case .available(let account): accountProblem = account.expiry.map { $0 < sampledAt && account.plan != 0 } == true ? 1 : 0
        case .disconnected: accountProblem = 0
        }
        return issueIDs.count + failures.count + extras.queueFailures.count + accountProblem
            + (extras.transfersFailed ? 1 : failedTransferCount)
    }

    init() {}

    init(items: [LibraryCloudItem], extras: CloudExtras, failures: [LibraryCloudKind] = [],
         profile: CloudProfileIndex, now: Date, previous: CloudBoard? = nil) {
        self.extras = extras
        self.failures = failures
        sampledAt = now
        var bytes = CloudByteTotal()
        struct FileKey: Hashable {
            let kind: LibraryCloudKind
            let hash: String
            let fileID: String
        }
        var transfers: [FileKey: [CloudTransfer]] = [:]
        var owners: [FileKey: String] = [:]
        var ambiguous = Set<FileKey>()
        for transfer in extras.transfers {
            if transfer.running { activeTransferIDs.insert(transfer.id) }
            if transfer.link != nil { linkCount += 1 }
            if transfer.status == "failed" { failedTransferCount += 1 }
            guard let hash = transfer.hash, !hash.isEmpty,
                  let kind = transfer.kind, let fileID = transfer.fileID else { continue }
            transfers[FileKey(kind: kind, hash: hash, fileID: fileID), default: []].append(transfer)
        }
        for item in items + extras.queued {
            if Task.isCancelled { return }
            guard byID[item.id] == nil else { continue }
            let job: CloudJob
            if let old = previous?.byID[item.id], old.item == item { job = old }
            else { job = CloudJob(item: item, profile: profile) }
            byID[job.id] = job
            jobs.append(job)
            if job.phase.needsAttention { issueIDs.append(job.id) }
            if job.occupiesSlot, item.remoteID != nil { liveIDs.append(job.id) }
            if item.ready {
                stored += 1
                bytes.add(job.size)
            }
            guard !item.activity.inQueue, !transfers.isEmpty, let hash = item.hash?.lowercased() else { continue }
            for file in item.files {
                guard let fileID = file.providerID else { continue }
                let key = FileKey(kind: item.kind, hash: hash, fileID: fileID)
                guard let list = transfers[key], !ambiguous.contains(key) else { continue }
                // A job receipt has a hash and a file id, but no download id.
                // Never attribute an ambiguous receipt to either copy.
                if let other = owners[key] {
                    ambiguous.insert(key)
                    links[other]?[file.id] = nil
                    if links[other]?.isEmpty == true { links[other] = nil }
                    for record in list { sizesByTransfer[record.id] = nil }
                    continue
                }
                owners[key] = job.id
                for record in list {
                    sizesByTransfer[record.id] = file.size
                    if record.link != nil && links[job.id]?[file.id] == nil {
                        links[job.id, default: [:]][file.id] = record
                    }
                }
            }
        }
        storedSize = bytes.bytes
        jobs.sort {
            if $0.group != $1.group { return $0.group.rawValue < $1.group.rawValue }
            if $0.group == .active && $0.phase.laneOrder != $1.phase.laneOrder {
                return $0.phase.laneOrder < $1.phase.laneOrder
            }
            let left = $0.item.activity.created ?? .distantPast
            let right = $1.item.activity.created ?? .distantPast
            return $0.group == .active ? left < right : left > right
        }
        all = CloudRows(jobs: jobs, query: .init())
        let incomplete = failures.contains { $0.provider == .torbox }
        slots = CloudSlotPlan(jobs: jobs, capacity: extras.plan?.slots, incomplete: incomplete, now: now)
        tidy = CloudTidy(jobs: jobs, now: now)
    }
}

/// All scans, string matching and layout projection run on this actor.
/// A cancelled search never replaces a newer selection.
actor CloudProjector {
    func index(_ profile: CloudProfileMedia) -> CloudProfileIndex { CloudProfileIndex(profile) }

    func board(items: [LibraryCloudItem], extras: CloudExtras, failures: [LibraryCloudKind],
               profile: CloudProfileIndex, now: Date, previous: CloudBoard? = nil) -> CloudBoard {
        CloudBoard(items: items, extras: extras, failures: failures, profile: profile, now: now, previous: previous)
    }

    func rows(in board: CloudBoard, matching query: CloudQuery) -> CloudRows {
        query == CloudQuery() ? board.all : CloudRows(jobs: board.jobs, query: query)
    }
}
