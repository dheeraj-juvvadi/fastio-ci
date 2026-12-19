import Foundation
import Testing
@testable import Fastio

struct LiveTVClockRedrawTests {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    private func changes(_ old: Double, _ new: Double, playing: Bool = false) -> Bool {
        let programme = IPTVProgramme(title: "Now", start: epoch + 60, stop: epoch + 1260)
        let cell = LiveTVGuideCell(programme: programme, x: 6, width: 120)
        return cell.changesAppearance(from: epoch + old, to: epoch + new, playing: playing,
                                      window: LiveTVGuideWindow(start: epoch), timeline: 1080)
    }

    @Test func timeOnlyRefreshLeavesStaticCellsAlone() {
        #expect(!changes(0, 30))
        #expect(!changes(180, 240))
        #expect(!changes(1260, 1380, playing: true))
        #expect(!changes(180, 181, playing: true))
        #expect(changes(180, 240, playing: true))
    }

    @Test func programmeBoundariesIncludeSkippedAndReversedIntervals() {
        #expect(changes(59, 60))
        #expect(changes(1259, 1260))
        #expect(changes(35, 1500))
        #expect(changes(1300, 59))
        #expect(changes(60, 59, playing: true))
    }
}
