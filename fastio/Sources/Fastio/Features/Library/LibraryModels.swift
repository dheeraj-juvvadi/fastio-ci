import Foundation

// MARK: - Library models (port of features/library/LibraryModels.kt)
//
// A saved title. Mirrors the source `LibraryItem` shape: the media fields the
// poster/grid needs, the `listKeys` collection membership, and `savedAt` (the
// source `savedAtEpochMs`) which drives the "Added" sorts.

public struct LibraryItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var type: String              // "movie" / "series"
    public var name: String
    public var poster: String?
    public var banner: String?
    public var logo: String?
    public var description: String?
    public var releaseInfo: String?
    public var rating: Double?
    public var genres: [String]
    public var posterShape: String       // "poster" / "landscape" / "square"
    public var listKeys: Set<String>     // collection ids this item belongs to
    public var savedAt: Date
    /// A manual choice is independent of watched flags and collection IDs.
    var status: LibraryWatchStatus? = nil

    public init(
        id: String,
        type: String,
        name: String,
        poster: String? = nil,
        banner: String? = nil,
        logo: String? = nil,
        description: String? = nil,
        releaseInfo: String? = nil,
        rating: Double? = nil,
        genres: [String] = [],
        posterShape: String = "poster",
        listKeys: Set<String> = [],
        savedAt: Date = Date()
    ) {
        self.id = id
        self.type = type
        self.name = name
        self.poster = poster
        self.banner = banner
        self.logo = logo
        self.description = description
        self.releaseInfo = releaseInfo
        self.rating = rating
        self.genres = genres
        self.posterShape = posterShape
        self.listKeys = listKeys
        self.savedAt = savedAt
    }

    /// Stable identity used by dedupe/sort ("type:id").
    public var displayKey: String { "\(type.lowercased()):\(id.trimmingCharacters(in: .whitespaces))" }

    public var mediaItem: MediaItem {
        MediaItem(
            id: id,
            type: MediaType(rawValue: type) ?? .movie,
            name: name,
            year: releaseInfo.flatMap { Int($0.prefix(4)) },
            poster: poster,
            background: banner,
            logo: logo,
            description: description,
            rating: rating,
            genres: genres,
            releaseInfo: releaseInfo
        )
    }

    enum CodingKeys: String, CodingKey {
        case id, type, name, poster, banner, logo, description
        case releaseInfo, rating, genres, posterShape, listKeys, savedAt, status
    }

    /// Tolerant decode: missing collections default to empty, missing dates to
    /// "now so far in the past it sorts last".
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        type = (try? c.decode(String.self, forKey: .type)) ?? "movie"
        name = (try? c.decode(String.self, forKey: .name)) ?? id
        poster = try? c.decodeIfPresent(String.self, forKey: .poster)
        banner = try? c.decodeIfPresent(String.self, forKey: .banner)
        logo = try? c.decodeIfPresent(String.self, forKey: .logo)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        releaseInfo = try? c.decodeIfPresent(String.self, forKey: .releaseInfo)
        rating = try? c.decodeIfPresent(Double.self, forKey: .rating)
        genres = (try? c.decodeIfPresent([String].self, forKey: .genres)) ?? []
        posterShape = (try? c.decodeIfPresent(String.self, forKey: .posterShape)) ?? "poster"
        listKeys = (try? c.decodeIfPresent(Set<String>.self, forKey: .listKeys)) ?? []
        status = try? c.decode(LibraryWatchStatus.self, forKey: .status)
        savedAt = (try? c.decode(Date.self, forKey: .savedAt)) ?? Date(timeIntervalSince1970: 0)
    }
}

public struct LibrarySection: Identifiable, Hashable, Sendable {
    public var id: String { type }
    public var type: String
    public var displayTitle: String
    public var items: [LibraryItem]

    public init(type: String, displayTitle: String, items: [LibraryItem]) {
        self.type = type
        self.displayTitle = displayTitle
        self.items = items
    }
}

public extension MediaItem {
    func toLibraryItem(savedAt: Date = Date()) -> LibraryItem {
        LibraryItem(
            id: id,
            type: type.rawValue,
            name: name,
            poster: poster,
            banner: background,
            logo: logo,
            description: description,
            releaseInfo: releaseInfo,
            rating: rating,
            genres: genres ?? [],
            savedAt: savedAt
        )
    }
}

/// `String.toLibraryDisplayTitle()` — "sci-fi" -> "Sci Fi", blank -> "Other".
public func libraryDisplayTitle(_ type: String) -> String {
    let normalized = type.trimmingCharacters(in: .whitespaces)
    if normalized.isEmpty { return "Other" }
    let titled = normalized
        .split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " })
        .filter { !$0.isEmpty }
        .map { token -> String in
            let lower = token.lowercased()
            guard let first = lower.first else { return lower }
            return first.uppercased() + lower.dropFirst()
        }
        .joined(separator: " ")
    return titled.isEmpty ? "Other" : titled
}
