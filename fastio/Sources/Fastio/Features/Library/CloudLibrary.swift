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

struct LibraryCloudFile: Identifiable, Sendable {
    let providerID: String?
    let name: String
    let size: Int64?
    let mime: String?
    var path: String? = nil
    var directURL: URL? = nil
    var isSample: Bool { DebridFilePicker.isSample(path ?? name) }
    var id: String { providerID.map { "id:" + $0 } ?? "name:" + name }
    var isVideo: Bool {
        mime?.lowercased().hasPrefix("video/") == true || DebridFilePicker.isVideo(name)
            || ["3g2", "3gp", "divx", "mts", "ogm", "ogv"].contains((name as NSString).pathExtension.lowercased())
    }
}

struct LibraryCloudItem: Identifiable, Sendable {
    let kind: LibraryCloudKind
    let providerID: String
    let name: String
    let status: String
    let ready: Bool
    let files: [LibraryCloudFile]
    var hash: String? = nil
    var id: String { kind.provider.rawValue + ":" + kind.rawValue + ":" + providerID }
    var downloadable: [LibraryCloudFile] {
        ready ? files.filter { $0.isVideo && $0.providerID != nil && !$0.isSample } : []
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
            guard let value = file.providerID, let id = Int(value) else { return nil }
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
private struct CloudWireID: Decodable {
    let value: String
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) { value = string }
        else { value = String(try container.decode(Int64.self)) }
    }
}

private struct CloudWireFile: Decodable {
    let id: CloudWireID?
    let name, short_name, path, absolute_path, mimetype, mime_type, link: String?
    let size: Int64?
    func mapped(parentName: String? = nil) -> LibraryCloudFile? {
        let candidates = [short_name, name, absolute_path, path].compactMap { raw -> String? in
            raw?.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init)
        }
        // Some TorBox responses repeat the folder title in short_name and name,
        // while absolute_path holds the only real video filename.
        guard let name = candidates.first(where: { $0 != parentName && !($0 as NSString).pathExtension.isEmpty }) ?? candidates.first else { return nil }
        return LibraryCloudFile(providerID: id?.value.nonemptyCloudID, name: name, size: size, mime: mime_type ?? mimetype,
                                path: path ?? absolute_path ?? self.name, directURL: link.flatMap(CloudLibraryClient.mediaURL))
    }
}

private extension String {
    var nonemptyCloudID: String? { isEmpty ? nil : self }
}

private struct TorBoxCloudWireItem: Decodable {
    let id: CloudWireID?
    let name, hash, status, download_state, state: String?
    let download_finished, download_present: Bool?
    let progress: Double?
    let files: [CloudWireFile]?
    func mapped(kind: LibraryCloudKind) -> LibraryCloudItem? {
        guard let id = id?.value.nonemptyCloudID ?? hash?.nonemptyCloudID else { return nil }
        let status = status ?? download_state ?? state ?? ""
        let normalized = status.lowercased()
        let ready = download_finished == true || download_present == true ||
            ["cached", "completed", "complete", "downloaded", "seeding", "uploading", "ready", "finished"].contains(normalized)
            || (normalized.isEmpty && (progress == 1 || progress == 100))
        var seen = Set<String>()
        let files = (files ?? []).compactMap { $0.mapped(parentName: name) }.filter { seen.insert($0.id).inserted }
        return LibraryCloudItem(kind: kind, providerID: id, name: name?.nonemptyCloudID ?? id,
                                status: status, ready: ready, files: files, hash: hash)
    }
}

private struct CloudEnvelope<T: Decodable>: Decodable {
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

    private func request<T: Decodable>(_ type: T.Type, provider: LibraryCloudProvider, path: String, key: String,
                                       query: [URLQueryItem] = [], mint: Bool = false) async throws -> T {
        try Task.checkCancellation()
        guard !key.isEmpty else { throw URLError(.userAuthenticationRequired) }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = provider == .torbox ? "api.torbox.app" : "www.premiumize.me"
        parts.path = (provider == .torbox ? "/v1/api/" : "/api/") + path
        parts.queryItems = query.isEmpty ? nil : query
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 18
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let (data, response) = try await fetch(request, provider == .torbox ? (mint ? .torboxRequestDL : .torbox) : .general)
        try Task.checkCancellation()
        guard (200..<300).contains(response.statusCode) else {
            throw URLError(response.statusCode == 401 || response.statusCode == 403 ? .userAuthenticationRequired : .badServerResponse)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    func validatePremiumize(key: String) async throws {
        let result = try await request(PremiumizeResult.self, provider: .premiumize, path: "account/info", key: key)
        guard result.status == "success" else { throw URLError(.userAuthenticationRequired) }
    }

    func list(_ kind: LibraryCloudKind, key: String) async throws -> [LibraryCloudItem] {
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
        var previousPage: [String]?
        while true {
            let page = try await request(CloudEnvelope<[TorBoxCloudWireItem]>.self, provider: .torbox,
                                         path: kind.rawValue + "/mylist", key: key,
                                         query: [.init(name: "offset", value: String(offset)), .init(name: "limit", value: "100")])
            guard page.success != false, let rows = page.data else { throw URLError(.badServerResponse) }
            let mapped = rows.compactMap { $0.mapped(kind: kind) }
            items.append(contentsOf: mapped.filter { seen.insert($0.id).inserted })
            if rows.count < 100 { return items }
            let signature = mapped.map(\.id)
            guard !signature.isEmpty, signature != previousPage else { throw URLError(.cannotParseResponse) }
            previousPage = signature
            offset += rows.count
        }
    }

    static func mediaURL(_ string: String) -> URL? {
        guard let url = URL(string: string), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }

    func playbackURL(item: LibraryCloudItem, fileID: String, key: String) async throws -> URL {
        guard !key.isEmpty, item.ready, let file = item.files.first(where: { $0.id == fileID }),
              file.isVideo else { throw URLError(.fileDoesNotExist) }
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

    func load(scope next: CloudLibraryScope, settings: DebridSettings, client: CloudLibraryClient = .init()) async {
        let id = UUID()
        generation = id
        scope = next
        items = []
        failures = []
        loading = next.enabled
        defer { if generation == id { loading = false } }
        guard next.enabled else { return }
        for kind in settings.cloudProviders.flatMap(\.kinds) {
            guard generation == id, !Task.isCancelled else { return }
            do {
                let page = try await client.list(kind, key: settings.apiKey(for: kind.provider.rawValue))
                guard generation == id, !Task.isCancelled else { return }
                items.append(contentsOf: page)
            } catch {
                guard generation == id, !Task.isCancelled else { return }
                failures.append(kind)
            }
        }
    }
}
