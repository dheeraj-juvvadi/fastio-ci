import CNuvioEngine
import Foundation

struct TorrentPreferences: Codable, Hashable, Sendable {
    enum Profile: String, Codable, CaseIterable { case soft, balanced, fast }
    enum Cache: Int, Codable, CaseIterable { case memory = 0, two = 2, five = 5, ten = 10 }
    var enabled = false
    var upload = false
    var hideStatistics = false
    var profile = Profile.balanced
    var cache = Cache.two
}

enum TorrentPlaybackError: LocalizedError {
    case library, invalidSource, failed, timedOut, active, invalidRoute
    var errorDescription: String? {
        switch self {
        case .library: "The bundled torrent engine could not start."
        case .invalidSource: "This source has an invalid torrent identity."
        case .failed: "The torrent engine could not prepare a playable file."
        case .timedOut: "No playable torrent metadata arrived in time. Try another source."
        case .active: "Stop torrent playback before clearing its cache."
        case .invalidRoute: "The torrent engine did not return a local stream."
        }
    }
}

enum TorrentSource: Sendable {
    case magnet(String), data(Data)

    static func identity(_ stream: Stream) -> (String, [String])? {
        if let raw = stream.url, !raw.isEmpty {
            guard let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "magnet",
                  let xt = parts.queryItems?.first(where: { $0.name == "xt" && $0.value?.lowercased().hasPrefix("urn:btih:") == true })?.value else { return nil }
            return (String(xt.dropFirst(9)), (parts.queryItems ?? []).filter { $0.name == "tr" }.compactMap(\.value))
        }
        guard let hash = stream.infoHash, !hash.isEmpty else { return nil }
        return (hash, stream.sources ?? [])
    }

    static func magnet(hash: String, trackers: [String]) throws -> String {
        let hash = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (hash.utf8.count == 40 && hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }))
            || (hash.utf8.count == 32 && hash.utf8.allSatisfy({ (97...122).contains($0) || (50...55).contains($0) })) else {
            throw TorrentPlaybackError.invalidSource
        }
        var parts = URLComponents()
        parts.scheme = "magnet"
        var query = [URLQueryItem(name: "xt", value: "urn:btih:" + hash)]
        var seen = Set<String>()
        for source in trackers.prefix(64) {
            let value = source.hasPrefix("tracker:") ? String(source.dropFirst(8)) : source
            guard value.utf8.count < 2048, let url = URL(string: value), let scheme = url.scheme?.lowercased(),
                  ["udp", "http", "https"].contains(scheme), url.host != nil, seen.insert(value).inserted else { continue }
            query.append(URLQueryItem(name: "tr", value: value))
        }
        parts.queryItems = query
        guard let magnet = parts.string else { throw TorrentPlaybackError.invalidSource }
        return magnet
    }
}

struct PreparedTorrent: Sendable {
    let url: URL
    let fileIndex: UInt32
    let size: UInt64
}

