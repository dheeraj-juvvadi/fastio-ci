import AppKit
import SwiftUI
import XCTest
@testable import Fastio

/// Exercise the actual representable with plain views. No player, media,
/// OpenGL context, account or visible window is needed.
@MainActor final class EmbeddedPlayerHostTests: XCTestCase {
    func testOnlyASkippedDrawGetsOneRetry() {
        var frames = EmbeddedFrameRequests()
        XCTAssertTrue(frames.enqueue())
        XCTAssertFalse(frames.enqueue())
        let first = frames.begin()
        XCTAssertTrue(frames.missed(first))
        XCTAssertTrue(frames.takeRetry(first))
        XCTAssertFalse(frames.takeRetry(first))

        XCTAssertTrue(frames.enqueue())
        let drawn = frames.begin()
        frames.drew()
        XCTAssertFalse(frames.missed(drawn))
        XCTAssertFalse(frames.takeRetry(drawn))
    }

    func testANewerFrameInvalidatesTheOutstandingRetry() {
        var frames = EmbeddedFrameRequests()
        XCTAssertTrue(frames.enqueue())
        let missed = frames.begin()
        XCTAssertTrue(frames.enqueue())
        XCTAssertFalse(frames.takeRetry(missed))
        XCTAssertFalse(frames.enqueue())
        let next = frames.begin()
        XCTAssertNotEqual(next, missed)
        XCTAssertFalse(frames.takeRetry(missed))
        XCTAssertTrue(frames.takeRetry(next))
    }

    func testReplacementMountsNewNativeViewWithoutAnIntermediateEmptyFrame() async throws {
        let first = NSView(), second = NSView()
        let host = NSHostingView(rootView: EmbeddedPlayerHost.mounted(first))
        host.sizingOptions = []
        let bounds = NSRect(x: 0, y: 0, width: 640, height: 360)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        host.frame = bounds
        window.contentView = host

        func settle(on expected: NSView, excluding previous: NSView) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            repeat {
                host.layoutSubtreeIfNeeded()
                if expected.isDescendant(of: host), !previous.isDescendant(of: host) { break }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            XCTAssertTrue(expected.isDescendant(of: host))
            XCTAssertFalse(previous.isDescendant(of: host))
            XCTAssertFalse(window.isVisible)
        }

        try await settle(on: first, excluding: second)
        // This is the coalesced change seen on Up next. There is no pass
        // with a nil overlay to dismantle the previous representable.
        host.rootView = EmbeddedPlayerHost.mounted(second)
        try await settle(on: second, excluding: first)
        host.rootView = EmbeddedPlayerHost.mounted(first)
        try await settle(on: first, excluding: second)
    }
}
