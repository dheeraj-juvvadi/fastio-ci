import SwiftUI
import CryptoKit

enum CustomPosterSurface: String, CaseIterable, Codable, Hashable {
    case home = "Home"
    case continueWatching = "Continue Watching"
    case collections = "Collections"
    case library = "Library"
    case search = "Search"
    case details = "Title details"
}

extension EnvironmentValues {
    @Entry var customPosterSurface: CustomPosterSurface = .home
}

struct CustomPosterTemplate {
    private enum Part { case literal(String), token([String], optional: Bool) }
    private let parts: [Part]
    private let pattern: String
    let host: String
    private static let services = ["imdb", "tmdb", "tvdb", "kitsu", "anilist", "mal", "anidb"]
    private static let allowed = Set(["id", "id_type", "typed_id", "type", "shape"] + services.map { $0 + "_id" })
    private static let token = try! NSRegularExpression(pattern: #"\{([a-z_]+(?:\|[a-z_]+)*)(\?)?\}"#)
    private static let rpdb = ["ratingposterdb.com", "aioratings.com", "top-posters.com", "btttr.cc"]

    init?(_ raw: String) {
        let pattern = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "%7B", with: "{", options: .caseInsensitive)
            .replacingOccurrences(of: "%7D", with: "}", options: .caseInsensitive)
            .replacingOccurrences(of: "%7C", with: "|", options: .caseInsensitive)
        guard pattern.utf8.count <= 8192, let schemeEnd = pattern.range(of: "://"),
              !pattern[schemeEnd.upperBound...].prefix(while: { $0 != "/" && $0 != "?" }).contains("{")
        else { return nil }
        let text = pattern as NSString
        var offset = 0
        var parsed: [Part] = []
        for match in Self.token.matches(in: pattern, range: NSRange(location: 0, length: text.length)) {
            let keys = text.substring(with: match.range(at: 1)).split(separator: "|").map(String.init)
            guard keys.allSatisfy(Self.allowed.contains) else { return nil }
            parsed.append(.literal(text.substring(with: NSRange(location: offset, length: match.range.location - offset))))
            parsed.append(.token(keys, optional: match.range(at: 2).location != NSNotFound))
            offset = NSMaxRange(match.range)
        }
        parsed.append(.literal(text.substring(from: offset)))
        let example = parsed.map { part -> String in
            if case .literal(let value) = part { return value }
            return "sample"
        }.joined()
        guard !example.contains("{"), !example.contains("}"), !example.contains("\\"),
              let components = URLComponents(string: example), ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              components.user == nil, components.password == nil, components.fragment == nil,
              let host = components.host?.lowercased(), !host.isEmpty,
              components.url != nil else { return nil }
        self.pattern = pattern
        self.parts = parsed
        self.host = host
    }

    func resolve(item: MediaItem, shape: PosterShape) -> URL? {
        let id = item.id
        let allowedID = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:"))
        guard !id.isEmpty, id.utf8.count <= 512, id != ".", id != "..",
              id.unicodeScalars.allSatisfy(allowedID.contains),
              !["srv1:", "server:", "file:", "http:", "https:", "plex:", "jellyfin:", "emby:"].contains(where: { id.lowercased().hasPrefix($0) })
        else { return nil }
        let components = id.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let imdb = id.hasPrefix("tt") && !id.dropFirst(2).isEmpty && id.dropFirst(2).allSatisfy { $0.isASCII && $0.isNumber }
        let namespace = imdb ? "imdb" : (components.count == 2 ? String(components[0]) : "unknown")
        let raw = components.count == 2 ? String(components[1]) : id
        let type = item.type == .movie ? "movie" : "series"
        let typed = ["tmdb", "tvdb"].contains(namespace) ? "\(type)-\(raw)" : raw
        var values = ["id": id, "type": type, "id_type": namespace, "typed_id": typed,
                      "shape": shape == .landscape ? "landscape" : (shape == .poster ? "poster" : "square")]
        if Self.services.contains(namespace) { values[namespace + "_id"] = raw }
        if let result = render(values) { return result }

        guard Self.rpdb.contains(where: { host == $0 || host.hasSuffix("." + $0) }),
              ["imdb","tmdb","tvdb"].contains(namespace), !raw.isEmpty else { return nil }
        for old in ["imdb","tmdb","tvdb"] where old != namespace {
            let key = "{\(old)_id}"
            guard pattern.contains(key), pattern.contains("/\(old)/") else { continue }
            let replacement = pattern.replacingOccurrences(of: "/\(old)/", with: "/\(namespace)/")
                .replacingOccurrences(of: "{type}-" + key, with: "{typed_id}")
                .replacingOccurrences(of: key, with: "{typed_id}")
            if let alternative = CustomPosterTemplate(replacement)?.render(values) { return alternative }
        }
        return nil
    }

    private func render(_ values: [String: String]) -> URL? {
        var result = ""
        for part in parts {
            switch part {
            case .literal(let text): result += text
            case .token(let keys, let optional):
                if let value = keys.lazy.compactMap({ values[$0] }).first(where: { !$0.isEmpty }) {
                    result += value
                } else if !optional { return nil }
            }
        }
        guard let url = URL(string: result), url.host?.lowercased() == host else { return nil }
        return url
    }
}

