import Foundation

// MARK: - Core media models
//
// Shapes follow the Stremio addon protocol (what Nuvio consumes): catalog
// metas, meta details, and streams. Decoding is deliberately lenient — real
// addons send numbers as strings, omit fields, and add custom keys freely.

public enum MediaType: String, Codable, Sendable, CaseIterable {
    case movie
    case series
    case channel
    case tv
}

public enum IDParser {
    /// "tt0133093" or "imdb:tt0133093" -> "tt0133093"
    public static func imdb(from id: String) -> String? {
        if id.hasPrefix("tt") { return id }
        if id.hasPrefix("imdb:") { return String(id.dropFirst(5)) }
        return nil
    }

    /// "tmdb:603" or "603" (only when prefixed) -> 603
    public static func tmdb(from id: String) -> Int? {
        if id.hasPrefix("tmdb:") { return Int(id.dropFirst(5)) }
        return nil
    }
}

/// Public trailer references from an addon's metadata. Movie stream URLs and
/// torrent entries are never used for banner playback.
public struct AddonTrailerReference: Codable, Hashable, Sendable {
    public var source: String?
    public var ytId: String?
    public var type: String?
}

public struct MediaItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String              // opaque, e.g. "tt0133093" / "tmdb:603"
    public var type: MediaType
    public var name: String
    public var year: Int?
    public var poster: String?
    public var background: String?
    public var logo: String?
    public var description: String?
    public var rating: Double?         // imdbRating
    public var genres: [String]?
    public var releaseInfo: String?
    public var runtime: String?
    public var status: String?
    public var ageRating: String?
    public var language: String?
    public var trailers: [AddonTrailerReference]?
    public var trailerStreams: [AddonTrailerReference]?
    public var videos: [Video]?

    public var imdbID: String? { IDParser.imdb(from: id) }
    public var tmdbID: Int? { IDParser.tmdb(from: id) }

    // Keep references to the original initializer (including as a function
    // value) valid. Calls that omit arguments use the defaults below.
    public init(id: String, type: MediaType, name: String, year: Int?, poster: String?, background: String?,
                logo: String?, description: String?, rating: Double?, genres: [String]?, releaseInfo: String?,
                runtime: String?, videos: [Video]?) {
        self.init(id: id, type: type, name: name, year: year, poster: poster, background: background,
                  logo: logo, description: description, rating: rating, genres: genres, releaseInfo: releaseInfo,
                  runtime: runtime, videos: videos, status: nil)
    }

    public init(
        id: String,
        type: MediaType,
        name: String,
        year: Int? = nil,
        poster: String? = nil,
        background: String? = nil,
        logo: String? = nil,
        description: String? = nil,
        rating: Double? = nil,
        genres: [String]? = nil,
        releaseInfo: String? = nil,
        runtime: String? = nil,
        videos: [Video]? = nil,
        status: String? = nil,
        ageRating: String? = nil,
        language: String? = nil
    ) {
        self.id = id
        self.type = type
        self.name = name
        self.year = year
        self.poster = poster
        self.background = background
        self.logo = logo
        self.description = description
        self.rating = rating
        self.genres = genres
        self.releaseInfo = releaseInfo
        self.runtime = runtime
        self.videos = videos
        self.status = status
        self.ageRating = ageRating
        self.language = language
    }

    enum CodingKeys: String, CodingKey {
        case id, type, name, poster, background, logo, description, genres
        case year, releaseInfo, runtime, videos, trailers, trailerStreams
        case status, ageRating, language
        case rating = "imdbRating"
    }

    // Keep aliases out of CodingKeys so backups only write canonical fields.
    private enum AddonKeys: String, CodingKey {
        case certification, originalLanguage, original_language
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? id
        type = (try? c.decode(MediaType.self, forKey: .type)) ?? .movie
        poster = try? c.decodeIfPresent(String.self, forKey: .poster)
        background = try? c.decodeIfPresent(String.self, forKey: .background)
        logo = try? c.decodeIfPresent(String.self, forKey: .logo)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        genres = try? c.decodeIfPresent([String].self, forKey: .genres)
        releaseInfo = try? c.decodeIfPresent(String.self, forKey: .releaseInfo)
        runtime = try? c.decodeIfPresent(String.self, forKey: .runtime)
        let aliases = try decoder.container(keyedBy: AddonKeys.self)
        func text<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> String? {
            guard let raw = try? container.decode(String.self, forKey: key) else { return nil }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        func ratingText<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> String? {
            text(container, key) ?? (try? container.decode(Int.self, forKey: key)).map(String.init)
        }
        status = text(c, .status)
        ageRating = ratingText(c, .ageRating) ?? ratingText(aliases, .certification)
        language = text(c, .language) ?? text(aliases, .originalLanguage) ?? text(aliases, .original_language)
        videos = (try? c.decodeIfPresent([Video].self, forKey: .videos)) ?? nil
        trailers = try? c.decodeIfPresent([AddonTrailerReference].self, forKey: .trailers)
        trailerStreams = try? c.decodeIfPresent([AddonTrailerReference].self, forKey: .trailerStreams)

        // year: Int or "2019" / "2019-05-01"
        if let y = try? c.decodeIfPresent(Int.self, forKey: .year) {
            year = y
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .year) {
            year = Int(s.prefix(4))
        } else {
            year = nil
        }

        // rating: Double or "8.7"
        if let r = try? c.decodeIfPresent(Double.self, forKey: .rating) {
            rating = r
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .rating) {
            rating = Double(s)
        } else {
            rating = nil
        }
    }
}

