import Foundation

/// Only the fields needed for presentation and action gating. Never retain a
/// provider's original URL, tracker, magnet, auth_id, or account settings here.
struct CloudActivity: Equatable, Sendable {
    var active: Bool?
    var present: Bool?
    var finished: Bool?
    var airlocked = false
    var bytes: Int64?
    var fraction: Double?
    var speed: Int64?
    var received: Int64?
    var eta: TimeInterval?
    var seeds: Int64?
    var created: Date?
    var cached: Date?
    var expires: Date?
    var tags: [String]?
    var hasProviderID = true
    var inQueue = false

    static func nonnegative(_ value: Int64?) -> Int64? { value.flatMap { $0 >= 0 ? $0 : nil } }

    static func progress(_ value: Double?) -> Double? {
        guard let value, value.isFinite, (0...100).contains(value) else { return nil }
        return value > 1 ? value / 100 : value
    }

    static func eta(_ seconds: Int64?) -> TimeInterval? {
        // qBittorrent uses 8,640,000 as the unknown ETA sentinel.
        guard let seconds, seconds > 0, seconds < 8_640_000 else { return nil }
        return TimeInterval(seconds)
    }

    static func date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let parser = Date.ISO8601FormatStyle(includingFractionalSeconds: raw.contains("."))
        return try? parser.parse(raw)
    }

    /// The cache can predate the user's addition. Neither the last metadata
    /// update nor the age of a cache hit tells us how long that job ran.
    var run: DateInterval? {
        guard let created, let cached, cached > created else { return nil }
        return DateInterval(start: created, end: cached)
    }
}

enum CloudPhase: String, Sendable, Equatable {
    case queued = "Queued", checking = "Checking", downloading = "Downloading", paused = "Paused"
    case stalled = "Stalled", failed = "Failed", seeding = "Seeding", ready = "In cloud"
    case missing = "Unavailable", blocked = "Restricted", unknown = "Unknown"

    init(item: LibraryCloudItem) {
        let state = item.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let info = item.activity
        if info.inQueue { self = .queued }
        else if info.airlocked { self = .blocked }
        else if info.finished == true && info.present == false { self = .missing }
        else if item.ready {
            self = info.active == true && ["seeding", "uploading", "stalledup", "forcedup"].contains(state)
                ? .seeding : .ready
        } else if state.contains("error") || state.contains("fail") || state.contains("missing") {
            self = .failed
        } else if state.contains("queued") || state.contains("waiting") { self = .queued }
        else if state.contains("pause") || state.contains("stopped") { self = .paused }
        else if state.contains("stall") { self = .stalled }
        else if state.contains("check") || state.contains("metadl") || state.contains("metadata") { self = .checking }
        else if state.contains("downloading") || state == "forceddl" || info.active == true { self = .downloading }
        else if info.present == false && info.active == false { self = .missing }
        else { self = .unknown }
    }

    var needsAttention: Bool { self == .stalled || self == .failed || self == .paused }
    var running: Bool { self == .checking || self == .downloading || self == .stalled || self == .seeding }

    var laneOrder: Int {
        switch self {
        case .downloading: return 0
        case .checking: return 1
        case .seeding: return 2
        case .stalled, .paused, .failed: return 3
        case .queued: return 5
        default: return 4
        }
    }
}

extension LibraryCloudItem {
    var phase: CloudPhase { CloudPhase(item: self) }
    var occupiesSlot: Bool {
        guard kind.provider == .torbox, !activity.inQueue, phase != .queued else { return false }
        return activity.active ?? phase.running
    }

    var remoteID: Int? {
        guard kind.provider == .torbox, activity.hasProviderID,
              let value = Int(providerID), value > 0, String(value) == providerID else { return nil }
        return value
    }

    var knownSize: Int64? {
        if let bytes = activity.bytes, bytes > 0 { return bytes }
        guard !files.isEmpty else { return nil }
        var total: Int64 = 0
        for file in files {
            guard let size = file.size, size >= 0, size <= Int64.max - total else { return nil }
            total += size
        }
        return total
    }

