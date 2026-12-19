import FastioRecs
import Foundation

/// Only fields used for eligibility or by MusicAffinity are on this list.
/// In particular, Location, Music Folder, Name, URLs and persistent IDs are opaque.
struct MusicExportTrack {
    enum Field: String {
        case id = "Track ID"
        case composer = "Composer"
        case artist = "Artist"
        case albumArtist = "Album Artist"
        case album = "Album"
        case plays = "Play Count"
        case played = "Play Date UTC"
        case released = "Release Date"
        case type = "Track Type"
        case podcast = "Podcast"
        case movie = "Movie"
        case tv = "TV Show"
        case video = "Has Video"
        case musicVideo = "Music Video"
        case audiobook = "Audiobook"
        case voiceMemo = "Voice Memo"
        case disabled = "Disabled"
    }

    private let id: UInt32
    private var composer: String?
    private var artist: String?
    private var albumArtist: String?
    private var album: String?
    private var plays = 0
    private var played: Date?
    private var released: Date?
    private var excluded = false

    init(id: UInt32) { self.id = id }

    var signal: MusicSignal? {
        // The engine matches this one name to a film's composer. Never multiply
        // a song's play count by creating one signal per credited performer.
        guard !excluded, let credit = composer ?? artist ?? albumArtist,
              plays > 0 || (album != nil && released != nil) else { return nil }
        return MusicSignal(artist: credit, album: album, plays: plays, lastPlayed: played, albumRelease: released)
    }

    mutating func set(_ field: Field, tag: String, text: String) throws {
        switch field {
        case .id:
            guard tag == "integer", text == String(id) else { throw MusicExportIssue.invalid }
        case .plays:
            guard tag == "integer", let count = Int32(text), count >= 0, String(count) == text
            else { throw MusicExportIssue.invalid }
            plays = Int(count)
        case .played, .released:
            // Play Date (without UTC) and Year are not precise UTC timestamps.
            let style = Date.ISO8601FormatStyle()
            guard tag == "date", text.utf8.count == 20,
                  let date = try? style.parse(text), style.format(date) == text else { throw MusicExportIssue.invalid }
            if field == .played { played = date } else { released = date }
        case .composer: composer = try Self.label(tag, text)
        case .artist: artist = try Self.label(tag, text)
        case .albumArtist: albumArtist = try Self.label(tag, text)
        case .album: album = try Self.label(tag, text)
        case .type:
            guard tag == "string" else { throw MusicExportIssue.invalid }
            if text == "URL" { excluded = true }
        case .podcast, .movie, .tv, .video, .musicVideo, .audiobook, .voiceMemo, .disabled:
            guard tag == "true" || tag == "false" else { throw MusicExportIssue.invalid }
            if tag == "true" { excluded = true }
        }
    }

    private static func label(_ tag: String, _ text: String) throws -> String? {
        guard tag == "string" else { throw MusicExportIssue.invalid }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        // A path or link placed in a metadata field must not reach recs.sqlite.
        // Slashes inside names such as AC/DC are legitimate.
        let lower = value.lowercased()
        guard value.rangeOfCharacter(from: .controlCharacters) == nil,
              !value.contains("\\"), !value.contains("://"),
              !lower.contains("%2f"), !lower.contains("%5c") else { throw MusicExportIssue.invalid }
        for token in lower.split(whereSeparator: \.isWhitespace) {
            if token.hasPrefix("file:") || token.hasPrefix("~/") || token.hasPrefix("./") ||
                token.hasPrefix("../") || (token.hasPrefix("/") && token != "/") {
                throw MusicExportIssue.invalid
            }
        }
        return value
    }
}
