import Foundation

// MARK: - TMDB wire models
//
// Only the fields the details surfaces consume. Decoding is lenient (optionals)
// because TMDB omits fields per title kind and language.

struct TMDBFindResponse: Decodable {
    var movieResults: [TMDBResult]?
    var tvResults: [TMDBResult]?

    enum CodingKeys: String, CodingKey {
        case movieResults = "movie_results"
        case tvResults = "tv_results"
    }
}

struct TMDBGenre: Decodable {
    var id: Int?
    var name: String?
}

struct TMDBResult: Decodable {
    var id: Int
    var mediaType: String?
    var title: String?
    var name: String?
    var originalTitle: String?
    var originalName: String?
    var overview: String?
    var posterPath: String?
    var backdropPath: String?
    var releaseDate: String?
    var firstAirDate: String?
    var voteAverage: Double?
    var popularity: Double?

    enum CodingKeys: String, CodingKey {
        case id, popularity
        case mediaType = "media_type"
        case title, name, overview
        case originalTitle = "original_title"
        case originalName = "original_name"
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case releaseDate = "release_date"
        case firstAirDate = "first_air_date"
        case voteAverage = "vote_average"
    }

    func mediaItem(fallbackType: MediaType) -> MediaItem {
        let kind: MediaType = mediaType == "tv" ? .series : MediaType(rawValue: mediaType ?? "") ?? fallbackType
        let date = releaseDate ?? firstAirDate
        return MediaItem(
            id: "tmdb:\(id)",
            type: kind,
            name: title ?? name ?? "Untitled",
            year: date.flatMap { Int($0.prefix(4)) },
            poster: TMDBImage.poster(posterPath),
            background: TMDBImage.backdrop(backdropPath),
            description: overview,
            rating: voteAverage,
            genres: nil,
            releaseInfo: date
        )
    }
}

struct TMDBCredits: Decodable {
    struct Cast: Decodable {
        var id: Int
        var name: String?
        var character: String?
        var profilePath: String?
        enum CodingKeys: String, CodingKey {
            case id, name, character
            case profilePath = "profile_path"
        }
    }
    struct Crew: Decodable {
        var id: Int
        var name: String?
        var job: String?
        var department: String?
    }
    var cast: [Cast]?
    var crew: [Crew]?
}

struct TMDBVideo: Decodable {
    var id: String
    var key: String?
    var name: String?
    var site: String?
    var type: String?
    var official: Bool?
}

struct TMDBCollectionRef: Decodable {
    var id: Int
    var name: String?
    var posterPath: String?
    var backdropPath: String?
    enum CodingKeys: String, CodingKey {
        case id, name
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
    }
}

struct TMDBCompany: Decodable {
    var id: Int
    var name: String?
    var logoPath: String?
    var originCountry: String?
    enum CodingKeys: String, CodingKey {
        case id, name
        case logoPath = "logo_path"
        case originCountry = "origin_country"
    }
}

struct TMDBCountry: Decodable {
    var iso3166: String?
    var name: String?
    enum CodingKeys: String, CodingKey {
        case iso3166 = "iso_3166_1"
        case name
    }
}

struct TMDBLanguage: Decodable {
    var englishName: String?
    var name: String?
    enum CodingKeys: String, CodingKey {
        case englishName = "english_name"
        case name
    }
}

struct TMDBExternalIDs: Decodable {
    var imdbID: String?
    var facebookID: String?
    var instagramID: String?
    var twitterID: String?
    var wikidataID: String?
    var youtubeID: String?
    enum CodingKeys: String, CodingKey {
        case imdbID = "imdb_id"
        case facebookID = "facebook_id"
        case instagramID = "instagram_id"
        case twitterID = "twitter_id"
        case wikidataID = "wikidata_id"
        case youtubeID = "youtube_id"
    }
}

struct TMDBReleaseDates: Decodable {
    struct Entry: Decodable {
        var certification: String?
        var type: Int?
        var releaseDate: String?
        enum CodingKeys: String, CodingKey {
            case certification, type
            case releaseDate = "release_date"
        }
    }
    struct Country: Decodable {
        var iso3166: String?
        var releaseDates: [Entry]?
        enum CodingKeys: String, CodingKey {
            case iso3166 = "iso_3166_1"
            case releaseDates = "release_dates"
        }
    }
    var results: [Country]?
}

struct TMDBCountryRatings: Decodable {
    struct Entry: Decodable {
        var rating: String?
        var iso3166: String?
        enum CodingKeys: String, CodingKey {
            case rating
            case iso3166 = "iso_3166_1"
        }
    }
    var results: [Entry]?
}

struct TMDBCollectionResponse: Decodable {
    var id: Int
    var name: String?
    var overview: String?
    var posterPath: String?
    var backdropPath: String?
    var parts: [TMDBResult]?
    enum CodingKeys: String, CodingKey {
        case id, name, overview, parts
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
    }
}