    func canPlay(_ file: LibraryCloudFile) -> Bool {
        guard ready, !activity.inQueue, !activity.airlocked, !file.infected, file.isVideo, file.size != 0 else { return false }
        if kind == .file { return file.providerID != nil || file.directURL != nil }
        guard let id = file.providerID else { return false }
        return Int(id).map { $0 >= 0 } ?? true  // Keep opaque provider ids.
    }

    /// Re-read the exact provider object before sending a mutation. An id in
    /// the queue can be the same number as a completely unrelated torrent.
    func isSameDownload(as previous: LibraryCloudItem) -> Bool {
        guard id == previous.id, remoteID != nil, name == previous.name,
              hash?.lowercased() == previous.hash?.lowercased(),
              activity.created == previous.activity.created else { return false }
        return (hash?.isEmpty == false || activity.created != nil) && knownSize == previous.knownSize
    }
}

struct CloudAccount: Equatable, Sendable, Decodable {
    let plan: Int?
    let expiry: Date?
    let lifetimeBytes: Int64?
    let extraSlots: Int
    var planName: String? { TorBoxClient.planName(plan) }

    func supportsQueue(at now: Date) -> Bool {
        guard let plan, [1, 2, 3].contains(plan) else { return false }
        return expiry.map { $0 > now } ?? true
    }

    // Public base limits at torbox.app/pricing. Unknown plans have no
    // guessed quota, and additional_concurrent_slots is account-specific.
    var slots: Int? {
        let base: Int
        switch plan {
        case 0: base = 1
        case 1: base = 3
        case 2: base = 10
        case 3: base = 5
        default: return nil
        }
        guard extraSlots >= 0, extraSlots <= Int.max - base else { return nil }
        return base + extraSlots
    }

    init(plan: Int?, expiry: Date? = nil, lifetimeBytes: Int64? = nil, extraSlots: Int = 0) {
        self.plan = plan
        self.expiry = expiry
        self.lifetimeBytes = lifetimeBytes
        self.extraSlots = extraSlots
    }

    private enum CodingKeys: String, CodingKey {
        case plan, premium_expires_at, total_bytes_downloaded, additional_concurrent_slots, id
    }

    init(from decoder: Decoder) throws {
        if var array = try? decoder.unkeyedContainer() {
            self = try array.decode(CloudAccount.self)
            return
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let plan = try values.decodeIfPresent(Int.self, forKey: .plan)
        guard plan != nil || (try? values.decode(CloudWireID.self, forKey: .id)) != nil else {
            throw URLError(.cannotParseResponse)
        }
        self.init(plan: plan,
                  expiry: CloudActivity.date(try values.decodeIfPresent(String.self, forKey: .premium_expires_at)),
                  lifetimeBytes: CloudActivity.nonnegative(try values.decodeIfPresent(Int64.self, forKey: .total_bytes_downloaded)),
                  extraSlots: try values.decodeIfPresent(Int.self, forKey: .additional_concurrent_slots) ?? 0)
    }
}

enum CloudDestination: String, CaseIterable, Sendable {
    case gofile, pixeldrain, onefichier = "1fichier", googledrive, onedrive
    static let pixeldrainLimit: Int64 = 107_374_182_400
    var title: String {
        switch self {
        case .gofile: return "GoFile"
        case .pixeldrain: return "Pixeldrain"
        case .onefichier: return "1Fichier"
        case .googledrive: return "Google Drive"
        case .onedrive: return "OneDrive"
        }
    }

    var allowedHosts: [String] {
        switch self {
        case .gofile: return ["gofile.io"]
        case .pixeldrain: return ["pixeldrain.com"]
        case .onefichier: return ["1fichier.com"]
        case .googledrive: return ["drive.google.com"]
        case .onedrive: return ["1drv.ms", "onedrive.live.com"]
        }
    }

