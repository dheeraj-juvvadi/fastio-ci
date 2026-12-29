import Foundation

// MARK: - TMDB -> normalised enrichment

enum TmdbMapping {
    private static let crewJobs: Set<String> = ["Director", "Writer", "Screenplay", "Creator", "Story"]

    static func enrichment(
        details: TMDBDetailsResponse,
        collection: TMDBCollectionResponse?,
        mediaType: MediaType,
        tmdbID: Int, modules: Set<TmdbModule> = Set(TmdbModule.allCases), language: String = "en"
    ) -> MetaEnrichment {
        var out = MetaEnrichment()
        out.tmdbID = tmdbID
        if modules.contains(.artwork) {
            out.backdrop = TMDBImage.backdrop(details.backdropPath)
            out.poster = TMDBImage.poster(details.posterPath)
            let logos = details.images?.logos ?? []
            let locale = language.split(separator: "-").first.map(String.init)
            let logo = logos.first { $0.language == locale } ?? logos.first { $0.language == "en" } ?? logos.first
            out.logo = TMDBImage.logo(logo?.filePath)
        }
        if modules.contains(.seasonPosters) {
            for season in details.seasons ?? [] { out.seasonPosters[season.seasonNumber] = TMDBImage.poster(season.posterPath) }
        }
        if modules.contains(.credits) {
            out.cast = cast(details.credits)
            out.crew = crew(details.credits)
        }
        if modules.contains(.trailers) { out.trailers = trailers(details.videos) }
        if modules.contains(.recommendations) {
            out.recommendations = results(details.recommendations?.results, type: mediaType)
            out.similar = results(details.similar?.results, type: mediaType)
        }
        if modules.contains(.collections), let collection {
            out.collection = MetaCollection(
                id: collection.id,
                name: collection.name ?? "Collection",
                posterPath: TMDBImage.poster(collection.posterPath),
                backdropPath: TMDBImage.backdrop(collection.backdropPath)
            )
            out.collectionItems = results(collection.parts, type: mediaType)
        }
        out.extra = extra(details, mediaType: mediaType, tmdbID: tmdbID, modules: modules)
        if modules.contains(.basicInfo) {
            out.localizedTitle = details.title.flatMap { $0.isEmpty ? nil : $0 }
                ?? details.name.flatMap { $0.isEmpty ? nil : $0 }
            out.overview = details.overview.flatMap { $0.isEmpty ? nil : $0 }
        }
        return out
    }

    static func cast(_ credits: TMDBCredits?) -> [MetaCastMember] {
        (credits?.cast ?? []).prefix(24).compactMap { member in
            guard let name = member.name, !name.isEmpty else { return nil }
            return MetaCastMember(
                id: member.id,
                name: name,
                character: member.character,
                profilePath: TMDBImage.profile(member.profilePath)
            )
        }
    }

    static func crew(_ credits: TMDBCredits?) -> [MetaCrewMember] {
        struct Credit: Hashable { let id: Int; let job: String }
        var seen = Set<Credit>()
        return (credits?.crew ?? []).compactMap { member in
            guard let name = member.name, let job = member.job, crewJobs.contains(job),
                  seen.insert(Credit(id: member.id, job: job)).inserted else { return nil }
            return MetaCrewMember(id: member.id, name: name, job: job)
        }
    }

    static func trailers(_ videos: TMDBDetailsResponse.VideoList?) -> [MetaTrailer] {
        (videos?.results ?? []).compactMap { video in
            guard let key = video.key, !key.isEmpty else { return nil }
            let site = video.site ?? "YouTube"
            guard site.lowercased() == "youtube" else { return nil }
            return MetaTrailer(
                id: video.id,
                key: key,
                name: video.name ?? "Trailer",
                site: site,
                type: video.type ?? "Trailer",
                isOfficial: video.official ?? false
            )
        }
    }

    static func results(_ rows: [TMDBResult]?, type: MediaType) -> [MediaItem] {
        (rows ?? []).map { $0.mediaItem(fallbackType: type) }
    }

    static func extra(
        _ details: TMDBDetailsResponse,
        mediaType: MediaType,
        tmdbID: Int, modules: Set<TmdbModule>
    ) -> MetaExtra {
        var out = MetaExtra()
        if modules.contains(.basicInfo) {
            out.voteAverage = details.voteAverage
            out.voteCount = details.voteCount
            out.genres = (details.genres ?? []).compactMap(\.name)
        }
        if modules.contains(.details) {
            out.status = details.status
            out.tagline = details.tagline
            out.originalTitle = details.originalTitle ?? details.originalName
            out.originalLanguage = details.originalLanguage
            out.homepage = details.homepage
            out.releaseDate = details.releaseDate ?? details.firstAirDate
            out.runtimeMinutes = details.runtime
                ?? details.episodeRunTime?.first(where: { $0 > 0 })
            out.budget = details.budget
            out.revenue = details.revenue
            out.seasonCount = details.numberOfSeasons
            out.episodeCount = details.numberOfEpisodes
            out.countries = (details.productionCountries ?? []).compactMap { $0.name ?? $0.iso3166 }
            out.languages = (details.spokenLanguages ?? []).compactMap { $0.englishName ?? $0.name }
            out.certification = certification(details, mediaType: mediaType)
            out.imdbID = details.externalIDs?.imdbID
            out.tmdbID = tmdbID
            out.facebookID = details.externalIDs?.facebookID
            out.instagramID = details.externalIDs?.instagramID
            out.twitterID = details.externalIDs?.twitterID
        }
        if modules.contains(.productions) {
            out.companies = (details.productionCompanies ?? []).compactMap { company in
                guard let name = company.name else { return nil }
                return MetaCompany(
                    id: company.id,
                    name: name,
                    logoPath: TMDBImage.logo(company.logoPath),
                    country: company.originCountry
                )
            }
        }
        if modules.contains(.networks) {
            out.networks = (details.networks ?? []).compactMap { network in
                guard let name = network.name else { return nil }
                return MetaCompany(
                    id: network.id,
                    name: name,
                    logoPath: TMDBImage.logo(network.logoPath),
                    country: network.originCountry
                )
            }
        }
        return out
    }

    private static func certification(
        _ details: TMDBDetailsResponse,
        mediaType: MediaType
    ) -> String? {
        if mediaType == .series || mediaType == .tv {
            let entry = details.contentRatings?.results?.first { $0.iso3166 == "US" }
            return entry?.rating
        }
        let countries = details.releaseDates?.results ?? []
        let preferred = countries.first { $0.iso3166 == "US" }
            ?? countries.first { $0.iso3166 == "GB" }
            ?? countries.first
        return preferred?.releaseDates?.lazy
            .compactMap { $0.certification }
            .first { !$0.isEmpty }
    }
}
