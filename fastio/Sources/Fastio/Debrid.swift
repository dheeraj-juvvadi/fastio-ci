import Foundation
import CryptoKit
import os

// MARK: - Debrid abstraction
//
// One provider is implemented natively (TorBox — Nuvio's native integration);
// RealDebrid / Premiumize can be added by conforming to `DebridProvider`
// without touching call sites. Credentials always come from the settings
// store (`DebridSettings`), never from literals.

public enum DebridError: Error, LocalizedError, Sendable {
    case missingCredentials
    case api(message: String)
    case http(status: Int, url: URL)
    case transport(description: String)
    case emptyResponse
    case unexpectedShape(String)
    /// Provider is throttling us. Never retry the same request immediately.
    case rateLimited(retryAfter: TimeInterval)
    /// The user removed the TorBox key while a session was running. No call
    /// may be made with the stale key.
    case torboxKeyRemoved

    public var errorDescription: String? {
        switch self {
        case .missingCredentials: return "No debrid API key configured."
        case .api(let message): return "Debrid provider error: \(message)"
        case .http(let status, _): return "Debrid provider returned HTTP \(status)."
        case .transport(let description): return "Debrid request failed: \(description)"
        case .emptyResponse: return "Debrid provider returned no data."
        case .unexpectedShape(let detail): return "Unexpected debrid response: \(detail)"
        case .rateLimited(let retryAfter):
            return "Debrid provider is rate limiting requests; retrying in \(Int(retryAfter.rounded())) s."
        case .torboxKeyRemoved:
            return "The TorBox key was removed."
        }
    }
}

public enum TorrentStatus: String, Codable, Sendable, CaseIterable {
    case queued
    case downloading
    case paused
    case completed
    case cached
    case error
    case unknown

    /// Provider-specific state strings are mapped here; anything unrecognized
    /// degrades to `.unknown` rather than failing the decode.
    public static func map(_ raw: String?) -> TorrentStatus {
        guard let raw = raw?.lowercased(), !raw.isEmpty else { return .unknown }
        if raw.contains("complete") || raw.contains("uploading") { return .completed }
        if raw.contains("cached") { return .cached }
        if raw.contains("download") || raw.contains("metadl") || raw.contains("checking") { return .downloading }
        if raw.contains("pause") { return .paused }
        if raw.contains("queued") || raw.contains("waiting") { return .queued }
        if raw.contains("error") || raw.contains("fail") { return .error }
        return .unknown
    }
}

public struct DebridAccount: Codable, Sendable {
    public var id: String?
    public var email: String?
    public var planName: String?
    public var premiumExpiresAt: Date?
    public var downloadedBytes: Int64?

    public init(
        id: String? = nil,
        email: String? = nil,
        planName: String? = nil,
        premiumExpiresAt: Date? = nil,
        downloadedBytes: Int64? = nil
    ) {
        self.id = id
        self.email = email
        self.planName = planName
        self.premiumExpiresAt = premiumExpiresAt
        self.downloadedBytes = downloadedBytes
    }
}

public struct DebridFile: Codable, Identifiable, Hashable, Sendable {
    public var id: Int
    public var name: String
    public var sizeBytes: Int64?
    public var shortName: String?

    public init(id: Int, name: String, sizeBytes: Int64? = nil, shortName: String? = nil) {
        self.id = id
        self.name = name
        self.sizeBytes = sizeBytes
        self.shortName = shortName
    }
}

public struct DebridTorrent: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var hash: String?
    public var sizeBytes: Int64?
    public var status: TorrentStatus
    public var progress: Double          // 0...1
    public var files: [DebridFile]
    public var rawState: String?

    public init(
        id: String,
        name: String,
        hash: String? = nil,
        sizeBytes: Int64? = nil,
        status: TorrentStatus = .unknown,
        progress: Double = 0,
        files: [DebridFile] = [],
        rawState: String? = nil
    ) {
        self.id = id
        self.name = name
        self.hash = hash
        self.sizeBytes = sizeBytes
        self.status = status
        self.progress = progress
        self.files = files
        self.rawState = rawState
    }

    var downloadableVideos: [DebridFile] {
        guard status == .completed || status == .cached else { return [] }
        var seen = Set<Int>()
        return files.filter {
            $0.id >= 0 && $0.sizeBytes != 0 && DebridFilePicker.isVideo($0.name)
                && !DebridFilePicker.isSample($0.name) && seen.insert($0.id).inserted
        }
    }

    /// Best video file by size, used to resolve a playable link when the
    /// caller has no explicit file selection.
    public var largestVideoFile: DebridFile? {
        let videoExtensions = ["mkv", "mp4", "avi", "mov", "m4v", "webm", "ts"]
        let videos = files.filter { file in
            videoExtensions.contains((file.name as NSString).pathExtension.lowercased())
        }
        let candidates = videos.isEmpty ? files : videos
        return candidates.max { ($0.sizeBytes ?? 0) < ($1.sizeBytes ?? 0) }
    }
}

public protocol DebridProvider: Sendable {
    var id: String { get }
    var displayName: String { get }

