import AppKit
import Testing
@testable import Fastio

@MainActor
struct LiveTVHeaderTextTests {
    @Test func guideHeaderKeepsIntrinsicSizeAndAccessibleTextAcrossRefreshes() {
        let line = LiveTVHeaderText.Line(frame: .zero)
        line.update("Live TV", style: .title)
        let heading = line.intrinsicContentSize
        #expect(heading.width > 60 && heading.height >= 30)
        #expect(line.accessibilityRole() == .staticText)
        #expect(line.accessibilityValue() as? String == "Live TV")
        line.needsDisplay = false
        line.update("Live TV", style: .title)
        #expect(!line.needsDisplay)
        #expect(line.intrinsicContentSize == heading)
        line.update("Live TV", style: .metadata)
        let summary = line.intrinsicContentSize
        #expect(summary.height < heading.height)
        #expect(summary.width < heading.width)
        let localized = "వార్తలు · 30000 channels"
        line.update(localized, style: .metadata)
        #expect(line.accessibilityValue() as? String == localized)
        #expect(line.intrinsicContentSize.width > summary.width)
        #expect(line.hitTest(.zero) == nil)
    }
}