struct TMDBPersonResponse: Decodable {
    struct CombinedCredits: Decodable {
        var cast: [TMDBResult]?
        var crew: [TMDBResult]?
    }
    var id: Int
    var name: String?
    var biography: String?
    var birthday: String?
    var deathday: String?
    var placeOfBirth: String?
    var profilePath: String?
    var combinedCredits: CombinedCredits?
    enum CodingKeys: String, CodingKey {
        case id, name, biography, birthday, deathday
        case placeOfBirth = "place_of_birth"
        case profilePath = "profile_path"
        case combinedCredits = "combined_credits"
    }
}

struct TMDBDetailsResponse: Decodable {
    struct Season: Decodable {
        var seasonNumber: Int
        var posterPath: String?
        enum CodingKeys: String, CodingKey {
            case seasonNumber = "season_number"
            case posterPath = "poster_path"
        }
    }
    struct Images: Decodable {
        struct Logo: Decodable {
            var filePath: String?
            var language: String?
            enum CodingKeys: String, CodingKey {
                case filePath = "file_path"
                case language = "iso_639_1"
            }
        }
        var logos: [Logo]?
    }
    var seasons: [Season]?
    var images: Images?
    var posterPath: String?
    var backdropPath: String?
    var id: Int
    var title: String?
    var name: String?
    var overview: String?
    var tagline: String?
    var status: String?
    var originalTitle: String?
    var originalName: String?
    var originalLanguage: String?
    var homepage: String?
    var releaseDate: String?
    var firstAirDate: String?
    var runtime: Int?
    var episodeRunTime: [Int]?
    var budget: Int?
    var revenue: Int?
    var voteAverage: Double?
    var voteCount: Int?
    var numberOfSeasons: Int?
    var numberOfEpisodes: Int?
    var genres: [TMDBGenre]?
    var productionCompanies: [TMDBCompany]?
    var productionCountries: [TMDBCountry]?
    var spokenLanguages: [TMDBLanguage]?
    var networks: [TMDBCompany]?
    var credits: TMDBCredits?
    var videos: VideoList?
    var recommendations: ResultList?
    var similar: ResultList?
    var releaseDates: TMDBReleaseDates?
    var contentRatings: TMDBCountryRatings?
    var externalIDs: TMDBExternalIDs?
    var belongsToCollection: TMDBCollectionRef?
    var nextEpisodeToAir: TMDBEpisodeAir?

    struct VideoList: Decodable { var results: [TMDBVideo]? }
    struct ResultList: Decodable { var results: [TMDBResult]? }

    /// The next scheduled episode, present on `/tv/{id}` responses only. Used by
    /// the episode-release notification scheduler.
    struct TMDBEpisodeAir: Decodable {
        var airDate: String?
        var seasonNumber: Int?
        var episodeNumber: Int?
        var name: String?

        enum CodingKeys: String, CodingKey {
            case airDate = "air_date"
            case seasonNumber = "season_number"
            case episodeNumber = "episode_number"
            case name
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, title, name, overview, tagline, status, homepage, runtime, budget, revenue, genres
        case seasons, images
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case originalTitle = "original_title"
        case originalName = "original_name"
        case originalLanguage = "original_language"
        case releaseDate = "release_date"
        case firstAirDate = "first_air_date"
        case episodeRunTime = "episode_run_time"
        case voteAverage = "vote_average"
        case voteCount = "vote_count"
        case numberOfSeasons = "number_of_seasons"
        case numberOfEpisodes = "number_of_episodes"
        case productionCompanies = "production_companies"
        case productionCountries = "production_countries"
        case spokenLanguages = "spoken_languages"
        case networks, credits, videos, recommendations, similar
        case releaseDates = "release_dates"
        case contentRatings = "content_ratings"
        case externalIDs = "external_ids"
        case belongsToCollection = "belongs_to_collection"
        case nextEpisodeToAir = "next_episode_to_air"
    }
}

struct TMDBSeasonEpisodes: Decodable {
    struct Episode: Decodable {
        let episodeNumber: Int
        let name: String?
        let overview: String?
        let stillPath: String?
        let runtime: Int?
        enum CodingKeys: String, CodingKey {
            case episodeNumber = "episode_number"
            case name, overview, runtime
            case stillPath = "still_path"
        }

        func applying(to video: Video) -> Video {
            var result = video
            if let name, !name.isEmpty { result.title = name }
            if let overview, !overview.isEmpty { result.overview = overview }
            result.thumbnail = TMDBImage.backdrop(stillPath) ?? video.thumbnail
            return result
        }
    }
    let episodes: [Episode]
}

enum TMDBImage {
    static func poster(_ path: String?) -> String? { url(path, size: "w500") }
    static func backdrop(_ path: String?) -> String? { url(path, size: "w780") }
    static func logo(_ path: String?) -> String? { url(path, size: "w300") }
    /// Portrait cards are 124 pt wide, so w185 is soft on a Retina display.
    static func profile(_ path: String?) -> String? { url(path, size: "h632") }

    private static func url(_ path: String?, size: String) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return "https://image.tmdb.org/t/p/\(size)\(path)"
    }
}