    func validateCredentials() async throws -> DebridAccount
    func listTorrents() async throws -> [DebridTorrent]
    func addMagnet(_ magnet: String, name: String?) async throws -> DebridTorrent
    /// hash (lowercased) -> cached on the provider's servers right now.
    func checkCached(hashes: [String]) async throws -> [String: Bool]
    func requestDownloadURL(torrentID: String, fileID: Int?) async throws -> URL
    /// Fetches one torrent, including its file list, by provider id.
    func torrent(torrentID: String) async throws -> DebridTorrent?
}

public extension DebridProvider {
    func checkCached(hash: String) async throws -> Bool {
        try await checkCached(hashes: [hash]).values.first ?? false
    }

    func torrent(torrentID: String) async throws -> DebridTorrent? { nil }
}

// MARK: - TorBox
//
// Native provider, mirroring Nuvio's built-in integration.
// API base: https://api.torbox.app/v1/api ; auth: `Authorization: Bearer <key>`
// (requestdl additionally takes the key as a `token` query param — we send
// both). Every response is wrapped in { success, error, detail, data }.
//
// Endpoint shapes assumed here (defensive, because TorBox has iterated on
// wrappers before):
//   GET  /user/me                              -> data: { id, email, plan, premium_expires_at, total_downloaded } (or [account])
//   GET  /torrents/mylist?bypass_cache=true    -> data: [torrent]
//   POST /torrents/createtorrent (multipart)   -> data: { torrent_id, hash } or [torrent]
//   GET  /torrents/checkcached?hash=h1,h2&format=list -> data: [hash] | {hash: ...} | [{hash,...}]
//   GET  /torrents/requestdl?token=&torrent_id=&file_id=&redirect=false -> data: "https://..."
// Plan ints mapped as 0 free, 1 essential, 2 pro, 3 standard (documented
// assumption; falls back to "Free" for unknown values).

/// A playback click, a download and a caption picker may all ask TorBox for
/// the same file. Once a mint is submitted, let it finish and cache its result
/// even if one subscriber navigates away.
private actor TorBoxMints {
    static let shared = TorBoxMints()
    private var tasks: [String: Task<URL, Error>] = [:]

    func run(key: String, mint: @escaping @Sendable () async throws -> URL) async throws -> URL {
        if let current = tasks[key] { return try await current.value }
        try Task.checkCancellation()
        let task = Task { try await mint() }
        tasks[key] = task
        defer { tasks[key] = nil }
        return try await task.value
    }
}

public final class TorBoxClient: DebridProvider, Sendable {
    public let id = "torbox"
    public let displayName = "TorBox"

    public static let defaultBaseURL = URL(string: "https://api.torbox.app/v1/api")!
    public static let defaultTimeout: TimeInterval = 30

    var cacheAccount: String { DebridResolveKey.account(apiKey) }
    private let apiKey: String
    private let baseURL: URL

    public init(apiKey: String, baseURL: URL = TorBoxClient.defaultBaseURL) {
        self.apiKey = apiKey
        self.baseURL = baseURL
    }

    // MARK: DebridProvider

    public func validateCredentials() async throws -> DebridAccount {
        let payload: TorBoxAccountPayload = try await getEnvelope("/user/me", kind: .torbox)
        return DebridAccount(
            id: payload.id.map(String.init),
            email: payload.email,
            planName: TorBoxClient.planName(payload.plan),
            premiumExpiresAt: TorBoxClient.parseDate(payload.premium_expires_at),
            downloadedBytes: payload.total_downloaded
        )
    }

    public func listTorrents() async throws -> [DebridTorrent] {
        let payloads: [TorBoxTorrentPayload] = try await getEnvelope(
            "/torrents/mylist",
            query: [("bypass_cache", "true")],
            kind: .torbox
        )
        return payloads.map(\.mapped)
    }