public struct Video: Codable, Identifiable, Hashable, Sendable {
    public var id: String              // e.g. "tt0133093:1:2"
    public var title: String?
    public var season: Int?
    public var episode: Int?
    public var released: String?
    public var thumbnail: String?
    public var overview: String?
    /// Per-episode metadata supplied by an add-on. Runtime is in minutes.
    public var rating: Double?
    public var runtime: Int?
    public var available: Bool?

    public init(
        id: String,
        title: String? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        released: String? = nil,
        thumbnail: String? = nil,
        overview: String? = nil,
        rating: Double? = nil,
        runtime: Int? = nil,
        available: Bool? = nil
    ) {
        self.id = id
        self.title = title
        let parsed = Video.parseID(id)
        self.season = season ?? parsed.season
        self.episode = episode ?? parsed.episode
        self.released = released
        self.thumbnail = thumbnail
        self.overview = overview
        self.rating = rating.flatMap { $0.isFinite && $0 > 0 && $0 <= 10 ? $0 : nil }
        self.runtime = runtime.flatMap { $0 > 0 && $0 <= Int.max / 60 ? $0 : nil }
        self.available = available
    }

    public var label: String {
        if let s = season, let e = episode { return "S\(s)E\(e)" }
        return title ?? id
    }

    /// Stremio episode ids end in ":season:episode"; fall back to that when
    /// the addon omits explicit season/episode fields.
    static func parseID(_ id: String) -> (season: Int?, episode: Int?) {
        let parts = id.split(separator: ":")
        guard parts.count >= 3,
              let s = Int(parts[parts.count - 2]),
              let e = Int(parts[parts.count - 1]) else { return (nil, nil) }
        return (s, e)
    }

    enum CodingKeys: String, CodingKey {
        case id, title, season, episode, released, thumbnail, overview, rating, runtime, available
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        released = try? c.decodeIfPresent(String.self, forKey: .released)
        thumbnail = try? c.decodeIfPresent(String.self, forKey: .thumbnail)
        overview = try? c.decodeIfPresent(String.self, forKey: .overview)
        if c.contains(.available) {
            available = (try? c.decode(Bool.self, forKey: .available))
                ?? (try? c.decode(String.self, forKey: .available)).flatMap { Bool($0.lowercased()) }
        }
        if c.contains(.rating) {
            let value = (try? c.decode(Double.self, forKey: .rating))
                ?? (try? c.decode(String.self, forKey: .rating)).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            rating = value.flatMap { $0.isFinite && $0 > 0 && $0 <= 10 ? $0 : nil }
        }
        if c.contains(.runtime) {
            let value = (try? c.decode(Int.self, forKey: .runtime))
                ?? DetailFormatting.runtimeMinutes(try? c.decode(String.self, forKey: .runtime))
            runtime = value.flatMap { $0 > 0 && $0 <= Int.max / 60 ? $0 : nil }
        }
        let parsed = Video.parseID(id)
        if let s = try? c.decodeIfPresent(Int.self, forKey: .season) { season = s } else { season = parsed.season }
        if let e = try? c.decodeIfPresent(Int.self, forKey: .episode) { episode = e } else { episode = parsed.episode }
    }
}