    func unavailableReason(file: LibraryCloudFile?) -> String? {
        switch self {
        case .googledrive, .onedrive: return "Sign-in unavailable"
        case .pixeldrain:
            if let bytes = file?.size, bytes >= Self.pixeldrainLimit { return "File too big" }
            return "API key required"
        case .gofile, .onefichier: break
        }
        guard let file, !file.infected, file.size != 0, let raw = file.providerID,
              let id = Int(raw), id >= 0, String(id) == raw else { return "Choose a file" }
        if self == .onefichier {
            guard let size = file.size, size > 0 else { return "Size unknown" }
            if size > 2_147_483_647 { return "File too big" }
        }
        return nil
    }
}

/// These are provider-hosted transfer records, separate from temporary
/// playback URLs. We never persist either kind of URL in the Cloud screen.
struct CloudTransfer: Identifiable, Equatable, Sendable, Decodable {
    let id: String
    let hash: String?
    let kind: LibraryCloudKind?
    let destination: CloudDestination?
    let fileID: String?
    let name: String?
    let status: String
    let progress: Double?
    let link: URL?
    let updated: Date?

    var running: Bool { ["pending", "preparing", "uploading"].contains(status) }
    var title: String { destination?.title ?? "TorBox transfer" }

    private enum CodingKeys: String, CodingKey {
        case id, hash, type, integration, file_id, file_name, status, progress, download_url, updated_at, zip
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(CloudWireID.self, forKey: .id).value
        hash = try value.decodeIfPresent(String.self, forKey: .hash)?.lowercased()
        switch try value.decodeIfPresent(String.self, forKey: .type)?.lowercased() {
        case "torrent", "torrents": kind = .torrent
        case "usenet": kind = .usenet
        case "webdownload", "webdl": kind = .web
        default: kind = nil
        }
        let host = try value.decodeIfPresent(String.self, forKey: .integration) ?? ""
        destination = CloudDestination(rawValue: host.lowercased().filter { $0.isLetter || $0.isNumber })
        let zip = try value.decodeIfPresent(Bool.self, forKey: .zip) ?? false
        fileID = zip ? nil : try value.decodeIfPresent(CloudWireID.self, forKey: .file_id)?.value
        name = try value.decodeIfPresent(String.self, forKey: .file_name)
        let state = try value.decode(String.self, forKey: .status).lowercased()
        status = destination == .pixeldrain && !["pending", "preparing", "uploading", "completed", "failed"].contains(state)
            ? "unknown" : state
        progress = CloudActivity.progress(try value.decodeIfPresent(Double.self, forKey: .progress))
        updated = CloudActivity.date(try value.decodeIfPresent(String.self, forKey: .updated_at))
        let raw = try value.decodeIfPresent(String.self, forKey: .download_url)
        if status == "completed", let destination, let raw, let url = URL(string: raw),
           let domain = url.host?.lowercased(), url.scheme?.lowercased() == "https",
           url.user == nil, url.password == nil, url.port == nil || url.port == 443,
           destination.allowedHosts.contains(where: { domain == $0 || domain.hasSuffix("." + $0) }),
           destination != .pixeldrain || Self.pixeldrainLink(raw) {
            link = url
        } else {
            link = nil
        }
    }

    // The documented result is a public file page. Never copy or open
    // provider-supplied query strings, subdomains or additional path segments.
    private static func pixeldrainLink(_ raw: String) -> Bool {
        let prefix = "https://pixeldrain.com/u/"
        guard raw.hasPrefix(prefix) else { return false }
        let id = raw.dropFirst(prefix.count)
        return (1...32).contains(id.utf8.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    func matches(_ item: LibraryCloudItem, file: LibraryCloudFile) -> Bool {
        guard let hash, !hash.isEmpty, fileID != nil,
              kind == item.kind, !item.activity.inQueue else { return false }
        return item.hash?.lowercased() == hash && fileID == file.providerID
    }
}