    public func addMagnet(_ magnet: String, name: String? = nil) async throws -> DebridTorrent {
        let boundary = "fastio-\(UUID().uuidString)"
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"magnet\"\r\n\r\n")
        append(magnet)
        append("\r\n")
        if let name, !name.isEmpty {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"name\"\r\n\r\n")
            append(name)
            append("\r\n")
        }
        append("--\(boundary)--\r\n")

        let req = request(
            path: "/torrents/createtorrent",
            method: "POST",
            body: body,
            contentType: "multipart/form-data; boundary=\(boundary)"
        )
        let envelope: TorBoxEnvelope<TorBoxCreatedPayload> = try await send(req, kind: .torboxCreateTorrentUncached)
        if envelope.success == false {
            throw DebridError.api(message: envelope.error ?? envelope.detail ?? "create torrent failed")
        }
        guard let created = envelope.data else { throw DebridError.emptyResponse }
        return DebridTorrent(
            id: created.torrentID.map(String.init) ?? created.hash ?? "",
            name: name ?? "magnet",
            hash: created.hash?.lowercased(),
            status: .queued,
            files: (created.files ?? []).map(\.mapped)
        )
    }

    public func torrent(torrentID: String) async throws -> DebridTorrent? {
        let payload: TorBoxTorrentPayloadList = try await getEnvelope(
            "/torrents/mylist",
            query: [("id", torrentID), ("bypass_cache", "true")],
            kind: .torbox
        )
        guard let torrent = payload.items.first else { return nil }
        return torrent.mapped
    }

    public func checkCached(hashes: [String]) async throws -> [String: Bool] {
        guard !hashes.isEmpty else { return [:] }
        let normalized = hashes.map { $0.lowercased() }
        let ttl = CacheKind.checkCached.ttl

        var result: [String: Bool] = [:]
        var missing: [String] = []
        for hash in normalized {
            let key = "torbox:cached:\(hash)"
            if let entry = await ResponseCache.shared.lookup(key),
               entry.isFresh(ttl: ttl),
               let value = String(data: entry.data, encoding: .utf8) {
                result[hash] = value == "1"
            } else {
                missing.append(hash)
            }
        }
        guard !missing.isEmpty else { return result }

        var index = 0
        while index < missing.count {
            let chunk = Array(missing[index..<min(index + 100, missing.count)])
            index += 100
            let payload: TorBoxCheckCached = try await getEnvelope(
                "/torrents/checkcached",
                query: [
                    ("hash", chunk.joined(separator: ",")),
                    ("format", "list"),
                    ("list_files", "false")
                ],
                kind: .torbox
            )
            let cached = Set(payload.hashes.map { $0.lowercased() })
            for hash in chunk {
                let isCached = cached.contains(hash)
                result[hash] = isCached
                await ResponseCache.shared.store(
                    "torbox:cached:\(hash)",
                    data: Data((isCached ? "1" : "0").utf8)
                )
            }
        }
        return result
    }

    public func requestDownloadURL(torrentID: String, fileID: Int?) async throws -> URL {
        try await requestDownloadURL(torrentID: torrentID, fileID: fileID, failedHost: nil)
    }

    public func requestDownloadURL(torrentID: String, fileID: Int?, failedHost: String?, forceRefresh: Bool = false) async throws -> URL {
        // A negative ID is a parse placeholder, never a TorBox file: minting it
        // would return the wrong member (or the whole torrent).
        guard fileID.map({ $0 >= 0 }) != false else {
            throw DebridError.unexpectedShape("invalid file id")
        }
        let key = "torbox:requestdl:\(cacheAccount):\(baseURL.absoluteString):\(torrentID):\(fileID.map(String.init) ?? "all")"
        if let entry = await ResponseCache.shared.lookup(key),
           entry.isFresh(ttl: CacheKind.requestLink.ttl),
           let string = String(data: entry.data, encoding: .utf8),
           let url = URL(string: string) {
            if !forceRefresh, url.host?.lowercased() != failedHost?.lowercased() { return url }
            await ResponseCache.shared.invalidate(key)
        }

        return try await TorBoxMints.shared.run(key: key) {
            try await self.mintURL(torrentID: torrentID, fileID: fileID, cacheKey: key)
        }
    }

    private func mintURL(torrentID: String, fileID: Int?, cacheKey: String) async throws -> URL {
        let host = baseURL.host ?? "api.torbox.app"
        // A 429 is not an expired link: never mint while the host is blocked.
        let wait = await RateLimiter.shared.blockedFor(host: host)
        if wait > 0 { throw DebridError.rateLimited(retryAfter: wait) }

        var query: [(String, String)] = [
            ("token", apiKey),
            ("torrent_id", torrentID),
            ("redirect", "false"),
            ("zip_link", "false")
        ]
        if let fileID { query.append(("file_id", String(fileID))) }
        let urlString: String = try await getEnvelope(
            "/torrents/requestdl",
            query: query,
            kind: .torboxRequestDL
        )
        guard let url = URL(string: urlString), url.scheme == "https" || url.scheme == "http" else {
            throw DebridError.unexpectedShape("requestdl returned a non-URL payload")
        }
        await ResponseCache.shared.store(cacheKey, data: Data(url.absoluteString.utf8))
        return url
    }

    // MARK: Helpers

    private func request(
        path: String,
        query: [(String, String)] = [],
        method: String = "GET",
        body: Data? = nil,
        contentType: String? = nil
    ) -> URLRequest {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let basePath = comps?.path ?? ""
        comps?.path = basePath + path
        var items = comps?.queryItems ?? []
        items.append(contentsOf: query.map { URLQueryItem(name: $0.0, value: $0.1) })
        comps?.queryItems = items.isEmpty ? nil : items

        var req = URLRequest(url: comps?.url ?? baseURL)
        req.httpMethod = method
        req.timeoutInterval = TorBoxClient.defaultTimeout
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("fastio/0.1 (macOS)", forHTTPHeaderField: "User-Agent")
        if let body { req.httpBody = body }
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        return req
    }

    private func send<T: Decodable>(
        _ request: URLRequest,
        kind: RateLimiter.Kind
    ) async throws -> T {
        let url = request.url ?? baseURL
        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await HTTP.data(for: request, kind: kind)
        } catch is RateLimiter.WaitError {
            let wait = await RateLimiter.shared.blockedFor(host: url.host ?? "")
            if wait > 0 { throw DebridError.rateLimited(retryAfter: wait) }
            throw DebridError.transport(description: "The provider request could not complete.")
        } catch {
            throw DebridError.transport(description: "The provider request could not complete.")
        }

        if !(200..<300).contains(http.statusCode) {
            if http.statusCode == 429 || http.statusCode >= 500 {
                // HTTP has already applied this response to the host. Pass
                // its actual delay through to renewal without a second strike.
                let wait = await RateLimiter.shared.blockedFor(host: url.host ?? "")
                let advertised = RetryAfterParser.advertised(by: http)
                throw DebridError.rateLimited(retryAfter: max(advertised ?? 0, ceil(wait)))
            }
            let envelope = try? JSONDecoder().decode(TorBoxErrorEnvelope.self, from: data)
            if let code = envelope?.error, !code.isEmpty {
                let detail = envelope?.detail.map { " — \($0)" } ?? ""
                throw DebridError.api(message: "HTTP \(http.statusCode): \(code)\(detail)")
            }
            throw DebridError.http(status: http.statusCode, url: url)
        }

        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw DebridError.unexpectedShape(String(describing: error))
        }
    }

    private func getEnvelope<T: Decodable>(
        _ path: String,
        query: [(String, String)] = [],
        kind: RateLimiter.Kind = .torbox
    ) async throws -> T {
        let envelope: TorBoxEnvelope<T> = try await send(request(path: path, query: query), kind: kind)
        if envelope.success == false {
            throw DebridError.api(message: envelope.error ?? envelope.detail ?? "request failed")
        }
        guard let data = envelope.data else { throw DebridError.emptyResponse }
        return data
    }

    static func planName(_ plan: Int?) -> String? {
        switch plan {
        case 0: return "Free"
        case 1: return "Essential"
        case 2: return "Pro"
        case 3: return "Standard"
        default: return plan == nil ? nil : "Plan \(plan!)"
        }
    }

    static func parseDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}

