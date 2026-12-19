import Foundation

struct AddonCaption: Codable, Hashable, Sendable {
    let id: String?
    let lang: String
    let url: String

    var remoteURL: URL? {
        guard let value = URL(string: url), ["http", "https"].contains(value.scheme?.lowercased() ?? ""),
              value.host?.isEmpty == false, value.user == nil, value.password == nil else { return nil }
        return value
    }

    var label: String { Locale.current.localizedString(forLanguageCode: lang) ?? lang }
}

struct AddonCaptionRequest: Equatable, Sendable {
    let type: String
    let videoID: String
    var videoHash: String?
    var videoSize: Int64?
    var filename: String?

    func resourceURL(_ client: AddonClient) -> URL? {
        var extras: [String] = []
        if let videoHash, videoHash.utf8.count == 16, videoHash.allSatisfy(\.isHexDigit) {
            extras.append("videoHash=" + videoHash)
        }
        if let videoSize, videoSize > 0 { extras.append("videoSize=\(videoSize)") }
        if let filename, !filename.isEmpty {
            let name = (filename as NSString).lastPathComponent
            extras.append("filename=" + AddonClient.percentEncodeQueryComponent(name))
        }
        let path = ["subtitles", AddonClient.percentEncodeSegment(type), AddonClient.percentEncodeSegment(videoID)]
            + (extras.isEmpty ? [] : [extras.joined(separator: "&")])
        return client.makeURL(path: path.joined(separator: "/") + ".json")
    }
}

struct CloudCaptionSource: Equatable, Sendable {
    let torrentID: String
    let videoID: Int
    let account: String
    let knownFiles: [DebridFile]?

    func matchingFiles(_ files: [DebridFile]) -> [DebridFile] {
        guard let video = files.first(where: { $0.id == videoID }) else { return [] }
        func stem(_ file: DebridFile) -> String {
            ((file.name as NSString).deletingPathExtension as NSString).lastPathComponent.lowercased()
        }
        let videoStem = stem(video)
        let videoDirectory = (video.name as NSString).deletingLastPathComponent.lowercased()
        let nearby = files.filter { DebridFilePicker.isVideo($0.name) &&
            ($0.name as NSString).deletingLastPathComponent.lowercased() == videoDirectory }
        return files.filter { file in
            guard ["srt", "vtt", "ass", "ssa"].contains((file.name as NSString).pathExtension.lowercased()),
                  (file.sizeBytes ?? 1) > 0, (file.sizeBytes ?? 1) <= 4 * 1024 * 1024 else { return false }
            let name = stem(file)
            let folder = (file.name as NSString).deletingLastPathComponent.lowercased()
            let attached = folder == videoDirectory || (folder as NSString).deletingLastPathComponent == videoDirectory
            guard attached, !videoStem.isEmpty else { return false }
            let matched = nearby.filter { candidate in
                let prefix = stem(candidate)
                return name == prefix || [".", "-", "_", " "].contains { name.hasPrefix(prefix + $0) }
            }.max { stem($0).count < stem($1).count }
            if let matched { return matched.id == videoID }
            // A bare language code is only unambiguous beside a single video.
            return nearby.count == 1 && (2...3).contains(name.count) && name.allSatisfy(\.isLetter) &&
                Locale.LanguageCode.isoLanguageCodes.contains(Locale.LanguageCode(name))
        }
    }
}

/// Subtitle files are scoped to one player. An already-loaded local file can be
/// selected again by mpv without opening the movie or making a network request.
actor CaptionFiles {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-captions-" + UUID().uuidString)
    private var files: [URL: URL] = [:]
    private var order: [URL] = []
    private let read: @Sendable (URL) async throws -> Data

    init(read: @escaping @Sendable (URL) async throws -> Data = {
        try await SubtitleSyncFetch.read($0, limit: 4 * 1024 * 1024)
    }) { self.read = read }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func file(for url: URL, cloudTransfer: Bool = false) async throws -> URL {
        if let saved = files[url] { return saved }
        let data: Data
        if cloudTransfer {
            let directory = MediaConnectionSlot.sharedDirectory
            let slot = try await MediaConnectionSlot.acquire(in: directory, for: url)
            defer { withExtendedLifetime(slot) {} }
            data = try await SubtitleSyncFetch.read(url, limit: 4 * 1024 * 1024, dedicatedConnection: true) { http in
                if let delay = DownloadStream.backoff(http), let key = MediaCooldown.hostKey(http.url ?? url) {
                    MediaCooldown.record(in: directory, key: key, seconds: delay)
                }
            }
        } else { data = try await read(url) }
        try Task.checkCancellation()
        if let saved = files[url] { return saved }
        // Pass only recognized text captions to the player. Its global media
        // headers and playlist handling must never be used to fetch a sidecar.
        let header = String(decoding: data.prefix(4096), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        let ext: String
        if header.hasPrefix("[Script Info]") { ext = "ass" }
        else {
            _ = try SubtitleCueParser.starts(in: data)
            ext = header.hasPrefix("WEBVTT") ? "vtt" : "srt"
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try data.write(to: file, options: .atomic)
        order.append(url)
        files[url] = file
        if order.count > 8, let evicted = files.removeValue(forKey: order.removeFirst()) {
            try? FileManager.default.removeItem(at: evicted)
        }
        return file
    }
}

// A malformed optional sidecar must never discard an otherwise playable stream.
extension KeyedDecodingContainer {
    func decodeIfPresent(_ type: [AddonCaption].Type, forKey key: Key) throws -> [AddonCaption]? {
        guard var list = try? nestedUnkeyedContainer(forKey: key) else { return nil }
        var result: [AddonCaption] = []
        while !list.isAtEnd, result.count < 250 {
            let entry = try list.superDecoder()
            if let caption = try? AddonCaption(from: entry), caption.remoteURL != nil { result.append(caption) }
        }
        return result
    }
}
