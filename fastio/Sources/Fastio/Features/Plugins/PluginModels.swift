import Foundation

struct PluginManifest: Codable, Sendable {
    let name: String
    let version: String
    let description: String?
    let scrapers: [PluginManifestScraper]
}

struct PluginManifestScraper: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    let version: String
    let filename: String
    let supportedTypes: [String]?
    let enabled: Bool?
    let supportedPlatforms: [String]?
    let disabledPlatforms: [String]?
    let hasSettings: Bool?
    var availableOnMac: Bool {
        !(disabledPlatforms ?? []).contains("macos") &&
        (supportedPlatforms == nil || supportedPlatforms!.contains("macos"))
    }
}

struct PluginRepositoryEntry: Codable, Identifiable, Sendable {
    var id = UUID()
    let address: String
    var manifest: PluginManifest
    var enabled = true
    var disabledScraperIDs: Set<String> = []
    var updatedAt = Date()
    var scraperSettings: [String: [String: PluginSettingValue]]?

    var toggleableIDs: Set<String> {
        Set(manifest.scrapers.filter { $0.enabled != false && $0.availableOnMac }.map(\.id))
    }

}

extension PluginRepositoryEntry {
    // Legacy installs can lack the newer switches. Preserve the repository UUID:
    // downloaded scripts and their configuration are keyed by it.
    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        id = try data.decode(UUID.self, forKey: .id)
        address = try data.decode(String.self, forKey: .address)
        manifest = try data.decode(PluginManifest.self, forKey: .manifest)
        enabled = try data.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        disabledScraperIDs = try data.decodeIfPresent(Set<String>.self, forKey: .disabledScraperIDs) ?? []
        updatedAt = try data.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        scraperSettings = try data.decodeIfPresent([String: [String: PluginSettingValue]].self, forKey: .scraperSettings)
    }
}

struct PluginExecutionSource: Sendable {
    let repository: PluginRepositoryEntry
    let scraper: PluginManifestScraper
    let code: String
}

struct PluginStreamResult: Decodable, Sendable {
    let title: String?
    let name: String?
    let url: String?
    let quality: String?
    let headers: [String: String]?
    var playableURL: URL? {
        guard let url, let address = URL(string: url), ["http", "https"].contains(address.scheme?.lowercased() ?? ""),
              address.host?.isEmpty == false else { return nil }
        return address
    }
}

enum PluginRepositoryClient {
    static func manifestAddress(_ raw: String) throws -> URL {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.contains("://") { value = "https://" + value }
        guard var parts = URLComponents(string: value), parts.host?.isEmpty == false,
              ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil else { throw SourceServiceError.invalidAddress }
        parts.fragment = nil
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        // Existing repositories can have explicitly named JSON manifests.
        if (path as NSString).pathExtension.lowercased() != "json" { path += "/manifest.json" }
        parts.percentEncodedPath = path
        guard let url = parts.url else { throw SourceServiceError.invalidAddress }
        return url
    }

    static func fetch(_ raw: String) async throws -> (String, PluginManifest, [String: String]) {
        let url = try manifestAddress(raw)
        let data = try await SourceHTTP.data(HTTP.request(url: url), maximumBytes: 1024 * 1024)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
        guard !manifest.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !manifest.version.isEmpty, !manifest.scrapers.isEmpty, manifest.scrapers.count <= 100,
              Set(manifest.scrapers.map(\.id)).count == manifest.scrapers.count else {
            throw SourceServiceError.unsupported("The repository must provide a name, version and unique scraper definitions.")
        }
        var code: [String: String] = [:]
        for scraper in manifest.scrapers {
            try Task.checkCancellation()
            guard !scraper.id.isEmpty, !scraper.filename.isEmpty,
                  let file = URL(string: scraper.filename, relativeTo: url)?.absoluteURL,
                  file.scheme == url.scheme, file.host == url.host, file.port == url.port else {
                throw SourceServiceError.unsupported("Plugin scripts must come from the repository's own server.")
            }
            let script = try await SourceHTTP.data(HTTP.request(url: file), maximumBytes: 2 * 1024 * 1024)
            guard let text = String(data: script, encoding: .utf8), !text.isEmpty else { throw SourceServiceError.invalidResponse }
            code[scraper.id] = text
        }
        return (url.absoluteString, manifest, code)
    }
}

enum PluginSettingValue: Codable, Equatable, Sendable {
    case text(String)
    case toggle(Bool)

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let flag = try? value.decode(Bool.self) { self = .toggle(flag) }
        else { self = .text(try value.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .text(let text): try value.encode(text)
        case .toggle(let flag): try value.encode(flag)
        }
    }

    var javascriptValue: Any {
        switch self {
        case .text(let text): return text
        case .toggle(let flag): return flag
        }
    }
}

struct PluginSettingsField: Decodable, Sendable {
    struct Option: Decodable, Sendable { let value, label: String }
    let type: String
    let key: String?
    let label: String
    let description, placeholder: String?
    let isPassword: Bool?
    let defaultValue: PluginSettingValue?
    let options: [Option]?
}
