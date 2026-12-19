import Foundation

/// Tracks only the transition Fastio requested. A viewer who exits and then
/// re-enters full screen has chosen a new state, even if it looks identical.
struct TheaterPresentation {
    private enum Phase {
        case waiting, requested, entering, owned, finished
    }

    private let sessionID: UUID
    private var phase: Phase
    private var ending = false

    init?(sessionID: UUID, profileID: UUID?, activeProfileID: UUID?,
          enabled: Bool, initiallyFullScreen: Bool) {
        guard enabled, let profileID, profileID == activeProfileID else { return nil }
        self.sessionID = sessionID
        phase = initiallyFullScreen ? .finished : .waiting
    }

    var isFinished: Bool { phase == .finished }
    var awaitingEntry: Bool { phase == .requested || phase == .entering }

    /// Called once on confirmed clock advancement. Never queue a surprise
    /// transition for when a background window later becomes key.
    mutating func requestEntry(sessionID: UUID, canEnter: Bool) -> Bool {
        guard sessionID == self.sessionID, phase == .waiting else { return false }
        phase = canEnter ? .requested : .finished
        return canEnter
    }

    mutating func willEnter() {
        phase = phase == .requested ? .entering : .finished
    }

    /// A stop during the native transition must wait until AppKit is ready
    /// to exit. Recheck the state on the next turn of the main run loop.
    mutating func didEnter() -> Bool {
        guard phase == .entering else {
            relinquish()
            return false
        }
        phase = .owned
        return ending
    }

    mutating func relinquish() {
        phase = .finished
    }

    /// Returns true exactly once, and only for a confirmed, unchanged entry.
    mutating func finish(isFullScreen: Bool) -> Bool {
        ending = true
        guard !awaitingEntry else { return false }
        let shouldExit = phase == .owned && isFullScreen
        relinquish()
        return shouldExit
    }
}
