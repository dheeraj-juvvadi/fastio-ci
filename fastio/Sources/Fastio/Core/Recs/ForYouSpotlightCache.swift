import FastioRecs
import Foundation

/// Read only the public fields of an existing TMDB enrichment response.
/// A miss never invokes the client's transport or an ID lookup.
struct ForYouSpotlightCache: Sendable {
    struct Details: Decodable {
        struct Season: Decodable {
            let season_number: Int
            let episode_count: Int?
        }

        let id: Int
        let images: TMDBDetailsResponse.Images?
        let poster_path: String?
        let backdrop_path: String?
        let seasons: [Season]?

        func seasonCount(_ number: Int) -> Int? {
            guard number > 0, let seasons, seasons.count <= 256 else { return nil }
            let matches = seasons.filter { $0.season_number == number }
            guard matches.count == 1, let count = matches.first?.episode_count, count > 0 else { return nil }
            return count
        }
    }

    private let language: String
    private let queries: [TitleID.Kind: String]

    init(settings: EnrichmentSettings) {
        let client = TmdbClient(settings: settings)
        let language = client.configuration.language
        self.language = language
        guard settings.tmdbEnabled, settings.tmdbModules.contains(.artwork),
              language.utf8.count <= 64 else { queries = [:]; return }
        // Keep the exact query order and locale used by TmdbClient.get.
        func query(_ kind: String) -> String {
            var items = client.enrichmentQuery(kind: kind)
            if !language.isEmpty { items.append(URLQueryItem(name: "language", value: language)) }
            return items.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        }
        queries = [.movie: query("movie"), .tv: query("tv")]
    }

    func key(for id: TitleID) -> String? {
        queries[id.kind].map { "tmdb:v1:\(id.kind.rawValue)/\(id.tmdb)?\($0)" }
    }

    func logo(in details: Details?) -> String? {
        guard let logos = details?.images?.logos else { return nil }
        let locale = language.split(separator: "-").first.map(String.init)
        let candidates = logos.prefix(64)
        let logo = candidates.first { $0.language == locale } ?? candidates.first { $0.language == "en" } ?? candidates.first
        return TMDBImage.logo(logo?.filePath)
    }

    /// The worker owns this map. Use only the current profile's prior exact
    /// matches and skip absent, malformed or unusually large files.
    static func identities(in root: URL, profile: UUID) -> [String: Int] {
        let file = root.appendingPathComponent(profile.uuidString.lowercased()).appendingPathComponent("ids.json")
        let limit = 512 * 1_024
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, (1...limit).contains(size),
              let handle = try? FileHandle(forReadingFrom: file) else { return [:] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }
}