// MARK: - File selection
//
// `Stream.fileIdx` is the addon's index into the torrent's file list. When it
// is absent, series must be matched by episode before falling back to size.

public enum DebridFilePicker {
    private static let videoExtensions = ["mkv", "mp4", "avi", "mov", "m4v", "webm", "ts"]

    public static func select(
        files: [DebridFile],
        fileIdx: Int?,
        season: Int?,
        episode: Int?,
        sizeBytes: Int64? = nil
    ) -> DebridFile? {
        guard !files.isEmpty else { return nil }
        // The stream's exact byte size names one file. In a multi-film pack the
        // addon's fileIdx and TorBox's file ids disagree: a 16.46 GB source
        // played a 29.1 GB film, mpv found no matching index and hung.
        if let sizeBytes, sizeBytes > 0 {
            let exact = files.filter { $0.sizeBytes == sizeBytes }
            if exact.count == 1 { return exact[0] }
        }
        let videos = files.filter { isVideo($0.name) && !isSample($0.name) }
        let wantsEpisode = season != nil && episode != nil
        func fits(_ f: DebridFile) -> Bool {
            guard let season, let episode else { return true }
            return matchesEpisode(f.name, season: season, episode: episode)
        }
        // Stremio's fileIdx is the torrent's own file order, which TorBox file ids
        // follow; the array position is only a fallback. Trust it unless it names a
        // different episode than the one requested.
        if let fileIdx {
            let byIndex = files.first(where: { $0.id == fileIdx })
                ?? (files.indices.contains(fileIdx) ? files[fileIdx] : nil)
            if let f = byIndex, !wantsEpisode || fits(f) { return f }
        }
        let largest: ([DebridFile]) -> DebridFile? = { $0.max { ($0.sizeBytes ?? 0) < ($1.sizeBytes ?? 0) } }
        if wantsEpisode, let match = largest(videos.filter(fits)) {
            return match
        }
        return largest(videos.isEmpty ? files : videos)
    }

    static func isSample(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("/sample/") || lower.hasPrefix("sample/")
            || lower.contains(".sample.") || lower.contains("-sample.")
    }

    // MARK: Season packs (strict)
    //
    // `select` above stays lenient for downloads and the daemon's re-resolve:
    // it always names some file. Playback of an episode uses `episodeFile`,
    // which answers nil instead of guessing inside an ambiguous pack, so a
    // season pack never starts the wrong episode.

    private static let episodeTagPattern = #/(?i)(?:^|[^a-z0-9])(?:s([0-9]+)[ ._-]*e([0-9]+)|([0-9]{1,2})x([0-9]{1,3}))(?![0-9])/#
    private static let seasonFolderPattern = #/(?i)(?:^|[^a-z0-9])(?:season[ ._-]*|s)([0-9]+)(?![a-z0-9])/#
    private static let episodeOnlyPattern = #/(?i)(?:^|[^a-z0-9])e([0-9]+)(?![0-9])/#
    private static let continuationPattern = #/(?i)^[ ._]*(?:e[0-9]+|x[0-9]+|-[ ._]*(?:e)?[0-9]{1,3}(?![0-9])(?=$|[ ._\-]))/#

