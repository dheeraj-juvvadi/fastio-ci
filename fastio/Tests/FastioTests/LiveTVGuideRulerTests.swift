import AppKit
import SwiftUI
import Testing
@testable import Fastio

@MainActor struct LiveTVGuideRulerTests {
    private final class Selection {
        var shift = 0
    }

    @Test func navigationReturnsToNowAndRetiredControlsNeverChangeSelection() throws {
        let selection = Selection()
        let ruler = LiveTVGuideRuler.Ruler(frame: CGRect(x: 0, y: 0, width: 1200, height: 33))
        func update(enabled: Bool = true, rtl: Bool = false) {
            let now = Date(timeIntervalSince1970: 1_790_000_000)
            let interval = LiveTVGuideWindow(now: now, shift: selection.shift)
            let binding = Binding(get: { selection.shift }, set: { selection.shift = $0 })
            ruler.update(LiveTVGuideRuler(interval: interval, now: now, column: 260,
                                          nowX: interval.contains(now) ? interval.x(now, width: 940) : nil,
                                          accent: NSColor.red, shift: binding), enabled: enabled, rtl: rtl)
        }
        func button(_ label: String) -> NSView? {
            ruler.subviews.first { $0.accessibilityLabel() == label }
        }
        let earlier = String(localized: "Earlier"), later = String(localized: "Later")
        let reset = String(localized: "Back to now")
        update()
        let left = try #require(button(earlier))
        let right = try #require(button(later))
        #expect(left.frame.minX < right.frame.minX)
        #expect(button(reset) == nil)
        #expect(right.accessibilityPerformPress())
        #expect(selection.shift == 1)
        update(rtl: true)
        #expect(left.frame.minX > right.frame.minX)
        let back = try #require(button(reset))
        #expect(back.accessibilityPerformPress())
        #expect(selection.shift == 0)
        update()
        #expect(button(reset) == nil)
        #expect(!back.accessibilityPerformPress())
        selection.shift = LiveTVGuideWindow.shifts.lowerBound
        update()
        #expect(!left.accessibilityPerformPress())
        selection.shift = LiveTVGuideWindow.shifts.upperBound
        update()
        #expect(!right.accessibilityPerformPress())
        update(enabled: false)
        #expect(!left.accessibilityPerformPress())
        let disabledReset = try #require(button(reset))
        #expect(!disabledReset.accessibilityPerformPress())
        update()
        LiveTVGuideRuler.dismantleNSView(ruler, coordinator: ())
        #expect(!left.accessibilityPerformPress())
        #expect(selection.shift == LiveTVGuideWindow.shifts.upperBound)
    }
}