// MARK: - Streams

public struct BehaviorHints: Codable, Hashable, Sendable {
    public var cached: Bool?
    public var notWebReady: Bool?
    public var bingeGroup: String?
    public var filename: String?
    public var videoHash: String?
    public var videoSize: Int64?
    /// Some addons advertise the torrent file index here instead of at the
    /// stream's top level. Read through `Stream.debridFileIdx`.
    public var fileIdx: Int?
    public var countryWhitelist: [String]?
    public var proxyHeaders: ProxyHeaders?

    public struct ProxyHeaders: Codable, Hashable, Sendable {
        public var request: [String: String]?
        public var response: [String: String]?
        public init(request: [String: String]? = nil, response: [String: String]? = nil) {
            self.request = request
            self.response = response
        }
    }

    public init() {}

    /// Descriptive hints are optional extras, so a wrongly typed one is only
    /// ignored. Proxy headers decide whether the link opens and stay strict.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        func number(_ key: CodingKeys) -> Int64? {
            if let value = try? fields.decodeIfPresent(Int64.self, forKey: key) { return value }
            if let value = try? fields.decodeIfPresent(Double.self, forKey: key) { return Int64(exactly: value.rounded()) }
            return (try? fields.decodeIfPresent(String.self, forKey: key)).flatMap { Int64($0) }
        }
        cached = try? fields.decodeIfPresent(Bool.self, forKey: .cached)
        notWebReady = try? fields.decodeIfPresent(Bool.self, forKey: .notWebReady)
        bingeGroup = try? fields.decodeIfPresent(String.self, forKey: .bingeGroup)
        filename = try? fields.decodeIfPresent(String.self, forKey: .filename)
        videoHash = try? fields.decodeIfPresent(String.self, forKey: .videoHash)
        videoSize = number(.videoSize)
        fileIdx = number(.fileIdx).flatMap { Int(exactly: $0) }
        countryWhitelist = try? fields.decodeIfPresent([String].self, forKey: .countryWhitelist)
        proxyHeaders = try fields.decodeIfPresent(ProxyHeaders.self, forKey: .proxyHeaders)
    }
}

enum StreamAvailability: Equatable {
    case cached, pending, uncached, unavailable, unknown

    var label: String {
        switch self {
        case .cached: "Instant"
        case .pending: "Waiting on TorBox"
        case .uncached: "Not cached"
        case .unavailable: "Provider unavailable"
        case .unknown: "Availability unknown"
        }
    }

    var canStartAutomatically: Bool { self != .pending && self != .unavailable }
}

public struct Stream: Codable, Identifiable, Hashable, Sendable {
    // Only native media-server discovery can issue an authenticated Silo selection.
    var siloSelection: SiloSelection?
    // Native server credentials stay in memory. Addons can explicitly
    // advertise a BIF or sprite WebVTT sidecar in the optional preview field.
    var serverScenePreview: ScenePreviewSheet?
    var preview: ScenePreviewSidecar?
    var scenePreview: ScenePreviewSheet? { serverScenePreview ?? preview?.sheet }
    enum CodingKeys: String, CodingKey {
        case url, ytId, infoHash, fileIdx, externalUrl, name, title, description, sources, behaviorHints, subtitles, preview
    }
    public var url: String?
    public var ytId: String?
    public var infoHash: String?
    public var fileIdx: Int?
    public var externalUrl: String?
    public var name: String?
    public var title: String?
    public var description: String?
    var subtitles: [AddonCaption]?
    public var sources: [String]?
    public var behaviorHints: BehaviorHints?

