import Foundation

/// Shared episode context-menu composition for the card and list layouts.
struct EpisodeMenuEntry: Identifiable, Equatable {
    enum Action: Hashable {
        case toggleWatched
        case markPreviousWatched
        case playManually
        case play
    }

    let action: Action
    let title: String

    var id: Action { action }
}

struct PreviousEpisodeAction {
    let areWatched: Bool
    let perform: () -> Void
}

enum EpisodeMenu {
    static func entries(isWatched: Bool, previousAreWatched: Bool?) -> [EpisodeMenuEntry] {
        var entries = [
            EpisodeMenuEntry(action: .play, title: "Play"),
            EpisodeMenuEntry(action: .playManually, title: "Choose source…"),
            EpisodeMenuEntry(action: .toggleWatched,
                             title: isWatched ? "Mark unwatched" : "Mark watched")
        ]
        if let previousAreWatched {
            entries.append(EpisodeMenuEntry(action: .markPreviousWatched,
                                            title: previousAreWatched ? "Mark previous episodes unwatched" : "Mark previous episodes watched"))
        }
        return entries
    }
}