    /// The episode file of a pack, or nil when the pack does not identify one.
    ///
    /// Order: the addon's index (unless it names another episode the pack
    /// also has), the unique standalone tag match, the addon's filename, the
    /// exact advertised size, then a single-title release with small extras.
    static func episodeFile(
        files: [DebridFile],
        fileIdx: Int?,
        season: Int?,
        episode: Int?,
        sizeBytes: Int64? = nil,
        filename: String? = nil
    ) -> DebridFile? {
        let addressable = files.filter { $0.id >= 0 }
        guard let season, let episode else {
            return select(files: addressable, fileIdx: fileIdx.flatMap { $0 >= 0 ? $0 : nil },
                          season: nil, episode: nil, sizeBytes: sizeBytes)
        }
        let playable = playableVideos(in: addressable)
        let indexed = fileIdx.flatMap { index -> DebridFile? in
            guard index >= 0 else { return nil }
            return addressable.first { $0.id == index } ?? (files.indices.contains(index) ? files[index] : nil)
        }
        let tagged = playable.map { ($0, episodeTag(in: $0.name)) }
        let wanted = tagged.compactMap { file, tag in tag?.season == season && tag?.episode == episode ? file : nil }

        if let indexed, indexed.id >= 0, playable.contains(indexed) {
            let tag = episodeTag(in: indexed.name)
            let agrees = tag.map { $0.season == season && $0.episode == episode } ?? true
            // An index that names a different episode is only trusted when the
            // pack has no file tagged with the requested one (absolute numbering).
            if agrees || wanted.isEmpty { return indexed }
        }

        let untagged = tagged.allSatisfy { $0.1 == nil }
        let candidates = untagged ? playable : wanted
        if candidates.count == 1 { return candidates[0] }
        if let filename, let basename = pathComponents(filename).last {
            let named = candidates.filter {
                pathComponents($0.name).last == basename || $0.shortName.flatMap { pathComponents($0).last } == basename
            }
            if named.count == 1 { return named[0] }
        }
        if let sizeBytes, sizeBytes > 0 {
            let exact = candidates.filter { $0.sizeBytes == sizeBytes }
            if exact.count == 1 { return exact[0] }
        }

        // A single-title release may carry short playable extras. Require known
        // sizes and cap both each extra and their combined size.
        guard untagged, let main = candidates.indices.max(by: {
            (candidates[$0].sizeBytes ?? 0) < (candidates[$1].sizeBytes ?? 0)
        }), let mainSize = candidates[main].sizeBytes, mainSize > 0 else { return nil }
        let extraLimit = min(mainSize / 5, 256 * 1024 * 1024)
        var remainingExtraBytes = mainSize / 4
        for index in candidates.indices where index != main {
            guard let size = candidates[index].sizeBytes, size > 0, size <= extraLimit,
                  size <= remainingExtraBytes else { return nil }
            remainingExtraBytes -= size
        }
        return candidates[main]
    }

    /// Torrent lists can be long; async callers run the match off the main actor.
    static func resolve(files: [DebridFile], fileIdx: Int?, season: Int?, episode: Int?,
                                    sizeBytes: Int64? = nil, filename: String? = nil) async -> DebridFile? {
        episodeFile(files: files, fileIdx: fileIdx, season: season, episode: episode,
                    sizeBytes: sizeBytes, filename: filename)
    }

    /// A sample is marked by name or folder and is never more than a tenth of
    /// the largest video, so a title that merely contains "sample" survives.
    static func isSample(_ name: String, size: Int64?, largest: Int64) -> Bool {
        if let size, size > largest / 10 { return false }
        let parts = pathComponents(name)
        guard let basename = parts.last else { return false }
        return parts.dropLast().contains { $0 == "sample" || $0 == "samples" }
            || basename.contains("-sample.") || basename.contains(".sample.")
            || (String(basename) as NSString).deletingPathExtension == "sample"
    }

    /// Addressable, non-empty, non-sample video files.
    static func playableVideos(in files: [DebridFile]) -> [DebridFile] {
        let videos = files.filter { $0.id >= 0 && ($0.sizeBytes ?? 1) > 0 && isVideo($0.name) }
        let largest = videos.compactMap(\.sizeBytes).max() ?? 0
        return videos.filter { !isSample($0.name, size: $0.sizeBytes, largest: largest) }
    }

    /// `S01E02`, `1x02`, or `E02` inside a season folder. `combined` marks a
    /// multi-episode file (`S01E02E03`, `S01E02-E03`, `1x2-3`): it can be
    /// started explicitly but is never an implicit next-file advance.
    static func episodeTag(in path: String) -> (season: Int, episode: Int, combined: Bool)? {
        let parts = pathComponents(path)
        guard let basename = parts.last else { return nil }
        let name = String(basename)
        let stem = isVideo(name) ? (name as NSString).deletingPathExtension : name
        let matches = stem.matches(of: episodeTagPattern)
        if let match = matches.first,
           let season = (match.1 ?? match.3).flatMap({ Int($0) }),
           let episode = (match.2 ?? match.4).flatMap({ Int($0) }) {
            let combined = matches.count > 1
                || stem[match.range.upperBound...].prefixMatch(of: continuationPattern) != nil
            return (season, episode, combined)
        }
        guard let match = stem.firstMatch(of: episodeOnlyPattern), let episode = Int(match.1),
              let folder = parts.dropLast().last(where: { $0.firstMatch(of: seasonFolderPattern) != nil }),
              let seasonMatch = folder.firstMatch(of: seasonFolderPattern),
              let season = Int(seasonMatch.1) else { return nil }
        let combined = stem.matches(of: episodeOnlyPattern).count > 1
            || stem[match.range.upperBound...].prefixMatch(of: continuationPattern) != nil
        return (season, episode, combined)
    }