    public init(
        url: String? = nil,
        ytId: String? = nil,
        infoHash: String? = nil,
        fileIdx: Int? = nil,
        externalUrl: String? = nil,
        name: String? = nil,
        title: String? = nil,
        description: String? = nil,
        sources: [String]? = nil,
        behaviorHints: BehaviorHints? = nil
    ) {
        self.url = url
        self.ytId = ytId
        self.infoHash = infoHash
        self.fileIdx = fileIdx
        self.externalUrl = externalUrl
        self.name = name
        self.title = title
        self.description = description
        self.sources = sources
        self.behaviorHints = behaviorHints
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(url: try fields.decodeIfPresent(String.self, forKey: .url),
                  ytId: try fields.decodeIfPresent(String.self, forKey: .ytId),
                  infoHash: try fields.decodeIfPresent(String.self, forKey: .infoHash),
                  fileIdx: try fields.decodeIfPresent(Int.self, forKey: .fileIdx),
                  externalUrl: try fields.decodeIfPresent(String.self, forKey: .externalUrl),
                  name: try fields.decodeIfPresent(String.self, forKey: .name),
                  title: try fields.decodeIfPresent(String.self, forKey: .title),
                  description: try fields.decodeIfPresent(String.self, forKey: .description),
                  sources: try fields.decodeIfPresent([String].self, forKey: .sources),
                  behaviorHints: try fields.decodeIfPresent(BehaviorHints.self, forKey: .behaviorHints))
        subtitles = try fields.decodeIfPresent([AddonCaption].self, forKey: .subtitles)
        preview = try? fields.decodeIfPresent(ScenePreviewSidecar.self, forKey: .preview)
    }

    /// Stable-ish identity for SwiftUI lists. Streams have no protocol id.
    public var id: String {
        if let siloSelection { return "silo:\(siloSelection.connectionID)/\(siloSelection.itemID)/\(siloSelection.fileID)" }
        if let h = infoHash { return "\(h)#\(fileIdx ?? -1)" }
        if let u = url { return u }
        if let y = ytId { return "yt:\(y)" }
        return "\(name ?? "")|\(title ?? "")"
    }

    /// Debrid / cached flag as advertised by the addon.
    var availability: StreamAvailability {
        let label = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Formatted AIOStreams results may have no behaviorHints.cached field.
        // Only recognize provider status badges, never emoji in a film title.
        if label.hasPrefix("[❌]") { return .unavailable }
        if label.hasPrefix("[TB⏳]") { return .pending }
        if let cached = behaviorHints?.cached { return cached ? .cached : .uncached }
        if label.hasPrefix("[TB⚡]") || label.hasPrefix("[TB+]") { return .cached }
        return .unknown
    }

    public var isCached: Bool { availability == .cached }

    public var bestURL: URL? {
        if let u = url, let parsed = URL(string: u) { return parsed }
        if let u = externalUrl, let parsed = URL(string: u) { return parsed }
        return nil
    }
}

// MARK: - Stream title hint parsing

/// Scrapers and community addons advertise quality and file size inside the
/// stream title/filename. Parse conservatively: token-exact quality tags and
/// one size match; never invent values.
public enum StreamTitleParser {
    public static func quality(in text: String) -> String? {
        quality(tokens: tokens(in: text))
    }

    /// Lowercased letter/number words, the unit every hint match uses.
    static func tokens(in text: String) -> Set<String> {
        Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
    }

    static func quality(tokens: Set<String>) -> String? {
        if tokens.contains("2160p") || tokens.contains("4k") || tokens.contains("uhd") { return "2160p" }
        if tokens.contains("1440p") { return "1440p" }
        if tokens.contains("1080p") || tokens.contains("fhd") { return "1080p" }
        if tokens.contains("720p") { return "720p" }
        if tokens.contains("480p") || tokens.contains("sd") { return "480p" }
        if tokens.contains("cam") || tokens.contains("ts") { return "CAM" }
        return nil
    }

    public static func sizeBytes(in text: String) -> Int64? {
        guard let regex = sizeRegex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let valueRange = Range(match.range(at: 1), in: text),
              let unitRange = Range(match.range(at: 2), in: text),
              let value = Double(text[valueRange]) else { return nil }
        let unit = text[unitRange].lowercased()
        // Decimal units to match what scrapers/titles mean by "GB" and
        // ByteCountFormatter's .file style used for display.
        let multiplier = unit.hasPrefix("g") ? 1_000_000_000.0 : 1_000_000.0
        // Badge previews can parse arbitrary addon filenames. An oversized
        // number is an unusable hint, never a reason to trap the process.
        return Int64(exactly: (value * multiplier).rounded(.towardZero))
    }

