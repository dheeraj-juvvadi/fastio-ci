import Foundation
import CryptoKit

/// Offline download states. `paused` is a user pause; `failed` keeps the
/// partial file so Retry resumes from the last written byte.
enum DownloadState: String, Codable, Sendable {
    case queued
    case downloading
    case paused
    case completed
    case failed

    var isActive: Bool { self == .downloading }
    var canResume: Bool { self == .paused || self == .failed || self == .queued }
}

struct DownloadItem: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var title: String
    var subtitle: String?
    var poster: String?
    /// The direct HTTP(S) link, kept in memory only: debrid links carry a
    /// token and must never be written to disk. Torrent items re-mint theirs.
    var sourceURL: String = ""
    /// Credential-bearing headers are memory-only, like the URL.
    var requestHeaders: [String: String] = [:]
    /// Lets a reselected identical link resume without persisting its token.
    var cloudAccount: String?
    var cloudFile: LibraryCloudLocator?
    /// Only a user-approved separate upgrade carries the original download's ID.
    var episodeUpgradeOf: UUID?
    var canResolveAgain: Bool { infoHash != nil || cloudFile != nil }
    var mintedAccount: String?
    var sourceIdentity: String?
    var itemID: String?
    var mediaType: String?
    var season: Int?
    var episode: Int?
    var fileName: String
    /// Torrent streams download through debrid: the link is minted at start
    /// and re-minted once if the provider expires it.
    var infoHash: String?
    var fileIdx: Int?
    var sizeBytes: Int64?
    /// Provider ids kept so a re-mint can skip adding the magnet again.
    var torrentID: String?
    var fileID: Int?
    var bytesReceived: Int64 = 0
    var bytesTotal: Int64?
    var state: DownloadState = .queued
    var error: String?
    var createdAt = Date()
    var updatedAt = Date()

    var progress: Double {
        guard let total = bytesTotal, total > 0 else { return 0 }
        return min(1, max(0, Double(bytesReceived) / Double(total)))
    }

    enum CodingKeys: String, CodingKey {
        case id, title, subtitle, poster, itemID, mediaType, season, episode
        case cloudFile, episodeUpgradeOf
        case fileName, infoHash, fileIdx, sizeBytes, torrentID, fileID, sourceIdentity, cloudAccount, mintedAccount
        case bytesReceived, bytesTotal, state, error, createdAt, updatedAt
    }

    init(
        id: UUID = UUID(), title: String, subtitle: String? = nil,
        poster: String? = nil, sourceURL: String = "", requestHeaders: [String: String] = [:], itemID: String? = nil,
        mediaType: String? = nil, season: Int? = nil, episode: Int? = nil,
        fileName: String, infoHash: String? = nil, fileIdx: Int? = nil,
        sizeBytes: Int64? = nil, torrentID: String? = nil, fileID: Int? = nil,
        bytesReceived: Int64 = 0, bytesTotal: Int64? = nil,
        state: DownloadState = .queued, error: String? = nil,
        createdAt: Date = Date(), updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.poster = poster
        self.sourceURL = sourceURL
        self.requestHeaders = requestHeaders
        self.sourceIdentity = Self.identity(for: sourceURL)
        self.itemID = itemID
        self.mediaType = mediaType
        self.season = season
        self.episode = episode
        self.fileName = fileName
        self.infoHash = infoHash
        self.fileIdx = fileIdx
        self.sizeBytes = sizeBytes
        self.torrentID = torrentID
        self.fileID = fileID
        self.bytesReceived = bytesReceived
        self.bytesTotal = bytesTotal
        self.state = state
        self.error = error
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        poster = try c.decodeIfPresent(String.self, forKey: .poster)
        sourceURL = ""
        mintedAccount = try c.decodeIfPresent(String.self, forKey: .mintedAccount)
        cloudFile = try c.decodeIfPresent(LibraryCloudLocator.self, forKey: .cloudFile)
        episodeUpgradeOf = try c.decodeIfPresent(UUID.self, forKey: .episodeUpgradeOf)
        cloudAccount = try c.decodeIfPresent(String.self, forKey: .cloudAccount)
        sourceIdentity = try c.decodeIfPresent(String.self, forKey: .sourceIdentity)
        itemID = try c.decodeIfPresent(String.self, forKey: .itemID)
        mediaType = try c.decodeIfPresent(String.self, forKey: .mediaType)
        season = try c.decodeIfPresent(Int.self, forKey: .season)
        episode = try c.decodeIfPresent(Int.self, forKey: .episode)
        fileName = try c.decode(String.self, forKey: .fileName)
        infoHash = try c.decodeIfPresent(String.self, forKey: .infoHash)
        fileIdx = try c.decodeIfPresent(Int.self, forKey: .fileIdx)
        sizeBytes = try c.decodeIfPresent(Int64.self, forKey: .sizeBytes)
        torrentID = try c.decodeIfPresent(String.self, forKey: .torrentID)
        fileID = try c.decodeIfPresent(Int.self, forKey: .fileID)
        bytesReceived = try c.decodeIfPresent(Int64.self, forKey: .bytesReceived) ?? 0
        bytesTotal = try c.decodeIfPresent(Int64.self, forKey: .bytesTotal)
        state = try c.decodeIfPresent(DownloadState.self, forKey: .state) ?? .queued
        error = try c.decodeIfPresent(String.self, forKey: .error)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    static func identity(for url: String) -> String? {
        guard !url.isEmpty else { return nil }
        return SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(subtitle, forKey: .subtitle)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(itemID, forKey: .itemID)
        try c.encodeIfPresent(mediaType, forKey: .mediaType)
        try c.encodeIfPresent(season, forKey: .season)
        try c.encodeIfPresent(episode, forKey: .episode)
        try c.encode(fileName, forKey: .fileName)
        try c.encodeIfPresent(mintedAccount, forKey: .mintedAccount)
        try c.encodeIfPresent(cloudFile, forKey: .cloudFile)
        try c.encodeIfPresent(episodeUpgradeOf, forKey: .episodeUpgradeOf)
        try c.encodeIfPresent(cloudAccount, forKey: .cloudAccount)
        try c.encodeIfPresent(sourceIdentity, forKey: .sourceIdentity)
        try c.encodeIfPresent(infoHash, forKey: .infoHash)
        try c.encodeIfPresent(fileIdx, forKey: .fileIdx)
        try c.encodeIfPresent(sizeBytes, forKey: .sizeBytes)
        try c.encodeIfPresent(torrentID, forKey: .torrentID)
        try c.encodeIfPresent(fileID, forKey: .fileID)
        try c.encode(bytesReceived, forKey: .bytesReceived)
        try c.encodeIfPresent(bytesTotal, forKey: .bytesTotal)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(error, forKey: .error)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
    }
}

enum DownloadFormat {
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, value), countStyle: .file)
    }

    static func eta(remaining: Int64, rate: Double) -> String? {
        guard rate.isFinite, rate > 0, remaining > 0,
              let seconds = Int(exactly: (Double(remaining) / rate).rounded(.down)) else { return nil }
        guard seconds > 0, seconds < 60 * 60 * 24 else { return nil }
        if seconds >= 3600 { return "\(seconds / 3600)h \(seconds / 60 % 60)m left" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s left" }
        return "\(seconds)s left"
    }

    static func sanitized(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = cleaned.split(separator: " ").joined(separator: " ")
        return String(collapsed.prefix(120)).isEmpty ? "Download" : String(collapsed.prefix(120))
    }
}
