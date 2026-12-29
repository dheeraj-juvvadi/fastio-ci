import Foundation

// MARK: - Stremio addon protocol client
//
// Implements the transport surface Nuvio uses: manifest, catalog (paging +
// search), meta, streams and subtitles. Resource requests share a response cache. All requests
// carry a 15 s timeout and decode leniently (unknown keys ignored by
// JSONDecoder; missing keys tolerated by the model decoders).

public enum AddonError: Error, LocalizedError, Sendable {
    case invalidURL(String)
    case http(status: Int, url: URL)
    case decoding(description: String, url: URL)
    case transport(description: String, url: URL)
    /// No usable connection: reachability is the caller's business, but the
    /// Home rows surface it as "you're offline" rather than a generic failure.
    case offline(url: URL)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let s):
            return "Invalid addon URL: \(s)"
        case .http(let status, let url):
            return "Addon returned HTTP \(status) for \(url.absoluteString)"
        case .decoding(let description, let url):
            return "Could not decode addon response from \(url.absoluteString): \(description)"
        case .transport(let description, let url):
            return "Addon request failed for \(url.absoluteString): \(description)"
        case .offline(let url):
            return "No network connection for \(url.absoluteString)"
        }
    }
}

public final class AddonClient: Sendable {

    /// Normalized transport URL: always ends in `/manifest.json`, original
    /// query string preserved (mirrors Nuvio's `transportUrl` handling).
    public let manifestURL: URL

    /// Base for resource calls: manifest.json stripped, trailing slash kept.
    /// Query string is stored separately and re-appended to every call.
    public let baseURL: URL

    public static let defaultTimeout: TimeInterval = 15
    static let emptyStreamsTTL: TimeInterval = 15

    private let addonQuery: String?

    public init(manifestURL rawURL: URL) {
        let normalized = AddonClient.normalize(rawURL)
        self.manifestURL = normalized.transport
        self.baseURL = normalized.base
        self.addonQuery = normalized.query
    }