    private static let sizeRegex = try? NSRegularExpression(
        pattern: "(\\d+(?:\\.\\d+)?)\\s*([GM]i?B)\\b",
        options: [.caseInsensitive]
    )
}

public extension Stream {
    /// All text that may carry hints, in priority order.
    var hintText: String {
        [name, title, description, behaviorHints?.filename]
            .compactMap { $0 }
            .joined(separator: " ")
    }

    var quality: String? { StreamHintCache.shared.hints(for: hintText).quality }

    /// behaviorHints.videoSize wins; otherwise parse "14.2 GB" out of the title.
    var sizeBytes: Int64? {
        if let advertised = behaviorHints?.videoSize, advertised > 0 { return advertised }
        return StreamHintCache.shared.hints(for: hintText).size
    }

    /// Exact length only. nvp treats the size it is given as the file
    /// length, so a size parsed from "85.47 GB" in the title must never reach
    /// it: tail reads (MP4 moov, MKV cues) then miss and playback fails.
    var exactSizeBytes: Int64? {
        guard let advertised = behaviorHints?.videoSize, advertised > 0 else { return nil }
        return advertised
    }

    var sizeLabel: String? {
        guard let bytes = sizeBytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Compact descriptor for stream rows: "TorBox | 1080p | 14.2 GB".
    var displayLabel: String {
        var parts: [String] = []
        if let name, !name.isEmpty { parts.append(name) }
        if let quality { parts.append(quality) }
        if let sizeLabel { parts.append(sizeLabel) }
        if isCached { parts.append("cached") }
        return parts.joined(separator: " | ")
    }
}

// MARK: - Addon manifest

public struct AddonResource: Codable, Hashable, Sendable {
    public var name: String          // "catalog", "meta", "stream", "subtitles", ...
    public var types: [String]?      // nil = every type the addon declares
    public var idPrefixes: [String]? // nil = all ids

    public init(name: String, types: [String]? = nil, idPrefixes: [String]? = nil) {
        self.name = name
        self.types = types
        self.idPrefixes = idPrefixes
    }

    /// Manifests may list a resource as a plain string ("stream") or as an
    /// object ({ name, types, idPrefixes }).
    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let name = try? single.decode(String.self) {
            self.name = name
            self.types = nil
            self.idPrefixes = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        types = try? c.decodeIfPresent([String].self, forKey: .types)
        idPrefixes = try? c.decodeIfPresent([String].self, forKey: .idPrefixes)
    }

    enum CodingKeys: String, CodingKey { case name, types, idPrefixes }
}

public struct AddonCatalog: Codable, Hashable, Sendable {
    public var type: String
    public var id: String
    public var name: String?
    public var extra: [CatalogExtra]?

    public init(type: String, id: String, name: String? = nil, extra: [CatalogExtra]? = nil) {
        self.type = type
        self.id = id
        self.name = name
        self.extra = extra
    }

    public var supportsSearch: Bool {
        extra?.contains { $0.name == "search" } ?? false
    }
}

public struct CatalogExtra: Codable, Hashable, Sendable {
    public var name: String
    public var isRequired: Bool?
    public var options: [String]?

    public init(name: String, isRequired: Bool? = nil, options: [String]? = nil) {
        self.name = name
        self.isRequired = isRequired
        self.options = options
    }
}

public struct AddonManifest: Codable, Hashable, Sendable {
    public var id: String
    public var version: String?
    public var name: String
    public var description: String?
    public var logo: String?
    public var background: String?
    public var types: [String]
    public var resources: [AddonResource]
    public var catalogs: [AddonCatalog]
    public struct ConfigurationHints: Codable, Hashable, Sendable {
        public var configurable: Bool?
        public var configurationRequired: Bool?
    }
    public var behaviorHints: ConfigurationHints?
    public var supportsConfiguration: Bool {
        behaviorHints?.configurable == true || behaviorHints?.configurationRequired == true
    }
    public var idPrefixes: [String]?

    public init(
        id: String,
        name: String,
        version: String? = nil,
        description: String? = nil,
        logo: String? = nil,
        background: String? = nil,
        types: [String] = [],
        resources: [AddonResource] = [],
        catalogs: [AddonCatalog] = [],
        idPrefixes: [String]? = nil
    ) {
        self.id = id
        self.version = version
        self.name = name
        self.description = description
        self.logo = logo
        self.background = background
        self.types = types
        self.resources = resources
        self.catalogs = catalogs
        self.idPrefixes = idPrefixes
    }