    private static func pathComponents(_ path: String) -> [Substring] {
        path.lowercased().replacingOccurrences(of: "\\", with: "/").split(separator: "/")
    }

    static func isVideo(_ name: String) -> Bool {
        videoExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func matchesEpisode(_ path: String, season: Int, episode: Int) -> Bool {
        let lower = path.lowercased()
        if containsToken(lower, String(format: "s%02de%02d", season, episode)) { return true }
        for token in [
            String(format: "%dx%02d", season, episode),
            String(format: "%02dx%02d", season, episode)
        ] where containsToken(lower, token) {
            return true
        }
        // "E02" only counts inside a folder that names the season.
        let components = lower.split(separator: "/").map(String.init)
        guard let basename = components.last else { return false }
        let folders = components.dropLast()
        let seasonFolder = folders.contains { folder in
            containsToken(folder, String(format: "season %d", season))
                || containsToken(folder, String(format: "season %02d", season))
                || containsToken(folder, String(format: "s%02d", season))
        }
        return seasonFolder && containsToken(basename, String(format: "e%02d", episode))
    }

    private static func containsToken(_ haystack: String, _ token: String) -> Bool {
        var start = haystack.startIndex
        while let range = haystack.range(of: token, range: start..<haystack.endIndex) {
            let beforeOK = range.lowerBound == haystack.startIndex
                || !haystack[haystack.index(before: range.lowerBound)].isNumber
            let afterOK = range.upperBound == haystack.endIndex
                || !haystack[range.upperBound].isNumber
            if beforeOK && afterOK { return true }
            start = range.upperBound
        }
        return false
    }
}

// MARK: - Persisted debrid link cache
//
// Remembers which torrent/file a hash resolved to and the minted CDN URL, so a
// replay inside the URL's 3 h lifetime costs zero API calls. LRU, capped, and
// written off the caller's thread.

public struct DebridLinkEntry: Codable, Sendable {
    public var torrentID: String
    public var fileID: Int?
    /// The provider's size for `fileID`, when known. Optional so older
    /// `debrid-links.json` files keep decoding.
    public var sizeBytes: Int64?
    public var url: String
    public var mintedAt: Date
    /// `itemID` / `itemID:s:e`, the key WatchHistory and Continue Watching use.
    /// Optional so older `debrid-links.json` files keep decoding.
    public var playbackKey: String?

