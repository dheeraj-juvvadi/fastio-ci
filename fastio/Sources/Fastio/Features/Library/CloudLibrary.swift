import Foundation
import Combine

enum LibraryCloudProvider: String, CaseIterable, Codable, Sendable {
    case torbox, premiumize
    var title: String { self == .torbox ? "TorBox" : "Premiumize" }
    var kinds: [LibraryCloudKind] { self == .torbox ? [.torrent, .usenet, .web] : [.file] }
}

enum LibraryCloudKind: String, CaseIterable, Codable, Sendable {
    case torrent = "torrents", usenet, web = "webdl", file
    var title: String {
        switch self {
        case .torrent: "Torrents"
        case .usenet: "Usenet"
        case .web: "Web downloads"
        case .file: "Files"
        }
    }
    var provider: LibraryCloudProvider { self == .file ? .premiumize : .torbox }
}

struct LibraryCloudLocator: Codable, Hashable, Sendable {
    let kind: LibraryCloudKind
    let item: String
    let file: String
}

struct LibraryCloudFile: Identifiable, Equatable, Sendable {
    let providerID: String?
    let name: String
    let size: Int64?
    let mime: String?
    var path: String? = nil
    var directURL: URL? = nil
    var infected = false
    var isSample: Bool { DebridFilePicker.isSample(path ?? name) }
    var id: String { providerID.map { "id:" + $0 } ?? "name:" + name }
    var isVideo: Bool {
        mime?.lowercased().hasPrefix("video/") == true || DebridFilePicker.isVideo(name)
            || ["3g2", "3gp", "divx", "mts", "ogm", "ogv"].contains((name as NSString).pathExtension.lowercased())
    }
}

struct LibraryCloudItem: Identifiable, Equatable, Sendable {
    let kind: LibraryCloudKind
    let providerID: String
    let name: String
    let status: String
    let ready: Bool
    let files: [LibraryCloudFile]
    var hash: String? = nil
    var activity = CloudActivity()
    // Queued downloads have an independent id space and control endpoint.
    var id: String { (activity.inQueue ? "queued:" : "") + kind.provider.rawValue + ":" + kind.rawValue + ":" + providerID }
    var downloadable: [LibraryCloudFile] {
        ready ? files.filter { $0.isVideo && $0.providerID != nil && !$0.isSample && !$0.infected && $0.size != 0 } : []
    }
    func locator(for file: LibraryCloudFile) -> LibraryCloudLocator? {
        file.providerID.map { LibraryCloudLocator(kind: kind, item: providerID, file: $0) }
    }
    func matches(provider: LibraryCloudProvider?, type: LibraryCloudKind?, search: String) -> Bool {
        guard provider == nil || provider == kind.provider, type == nil || type == kind else { return false }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || name.localizedCaseInsensitiveContains(term) || files.contains { $0.name.localizedCaseInsensitiveContains(term) }
    }
    var captions: [DebridFile] {
        files.compactMap { file in
            guard !file.infected, let value = file.providerID, let id = Int(value), id >= 0 else { return nil }
            return DebridFile(id: id, name: file.path ?? file.name, sizeBytes: file.size, shortName: file.name)
        }
    }
}

extension DebridSettings {
    var cloudProviders: [LibraryCloudProvider] {
        LibraryCloudProvider.allCases.filter { !apiKey(for: $0.rawValue).isEmpty }
    }
}

// Provider identifiers can be numeric or opaque strings. Retain their wire identity.
struct CloudWireID: Decodable {
    let value: String
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) { value = string }
        else { value = String(try container.decode(Int64.self)) }
    }
}

struct CloudWireFile: Decodable {
    let id: CloudWireID?
    let name, short_name, path, absolute_path, mimetype, mime_type, link: String?
    let size: Int64?
    let infected: Bool?
    func mapped(parentName: String? = nil) -> LibraryCloudFile? {
        let candidates = [short_name, name, absolute_path, path].compactMap { raw -> String? in
            raw?.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init)
        }
        // Some TorBox responses repeat the folder title in short_name and name,
        // while absolute_path holds the only real video filename.
        guard let name = candidates.first(where: { $0 != parentName && !($0 as NSString).pathExtension.isEmpty }) ?? candidates.first else { return nil }
        return LibraryCloudFile(providerID: id?.value.nonemptyCloudID, name: name,
                                size: size.flatMap { $0 >= 0 ? $0 : nil }, mime: mime_type ?? mimetype,
                                path: path ?? absolute_path ?? self.name, directURL: link.flatMap(CloudLibraryClient.mediaURL),
                                infected: infected == true)
    }
}

private extension String {
    var nonemptyCloudID: String? { isEmpty ? nil : self }
}