    enum CodingKeys: String, CodingKey {
        case id, version, name, description, logo, background
        case types, resources, catalogs, idPrefixes, behaviorHints
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = (try? c.decode(String.self, forKey: .name)) ?? "Unknown addon"
        version = try? c.decodeIfPresent(String.self, forKey: .version)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        logo = try? c.decodeIfPresent(String.self, forKey: .logo)
        background = try? c.decodeIfPresent(String.self, forKey: .background)
        types = (try? c.decodeIfPresent([String].self, forKey: .types)) ?? []
        resources = (try? c.decodeIfPresent([AddonResource].self, forKey: .resources)) ?? []
        catalogs = (try? c.decodeIfPresent([AddonCatalog].self, forKey: .catalogs)) ?? []
        behaviorHints = try? c.decodeIfPresent(ConfigurationHints.self, forKey: .behaviorHints)
        idPrefixes = try? c.decodeIfPresent([String].self, forKey: .idPrefixes)
    }

    // MARK: Capability queries — the UI asks "which addons serve resource X".

    public func supports(resource: String, type: String? = nil) -> Bool {
        resources.contains { res in
            guard res.name == resource else { return false }
            guard let type else { return true }
            return (res.types?.contains(type) ?? types.contains(type))
        }
    }

    func supports(resource: String, type: String, id: String) -> Bool {
        resources.contains { entry in
            guard entry.name == resource, (entry.types ?? types).contains(type) else { return false }
            let prefixes = entry.idPrefixes ?? idPrefixes ?? []
            return prefixes.isEmpty || prefixes.contains { id.hasPrefix($0) }
        }
    }

    public func supports(id: String, type: String) -> Bool {
        guard types.contains(type) else { return false }
        guard let idPrefixes, !idPrefixes.isEmpty else { return true }
        return idPrefixes.contains { id.hasPrefix($0) }
    }

    public var resourceNames: [String] {
        Array(Set(resources.map(\.name))).sorted()
    }
}

// MARK: - Protocol responses

public struct CatalogResponse: Codable, Sendable {
    public var metas: [MediaItem]
    public init(metas: [MediaItem] = []) { self.metas = metas }
}

public struct MetaResponse: Codable, Sendable {
    public var meta: MediaItem?
    public init(meta: MediaItem? = nil) { self.meta = meta }
}

public struct StreamResponse: Codable, Sendable {
    public var streams: [Stream]?
    public init(streams: [Stream]? = nil) { self.streams = streams }

    /// One malformed row must not cost an addon its whole answer. When no row
    /// at all is readable the answer is still an error, not an empty list.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let rows = try fields.decodeIfPresent([LossyElement<Stream>].self, forKey: .streams) else { return }
        let readable = rows.compactMap { try? $0.result.get() }
        if readable.isEmpty, let first = rows.first { _ = try first.result.get() }
        streams = readable
    }
}

/// Keeps an array decodable when one of its elements is not.
struct LossyElement<Value: Decodable>: Decodable {
    let result: Result<Value, Error>
    init(from decoder: Decoder) throws { result = Result { try Value(from: decoder) } }
}

/// Title hints parsed once per distinct hint text. The source picker sorts,
/// filters, groups and keys the same few hundred streams many times per
/// redraw; re-splitting and regex-scanning every title each time made every
/// click there lag.
final class StreamHintCache: @unchecked Sendable {
    struct Hints {
        let quality: String?
        let size: Int64?
        let tokens: Set<String>
    }

    static let shared = StreamHintCache()
    private let lock = NSLock()
    private var entries: [String: Hints] = [:]

    func hints(for text: String) -> Hints {
        lock.lock()
        defer { lock.unlock() }
        if let hit = entries[text] { return hit }
        // A few searches' worth of titles; start over rather than grow forever.
        if entries.count >= 5_000 { entries.removeAll(keepingCapacity: true) }
        let tokens = StreamTitleParser.tokens(in: text)
        let hints = Hints(quality: StreamTitleParser.quality(tokens: tokens),
                          size: StreamTitleParser.sizeBytes(in: text), tokens: tokens)
        entries[text] = hints
        return hints
    }
}
