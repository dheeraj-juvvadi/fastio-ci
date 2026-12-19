import Foundation
import Testing
@testable import Fastio

/// No NSWindow, app, account or profile store is constructed by these tests.
struct TheaterPresentationTests {
    private let session = UUID()
    private let profile = UUID()

    private func make(fullScreen: Bool = false) throws -> TheaterPresentation {
        try #require(TheaterPresentation(sessionID: session, profileID: profile,
                                         activeProfileID: profile, enabled: true,
                                         initiallyFullScreen: fullScreen))
    }

    @Test func requiresExplicitOptInAndMatchingProfile() {
        let disabled = TheaterPresentation(sessionID: session, profileID: profile,
                                           activeProfileID: profile, enabled: false, initiallyFullScreen: false)
        let unknown = TheaterPresentation(sessionID: session, profileID: nil,
                                          activeProfileID: nil, enabled: true, initiallyFullScreen: false)
        let changed = TheaterPresentation(sessionID: session, profileID: profile,
                                          activeProfileID: UUID(), enabled: true, initiallyFullScreen: false)
        #expect(disabled == nil)
        #expect(unknown == nil)
        #expect(changed == nil)
    }

    @Test func noEntryDuringLoadingOrPausedStartupAndOnlyOneEntryAfterProgress() throws {
        var mode = try make()
        var clock = PlaybackStartupProgress()
        var entries: [Double] = []
        for (position, playing) in [(122.0, false), (122.0, true), (122.0, false),
                                    (303.0, true), (303.0, true), (303.04, true), (303.08, true)] {
            if clock.observe(position: position, playing: playing),
               mode.requestEntry(sessionID: session, canEnter: true) {
                entries.append(position)
            }
        }
        #expect(entries == [303.04])
        mode.willEnter()
        let pendingExit = mode.didEnter()
        let secondEntry = mode.requestEntry(sessionID: session, canEnter: true)
        let restore = mode.finish(isFullScreen: true)
        let repeated = mode.finish(isFullScreen: true)
        #expect(!pendingExit)
        #expect(!secondEntry)
        #expect(restore)
        #expect(!repeated)
        #expect(mode.isFinished)
    }

    @Test func preexistingFullScreenAndBackgroundWindowsAreLeftAlone() throws {
        var existing = try make(fullScreen: true)
        let request = existing.requestEntry(sessionID: session, canEnter: true)
        let exit = existing.finish(isFullScreen: true)
        #expect(!request)
        #expect(!exit)

        var background = try make()
        let skipped = background.requestEntry(sessionID: session, canEnter: false)
        let later = background.requestEntry(sessionID: session, canEnter: true)
        #expect(!skipped)
        #expect(!later)
        #expect(background.isFinished)
    }

    @Test func replacementIgnoresStaleProgressAndStopBeforePlaybackIsFinal() throws {
        var mode = try make()
        let stale = mode.requestEntry(sessionID: UUID(), canEnter: true)
        #expect(!stale)
        #expect(!mode.isFinished)
        let stopped = mode.finish(isFullScreen: false)
        let lateProgress = mode.requestEntry(sessionID: session, canEnter: true)
        #expect(!stopped)
        #expect(!lateProgress)
    }

    @Test func manualEntryBeforeFirstFrameDoesNotBecomeOurs() throws {
        var mode = try make()
        mode.willEnter()
        let delayed = mode.didEnter()
        let request = mode.requestEntry(sessionID: session, canEnter: true)
        let restore = mode.finish(isFullScreen: true)
        #expect(!delayed)
        #expect(!request)
        #expect(!restore)
    }

    @Test func manualExitAndReentryCancelRestoration() throws {
        var mode = try make()
        _ = mode.requestEntry(sessionID: session, canEnter: true)
        mode.willEnter()
        _ = mode.didEnter()
        mode.relinquish()
        mode.willEnter()
        _ = mode.didEnter()
        let restore = mode.finish(isFullScreen: true)
        #expect(!restore)
        #expect(mode.isFinished)
    }

    @Test(arguments: [true, false])
    func interruptedEntryRestoresOnlyAfterConfirmation(stopBeforeWillEnter: Bool) throws {
        var mode = try make()
        _ = mode.requestEntry(sessionID: session, canEnter: true)
        if !stopBeforeWillEnter { mode.willEnter() }
        let prematureExit = mode.finish(isFullScreen: true)
        #expect(!prematureExit)
        #expect(mode.awaitingEntry)
        if stopBeforeWillEnter { mode.willEnter() }
        let needsRestore = mode.didEnter()
        #expect(needsRestore)
        let restore = mode.finish(isFullScreen: true)
        let repeated = mode.finish(isFullScreen: true)
        #expect(restore)
        #expect(!repeated)
    }

    @Test func replacementCannotClaimAnOlderSessionsPendingTransition() throws {
        var original = try make()
        _ = original.requestEntry(sessionID: session, canEnter: true)
        original.willEnter()
        _ = original.finish(isFullScreen: false)

        let nextID = UUID()
        var replacement = try #require(TheaterPresentation(
            sessionID: nextID, profileID: profile, activeProfileID: profile,
            enabled: true, initiallyFullScreen: false
        ))
        let oldNeedsExit = original.didEnter()
        let newNeedsExit = replacement.didEnter()
        let oldExit = original.finish(isFullScreen: true)
        let newExit = replacement.finish(isFullScreen: true)
        #expect(oldNeedsExit)
        #expect(!newNeedsExit)
        #expect(oldExit)
        #expect(!newExit)
    }

    @Test func manualInputBetweenConfirmationAndDeferredExitWins() throws {
        var mode = try make()
        _ = mode.requestEntry(sessionID: session, canEnter: true)
        mode.willEnter()
        _ = mode.finish(isFullScreen: false)
        _ = mode.didEnter()
        mode.relinquish()
        let restore = mode.finish(isFullScreen: true)
        #expect(!restore)
    }

    @Test func failedOrUnconfirmedEntryCannotToggleTheWindowOnStop() throws {
        var failed = try make()
        _ = failed.requestEntry(sessionID: session, canEnter: true)
        failed.relinquish()
        let lateConfirmation = failed.didEnter()
        let lateExit = failed.finish(isFullScreen: true)
        #expect(!lateConfirmation)
        #expect(!lateExit)

        var changed = try make()
        _ = changed.requestEntry(sessionID: session, canEnter: true)
        changed.willEnter()
        _ = changed.didEnter()
        let alreadyWindowed = changed.finish(isFullScreen: false)
        #expect(!alreadyWindowed)
    }
}
