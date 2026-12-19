import Foundation
import zlib

enum StremioImportError: LocalizedError {
    case unavailable, approval, changedProfile, invalid, notReady
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Stremio could not be reached. Try again."
        case .approval: return "Stremio hasn’t approved this code. Finish linking in your browser, or get a new code."
        case .changedProfile: return "The profile changed. Start a new import for this profile."
        case .invalid: return "Stremio returned an unreadable response. Your profile is unchanged."
        case .notReady: return "The selected profile is still loading. Try again."
        }
    }
}

struct StremioRecord: Decodable, Sendable {
    struct Playback: Decodable, Sendable {
        let timeOffset: Int64?
        let duration: Int64?
        let timesWatched: Int?
        let lastWatched: String?
        let video_id: String?
        let watched: String?
    }
    let _id: String
    let name: String
    let type: String
    let removed: Bool
    let temp: Bool
    let poster: String?
    let posterShape: String?
    let _ctime: String?
    let _mtime: String
    let state: Playback

    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        return (try? Date(s, strategy: .iso8601.time(includingFractionalSeconds: true))) ?? (try? Date(s, strategy: .iso8601))
    }

    var modified: Date? { Self.date(_mtime) }
    var needsEpisodes: Bool {
        guard type == "series", !removed || temp else { return false }
        if let field = state.watched, !field.isEmpty { return true }
        guard (state.timeOffset ?? 0) > 0, let id = state.video_id else { return false }
        let episode = Video.parseID(id)
        guard let season = episode.season, let number = episode.episode else { return true }
        return id != "\(_id):\(season):\(number)"
    }
}

struct StremioLibraryImport {
    var library: [LibraryItem] = []
    var progress: [WatchHistoryEntry] = []
    var unmappedSeries = 0
    var skipped = 0

    static func watchedIDs(_ value: String, videos: [Video]) -> Set<String>? {
        let components = value.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count >= 3, let encoded = components.last, encoded.count <= 128_000,
              let anchorLength = Int(components[components.count - 2]), (1...500_000).contains(anchorLength),
              let compressed = Data(base64Encoded: String(encoded)), !compressed.isEmpty,
              videos.count <= 500_000 else { return nil }
        let anchor = components.dropLast(2).joined(separator: ":")
        let ordered = videos.sorted {
            if $0.season != $1.season { return ($0.season ?? Int.min) < ($1.season ?? Int.min) }
            if $0.episode != $1.episode { return ($0.episode ?? Int.min) < ($1.episode ?? Int.min) }
            return ($0.released ?? "") < ($1.released ?? "")
        }
        guard let anchorIndex = ordered.firstIndex(where: { $0.id == anchor }),
              Set(ordered.map(\.id)).count == ordered.count else { return nil }
        // zlib's length-limited inflate includes the stream checksum.
        var bytes = [UInt8](repeating: 0, count: 65_536)
        var count = uLongf(bytes.count)
        let rc = compressed.withUnsafeBytes {
            uncompress(&bytes, &count, $0.bindMemory(to: UInt8.self).baseAddress, uLong($0.count))
        }
        guard rc == Z_OK else { return nil }
        let shift = anchorLength - anchorIndex - 1
        return Set(ordered.enumerated().compactMap { index, video in
            let bit = index + shift
            guard bit >= 0, bit < ordered.count, bit / 8 < count, bytes[bit / 8] & (1 << (bit % 8)) != 0 else { return nil }
            return video.id
        })
    }