struct TorBoxCloudWireItem: Decodable {
    let id: CloudWireID?
    let name, hash, status, download_state, state: String?
    let download_finished, download_present: Bool?
    let progress: Double?
    let files: [CloudWireFile]?
    let active, cached, airlocked: Bool?
    let size, download_speed, total_downloaded, eta, seeds: Int64?
    let created_at, cached_at, expires_at: String?
    let tags: [String]?
    func mapped(kind: LibraryCloudKind) -> LibraryCloudItem? {
        guard let id = id?.value.nonemptyCloudID ?? hash?.nonemptyCloudID else { return nil }
        let status = download_state ?? status ?? state ?? ""
        let normalized = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fallback = ["cached", "completed", "complete", "downloaded", "seeding", "uploading", "ready", "finished"].contains(normalized)
            || (normalized.isEmpty && (progress == 1 || progress == 100))
        // A previously finished but evicted download is not playable. Older
        // responses omit the presence flags, so retain the status fallback.
        let ready = airlocked != true && download_present != false && download_finished != false
            && (download_finished == true || download_present == true || cached == true || fallback)
        let activity = CloudActivity(
            active: active, present: download_present, finished: download_finished, airlocked: airlocked == true,
            bytes: CloudActivity.nonnegative(size), fraction: CloudActivity.progress(progress),
            speed: CloudActivity.nonnegative(download_speed), received: CloudActivity.nonnegative(total_downloaded),
            eta: CloudActivity.eta(eta), seeds: CloudActivity.nonnegative(seeds),
            created: CloudActivity.date(created_at), cached: CloudActivity.date(cached_at),
            expires: CloudActivity.date(expires_at), tags: tags,
            hasProviderID: self.id?.value.nonemptyCloudID != nil)
        var seen = Set<String>()
        let files = (files ?? []).compactMap { $0.mapped(parentName: name) }.filter { seen.insert($0.id).inserted }
        return LibraryCloudItem(kind: kind, providerID: id, name: name?.nonemptyCloudID ?? id,
                                status: status, ready: ready, files: files, hash: hash, activity: activity)
    }
}

struct CloudEnvelope<T: Decodable>: Decodable {
    let success: Bool?
    let data: T?
}

private struct PremiumizeResult: Decodable {
    let status, link: String?
    let files: [CloudWireFile]?
}

struct CloudLibraryClient: Sendable {
    typealias Fetch = @Sendable (URLRequest, RateLimiter.Kind) async throws -> (Data, HTTPURLResponse)
    var fetch: Fetch = { try await HTTP.data(for: $0, kind: $1) }