    public init(
        torrentID: String,
        fileID: Int?,
        url: String,
        mintedAt: Date,
        playbackKey: String? = nil,
        sizeBytes: Int64? = nil
    ) {
        self.torrentID = torrentID
        self.fileID = fileID
        self.sizeBytes = sizeBytes
        self.url = url
        self.mintedAt = mintedAt
        self.playbackKey = playbackKey
    }
}

/// One key shape for the player and the speculative path, so a link minted in
/// the background is found by the click that follows.
public enum DebridResolveKey {
    static func account(_ key: String) -> String {
        SHA256.hash(data: Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    public static func make(hash: String, fileIdx: Int?, season: Int?, episode: Int?, account: String? = nil) -> String {
        let fileKey = fileIdx.flatMap { $0 >= 0 ? String($0) : nil }
        let prefix = (account.map { $0 + "/" } ?? "") + hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // "f3": an episode's resolution depends on the episode asked for, not
        // only the addon index (a wrong index is overridden by the pack's tags),
        // so the episode is part of the key. f2 entries are still read once,
        // through `DebridLinkCache.entry(for:playbackKey:)`.
        if let season, let episode {
            return prefix + "|s\(season)e\(episode)|\(fileKey ?? "auto")|f3"
        }
        // "f2": links minted before files were matched by size could point
        // at another film of the same pack; the old keys are never read again.
        return prefix + "|\(fileKey ?? "auto")|f2"
    }

    /// A daemon byte-cache key for one provider file. Used only when the addon
    /// gave neither an index nor an exact size, where `hash/-/-` would be the
    /// same key for every episode of a pack.
    static func mediaCacheKey(hash: String, torrentID: String, fileID: Int, account: String,
                              sizeBytes: Int64? = nil) -> String {
        let digest = SHA256.hash(data: Data("torbox|\(account)|\(hash.lowercased())|\(torrentID)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return NvpDaemonClient.cacheKey(hash: digest, fileIdx: fileID, size: sizeBytes)
    }
}

public final class DebridLinkCache: @unchecked Sendable {
    public static let shared = DebridLinkCache()
    public static let maxEntries = 500
    /// TorBox links last ~3 h; reuse only while ≥ 45 min remain so a film
    /// started from a cached link doesn't expire mid-play. The playback
    /// settings row can shorten this or disable reuse entirely.
    private static let lifetime = OSAllocatedUnfairLock(initialState: TimeInterval(2 * 60 * 60 + 15 * 60))
    public static var linkLifetime: TimeInterval {
        get { lifetime.withLock { $0 } }
        set { lifetime.withLock { $0 = newValue } }
    }

    private let queue = DispatchQueue(label: "com.fastio.debrid-link-cache")
    private let writer = PlaybackCacheWriter()
    let byteKeys = ResolvedPlaybackFile.KeySpace()
    private var entries: [String: DebridLinkEntry] = [:]
    private var order: [String] = []
    private let directory: URL?
    private var loadedFile: URL?
    private var loadedOverride: URL?
    /// Resolved at use, so a test's `StoreLocation.overrideDirectory` keeps
    /// the shared cache out of the real Application Support folder.
    public init() { directory = nil }
    init(directory: URL) { self.directory = directory }

    /// Resolution, hover and display reads leave both LRU and disk untouched.
    public func entry(for key: String, playbackKey: String? = nil) async -> DebridLinkEntry? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.loadIfNeeded()
                let value = self.lookupLocked(key, playbackKey: playbackKey)
                continuation.resume(returning: value)
            }
        }
    }

    /// Only confirmed playback promotes a hit. Keep the LRU in memory until
    /// the next mutation, and never extend the provider's mint timestamp.
    func confirmed(key: String, playbackKey: String, url: String) {
        queue.async {
            self.loadIfNeeded()
            guard let entry = self.entries[key], entry.url == url,
                  entry.playbackKey == nil || entry.playbackKey == playbackKey else { return }
            self.touch(key)
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
        await writer.flush()
    }

    /// Most recent fresh link for a playback row (X5 Continue Watching).
    public func entry(forPlaybackKey playbackKey: String, account: String) async -> DebridLinkEntry? {
        await withCheckedContinuation { continuation in
            self.queue.async {
                self.loadIfNeeded()
                let latest = self.entries.lazy.filter { $0.key.hasPrefix(account + "/") && $0.value.playbackKey == playbackKey }
                    .map(\.value).max { $0.mintedAt < $1.mintedAt }
                continuation.resume(returning: latest)
            }
        }
    }

    public func store(_ entry: DebridLinkEntry, for key: String) async {
        guard entry.fileID.map({ $0 >= 0 }) != false else { return }
        await withCheckedContinuation { continuation in
            queue.async {
                self.loadIfNeeded()
                self.entries[key] = entry
                self.touch(key)
                self.evictIfNeeded()
                self.persistLocked()
                continuation.resume()
            }
        }
    }

    /// A renewed or recovered link for the file already stored at `key`. A
    /// link that does not know the provider size keeps the size the earlier
    /// entry recorded for that same torrent file (never another file's).
    public func storeRenewed(_ entry: DebridLinkEntry, for key: String) async {
        guard entry.fileID.map({ $0 >= 0 }) != false else { return }
        await withCheckedContinuation { continuation in
            queue.async {
                self.loadIfNeeded()
                var entry = entry
                if entry.sizeBytes == nil, let previous = self.entries[key],
                   previous.torrentID == entry.torrentID, previous.fileID == entry.fileID {
                    entry.sizeBytes = previous.sizeBytes
                }
                self.entries[key] = entry
                self.touch(key)
                self.evictIfNeeded()
                self.persistLocked()
                continuation.resume()
            }
        }
    }

    public func invalidate(host: String) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.loadIfNeeded()
                let keys = self.entries.compactMap { key, entry in
                    URL(string: entry.url)?.host?.lowercased() == host.lowercased() ? key : nil
                }
                if !keys.isEmpty {
                    let removed = Set(keys)
                    for key in keys { self.entries[key] = nil }
                    self.order.removeAll { removed.contains($0) }
                    self.persistLocked()
                }
                continuation.resume()
            }
        }
    }

    // MARK: Queue-confined helpers

    private func loadIfNeeded() {
        let override = directory ?? StoreLocation.overrideDirectory
        guard loadedFile == nil || override != loadedOverride else { return }
        let file = (override ?? StoreLocation.directory).appendingPathComponent("debrid-links.json")
        loadedFile = file
        loadedOverride = override
        entries.removeAll()
        order.removeAll()
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String: DebridLinkEntry].self, from: data) else {
            return
        }
        entries = decoded.filter { $0.value.fileID.map({ $0 >= 0 }) != false }
        order = entries.keys.sorted { lhs, rhs in
            (decoded[lhs]?.mintedAt ?? .distantPast) < (decoded[rhs]?.mintedAt ?? .distantPast)
        }
        evictIfNeeded()
    }

    /// Episode keys moved from `hash|idx|f2` / `hash|sXeY|f2` to f3. A fresh f2
    /// link is still used once it provably names the same episode: by its
    /// playback key, or (without one) by a provider ID equal to the index.
    private func lookupLocked(_ key: String, playbackKey: String?) -> DebridLinkEntry? {
        if let value = entries[key] { return value }
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[3] == "f3" else { return nil }
        let indexed = parts[2] != "auto"
        let legacyKey = "\(parts[0])|\(indexed ? parts[2] : parts[1])|f2"
        guard let legacy = entries[legacyKey] else { return nil }
        if indexed {
            let matches = legacy.playbackKey.map { $0 == playbackKey }
                ?? legacy.fileID.map { String($0) == parts[2] }
                ?? false
            guard matches else { return nil }
        }
        return legacy
    }

    private func touch(_ key: String) {
        guard order.last != key else { return }
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
        order.append(key)
    }

    private func evictIfNeeded() {
        while order.count > Self.maxEntries {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    private func persistLocked() {
        guard let loadedFile else { return }
        writer.write(entries, to: loadedFile)
    }
}

// MARK: - TorBox wire types (file-private)

private struct TorBoxEnvelope<T: Decodable>: Decodable {
    var success: Bool?
    var error: String?
    var detail: String?
    var data: T?

    enum CodingKeys: String, CodingKey { case success, error, detail, data }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = (try? c.decodeIfPresent(Bool.self, forKey: .success)) ?? nil
        error = (try? c.decodeIfPresent(String.self, forKey: .error)) ?? nil
        detail = (try? c.decodeIfPresent(String.self, forKey: .detail)) ?? nil
        data = (try? c.decodeIfPresent(T.self, forKey: .data)) ?? nil
    }
}

