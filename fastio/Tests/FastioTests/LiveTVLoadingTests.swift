import AppKit
import QuartzCore
import Testing
@testable import Fastio

@MainActor struct LiveTVLoadingTests {
    @Test func placeholdersKeepGuideGeometryAndReuseSolidFillsOnResize() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let strip = LiveTVLoadingRows.Strip(frame: NSRect(x: 0, y: 0, width: 876, height: 264))
        strip.column = 248
        strip.layoutSubtreeIfNeeded()
        let host = try #require(strip.layer)
        let bars = try #require(host.sublayers)
        try #require(bars.count == 12)
        #expect(strip.accessibilityRole() == .staticText)
        #expect(strip.accessibilityLabel()?.isEmpty == false)
        #expect(host.masksToBounds)
        #expect(host.contents == nil)
        #expect(bars.allSatisfy { $0.contents == nil && $0.backgroundColor != nil })
        #expect(bars[0].frame == CGRect(x: 36, y: 237, width: 112, height: 10))
        #expect(bars[1].frame == CGRect(x: 250, y: 224, width: 624, height: 36))
        #expect(bars[11].frame.minY == 4)
        strip.setFrameSize(NSSize(width: 640, height: 120))
        strip.column = 176
        strip.layoutSubtreeIfNeeded()
        #expect(host.sublayers?.first === bars.first)
        #expect(bars[1].frame == CGRect(x: 178, y: 80, width: 460, height: 36))
        #expect(bars[5].frame.minY == -8)
        #expect(bars.allSatisfy { $0.animationKeys()?.isEmpty != false })
    }

    @Test func ringRequiresAnAttachedViewAndStopsOnSuspensionOrRetirement() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let frame = NSRect(x: 0, y: 0, width: 16, height: 16)
        let ring = LiveTVLoadingSpinner.Ring(frame: frame)
        let wheel = try #require(ring.layer?.sublayers?.first as? CAReplicatorLayer)
        #expect(wheel.instanceCount == 8)
        #expect(ring.accessibilityRole() == .progressIndicator)
        ring.updateAnimation(true)
        #expect(wheel.animation(forKey: "spin") == nil)

        // Exercise AppKit's attachment callbacks without ordering a window in.
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: frame)
        window.contentView = container
        container.addSubview(ring)
        #expect(wheel.animation(forKey: "spin") != nil)
        ring.updateAnimation(false)
        #expect(wheel.animation(forKey: "spin") == nil)
        ring.updateAnimation(true)
        ring.removeFromSuperview()
        #expect(wheel.animation(forKey: "spin") == nil)
        container.addSubview(ring)
        #expect(wheel.animation(forKey: "spin") != nil)
        LiveTVLoadingSpinner.dismantleNSView(ring, coordinator: ())
        #expect(wheel.animation(forKey: "spin") == nil)
        #expect(!window.isVisible)
    }
}
