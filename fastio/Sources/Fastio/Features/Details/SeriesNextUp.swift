import Foundation

// MARK: - Next-up episode
//
// The series page highlights the episode the user should continue with.
// A partially watched episode wins; otherwise the first unwatched episode is
// next, but only once at least one episode in the season is watched.

enum SeriesNextUp {
    static func episode(
        in episodes: [Video],
        watchedIDs: Set<String>,
        progressByID: [String: Double]
    ) -> Video? {
        if let active = episodes.first(where: { video in
            let progress = progressByID[video.id] ?? 0
            return progress > 0.01 && progress < 0.95 && !watchedIDs.contains(video.id)
        }) {
            return active
        }
        guard episodes.contains(where: { watchedIDs.contains($0.id) }) else { return nil }
        return episodes.first { !watchedIDs.contains($0.id) }
    }
}
