import Testing
@testable import Fastio

struct ShellPaneVisibilityTests {
    @Test func keyboardChangesOnlyAffectTheSelectedPane() {
        for still in [false, true] {
            let hidden = ShellPaneVisibility(selected: false, keyboard: false, reduceMotion: still)
            #expect(hidden == ShellPaneVisibility(selected: false, keyboard: true, reduceMotion: still))
            #expect(!hidden.active && !hidden.selected)
            #expect(hidden.offset == (still ? 0 : 8))
            let covered = ShellPaneVisibility(selected: true, keyboard: false, reduceMotion: still)
            let active = ShellPaneVisibility(selected: true, keyboard: true, reduceMotion: still)
            #expect(covered.selected && !covered.active && covered.offset == 0)
            #expect(active.selected && active.active && active.offset == 0)
            #expect(covered != hidden && covered != active)
        }
    }
}
