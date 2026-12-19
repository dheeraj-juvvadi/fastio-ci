import Foundation
import CryptoKit

/// Per-season fingerprints and results from on-device detection. One small
/// JSON file per series+season; fingerprints are kept in their compact binary
/// form (~19 KB per 10 min of audio). Nothing here is ever uploaded.
actor LocalSkipStore {
    static let shared = LocalSkipStore(directory: StoreLocation.directory
        .appendingPathComponent("local-skip", isDirectory: true))
    static let maxEpisodes = 40

    struct Episode: Codable, Equatable, Sendable {
        var duration: Double
        var head: Data?
        var tail: Data?
        var intro: [Double]?
        var creditsStart: Double?
        var updated: Date

        var headFingerprint: AudioFingerprint? { head.flatMap(AudioFingerprint.init(encoded:)) }
        var tailFingerprint: AudioFingerprint? { tail.flatMap(AudioFingerprint.init(encoded:)) }
        /// Stored times belong to one cut of the episode; another release with a
        /// different length gets fresh results.
        func matches(duration other: Double) -> Bool { abs(duration - other) < 2 }
    }

    private let directory: URL
    private var seasons: [String: [String: Episode]] = [:]

    init(directory: URL) { self.directory = directory }

    static func key(series: String, season: Int) -> String {
        let raw = "\(series)|\(season)|v\(AudioFingerprint.version)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func file(_ key: String) -> URL { directory.appendingPathComponent("\(key).json") }

    func episodes(series: String, season: Int) -> [String: Episode] {
        let key = Self.key(series: series, season: season)
        if let cached = seasons[key] { return cached }
        let loaded = (try? Data(contentsOf: file(key)))
            .flatMap { try? JSONDecoder().decode([String: Episode].self, from: $0) } ?? [:]
        seasons[key] = loaded
        return loaded
    }

    /// Applies `change` to one episode (created if absent, reset if its
    /// duration no longer matches) and returns the whole season.
    @discardableResult
    func update(series: String, season: Int, episode: Int, duration: Double,
                _ change: @Sendable (inout Episode) -> Void) -> [String: Episode] {
        let key = Self.key(series: series, season: season)
        var all = episodes(series: series, season: season)
        var entry = all[String(episode)].flatMap { $0.matches(duration: duration) ? $0 : nil }
            ?? Episode(duration: duration, updated: Date())
        change(&entry)
        entry.updated = Date()
        all[String(episode)] = entry
        if all.count > Self.maxEpisodes {
            let keep = all.sorted { $0.value.updated > $1.value.updated }.prefix(Self.maxEpisodes)
            all = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        seasons[key] = all
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: file(key), options: .atomic)
        return all
    }

    func clear() {
        seasons = [:]
        try? FileManager.default.removeItem(at: directory)
    }
}
