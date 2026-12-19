import Foundation

/// Metadata routes shared by Fastio and Nuvio Desktop. A watch link opens details
/// so that playback and provider selection still require the viewer's action.
struct TitleDeepLink: Equatable, Identifiable {
    let type: MediaType
    let contentID: String
    var id: String { "\(type.rawValue)/\(contentID)" }

    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["fastio", "nuvio"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let host = parts.host?.lowercased() else { return nil }

        let path = parts.percentEncodedPath.split(separator: "/").compactMap { String($0).removingPercentEncoding }
        let items = parts.queryItems ?? []
        func parameter(_ names: [String]) -> String? {
            let matches = items.filter { names.contains($0.name) }
            return matches.count == 1 ? matches[0].value : nil
        }
        let typeKeys = ["type", "mediaType", "media_type"]
        let idKeys = ["id", "imdb", "imdbId", "imdb_id", "tmdb", "tmdbId", "tmdb_id"]
        var provider: String?
        let rawID: String?
        let rawType: String?
        if host == "meta", path.isEmpty {
            rawType = parameter(typeKeys)
            rawID = parameter(idKeys)
            if items.contains(where: { ["tmdb", "tmdbId", "tmdb_id"].contains($0.name) }) { provider = "tmdb" }
        } else if ["meta", "detail", "details", "open", "watch"].contains(host), path.count == 2 {
            rawType = path[0]
            rawID = path[1]
        } else if ["imdb", "tmdb"].contains(host), (1...2).contains(path.count) {
            provider = host
            rawType = path.count == 2 ? path[0] : parameter(typeKeys)
            rawID = path.last
        } else if path.count == 1 {
            rawType = host
            rawID = path[0]
        } else {
            return nil
        }

        switch rawType?.lowercased() {
        case "movie", "movies", "film", "films": type = .movie
        case "series", "shows", "show", "tv", "tvshow", "tvshows": type = .series
        default: return nil
        }
        guard var value = rawID?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty, value.utf8.count <= 512,
              value.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_:.".unicodeScalars.contains($0) }),
              value != ".", value != ".." else { return nil }
        if provider == "tmdb" || value.hasPrefix("tmdb:") {
            if value.hasPrefix("tmdb:") { value.removeFirst(5) }
            guard let number = UInt64(value), number > 0 else { return nil }
            contentID = "tmdb:\(number)"
        } else {
            let imdb = provider == "imdb" || value.hasPrefix("imdb:")
            if value.hasPrefix("imdb:") { value.removeFirst(5) }
            if imdb {
                guard value.hasPrefix("tt"), !value.dropFirst(2).isEmpty,
                      value.dropFirst(2).allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            }
            contentID = value
        }
    }
}


// One inbox per window. Links delivered at cold launch wait for the normal
// account/profile gate; switching away clears a title owned by the old profile.
struct TitleLinkInbox {
    private(set) var pending: TitleDeepLink?
    var presented: TitleDeepLink?

    mutating func receive(_ url: URL, profile: UUID?) {
        guard let link = TitleDeepLink(url) else { return }
        if profile == nil { pending = link }
        else {
            pending = nil
            presented = link
        }
    }

    mutating func profileChanged(to profile: UUID?) {
        presented = nil
        if profile != nil {
            presented = pending
            pending = nil
        }
    }
}

/// These routes only select a page or prefill an invitation; joining is explicit.
enum UtilityDeepLink: Equatable {
    case downloads
    case party(String)
    case addon(URL)

    init?(_ url: URL) {
        if let code = PartyCode.pastedInvitation(url.absoluteString) {
            self = .party(code)
            return
        }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["nuvio", "fastio", "stremio"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil, parts.fragment == nil else { return nil }
        if let host = parts.host, host.contains(".") || host == "localhost" {
            parts.scheme = "https"
            guard let address = parts.url else { return nil }
            self = .addon(address)
            return
        }
        guard parts.scheme?.lowercased() != "stremio", parts.port == nil else { return nil }
        let path = parts.path.split(separator: "/")
        let query = parts.queryItems ?? []
        switch parts.host?.lowercased() {
        case "downloads" where path.isEmpty && query.isEmpty: self = .downloads
        default: return nil
        }
    }
}