    mutating func append(_ record: StremioRecord, videos: [Video]) {
        guard let media = MediaType(rawValue: record.type), [.movie, .series].contains(media),
              !record._id.isEmpty, !record.name.isEmpty, let modified = record.modified else { skipped += 1; return }
        guard !record.removed || record.temp else { return }
        let poster = record.poster.flatMap { URL(string: $0) }.flatMap {
            ["https", "http"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil ? $0.absoluteString : nil
        }
        if !record.removed && !record.temp {
            library.append(LibraryItem(id: record._id, type: record.type, name: record.name, poster: poster,
                posterShape: record.posterShape ?? "poster", savedAt: StremioRecord.date(record._ctime) ?? modified))
        }
        let state = record.state
        let duration = Double(max(0, state.duration ?? 0)) / 1000
        let offset = Double(max(0, state.timeOffset ?? 0)) / 1000
        // Fastio's persisted ISO-8601 history dates have whole-second precision.
        // Keep imports stable across a restart and preserve local ties.
        let eventDate = StremioRecord.date(state.lastWatched) ?? modified
        let updated = Date(timeIntervalSince1970: floor(eventDate.timeIntervalSince1970))
        func make(_ video: Video?, watched: Bool, resume: Bool) -> WatchHistoryEntry {
            WatchHistoryEntry(id: WatchHistory.key(itemID: record._id, season: video?.season, episode: video?.episode),
                itemID: record._id, mediaType: record.type, title: record.name, poster: poster,
                still: video?.thumbnail, positionSeconds: resume ? (duration > 0 ? min(duration, offset) : offset) : 0,
                durationSeconds: resume ? duration : 0, updatedAt: updated, season: video?.season,
                episode: video?.episode, watched: watched, sourceVideoID: video?.id)
        }
        if media == .movie {
            if offset > 0 || (state.timesWatched ?? 0) > 0 {
                progress.append(make(nil, watched: offset == 0 && (state.timesWatched ?? 0) > 0, resume: true))
            }
            return
        }
        var unresolved = false
        var active: Video?
        if let id = state.video_id, offset > 0 {
            active = videos.first { $0.id == id && $0.season != nil && $0.episode != nil }
            if active == nil {
                let parsed = Video(id: id)
                if let season = parsed.season, let episode = parsed.episode, season >= 0, episode >= 0,
                   id == "\(record._id):\(season):\(episode)" { active = parsed }
            }
            if let active { progress.append(make(active, watched: false, resume: true)) }
            else { unresolved = true }
        }
        if let field = state.watched, !field.isEmpty {
            if let watched = Self.watchedIDs(field, videos: videos) {
                for video in videos where watched.contains(video.id) && video.id != active?.id {
                    guard let season = video.season, season >= 0, let episode = video.episode, episode >= 0 else { unresolved = true; continue }
                    progress.append(make(video, watched: true, resume: false))
                }
            } else { unresolved = true }
        }
        if unresolved { unmappedSeries += 1 }
    }
}

struct StremioImportClient: Sendable {
    struct Pairing: Decodable, Sendable { let code: String; let link: URL }
    private struct Approval: Decodable { let authKey: String }
    private struct Envelope<T: Decodable>: Decodable { let result: T? }
    private struct Item: Decodable {
        let record: StremioRecord?
        init(from decoder: Decoder) throws { record = try? StremioRecord(from: decoder) }
    }
    let send: PrivateWriteRequest.Send
    init(send: @escaping PrivateWriteRequest.Send = PrivateWriteRequest.send) { self.send = send }

    private func request<T: Decodable>(_ request: URLRequest, approval: Bool = false) async throws -> T {
        let data: Data, status: Int
        do { (data, status) = try await send(request) }
        catch is CancellationError { throw CancellationError() }
        catch { throw StremioImportError.unavailable }
        try Task.checkCancellation()
        guard (200..<300).contains(status) else { throw StremioImportError.unavailable }
        guard data.count <= 32 * 1024 * 1024,
              let envelope = try? JSONDecoder().decode(Envelope<T>.self, from: data) else { throw StremioImportError.invalid }
        guard let result = envelope.result else { throw approval ? StremioImportError.approval : .invalid }
        return result
    }

    func pair() async throws -> Pairing {
        let result: Pairing = try await request(URLRequest(url: URL(string: "https://link.stremio.com/api/v2/create?type=Create")!))
        guard !result.code.isEmpty, result.code.count <= 100, result.link.scheme == "https",
              let host = result.link.host?.lowercased(),
              ["strem.io", "stremio.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }),
              result.link.user == nil, result.link.password == nil, result.link.port == nil || result.link.port == 443
        else { throw StremioImportError.invalid }
        return result
    }

    func approve(_ code: String) async throws -> String {
        var parts = URLComponents(string: "https://link.stremio.com/api/v2/read")!
        parts.queryItems = [.init(name: "type", value: "Read"), .init(name: "code", value: code)]
        let response: Approval = try await request(URLRequest(url: parts.url!), approval: true)
        guard !response.authKey.isEmpty else { throw StremioImportError.approval }
        return response.authKey
    }

    func library(_ key: String) async throws -> ([StremioRecord], Int) {
        var req = URLRequest(url: URL(string: "https://api.strem.io/api/datastoreGet")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["authKey": key, "collection": "libraryItem", "all": true, "ids": []])
        let items: [Item] = try await request(req)
        var newest: [String: StremioRecord] = [:]
        var skipped = 0
        for item in items {
            guard let record = item.record, let modified = record.modified else { skipped += 1; continue }
            let id = record.type + ":" + record._id
            if let prior = newest[id], let previous = prior.modified,
               previous > modified || previous == modified && (prior.removed || !record.removed) { continue }
            newest[id] = record
        }
        return (newest.values.sorted { $0._id < $1._id }, skipped)
    }

    func videos(_ id: String) async throws -> [Video] {
        guard id.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil else { return [] }
        let url = URL(string: "https://v3-cinemeta.strem.io/meta/series/\(id).json")!
        let (data, status) = try await send(URLRequest(url: url))
        guard status == 200, data.count <= 8 * 1024 * 1024,
              let meta = try JSONDecoder().decode(MetaResponse.self, from: data).meta,
              meta.id == id, meta.type == .series else { return [] }
        return meta.videos ?? []
    }
}
