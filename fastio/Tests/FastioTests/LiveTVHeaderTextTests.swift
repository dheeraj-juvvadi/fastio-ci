import AppKit
import Testing
@testable import Fastio

@MainActor
struct LiveTVHeaderTextTests {
    @Test func preparedTitlePreservesTheNativeHeadingSizeAndAccessibility() async {
        let title = await LiveTVPageTitle.prepare()
        let native = LiveTVHeaderText.Line(frame: .zero)
        native.update(title.text, style: .title)
        let prepared = LiveTVHeaderText.Line(frame: .zero)
        prepared.update(title.text, style: .title, measuredSize: title.size)
        #expect(prepared.intrinsicContentSize == native.intrinsicContentSize)
        #expect(prepared.accessibilityValue() as? String == title.text)
    }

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
        line.update("Select a channel to watch.", style: .instruction)
        #expect(line.intrinsicContentSize.width < 240)
        #expect(line.accessibilityValue() as? String == "Select a channel to watch.")
        line.setFrameSize(line.intrinsicContentSize)
        #expect(line.hitTest(NSPoint(x: line.frame.midX, y: line.frame.midY)) == nil)
    }

    @Test func detachedStripReleasesLineupAndRejectsOldAccessibilityActions() throws {
        let strip = LiveTVGroupStrip.Strip(frame: NSRect(x: 0, y: 0, width: 520, height: 36))
        let filters = LiveTVFilters()
        weak var retained: IPTVChannelIndex?
        func attach() {
            let station = IPTVChannel(id: "0", name: "Local", group: "Documentary", guideID: "",
                                      url: URL(fileURLWithPath: "/dev/null"))
            let index = IPTVChannelIndex(channels: [station])
            retained = index
            strip.update(LiveTVGroupStrip(index: index, favoriteCount: 0, group: "",
                                          favorites: false, filters: filters))
        }
        attach()
        let pill = try #require(strip.subviews.first { $0.accessibilityLabel() == "Documentary" })
        #expect(retained != nil)
        LiveTVGroupStrip.dismantleNSView(strip, coordinator: ())
        #expect(retained == nil)
        #expect(strip.count == 0)
        #expect(strip.subviews.isEmpty)
        #expect(!pill.accessibilityPerformPress())
        attach()
        #expect(!pill.accessibilityPerformPress())
        #expect(filters.group.isEmpty)
        #expect(strip.count == 3)
    }
}