/// Error-only view of the standard { success, error, detail } envelope so a
/// non-2xx body can still surface TorBox's error code.
private struct TorBoxErrorEnvelope: Decodable {
    var success: Bool?
    var error: String?
    var detail: String?
}

private struct TorBoxFilePayload: Decodable {
    var id: Int?
    var name: String?
    var size: Int64?
    var short_name: String?

    var mapped: DebridFile {
        DebridFile(
            id: id ?? 0,
            name: name ?? "file",
            sizeBytes: size,
            shortName: short_name
        )
    }
}

/// mylist with `id=` may answer one object instead of an array.
private struct TorBoxTorrentPayloadList: Decodable {
    var items: [TorBoxTorrentPayload]

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let list = try? single.decode([TorBoxTorrentPayload].self) {
            items = list
            return
        }
        items = [try single.decode(TorBoxTorrentPayload.self)]
    }
}

private struct TorBoxTorrentPayload: Decodable {
    var id: Int?
    var hash: String?
    var name: String?
    var size: Int64?
    var download_state: String?
    var progress: Double?
    var files: [TorBoxFilePayload]?

    var mapped: DebridTorrent {
        let rawProgress = progress ?? 0
        return DebridTorrent(
            id: id.map(String.init) ?? hash ?? UUID().uuidString,
            name: name ?? "Untitled torrent",
            hash: hash?.lowercased(),
            sizeBytes: size,
            status: TorrentStatus.map(download_state),
            progress: rawProgress > 1.5 ? min(rawProgress / 100, 1) : max(0, min(rawProgress, 1)),
            files: (files ?? []).map(\.mapped),            rawState: download_state
        )
    }
}

/// createtorrent answers either `{ torrent_id, hash }` or a full torrent list.
private struct TorBoxCreatedPayload: Decodable {
    var torrentID: Int?
    var hash: String?
    var files: [TorBoxFilePayload]?

    enum CodingKeys: String, CodingKey {
        case torrentID = "torrent_id"
        case hash
        case files
    }

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let list = try? single.decode([TorBoxTorrentPayload].self) {
            torrentID = list.first?.id
            hash = list.first?.hash
            files = list.first?.files
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        torrentID = (try? c.decodeIfPresent(Int.self, forKey: .torrentID)) ?? nil
        hash = (try? c.decodeIfPresent(String.self, forKey: .hash)) ?? nil
        files = (try? c.decodeIfPresent([TorBoxFilePayload].self, forKey: .files)) ?? nil
    }
}

/// Accepts any JSON value; used for opaque map values in checkcached.
private struct TorBoxAnyValue: Decodable {
    init(from decoder: Decoder) throws {}
}

private struct TorBoxCachedEntry: Decodable {
    var hash: String?
}

/// checkcached shape varies: plain hash list, array of objects with `hash`,
/// or a map keyed by hash (only cached entries present). All three reduce to
/// "this hash is present == cached now".
private struct TorBoxCheckCached: Decodable {
    var hashes: [String]

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let list = try? single.decode([String].self) {
            hashes = list
            return
        }
        if let entries = try? single.decode([TorBoxCachedEntry].self) {
            hashes = entries.compactMap(\.hash)
            return
        }
        if let map = try? single.decode([String: TorBoxAnyValue?].self) {
            hashes = Array(map.keys)
            return
        }
        throw DebridError.unexpectedShape("checkcached payload")
    }
}

private struct TorBoxAccountPayload: Decodable {
    var id: Int?
    var email: String?
    var plan: Int?
    var premium_expires_at: String?
    var total_downloaded: Int64?

    init(from decoder: Decoder) throws {
        let single = try? decoder.singleValueContainer()
        if let list = try? single?.decode([TorBoxAccountPayload].self) {
            self = list.first ?? TorBoxAccountPayload()
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(Int.self, forKey: .id)) ?? nil
        email = (try? c.decodeIfPresent(String.self, forKey: .email)) ?? nil
        plan = (try? c.decodeIfPresent(Int.self, forKey: .plan)) ?? nil
        premium_expires_at = (try? c.decodeIfPresent(String.self, forKey: .premium_expires_at)) ?? nil
        total_downloaded = (try? c.decodeIfPresent(Int64.self, forKey: .total_downloaded)) ?? nil
    }

    init() {}

    enum CodingKeys: String, CodingKey {
        case id, email, plan
        case premium_expires_at
        case total_downloaded
    }
}