/// Only the selection and revision belong in the exportable profile document.
/// A service key can live anywhere in a template, including an ordinary path component.
@MainActor final class CustomPosterVault {
    static let shared = CustomPosterVault()
    private var cached: [UUID: (UUID, CustomPosterTemplate?)] = [:]
    private let available: () -> Bool
    private let read: (String) -> String?
    private let write: (String, String) throws -> Void
    private let remove: (String) -> Void

    init(available: @escaping () -> Bool = { !SnapshotHarness.isActive && StoreLocation.overrideDirectory == nil },
         read: @escaping (String) -> String? = SourceCredentialVault.read,
         write: @escaping (String, String) throws -> Void = { try SourceCredentialVault.save($0, id: $1) },
         remove: @escaping (String) -> Void = SourceCredentialVault.remove) {
        self.available = available
        self.read = read
        self.write = write
        self.remove = remove
    }

    private static func key(_ id: UUID) -> String { "poster-template-" + id.uuidString }

    func template(profile: UUID?, revision: UUID?) -> CustomPosterTemplate? {
        guard let profile, let revision, available() else { return nil }
        if let (previous, template) = cached[profile], previous == revision { return template }
        let parsed = read(Self.key(profile)).flatMap(CustomPosterTemplate.init)
        cached[profile] = (revision, parsed)
        return parsed
    }

    func save(_ pattern: String, profile: UUID) throws -> UUID {
        guard let template = CustomPosterTemplate(pattern) else {
            throw SourceServiceError.unsupported("Enter an HTTP or HTTPS image template with supported placeholders and a fixed host.")
        }
        guard available() else { throw SourceServiceError.storage }
        try write(pattern, Self.key(profile))
        let revision = UUID()
        cached[profile] = (revision, template)
        return revision
    }

    func clear(_ profile: UUID) {
        cached[profile] = nil
        if available() { remove(Self.key(profile)) }
    }
}

extension View {
    func customPoster(for item: MediaItem?, on surface: CustomPosterSurface? = nil, shape: PosterShape = .poster,
                      size: CGSize) -> some View {
        modifier(CustomPosterArt(item: item, explicitSurface: surface, shape: shape, size: size))
    }
}

private struct CustomPosterArt: ViewModifier {
    let item: MediaItem?
    let explicitSurface: CustomPosterSurface?
    let shape: PosterShape
    let size: CGSize
    @Environment(\.customPosterSurface) private var inheritedSurface
    @ObservedObject private var settings = Settings.shared

    private var url: URL? {
        let style = settings.posters
        guard let item, style.usesTemplate(on: explicitSurface ?? inheritedSurface) else { return nil }
        return CustomPosterVault.shared.template(profile: settings.activeProfileID, revision: style.templateRevision)?
            .resolve(item: item, shape: shape)
    }

    func body(content: Content) -> some View {
        if let url { PrivatePosterImage(url: url, size: size, fallback: content).id(url) }
        else { content }
    }
}

private struct PrivatePosterImage<Fallback: View>: View {
    let url: URL
    let size: CGSize
    let fallback: Fallback
    @Environment(\.displayScale) private var scale
    @Environment(\.artworkPhase) private var artwork
    @State private var image: CGImageBox?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                CatalogArtworkFrames(box: image) { frame in
                    Image(decorative: frame, scale: scale).resizable().aspectRatio(contentMode: .fill)
                }
            }
            else if failed { fallback }
            else { Theme.raised }
        }.task(id: artwork == .covered ? nil : url) {
            guard artwork != .covered, image == nil, !failed, !Task.isCancelled else { return }
            do {
                let data = try await PrivatePosterSession.bytes(url)
                guard !Task.isCancelled else { return }
                let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
                let decoded = await ImagePipeline.shared.imageBox(from: data, cacheKey: key, targetSize: size, scale: scale)
                guard !Task.isCancelled else { return }
                image = decoded
                failed = image == nil
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

enum PrivatePosterSession {
    // Recreate redirected image requests so a provider's query/path key is
    // never sent as a Referer to its CDN. No app credentials or cookies.
    final class Redirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        static func follow(from original: URL?, to url: URL?) -> URLRequest? {
            guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  original?.scheme?.lowercased() != "https" || url.scheme?.lowercased() == "https",
                  url.host != nil, url.user == nil, url.password == nil else { return nil }
            var request = URLRequest(url: url)
            request.httpShouldHandleCookies = false
            return request
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(Self.follow(from: response.url, to: request.url))
        }
    }

    static func bytes(_ url: URL, using session: URLSession = session, maximum: Int = 16 * 1024 * 1024) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              response.expectedContentLength <= maximum else { throw SourceServiceError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximum else { throw SourceServiceError.invalidResponse }
            data.append(byte)
        }
        guard !data.isEmpty else { throw SourceServiceError.invalidResponse }
        try Task.checkCancellation()
        return data
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForResource = 12
        config.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 0)
        return URLSession(configuration: config, delegate: Redirect(), delegateQueue: nil)
    }()
}
