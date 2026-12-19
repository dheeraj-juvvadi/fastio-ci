import Foundation

/// How many shows have remembered audio/subtitle choices, for one profile.
/// The profile travels with the count so a result that arrives after a
/// profile switch is never shown, or acted on, for the new profile.
struct RememberedTrackShows: Equatable, Sendable {
    let profile: UUID
    let count: Int

    /// "1 show" / "12 shows"; nil when nothing is remembered.
    var fact: String? {
        count > 0 ? "\(count) \(count == 1 ? "show" : "shows")" : nil
    }
}

/// Settings' only doorway to `TrackChoiceMemory`: one read when the Languages
/// chapter appears (and on profile switch), and the Forget action. Nothing runs
/// while Settings is hidden, and only the active profile's file is touched.
enum RememberedTracksControl {
    static func count(for profile: UUID?, memory: TrackChoiceMemory = .shared) async -> RememberedTrackShows? {
        guard let profile else { return nil }
        return RememberedTrackShows(profile: profile, count: await memory.count(profileID: profile))
    }

    /// Forgets `shows.profile`'s remembered choices only while it is still the
    /// active profile. Returns the empty count to display, or nil if refused.
    @discardableResult
    static func forget(_ shows: RememberedTrackShows, activeProfile: UUID?,
                       memory: TrackChoiceMemory = .shared) async -> RememberedTrackShows? {
        guard let activeProfile, activeProfile == shows.profile else { return nil }
        await memory.forgetAll(profileID: activeProfile)
        return RememberedTrackShows(profile: activeProfile, count: 0)
    }

    /// The value to show for the active profile, never another profile's.
    static func visible(_ shows: RememberedTrackShows?, activeProfile: UUID?) -> RememberedTrackShows? {
        guard let shows, shows.profile == activeProfile else { return nil }
        return shows
    }
}