/// The native API is serialized outside the UI actor. An old session's stop
/// cannot destroy the replacement engine while metadata or pieces are arriving.
actor TorrentEngine {
    static let shared = TorrentEngine()

    private var engine: OpaquePointer?
    private var owner: UUID?

    static func cacheRoot(profile: UUID) -> URL {
        StoreLocation.directory.appendingPathComponent("torrent-cache", isDirectory: true)
            .appendingPathComponent(profile.uuidString.lowercased(), isDirectory: true)
    }

    static var libraryURL: URL? {
        let bundled = Bundle.main.privateFrameworksURL?.appendingPathComponent("libnuvio_engine.dylib")
        if let bundled, FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        #if DEBUG
        let vendor = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CNuvioEngine/vendor/libnuvio_engine.dylib")
        if FileManager.default.fileExists(atPath: vendor.path) { return vendor }
        #endif
        return nil
    }

    func prepare(token: UUID, source: TorrentSource, fileIndex: Int?, filename: String?, options: TorrentPreferences,
                 root: URL, library: URL? = TorrentEngine.libraryURL) async throws -> PreparedTorrent {
        try Task.checkCancellation()
        guard options.enabled else { throw TorrentPlaybackError.invalidSource }
        guard let library else { throw TorrentPlaybackError.library }
        if let owner { close(token: owner) }
        let state = root.appendingPathComponent("state"), cache = root.appendingPathComponent("pieces")
        for dir in [state, cache] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // Each preset controls libtorrent scheduling. Disk retention is separate
        // from the bounded working set required for continuous range streaming.
        let profile: UInt32 = options.profile == .soft ? 0 : options.profile == .fast ? 2 : 1
        let mib = UInt64(1024 * 1024)
        let memory: UInt64 = options.cache == .memory ? 128 * mib : 64 * mib
        guard let handle = ft_create(library.path, state.path, cache.path, memory,
            UInt64(options.cache.rawValue) * 1024 * mib, profile, options.upload ? 1 : 0, "/etc/ssl/cert.pem") else {
            throw TorrentPlaybackError.library
        }
        owner = token
        engine = handle
        do {
            var addID: UInt64 = 0
            let status: UInt32
            switch source {
            case .magnet(let magnet):
                status = ft_add_magnet(handle, magnet, &addID)
            case .data(let data):
                guard !data.isEmpty, data.count <= 8 * 1024 * 1024 else { throw TorrentPlaybackError.invalidSource }
                status = data.withUnsafeBytes { ft_add_data(handle, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &addID) }
            }
            guard status == 0 else { throw TorrentPlaybackError.invalidSource }
            var preparedID: UInt64?
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(60)
            while clock.now < deadline {
                try Task.checkCancellation()
                guard owner == token else { throw CancellationError() }
                var event = nuvio_engine_event()
                let poll = ft_poll(handle, &event)
                if poll == NUVIO_ENGINE_STATUS_NO_EVENT.rawValue {
                    try await Task.sleep(for: .milliseconds(40))
                    continue
                }
                guard poll == 0, event.type != NUVIO_ENGINE_EVENT_TORRENT_ERROR.rawValue else { throw TorrentPlaybackError.failed }
                if event.type == NUVIO_ENGINE_EVENT_TORRENT_METADATA_READY.rawValue, event.request_id == addID, preparedID == nil {
                    let torrentID = Self.string(&event.torrent_id)
                    var id: UInt64 = 0
                    let file = fileIndex.flatMap(UInt32.init(exactly:)) ?? UInt32.max
                    let result = ft_prepare(handle, torrentID, file, filename ?? "", &id)
                    guard result == 0 else { throw TorrentPlaybackError.failed }
                    preparedID = id
                } else if event.type == NUVIO_ENGINE_EVENT_STREAM_PREPARED.rawValue, event.request_id == preparedID {
                    guard let url = URL(string: Self.string(&event.stream_url)), url.scheme == "http",
                          ["127.0.0.1","localhost","[::1]"].contains(url.host), url.port != nil,
                          url.user == nil, url.password == nil else { throw TorrentPlaybackError.invalidRoute }
                    return PreparedTorrent(url: url, fileIndex: event.file_index, size: event.file_size)
                }
            }
            throw TorrentPlaybackError.timedOut
        } catch {
            close(token: token)
            throw error
        }
    }

    private static func string<T>(_ tuple: inout T) -> String {
        withUnsafeBytes(of: &tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    func status(token: UUID) -> String? {
        guard owner == token, let engine else { return nil }
        var snapshot = nuvio_engine_stats()
        guard ft_stats(engine, &snapshot) == 0 else { return nil }
        let rate = ByteCountFormatter.string(fromByteCount: Int64(clamping: snapshot.download_rate_bytes_per_second), countStyle: .file)
        return "\(snapshot.connected_peers) peers · \(rate)/s"
    }

    func close(token: UUID) {
        guard owner == token else { return }
        ft_destroy(engine)
        engine = nil
        owner = nil
    }

    func clearCache(profile: UUID) throws {
        guard owner == nil else { throw TorrentPlaybackError.active }
        let directory = Self.cacheRoot(profile: profile)
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }
}
