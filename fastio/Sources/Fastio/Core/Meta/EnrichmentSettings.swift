import Foundation
import Combine

// MARK: - Enrichment configuration
//
// TMDB/MDBList credentials are app-wide (like upstream's integrations object),
// stored separately from the profile document so the key is never duplicated
// into per-profile exports. Keys are only ever sent to the provider's own host.

public enum TmdbModule: String, CaseIterable, Codable, Hashable, Sendable {
    case trailers, artwork, basicInfo, details, credits, productions, networks, episodes, seasonPosters, recommendations, collections

    var title: String {
        switch self {
        case .trailers: "Trailers"
        case .artwork: "Title artwork and logos"
        case .basicInfo: "Localized titles and summaries"
        case .details: "Technical details and age ratings"
        case .credits: "Cast and crew"
        case .productions: "Production companies"
        case .networks: "TV networks"
        case .episodes: "Episode details and stills"
        case .seasonPosters: "Season posters"
        case .recommendations: "More like this"
        case .collections: "Movie collections"
        }
    }
}

public struct EnrichmentSettings: Codable, Hashable, Sendable {
    public var tmdbAPIKey: String
    public var tmdbEnabled: Bool
    public var tmdbModules: Set<TmdbModule>
    public var tmdbLanguage: String
    public var mdblistAPIKey: String
    public var mdblistEnabled: Bool
    /// Display order for rating badges, e.g. ["imdb", "tmdb", "trakt", "mdblist"].
    public var ratingSources: [String]

    public init(
        tmdbAPIKey: String = "",
        tmdbEnabled: Bool = true,
        tmdbLanguage: String = "en-US",
        tmdbModules: Set<TmdbModule> = Set(TmdbModule.allCases),
        mdblistAPIKey: String = "",
        mdblistEnabled: Bool = false,
        ratingSources: [String] = ["imdb", "tmdb", "trakt", "mdblist"]
    ) {
        self.tmdbAPIKey = tmdbAPIKey
        self.tmdbEnabled = tmdbEnabled
        self.tmdbModules = tmdbModules
        self.tmdbLanguage = tmdbLanguage
        self.mdblistAPIKey = mdblistAPIKey
        self.mdblistEnabled = mdblistEnabled
        self.ratingSources = ratingSources
    }

    enum CodingKeys: String, CodingKey {
        case tmdbAPIKey, tmdbEnabled, tmdbLanguage, tmdbModules
        case mdblistAPIKey, mdblistEnabled, ratingSources
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tmdbAPIKey = (try? c.decodeIfPresent(String.self, forKey: .tmdbAPIKey)) ?? ""
        let names = try c.decodeIfPresent([String].self, forKey: .tmdbModules)
        tmdbModules = names.map { Set($0.compactMap(TmdbModule.init(rawValue:))) } ?? Set(TmdbModule.allCases)
        tmdbEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .tmdbEnabled)) ?? true
        tmdbLanguage = (try? c.decodeIfPresent(String.self, forKey: .tmdbLanguage)) ?? "en-US"
        mdblistAPIKey = (try? c.decodeIfPresent(String.self, forKey: .mdblistAPIKey)) ?? ""
        mdblistEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .mdblistEnabled)) ?? false
        ratingSources = (try? c.decodeIfPresent([String].self, forKey: .ratingSources))
            ?? ["imdb", "tmdb", "trakt", "mdblist"]
    }

    public var trimmedTMDBKey: String {
        tmdbAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isTMDBConfigured: Bool {
        tmdbEnabled && !trimmedTMDBKey.isEmpty
    }

    /// TMDB keys are either a 32-char v3 key or a v4 JWT (starts with "eyJ").
    /// MDBList keys are opaque; only a length floor is enforced.
    public static func looksLikeTMDBKey(_ value: String) -> Bool {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.hasPrefix("eyJ") { return key.count > 40 }
        return key.count == 32 && key.allSatisfy { $0.isHexDigit }
    }
}

public final class EnrichmentStore: ObservableObject {
    public static let shared = EnrichmentStore()

    @Published public private(set) var settings = EnrichmentSettings()

    public static var fileURL: URL {
        StoreLocation.directory.appendingPathComponent("enrichment.json")
    }

    private init() {
        settings = Self.loadSettings(from: EnrichmentStore.fileURL)
    }

    static func loadSettings(from file: URL) -> EnrichmentSettings {
        guard let data = try? Data(contentsOf: file) else { return EnrichmentSettings() }
        guard let stored = try? JSONDecoder().decode(EnrichmentSettings.self, from: data) else {
            UnreadableFile.preserve(file)
            return EnrichmentSettings()
        }
        return stored
    }

    public func update(_ mutate: (inout EnrichmentSettings) -> Void) {
        var next = settings
        mutate(&next)
        guard next != settings else { return }
        settings = next
        save()
    }

    public func setTMDBKey(_ key: String) {
        update { $0.tmdbAPIKey = key.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    public func setMDBListKey(_ key: String) {
        update { $0.mdblistAPIKey = key.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: StoreLocation.directory,
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(settings)
            try data.write(to: EnrichmentStore.fileURL, options: .atomic)
        } catch {
            print("[fastio] enrichment settings save failed: \(error.localizedDescription)")
        }
    }
}
