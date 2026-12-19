import Testing
@testable import Fastio

struct BrowseWindowVisibilityTests {
    @Test func visibleWindowsDoNotNeedKeyboardFocus() {
        let otherDisplay = BrowseWindowState(ordered: true, miniaturized: false, exposed: true)
        #expect(otherDisplay.needsArtwork(offscreen: false))
        #expect(otherDisplay.needsArtwork(offscreen: true))
    }

    @Test func occlusionAndExplicitOrderOutAreDistinct() {
        let covered = BrowseWindowState(ordered: true, miniaturized: false, exposed: false)
        #expect(!covered.needsArtwork(offscreen: false))
        #expect(covered.needsArtwork(offscreen: true))
        for exposed in [false, true] {
            let hidden = BrowseWindowState(ordered: false, miniaturized: false, exposed: exposed)
            let minimized = BrowseWindowState(ordered: true, miniaturized: true, exposed: exposed)
            for offscreen in [false, true] {
                #expect(!hidden.needsArtwork(offscreen: offscreen))
                #expect(!minimized.needsArtwork(offscreen: offscreen))
            }
        }
    }
}
