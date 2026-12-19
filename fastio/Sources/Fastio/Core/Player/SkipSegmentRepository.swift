import Foundation
import CryptoKit

actor SkipSegmentRepository {
    static let shared = SkipSegmentRepository()
    private struct Cached: Codable { let at: Date; let segments: [SkipSegment] }
    private var values: [String: Cached] = [:]
    private let file = StoreLocation.directory.appendingPathComponent("skip-cache.json")
    private var loaded = false

    func intervals(identity: PlaybackIdentity, settings: SkipSourceSettings,
                   enrichment: EnrichmentSettings, simklClientID: String) async -> [SkipSegment] {
        if !loaded {
            loaded = true
            values = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Cached].self, from: $0) } ?? [:]
        }
        let config = (try? JSONEncoder().encode(settings)) ?? Data()
        let key = SHA256.hash(data: config + Data(identity.key.utf8)).map { String(format: "%02x", $0) }.joined()
        if let hit = values[key], Date().timeIntervalSince(hit.at) < 24 * 3600 { return hit.segments }
        var segments: [SkipSegment] = []
        var succeeded = false
        var imdb = IDParser.imdb(from: identity.itemID)
        if imdb == nil, let tmdb = IDParser.tmdb(from: identity.itemID), enrichment.isTMDBConfigured {
            let result = try? await TmdbClient(settings: enrichment).enrichment(imdbID: nil, tmdbID: tmdb, mediaType: identity.mediaType)
            imdb = result?.extra.imdbID
        }
        if !settings.introDBAddress.isEmpty, let imdb {
            do {
                let base = try SourceHTTP.address(settings.introDBAddress)
                var query = ["imdb_id": imdb]
                if let season = identity.season, let episode = identity.episode {
                    query["season"] = String(season); query["episode"] = String(episode)
                } else { query["is_movie"] = "true" }
                let url = try SourceHTTP.endpoint(base.absoluteString, path: "/segments", query: query)
                let object = try await SourceHTTP.json(HTTP.request(url: url))
                segments = SkipSegment.introDB(object, movie: identity.season == nil)
                succeeded = true
            } catch { /* Chapter markers remain available when a provider fails. */ }
        }
        if settings.animeSkipEnabled, !settings.animeSkipClientID.isEmpty, identity.episode != nil {
            if let result = try? await AnimeSkipClient.intervals(identity: identity,
                clientID: settings.animeSkipClientID, simklClientID: simklClientID) {
                let supplied = Set(segments.map(\.kind))
                segments += result.filter { !supplied.contains($0.kind) }
                succeeded = true
            }
        }
        guard !Task.isCancelled else { return [] }
        if succeeded {
            values[key] = Cached(at: Date(), segments: segments)
            values = values.filter { Date().timeIntervalSince($0.value.at) < 24 * 3600 }
            if values.count > 500 {
                values = Dictionary(uniqueKeysWithValues: values.sorted { $0.value.at > $1.value.at }.prefix(500).map { ($0.key, $0.value) })
            }
            try? JSONEncoder().encode(values).write(to: file, options: .atomic)
        }
        return segments.sorted { $0.start < $1.start }
    }

    func clear() {
        values = [:]
        try? FileManager.default.removeItem(at: file)
    }
}
