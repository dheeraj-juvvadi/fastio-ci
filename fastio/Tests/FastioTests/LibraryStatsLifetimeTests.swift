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

    private typealias Sample = BrowseHorizontalScrollMemory.Sample

    private func sample(_ x: CGFloat, viewport: CGFloat = 500) throws -> Sample {
        try #require(Sample(x: x, leading: 12, trailing: 8, width: 800, viewport: viewport))
    }

    @Test func compactRowKeepsInterruptedPositionWhileItFitsAndClampsBounce() throws {
        let row = BrowseHorizontalScrollMemory()
        let start = try sample(-42)
        let middle = try sample(180.5)
        let end = try sample(500)
        let clipped = try sample(500, viewport: 770)
        let fits = try sample(0, viewport: 840)
        #expect(start.offset == 0)
        #expect(clipped.offset == 50)
        #expect(end.offset == 320)
        #expect(Sample(x: .nan, leading: 0, trailing: 0, width: 800, viewport: 500) == nil)
        #expect(Sample(x: 10, leading: 0, trailing: 0, width: 800, viewport: 0) == nil)

        #expect(row.record(middle, previous: start, userInitiated: true) == nil)
        #expect(row.record(clipped, previous: middle, userInitiated: false) == nil)
        #expect(row.record(fits, previous: clipped, userInitiated: false) == nil)
        #expect(row.record(start, previous: fits, userInitiated: false) == 192.5)
        #expect(row.beginRestore() == 192.5)
        #expect(row.record(start, previous: nil, userInitiated: false) == nil)
        #expect(row.beginRestore() == 192.5)
        #expect(row.record(start, previous: middle, userInitiated: true) == nil)
        #expect(row.beginRestore() == nil)

        _ = row.record(middle, previous: start, userInitiated: true)
        #expect(row.beginRestore() == 192.5)
        _ = row.record(clipped, previous: nil, userInitiated: false)
        _ = row.record(try sample(-12, viewport: 770), previous: clipped, userInitiated: false)
        #expect(row.beginRestore() == nil)
    }

    @Test func tabControlsShelvesAndContinueWatchingAreIndependentAndSourceScoped() throws {
        var rows = LibraryHorizontalOffsets()
        let controls = rows[.filters(.saved)]
        let movies = rows[.shelf("movie")]
        let series = rows[.shelf("series")]
        let watching = rows[.continueWatching]
        _ = controls.record(try sample(44), previous: nil, userInitiated: true)
        _ = movies.record(try sample(65), previous: nil, userInitiated: true)
        _ = series.record(try sample(87), previous: nil, userInitiated: true)
        watching.recordPage(9)
        #expect(rows[.filters(.collections)].beginRestore() == nil)
        #expect(rows[.filters(.saved)].beginRestore() == 56)
        #expect(rows[.shelf("series")].beginRestore() == 99)
        #expect(rows[.shelf("movie")].beginRestore() == 77)
        #expect(rows[.continueWatching].restorePage(count: 7) == 6)

        rows.retainShelves([LibrarySection(type: "series", displayTitle: "Shows", items: [])])
        #expect(rows[.shelf("series")] === series)
        #expect(rows[.shelf("movie")].beginRestore() == nil)
        #expect(rows[.filters(.saved)] === controls)
        #expect(rows[.continueWatching].restorePage(count: 14) == 6)
        #expect(rows[.continueWatching].restorePage(count: 0) == 0)

        // A late callback from the old profile cannot populate the new rows.
        rows = LibraryHorizontalOffsets()
        _ = series.record(try sample(300), previous: nil, userInitiated: true)
        watching.recordPage(2)
        #expect(rows[.shelf("series")].beginRestore() == nil)
        #expect(rows[.filters(.saved)].beginRestore() == nil)
        #expect(rows[.continueWatching].restorePage(count: 14) == 0)
    }
}
