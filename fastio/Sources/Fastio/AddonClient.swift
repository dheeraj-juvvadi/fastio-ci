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
    static func percentEncodeSegment(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~:@!$&'()*+,;=")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    static func percentEncodeQueryComponent(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// Escapes characters that are invalid inside a URL path (spaces,
    /// non-ASCII, bare "%") while preserving existing %HH escapes, so callers
    /// can pass pre-encoded segment values without double-encoding. "?" and
    /// "#" are always escaped because the path is finished when this runs.
    static func sanitizeEncodedPath(_ path: String) -> String {
        var out = ""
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
            let data = try await fetch(url: manifestURL, kind: .manifest, forceRefresh: true)
            return try decode(data, url: manifestURL)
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
        let response: CatalogResponse = try await get(url, kind: .catalog)
        TitleIndex.shared.ingest(response.metas, manifestURL: manifestURL.absoluteString, firstRank: skip ?? 0)
        return response
    }

    /// GET /catalog/{type}/{id}/search={query}.json
    public func search(type: String, id: String, query: String, skip: Int? = nil) async throws -> CatalogResponse {
        let (pathID, extra) = AddonClient.splitExtra(id)
        let pagination = skip.map { "&skip=\($0)" } ?? ""
        let path = "catalog/\(AddonClient.percentEncodeSegment(type))/\(AddonClient.percentEncodeSegment(pathID))/search=\(AddonClient.percentEncodeQueryComponent(query))\(pagination).json"
        guard let url = makeURL(path: path, queryParts: extra) else {
            throw AddonError.invalidURL(path)
        }
        let response: CatalogResponse = try await get(url, kind: .catalog)
        TitleIndex.shared.ingest(response.metas, manifestURL: manifestURL.absoluteString, firstRank: TitleIndex.searchRank)
        return response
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
        guard let url = makeURL(path: path, queryParts: extra),
              let entry = await ResponseCache.shared.lookup(url.absoluteString),
              entry.isFresh(ttl: CacheKind.streams.ttl) else { return nil }
        return try? decode(entry.data, url: url)
    }

    /// GET /stream/{type}/{id}.json
    public func streams(type: String, id: String, forceRefresh: Bool = false) async throws -> StreamResponse {
        let (pathID, extra) = AddonClient.splitExtra(id)
        let path = "stream/\(AddonClient.percentEncodeSegment(type))/\(AddonClient.percentEncodeSegment(pathID)).json"
        guard let url = makeURL(path: path, queryParts: extra) else {
            throw AddonError.invalidURL(path)
        }
        if forceRefresh {
            if let host = url.host, await RateLimiter.shared.isBlocked(host: host) {
                throw AddonError.transport(description: "provider is temporarily unavailable", url: url)
            }
            let data = try await fetch(url: url, kind: .streams, forceRefresh: true)
            return try decode(data, url: url)
        }
        return try await get(url, kind: .streams)
    }

    func subtitles(_ selection: AddonCaptionRequest, retry: Bool = false) async throws -> [AddonCaption] {
        struct Response: Decodable { let subtitles: [AddonCaption]? }
        guard let url = selection.resourceURL(self) else { throw AddonError.invalidURL("subtitles") }
        if retry { await ResponseCache.shared.clearNegative(url.absoluteString) }
        let response: Response = try await get(url, kind: .general)
        return response.subtitles ?? []
    }

    // MARK: Transport

    private func get<T: Decodable>(_ url: URL, kind: CacheKind) async throws -> T {
        let key = url.absoluteString
        // Catalog failures must remain immediately retryable from the UI.
        let cachesFailures: Bool
        if case .catalog = kind { cachesFailures = false } else { cachesFailures = true }
        try Task.checkCancellation()

        let permitsStale: Bool
        if case .streams = kind { permitsStale = false } else { permitsStale = true }
        var refreshExpiredLinks = false
        if let entry = await ResponseCache.shared.lookup(key, retainInMemory: kind.keepsEncodedBytesInMemory) {
            let fresh = entry.isFresh(ttl: kind.ttl)
            if fresh || permitsStale {
                if let decoded: T = try? decode(entry.data, url: url) {
                    if !fresh, !(await ResponseCache.shared.isNegative(key)) {
                        // Request clients are temporary; retain this one until
                        // its background revalidation has finished.
                        Task(priority: .utility) {
                            do { _ = try await self.fetch(url: url, kind: kind, forceRefresh: true) }
                            catch { if cachesFailures { await ResponseCache.shared.markFailure(key) } }
                        }
                    }
                    return decoded
                }
                await ResponseCache.shared.invalidate(key)
            } else {
                // A stale stream list may contain signed or retired media URLs.
                // Keep other addon results flowing while refreshing this one.
                refreshExpiredLinks = true
            }
        }

        if cachesFailures, await ResponseCache.shared.isNegative(key) {
            throw AddonError.transport(description: "addon temporarily unavailable", url: url)
        }

        do {
            let data = try await fetch(url: url, kind: kind, forceRefresh: refreshExpiredLinks)
            return try decode(data, url: url)
        } catch {
            try Task.checkCancellation()
            if cachesFailures { await ResponseCache.shared.markFailure(key) }
            if permitsStale, let entry = await ResponseCache.shared.lookup(key, retainInMemory: kind.keepsEncodedBytesInMemory),
               let decoded: T = try? decode(entry.data, url: url) {
                return decoded
            }
            throw error
        }
    }

    /// Coalesced network hop. Concurrent callers of the same URL share a Task.
    private func fetch(url: URL, kind: CacheKind, forceRefresh: Bool = false) async throws -> Data {
        let key = url.absoluteString
        var request = HTTP.request(url: url, timeout: AddonClient.defaultTimeout)
        if forceRefresh { request.cachePolicy = .reloadIgnoringLocalCacheData }

        return try await SingleFlight.shared.run(key: forceRefresh ? "refresh:" + key : key) { [request, url, key] in
            do {
                let (data, http) = try await HTTP.data(for: request, kind: .addon)
                guard (200..<300).contains(http.statusCode) else {
                    throw AddonError.http(status: http.statusCode, url: url)
                }
                if case .manifest = kind {
                    // Stored settings from older versions decode leniently; remote installs
                    // must be actual manifests before replacing any cached response.
                    struct Identity: Decodable { let id, name: String }
                    guard let identity = try? JSONDecoder().decode(Identity.self, from: data),
                          !identity.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !identity.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw AddonError.decoding(description: "Missing manifest name or ID.", url: url)
                    }
                }
                try Task.checkCancellation()
                await ResponseCache.shared.store(key, data: data, retainInMemory: kind.keepsEncodedBytesInMemory)
                return data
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
