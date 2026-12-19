import Foundation
import MusicKit

public struct MusicSignal: Codable, Equatable, Sendable {
    public var artist: String
    public var album: String?
    public var plays: Int
    public var lastPlayed: Date?
    public var albumRelease: Date?

    public init(artist: String, album: String? = nil, plays: Int, lastPlayed: Date? = nil, albumRelease: Date? = nil) {
        self.artist = artist
        self.album = album
        self.plays = max(0, plays)
        self.lastPlayed = lastPlayed
        self.albumRelease = albumRelease
    }
}

public protocol MusicSignalSource: Sendable {
    func signals() async throws -> [MusicSignal]
}

public struct LibraryMusicSource: MusicSignalSource {
    private let enabled: Bool

    public init(enabled: Bool = false) { self.enabled = enabled }

    public func signals() async throws -> [MusicSignal] {
        guard enabled, MusicAuthorization.currentStatus == .authorized else { return [] }
        var request = MusicLibraryRequest<Song>()
        request.limit = 200
        request.sort(by: \.playCount, ascending: false)
        let response = try await request.response()
        return response.items.compactMap { song in
            let plays = song.playCount ?? 0
            guard plays > 0 || song.releaseDate != nil else { return nil }
            return MusicSignal(artist: song.artistName, album: song.albumTitle, plays: plays,
                               lastPlayed: song.lastPlayedDate, albumRelease: song.releaseDate)
        }
    }
}

struct MusicAffinity {
    let artists: [String: [MusicSignal]]

    init(_ signals: [MusicSignal]) { artists = Dictionary(grouping: signals) { TMDB.normalized($0.artist) } }

    func fit(_ title: Title, now: Date) -> (affinity: Double, timing: Double) {
        var affinity = 0.0
        var timing = 0.0
        for composer in title.credits where composer.role == .composer {
            let songs = artists[TMDB.normalized(composer.name)] ?? []
            let plays = songs.reduce(0.0) { total, song in
                guard song.lastPlayed.map({ $0 <= now }) ?? true else { return total }
                return total + Double(song.plays) * exp2(-max(0, song.lastPlayed.map { days(now, since: $0) } ?? 180) / 365)
            }
            affinity = max(affinity, bounded(log1p(plays) / 14, 0.32))
            let name = TMDB.normalized(title.name)
            if !name.isEmpty, songs.contains(where: { song in
                guard let date = song.albumRelease, (0...35).contains(days(now, since: date)), let album = song.album else { return false }
                let clean = TMDB.normalized(album)
                return clean == name || clean.hasPrefix(name + " original") || clean.hasPrefix(name + " soundtrack")
            }) { timing = max(timing, 0.19) }
        }
        return (affinity, timing)
    }
}

extension RecsStore {
    public func refreshMusic(profile: String, source: any MusicSignalSource) async throws {
        let signals = try await source.signals()
        try save(music: signals, profile: profile)
    }
}