    func request<T: Decodable>(_ type: T.Type, provider: LibraryCloudProvider, path: String, key: String,
                                       query: [URLQueryItem] = [], mint: Bool = false) async throws -> T {
        try Task.checkCancellation()
        guard !key.isEmpty else { throw URLError(.userAuthenticationRequired) }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = provider == .torbox ? "api.torbox.app" : "www.premiumize.me"
        parts.path = (provider == .torbox ? "/v1/api/" : "/api/") + path
        parts.queryItems = query.isEmpty ? nil : query
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = HTTP.request(url: url, timeout: 18)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let (data, response) = try await fetch(request, provider == .torbox ? (mint ? .torboxRequestDL : .torbox) : .general)
        try Task.checkCancellation()
        guard (200..<300).contains(response.statusCode) else {
            if provider == .torbox && (response.statusCode == 429 || response.statusCode >= 500) {
                throw CloudRequestError.throttled
            }
            throw URLError(response.statusCode == 401 || response.statusCode == 403 ? .userAuthenticationRequired : .badServerResponse)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    func validatePremiumize(key: String) async throws {
        let result = try await request(PremiumizeResult.self, provider: .premiumize, path: "account/info", key: key)
        guard result.status == "success" else { throw URLError(.userAuthenticationRequired) }
    }

    func list(_ kind: LibraryCloudKind, key: String, fresh: Bool = false) async throws -> [LibraryCloudItem] {
        if kind == .file {
            let result = try await request(PremiumizeResult.self, provider: .premiumize, path: "item/listall", key: key)
            guard result.status == "success", let files = result.files else { throw URLError(.badServerResponse) }
            var groups: [String: (name: String, files: [LibraryCloudFile])] = [:]
            for raw in files {
                guard let file = raw.mapped() else { continue }
                let path = raw.path?.split(separator: "/") ?? []
                let folder = path.count > 1 ? String(path[0]) : nil
                let id = folder.map { "folder:" + $0 } ?? ("file:" + (file.providerID ?? file.name))
                groups[id, default: (folder ?? file.name, [])].files.append(file)
            }
            return groups.map { id, group in
                var seen = Set<String>()
                let unique = group.files.filter { seen.insert($0.id).inserted }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return LibraryCloudItem(kind: kind, providerID: id, name: group.name, status: "Ready", ready: true, files: unique)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        var offset = 0
        var items: [LibraryCloudItem] = []
        var seen = Set<String>()
        while true {
            var query = [URLQueryItem(name: "offset", value: String(offset)), .init(name: "limit", value: "100")]
            if fresh { query.append(.init(name: "bypass_cache", value: "true")) }
            let page = try await request(CloudEnvelope<[TorBoxCloudWireItem]>.self, provider: .torbox,
                                         path: kind.rawValue + "/mylist", key: key,
                                         query: query)
            guard page.success != false, let rows = page.data else { throw URLError(.badServerResponse) }
            let previousCount = items.count
            let mapped = rows.compactMap { $0.mapped(kind: kind) }
            items.append(contentsOf: mapped.filter { seen.insert($0.id).inserted })
            if rows.count < 100 { return items }
            guard items.count > previousCount else { throw URLError(.cannotParseResponse) }
            offset += rows.count
        }
    }

    static func mediaURL(_ string: String) -> URL? {
        guard let url = URL(string: string), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }

    func playbackURL(item: LibraryCloudItem, fileID: String, key: String) async throws -> URL {
        guard !key.isEmpty, item.ready, let file = item.files.first(where: { $0.id == fileID }),
              file.isVideo, !file.infected, file.size != 0 else { throw URLError(.fileDoesNotExist) }
        if item.kind == .file, let direct = file.directURL { return direct }
        guard let ref = item.locator(for: file) else { throw URLError(.fileDoesNotExist) }
        return try await resolve(ref, key: key)
    }

    func resolve(_ ref: LibraryCloudLocator, key: String, refresh: Bool = false) async throws -> URL {
        if ref.kind == .torrent, let fileID = Int(ref.file) {
            return try await TorBoxClient(apiKey: key).requestDownloadURL(torrentID: ref.item, fileID: fileID, failedHost: nil, forceRefresh: refresh)
        }
        let candidate: String?
        if ref.kind == .file {
            let result = try await request(PremiumizeResult.self, provider: .premiumize, path: "item/details", key: key,
                                           query: [.init(name: "id", value: ref.file)])
            guard result.status == "success" else { throw URLError(.badServerResponse) }
            candidate = result.link
        } else {
            let field = ref.kind == .usenet ? "usenet_id" : ref.kind == .web ? "web_id" : "torrent_id"
            let query = [("token", key), (field, ref.item), ("file_id", ref.file), ("redirect", "false"), ("zip_link", "false")]
            let result = try await request(CloudEnvelope<String>.self, provider: .torbox, path: ref.kind.rawValue + "/requestdl",
                                           key: key, query: query.map { .init(name: $0.0, value: $0.1) }, mint: true)
            guard result.success != false else { throw URLError(.badServerResponse) }
            candidate = result.data
        }
        guard let candidate, let url = Self.mediaURL(candidate) else { throw URLError(.badServerResponse) }
        return url
    }
}

struct CloudLibraryScope: Hashable, Sendable {
    let profile: UUID?
    let enabled: Bool
    private let accounts: [LibraryCloudProvider: String]
    init(profile: UUID?, settings: DebridSettings) {
        self.profile = profile
        enabled = settings.cloudLibraryEnabled
        accounts = Dictionary(uniqueKeysWithValues: settings.cloudProviders.compactMap { provider in
            DownloadItem.identity(for: settings.apiKey(for: provider.rawValue)).map { (provider, $0) }
        })
    }
    func account(for provider: LibraryCloudProvider) -> String? { enabled ? accounts[provider] : nil }
}

@MainActor final class CloudLibraryBrowseStore: ObservableObject {
    @Published private(set) var items: [LibraryCloudItem] = []
    @Published private(set) var failures: [LibraryCloudKind] = []
    @Published private(set) var loading = false
    private(set) var scope: CloudLibraryScope?
    private var generation = UUID()

    func load(scope next: CloudLibraryScope, settings: DebridSettings, client: CloudLibraryClient = .init(),
              fresh: Bool = false) async {
        let id = UUID()
        generation = id
        let permitted = next.enabled && CloudLibraryScope(profile: next.profile, settings: settings) == next
        let reset = scope != next || !permitted
        scope = next
        if reset && !items.isEmpty { items = [] }
        if reset && !failures.isEmpty { failures = [] }
        if loading != permitted { loading = permitted }
        defer { if generation == id && loading { loading = false } }
        guard permitted else { return }
        var pages: [[LibraryCloudItem]] = []
        var failedKinds: [LibraryCloudKind] = []
        var torboxBlocked = false
        for kind in settings.cloudProviders.flatMap(\.kinds) {
            guard generation == id, !Task.isCancelled else { return }
            if torboxBlocked && kind.provider == .torbox {
                failedKinds.append(kind)
                continue
            }
            do {
                let page = try await client.list(kind, key: settings.apiKey(for: kind.provider.rawValue), fresh: fresh)
                guard generation == id, !Task.isCancelled else { return }
                pages.append(page)
            } catch {
                guard generation == id, !Task.isCancelled else { return }
                failedKinds.append(kind)
                if kind.provider == .torbox && CloudRequestError.needsBackoff(error) { torboxBlocked = true }
            }
        }
        let changed = await Self.merge(pages, previous: items)
        guard generation == id, !Task.isCancelled else { return }
        if let changed { items = changed }
        if failures != failedKinds { failures = failedKinds }
    }

    private nonisolated static func merge(_ pages: [[LibraryCloudItem]],
                                          previous: [LibraryCloudItem]) async -> [LibraryCloudItem]? {
        let next = pages.flatMap { $0 }
        return previous == next ? nil : next
    }
}
