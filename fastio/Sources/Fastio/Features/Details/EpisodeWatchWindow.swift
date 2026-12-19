import Foundation

// MARK: - Episode ordering
//
// Shared by the series detail actions so "mark previous watched" follows the
// same display order as the season episode list.

enum EpisodeWatchWindow {
    static func earlierSeasons(_ videos: [Video], before season: Int, now: Date = Date()) -> [Video] {
        DetailEpisodeState.released(videos, now: now).filter {
            guard let number = $0.season else { return false }
            return number > 0 && number < season
        }
    }

    static func manualVideo(seriesID: String, groups: [SeasonGroup], season: String, episode: String) -> Video? {
        func number(_ raw: String) -> Int? {
            let digits = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(digits)
        }
        guard !seriesID.isEmpty, let season = number(season), let episode = number(episode), episode > 0 else { return nil }
        if let listed = groups.first(where: { $0.season == season })?.episodes.first(where: { $0.episode == episode }) {
            return listed
        }
        return Video(id: "\(seriesID):\(season):\(episode)", title: "Episode \(episode)", season: season, episode: episode)
    }

    static func matches(_ video: Video, query: String) -> Bool {
        var fields = [video.title ?? "", video.released ?? ""]
        if let number = video.episode {
            fields.append("Episode \(number)")
            if let season = video.season { fields.append(String(format: "S%02dE%02d", season, number)) }
        }
        if let date = homeReleaseDate(video.released) {
            fields.append(date.formatted(date: .long, time: .omitted))
        }
        return fields.contains { $0.localizedStandardContains(query) }
    }

    /// Episodes listed before `video` in the currently displayed season order.
    static func previous(in episodes: [Video], before video: Video) -> [Video] {
        guard let index = episodes.firstIndex(where: { $0.id == video.id }) else { return [] }
        return Array(episodes[..<index])
    }
}
