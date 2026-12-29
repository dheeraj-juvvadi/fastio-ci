import Foundation

// MARK: - Normalised enrichment model
//
// The details UI never talks to TMDB directly: the client converts wire models
// into these value types so sections can render from addon metadata alone and
// simply hide when the enrichment is unavailable.

struct MetaCastMember: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let character: String?
    let profilePath: String?
    var profileURL: URL? { profilePath.flatMap(URL.init(string:)) }
}

struct MetaCrewMember: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let job: String
}

struct MetaCompany: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let logoPath: String?
    let country: String?
}

struct MetaTrailer: Identifiable, Hashable, Sendable {
    let id: String
    let key: String
    let name: String
    let site: String
    let type: String
    let isOfficial: Bool

    var youtubeURL: URL? {
        guard site.lowercased() == "youtube" else { return nil }
        return URL(string: "https://www.youtube.com/watch?v=\(key)")
    }

    var category: String {
        let value = type.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? "Trailer" : value
    }
}

extension MetaTrailer {
    /// Trailers first, then teasers, clips and extras; official uploads lead
    /// within a kind. The provider's order is kept otherwise.
    static func ranked(_ trailers: [MetaTrailer]) -> [MetaTrailer] {
        guard trailers.count > 1 else { return trailers }
        func kind(_ trailer: MetaTrailer) -> Int {
            switch trailer.category.lowercased() {
            case "trailer": return 0
            case "teaser": return 1
            case "clip": return 2
            case "featurette": return 3
            case "behind the scenes": return 4
            default: return 5
            }
        }
        // Normalize the category once per row. Stable sorting preserves
        // provider order without comparing or moving the full payload.
        return trailers.indices.map { index in
            let trailer = trailers[index]
            return (index: index, rank: kind(trailer) * 2 + (trailer.isOfficial ? 0 : 1))
        }.sorted { $0.rank < $1.rank }.map { trailers[$0.index] }
    }
}

struct MetaCollection: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let posterPath: String?
    let backdropPath: String?
}

struct MetaReview: Identifiable, Hashable, Sendable {
    let id: String
    let author: String
    let avatarURL: String?
    let rating: Double?
    let body: String
    let spoiler: Bool
    let likes: Int
    let date: String
}

struct MetaExtra: Hashable, Sendable {
    var status: String?
    var tagline: String?
    var originalTitle: String?
    var originalLanguage: String?
    var homepage: String?
    var releaseDate: String?
    var runtimeMinutes: Int?
    var budget: Int?
    var revenue: Int?
    var voteAverage: Double?
    var voteCount: Int?
    var seasonCount: Int?
    var episodeCount: Int?
    var certification: String?
    var genres: [String] = []
    var countries: [String] = []
    var languages: [String] = []
    var companies: [MetaCompany] = []
    var networks: [MetaCompany] = []
    var imdbID: String?
    var tmdbID: Int?
    var facebookID: String?
    var instagramID: String?
    var twitterID: String?
}

extension MetaExtra {
    var hasTableData: Bool {
        status != nil || originalTitle != nil || originalLanguage != nil
            || releaseDate != nil || runtimeMinutes != nil || seasonCount != nil
            || episodeCount != nil || certification != nil || budget != nil
            || revenue != nil || !countries.isEmpty || !networks.isEmpty
            || imdbID != nil || tmdbID != nil || homepage != nil || !genres.isEmpty
    }
}

struct MetaEnrichment: Sendable {
    var localizedTitle: String?
    var overview: String?
    var poster: String?
    var backdrop: String?
    var logo: String?
    var seasonPosters: [Int: String] = [:]

    func applying(to base: MediaItem) -> MediaItem {
        var item = base
        item.name = localizedTitle ?? item.name
        item.description = overview ?? item.description
        item.poster = poster ?? item.poster
        item.background = backdrop ?? item.background
        item.logo = logo ?? item.logo
        item.rating = item.rating ?? extra.voteAverage
        if !extra.genres.isEmpty { item.genres = extra.genres }
        if let minutes = extra.runtimeMinutes { item.runtime = String(minutes) }
        return item
    }

    var tmdbID: Int?
    var cast: [MetaCastMember] = []
    var crew: [MetaCrewMember] = []
    var trailers: [MetaTrailer] = []
    var recommendations: [MediaItem] = []
    var similar: [MediaItem] = []
    var collection: MetaCollection?
    var collectionItems: [MediaItem] = []
    var reviews: [MetaReview] = []
    var extra = MetaExtra()

    var hasAnyContent: Bool {
        !cast.isEmpty || !trailers.isEmpty || !recommendations.isEmpty
            || !similar.isEmpty || collection != nil || extra != MetaExtra()
    }

    /// Recommended rail prefers TMDB recommendations, then similar titles.
    var moreLikeThis: [MediaItem] {
        var seen = Set<String>()
        var result: [MediaItem] = []
        result.reserveCapacity(recommendations.count + similar.count)
        for rows in [recommendations, similar] {
            for item in rows where seen.insert(item.id).inserted { result.append(item) }
        }
        return result
    }
}

enum PersonCreditOrder: String, CaseIterable, Sendable {
    case popular = "Popular", latest = "Latest", upcoming = "Upcoming"

    static func sections(_ rows: [TMDBResult], today: String) -> [Self: [MediaItem]] {
        struct Identity: Hashable { let id: Int; let series: Bool }
        var seen = Set<Identity>()
        let credits = rows.compactMap { row -> (item: MediaItem, rank: Double, date: String)? in
            guard row.mediaType == "movie" || row.mediaType == "tv",
                  seen.insert(Identity(id: row.id, series: row.mediaType == "tv")).inserted else { return nil }
            let item = row.mediaItem(fallbackType: .movie)
            return (item, row.popularity ?? 0, row.releaseDate ?? row.firstAirDate ?? "")
        }
        let dated = credits.filter { $0.date.count == 10 }
        return [
            .popular: credits.sorted { $0.rank > $1.rank }.map(\.item),
            .latest: dated.filter { $0.date <= today }.sorted { $0.date > $1.date }.map(\.item),
            .upcoming: dated.filter { $0.date > today }.sorted { $0.date < $1.date }.map(\.item)
        ]
    }
}

struct PersonProfile: Sendable {
    let id: Int
    let name: String
    let biography: String?
    let birthday: String?
    let deathday: String?
    let placeOfBirth: String?
    let profilePath: String?
    let credits: [PersonCreditOrder: [MediaItem]]

    var profileURL: URL? { profilePath.flatMap(URL.init(string:)) }
}

enum MetaFormat {
    private static let dayParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func calendarDay(from value: String) -> Date? { dayParser.date(from: value) }

    static func money(_ value: Int?) -> String? {
        guard let value, value > 0 else { return nil }
        return NumberFormatter.money.string(from: NSNumber(value: value))
    }

    static func runtime(_ minutes: Int?) -> String? {
        guard let minutes, minutes > 0 else { return nil }
        let hours = minutes / 60
        let rest = minutes % 60
        if hours == 0 { return "\(rest) min" }
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }

    static func date(_ raw: String?) -> String? {
        guard let raw, raw.count >= 10 else { return raw }
        guard let date = calendarDay(from: String(raw.prefix(10))) else { return raw }
        return DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .none)
    }
}

private extension NumberFormatter {
    static let money: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.maximumFractionDigits = 0
        return formatter
    }()
}
