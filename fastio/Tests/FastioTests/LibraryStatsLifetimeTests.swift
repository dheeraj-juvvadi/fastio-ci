import SwiftUI
import Testing
@testable import Fastio

/// Exercise the root used by both screens without loading user stores,
/// creating a window or fetching any artwork.
@MainActor
struct LibraryStatsLifetimeTests {
    private final class Payload {}

    private struct ScrollContent: View {
        let payload: Payload
        var body: some View { Color.clear }
    }

    @Test func hiddenRootSkipsProjectionAndReleasesScrollContent() {
        var projections = 0
        weak var retained: Payload?
        func project(_ payload: Payload) -> ScrollContent {
            projections += 1
            return ScrollContent(payload: payload)
        }
        func root(mounted: Bool) -> BrowseScrollHost<ScrollContent> {
            let payload = Payload()
            retained = payload
            return BrowseScrollHost(mounted: mounted) { project(payload) }
        }

        var host = root(mounted: true)
        withExtendedLifetime(host) {
            #expect(projections == 1)
            #expect(retained != nil)
        }
        weak var previous = retained
        host = root(mounted: false)
        withExtendedLifetime(host) {
            #expect(previous == nil)
            #expect(retained == nil)
            #expect(projections == 1)
        }
        host = root(mounted: true)
        withExtendedLifetime(host) {
            #expect(projections == 2)
            #expect(retained != nil)
        }
    }

    @Test func interruptedGridAndRecapOffsetsSurviveSeparatelyUntilGridReset() {
        let grid = BrowseScrollMemory()
        let recap = BrowseScrollMemory()
        grid.record(300, userInitiated: true)
        recap.record(144.25, userInitiated: true)
        grid.record(721.5, userInitiated: true)
        #expect(grid.beginRestore() == 721.5)
        #expect(recap.beginRestore() == 144.25)
        // A newly mounted scroll view can briefly report its initial origin.
        grid.record(0, userInitiated: false)
        recap.record(0, userInitiated: false)
        #expect(grid.offset == 721.5)
        #expect(recap.offset == 144.25)

        // A filter or profile change resets the grid even while it is absent.
        grid.reset()
        #expect(grid.beginRestore() == nil)
        #expect(recap.beginRestore() == 144.25)
        recap.record(0, userInitiated: true)
        #expect(recap.beginRestore() == nil)
    }
}
