import AppKit
import AVKit
import SwiftUI
import XCTest
@testable import Fastio

@MainActor final class NativeAVSurfaceTests: XCTestCase {
    private final class HiddenWindow: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
    }

    private func playerViews(in root: NSView) -> [AVPlayerView] {
        ([root as? AVPlayerView].compactMap { $0 }) + root.subviews.flatMap(playerViews)
    }

    private func settle(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard predicate() else { XCTFail("Native playback did not reach the expected state"); throw URLError(.timedOut) }
    }

    func testLiveAndFolderMountReplacePlayAndDismantle() async throws {
        guard let path = ProcessInfo.processInfo.environment["FASTIO_NATIVE_AV_FIXTURE"] else {
            throw XCTSkip("Run native_av_surfaces.py with a test bundle to exercise both offscreen routes.")
        }
        let media = URL(fileURLWithPath: path)
        let storeURL = media.deletingLastPathComponent().appendingPathComponent("test-store")
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = storeURL
        defer { StoreLocation.overrideDirectory = nil }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = HiddenWindow(contentRect: .init(x: -30_000, y: -30_000, width: 900, height: 550),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); window.close() }
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        window.contentView = host
        window.orderBack(nil)
        XCTAssertFalse(NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }))

        let profile = UUID()
        let source = IPTVSource(id: UUID(), name: "Synthetic lineup", kind: .playlist)
        let file = storeURL.appendingPathComponent("sources.json")
        try JSONEncoder().encode(IPTVSourceList(sources: [source], selected: source.id)).write(to: file)
        let store = IPTVStore(profile: profile, file: file, currentProfile: { profile },
                              read: { _ in nil }, write: { _,_ in }, erase: { _ in })
        let live = LiveChannelPlayer()
        let first = IPTVChannel(id: "channel1", name: "First local channel", group: "", guideID: "", url: media)
        let second = IPTVChannel(id: "channel2", name: "Second local channel", group: "", guideID: "", url: media)
        host.rootView = AnyView(ProfileLiveTV(profile: profile, active: true, store: store, playback: live))
        live.tune(first)
        let oldLive = try XCTUnwrap(live.player)
        try await settle { self.playerViews(in: host).first?.player === oldLive && oldLive.currentTime().seconds > 0.12 }
        live.tune(second)
        let nextLive = try XCTUnwrap(live.player)
        XCTAssertNil(oldLive.currentItem)
        try await settle {
            let views = self.playerViews(in: host)
            return views.count == 1 && views[0].player === nextLive && nextLive.currentTime().seconds > 0.12
        }
        let liveView = try XCTUnwrap(playerViews(in: host).first)
        XCTAssertEqual(liveView.accessibilityLabel(), second.name)
        host.rootView = AnyView(EmptyView())
        try await settle { liveView.player == nil && self.playerViews(in: host).isEmpty && nextLive.currentItem == nil }

        let preview = FolderVideoPreview()
        let folder = CollectionFolderDefinition(title: "Local preview")
        host.rootView = AnyView(CollectionFolderScreen(folder: folder, viewMode: "ROWS", showAll: false, preview: preview))
        preview.play(media)
        let firstPreview = try XCTUnwrap(preview.player)
        try await settle { self.playerViews(in: host).first?.player === firstPreview && firstPreview.currentTime().seconds > 0.12 }
        preview.play(media)
        let replacement = try XCTUnwrap(preview.player)
        XCTAssertNil(firstPreview.currentItem)
        try await settle { self.playerViews(in: host).count == 1 && self.playerViews(in: host)[0].player === replacement && replacement.currentTime().seconds > 0.12 }
        let folderView = try XCTUnwrap(playerViews(in: host).first)
        XCTAssertEqual(folderView.accessibilityLabel(), folder.title)
        host.rootView = AnyView(EmptyView())
        try await settle { self.playerViews(in: host).isEmpty && folderView.player == nil && replacement.currentItem == nil }
        XCTAssertNil(preview.player)
        XCTAssertFalse(NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }))
    }
}