    public convenience init?(urlString: String) {
        var address = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return nil }
        if address.lowercased().hasPrefix("stremio://") {
            address = "https://" + address.dropFirst("stremio://".count)
        } else if !address.contains("://") {
            address = "https://" + address
        }
        guard let url = URL(string: address), let host = url.host, !host.isEmpty,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        self.init(manifestURL: url)
    }

    // MARK: URL normalization

    struct Normalized {
        let transport: URL
        let base: URL
        let query: String?
    }

    /// Accepts `https://host`, `https://host/`, `https://host/manifest.json`
    /// and query-bearing variants (`.../manifest.json?token=1` or `...?token=1`).
    /// Always produces a transport URL ending in `/manifest.json` and a base
    /// URL ending in `/`, both keeping the original query string.
    static func normalize(_ raw: URL) -> Normalized {
        var comps = URLComponents(url: raw, resolvingAgainstBaseURL: false)
        comps?.fragment = nil
        var path = comps?.percentEncodedPath ?? ""
        while path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty { path = "/" }
        if !path.hasSuffix("/manifest.json") {
            if !path.hasSuffix("/") { path += "/" }
            path += "manifest.json"
        }
        let query = comps?.percentEncodedQuery

        var transportComps = comps
        transportComps?.percentEncodedPath = path
        let transport = transportComps?.url ?? raw

        var basePath = String(path.dropLast("/manifest.json".count))
        if basePath.isEmpty { basePath = "/" }
        if !basePath.hasSuffix("/") { basePath += "/" }

        var baseComps = comps
        baseComps?.percentEncodedPath = basePath
        baseComps?.query = nil
        let base = baseComps?.url ?? raw

        return Normalized(transport: transport, base: base, query: query)
    }

    // MARK: URL building

    /// RFC 3986 pchar minus "/" and "?" — safe inside a path segment while
    /// still carrying Stremio id forms like "tt123:1:2" and "search=foo".
    private static let segmentCharacters: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~:@!$&'()*+,;=")
        return allowed
    }()

    private static let queryCharacters: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    static func percentEncodeSegment(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: segmentCharacters) ?? s
    }

    static func percentEncodeQueryComponent(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: queryCharacters) ?? s
    }

    /// Escapes characters that are invalid inside a URL path (spaces,
    /// non-ASCII, bare "%") while preserving existing %HH escapes, so callers
    /// can pass pre-encoded segment values without double-encoding. "?" and
    /// "#" are always escaped because the path is finished when this runs.
    static func sanitizeEncodedPath(_ path: String) -> String {
        // Most requests already consist solely of safe path bytes.
        if path.utf8.allSatisfy({ byte in
            switch byte {
            case 48...57, 65...90, 97...122, 45, 46, 47, 58, 61, 95: true
            default: false
            }
        }) { return path }
        var out = ""
        out.reserveCapacity(path.utf8.count)
        var index = path.startIndex
        let allowed = "-._~:@!$&'()*+,;=/"
        while index < path.endIndex {
            let ch = path[index]
            if ch == "%" {
                let next = path.index(after: index)
                let next2 = next < path.endIndex ? path.index(after: next) : next
                if next < path.endIndex, next2 < path.endIndex,
                   path[next].isHexDigit, path[next2].isHexDigit {
                    out.append(contentsOf: path[index...next2])
                    index = path.index(after: next2)
                    continue
                }
                out += "%25"
            } else if ch == " " {
                out += "%20"
            } else if ch == "?" {
                out += "%3F"
            } else if ch == "#" {
                out += "%23"
            } else if ch.isASCII && (ch.isLetter || ch.isNumber || allowed.contains(ch)) {
                out.append(ch)
            } else {
                out += String(ch).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
            }
            index = path.index(after: index)
        }
        return out
    }

    /// Builds a resource URL against the normalized base, appending any query
    /// parts after the addon's original query string.
    public func makeURL(path: String, queryParts: [(String, String)] = []) -> URL? {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let basePath = comps?.percentEncodedPath ?? "/"
        comps?.percentEncodedPath = basePath + AddonClient.sanitizeEncodedPath(path)
        var qs = addonQuery ?? ""
        if !queryParts.isEmpty {
            let encoded = queryParts
                .map { "\(AddonClient.percentEncodeQueryComponent($0.0))=\(AddonClient.percentEncodeQueryComponent($0.1))" }
                .joined(separator: "&")
            qs = qs.isEmpty ? encoded : qs + "&" + encoded
        }
        comps?.percentEncodedQuery = qs.isEmpty ? nil : qs
        return comps?.url
    }

    /// Splits a Stremio id that carries path-style extras: "top?genre=Action"
    /// -> ("top", [("genre", "Action")]).
    static func splitExtra(_ id: String) -> (path: String, query: [(String, String)]) {
        guard let idx = id.firstIndex(of: "?") else { return (id, []) }
        let path = String(id[..<idx])
        let rawQuery = String(id[id.index(after: idx)...])
        return (path, parseQuery(rawQuery))
    }

    static func parseQuery(_ raw: String) -> [(String, String)] {
        raw.split(separator: "&").compactMap { pair in
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = kv.first, !key.isEmpty else { return nil }
            let value = kv.count > 1 ? String(kv[1]) : ""
            return (String(key).removingPercentEncoding ?? String(key),
                    value.removingPercentEncoding ?? value)
        }
    }

    // MARK: Resource fetches

    public func fetchManifest(forceRefresh: Bool = false) async throws -> AddonManifest {
        if forceRefresh {
            return try await fetch(url: manifestURL, kind: .manifest, forceRefresh: true)
        }
        return try await get(manifestURL, kind: .manifest)
    }

    /// GET /catalog/{type}/{id}/{extras}.json
    /// `id` may itself carry extras ("top?genre=Action"); the original addon
    /// query is preserved and skip/limit are appended.
    public func catalog(
        type: String,
        id: String,
        skip: Int? = nil,
        limit: Int? = nil
    ) async throws -> CatalogResponse {
        var (pathID, extra) = AddonClient.splitExtra(id)
        if let skip { extra.append(("skip", String(skip))) }
        if let limit { extra.append(("limit", String(limit))) }
        let suffix = extra.isEmpty ? "" : "/" + extra.map {
            AddonClient.percentEncodeQueryComponent($0.0) + "=" + AddonClient.percentEncodeQueryComponent($0.1)
        }.joined(separator: "&")
        let path = "catalog/\(AddonClient.percentEncodeSegment(type))/\(AddonClient.percentEncodeSegment(pathID))\(suffix).json"
        guard let url = makeURL(path: path) else {
            throw AddonError.invalidURL(path)
        }
        return try await get(url, kind: .catalog, firstRank: skip ?? 0)
    }

    /// GET /catalog/{type}/{id}/search={query}.json
    public func search(type: String, id: String, query: String, skip: Int? = nil) async throws -> CatalogResponse {
        let (pathID, extra) = AddonClient.splitExtra(id)
        let pagination = skip.map { "&skip=\($0)" } ?? ""
        let path = "catalog/\(AddonClient.percentEncodeSegment(type))/\(AddonClient.percentEncodeSegment(pathID))/search=\(AddonClient.percentEncodeQueryComponent(query))\(pagination).json"
        guard let url = makeURL(path: path, queryParts: extra) else {
            throw AddonError.invalidURL(path)
        }
        return try await get(url, kind: .catalog, firstRank: TitleIndex.searchRank)
    }

    /// GET /meta/{type}/{id}.json
    public func meta(type: String, id: String) async throws -> MetaResponse {
        let (pathID, extra) = AddonClient.splitExtra(id)
        let path = "meta/\(AddonClient.percentEncodeSegment(type))/\(AddonClient.percentEncodeSegment(pathID)).json"
        guard let url = makeURL(path: path, queryParts: extra) else {
            throw AddonError.invalidURL(path)
        }
        return try await get(url, kind: .meta)
    }

    // Speculative preview setup must never refresh a stale listing.
    func cachedMovieStreams(id: String) async -> StreamResponse? {
        let (pathID, extra) = AddonClient.splitExtra(id)
        let path = "stream/movie/\(AddonClient.percentEncodeSegment(pathID)).json"
        guard let url = makeURL(path: path, queryParts: extra) else { return nil }
        let key = ResourceKey(url: url, stage: .preview)
        return try? await SingleFlight.shared.value(for: key) { [self] () -> StreamResponse? in
            guard let entry = await ResponseCache.shared.lookup(url.absoluteString),
                  entry.isFresh(ttl: CacheKind.streams.ttl) else { return nil }
            return try decode(entry.data, url: url) as StreamResponse
        }
    }

    /// GET /stream/{type}/{id}.json
    public func streams(type: String, id: String, forceRefresh: Bool = false) async throws -> StreamResponse {
        let (pathID, extra) = AddonClient.splitExtra(id)
        let path = "stream/\(AddonClient.percentEncodeSegment(type))/\(AddonClient.percentEncodeSegment(pathID)).json"
        guard let url = makeURL(path: path, queryParts: extra) else {
            throw AddonError.invalidURL(path)
        }
        if forceRefresh {
            return try await fetch(url: url, kind: .streams, forceRefresh: true)
        }
        return try await get(url, kind: .streams)
    }

    func subtitles(_ selection: AddonCaptionRequest, retry: Bool = false) async throws -> [AddonCaption] {
        struct Response: Decodable, Sendable { let subtitles: [AddonCaption]? }
        guard let url = selection.resourceURL(self) else { throw AddonError.invalidURL("subtitles") }
        if retry { await ResponseCache.shared.clearNegative(url.absoluteString) }
        let response: Response = try await get(url, kind: .general)
        return response.subtitles ?? []
    }

    // MARK: Transport

    // A force refresh cannot join a cache hit, but it can join a physical
    // fetch. Speculative previews can only share other cache-only reads.
    struct ResourceKey: Hashable, Sendable {
        enum Stage: Hashable, Sendable { case preview, lookup(firstRank: Int?), network }
        let url: URL
        let stage: Stage
        let session = HTTP.sessionOverride.map { ObjectIdentifier($0) }
    }

    private func get<T: Decodable & Sendable>(
        _ url: URL, kind: CacheKind, firstRank: Int? = nil
    ) async throws -> T {
        let key = ResourceKey(url: url, stage: .lookup(firstRank: firstRank))
        return try await SingleFlight.shared.value(for: key) { [self] in
            let result: T = try await cachedOrFetch(url, kind: kind)
            try Task.checkCancellation()
            if let firstRank, let catalog = result as? CatalogResponse {
                TitleIndex.shared.ingest(catalog.metas, manifestURL: manifestURL.absoluteString, firstRank: firstRank)
            }
            return result
        }
    }

    private func cachedOrFetch<T: Decodable & Sendable>(_ url: URL, kind: CacheKind) async throws -> T {
        let key = url.absoluteString
        let cache = ResponseCache.shared
        // A slow catalog or stream provider must be immediately retryable.
        let cachesFailures = kind != .catalog && kind != .streams
        let retain = kind.keepsEncodedBytesInMemory
        let entry = await cache.lookup(key, retainInMemory: retain)
        try Task.checkCancellation()
        if let entry {
            let fresh = entry.isFresh(ttl: kind.ttl)
            if !fresh && kind == .streams {
                // A stale list may contain retired or expired signed links.
                return try await fetch(url: url, kind: kind, forceRefresh: true)
            }
            if let decoded: T = try? decode(entry.data, url: url) {
                if let list = decoded as? StreamResponse, list.streams?.isEmpty != false,
                   !entry.isFresh(ttl: Self.emptyStreamsTTL) {
                    return try await fetch(url: url, kind: kind, forceRefresh: true)
                }
                if !fresh {
                    await Self.revalidations.schedule(url, cachesFailures: cachesFailures) { [self] in
                        let _: T = try await fetch(url: url, kind: kind, forceRefresh: true)
                    }
                }
                return decoded
            }
            await cache.invalidate(key)
        }
        if cachesFailures, await cache.isNegative(key) {
            throw AddonError.transport(description: "addon temporarily unavailable", url: url)
        }

        do {
            return try await fetch(url: url, kind: kind, forceRefresh: entry != nil)
        } catch {
            try Task.checkCancellation()
            if cachesFailures { await Self.rememberFailure(url) }
            // A concurrent refresh may have populated the cache during the miss.
            if kind != .streams, let fallback = await cache.lookup(key, retainInMemory: retain),
               let decoded: T = try? decode(fallback.data, url: url) {
                return decoded
            }
            throw error
        }
    }

    private static let revalidations = Revalidations()

    private static func rememberFailure(_ url: URL) async {
        guard !Task.isCancelled else { return }
        // A temporary host block already suppresses requests. Do not turn
        // it into a three-minute negative entry for every unrelated title.
        if let host = url.host, await RateLimiter.shared.isBlocked(host: host) { return }
        await ResponseCache.shared.markFailure(url.absoluteString)
    }

    private actor Revalidations {
        private var pending = Set<String>()

        // Keep the stale read independent of the negative-cache check, HTTP
        // latency and disk write. Only one background owner per URL is needed.
        func schedule(_ url: URL, cachesFailures: Bool,
                      operation: @escaping @Sendable () async throws -> Void) {
            let key = url.absoluteString
            guard pending.insert(key).inserted else { return }
            Task(priority: .utility) {
                defer { pending.remove(key) }
                guard !(await ResponseCache.shared.isNegative(key)) else { return }
                do { try await operation() }
                catch {
                    if cachesFailures { await AddonClient.rememberFailure(url) }
                }
            }
        }
    }

    // The local manifest model accepts older settings with missing fields.
    // Check remote identities using the same JSON parse as the full model.
    private struct RemoteManifest: Decodable {
        private struct Identity: Decodable { let id, name: String }
        let value: AddonManifest

        init(from decoder: Decoder) throws {
            let identity = try Identity(from: decoder)
            guard !identity.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !identity.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                       debugDescription: "Missing manifest name or ID."))
            }
            value = try AddonManifest(from: decoder)
        }
    }

    private func fetch<T: Decodable & Sendable>(
        url: URL, kind: CacheKind, forceRefresh: Bool
    ) async throws -> T {
        let key = ResourceKey(url: url, stage: .network)
        return try await SingleFlight.shared.value(for: key) { [self] in
            // Do not occupy one of the limited fan-out slots sleeping on a
            // blocked provider. Manual retries already clear guessed blocks.
            if let host = url.host, await RateLimiter.shared.isBlocked(host: host) {
                throw AddonError.transport(description: "provider is temporarily unavailable", url: url)
            }
            var request = HTTP.request(url: url, timeout: Self.defaultTimeout)
            // Signed links and manual manifest installs must always get a
            // network answer once the app-level cache has been bypassed.
            if forceRefresh || kind == .streams || kind == .manifest {
                request.cachePolicy = .reloadIgnoringLocalCacheData
            }
            do {
                let (data, http) = try await HTTP.data(for: request, kind: .addon)
                guard (200..<300).contains(http.statusCode) else {
                    throw AddonError.http(status: http.statusCode, url: url)
                }
                try Task.checkCancellation()
                let decoded: T
                if kind == .manifest {
                    guard let manifest = try? JSONDecoder().decode(RemoteManifest.self, from: data),
                          let typed = manifest.value as? T else {
                        throw AddonError.decoding(description: "Missing manifest name or ID.", url: url)
                    }
                    decoded = typed
                } else if case .streams = kind {
                    // A broken refresh must not replace the last usable listing.
                    // Return that validated instance to every waiter.
                    let listing: StreamResponse = try decode(data, url: url)
                    guard let typed = listing as? T else {
                        throw AddonError.decoding(description: "Unexpected stream response type.", url: url)
                    }
                    decoded = typed
                } else {
                    decoded = try decode(data, url: url)
                }
                try Task.checkCancellation()
                await ResponseCache.shared.store(url.absoluteString, data: data,
                                                 retainInMemory: kind.keepsEncodedBytesInMemory)
                return decoded
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as AddonError {
                throw error
            } catch let error as URLError where Self.isOffline(error) {
                throw AddonError.offline(url: url)
            } catch {
                throw AddonError.transport(description: error.localizedDescription, url: url)
            }
        }
    }

    private static func isOffline(_ error: URLError) -> Bool {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    private func decode<T: Decodable>(_ data: Data, url: URL) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw AddonError.decoding(description: String(describing: error), url: url)
        }
    }
}
