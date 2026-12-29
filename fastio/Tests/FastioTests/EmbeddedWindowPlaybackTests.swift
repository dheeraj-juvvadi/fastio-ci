import AppKit
import AVFoundation
import XCTest
@testable import Fastio

/// Real libmpv, OpenGL and AVFoundation. The window is never shown on a
/// display. Only its occlusion notifications are simulated.
@MainActor final class EmbeddedWindowPlaybackTests: XCTestCase {
    private final class Window: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
        private var exposed = true
        override var occlusionState: NSWindow.OcclusionState { exposed ? [.visible] : [] }
        func expose(_ value: Bool) {
            exposed = value
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    private enum Primary { case red, blue }
    private struct Failure: Error { var message: String }

    /// Each half of the raw movie has a different, solid, unambiguous colour.
    private func makeMovie(at url: URL) throws {
        let y = 96 * 54, uv = y / 4
        var clip = Data("YUV4MPEG2 W96 H54 F24:1 Ip A1:1 C420jpeg\n".utf8)
        for i in 0..<144 {
            clip.append(Data("FRAME\n".utf8))
            clip.append(Data(repeating: i < 72 ? 81 : 41, count: y))
            clip.append(Data(repeating: i < 72 ? 90 : 240, count: uv))
            clip.append(Data(repeating: i < 72 ? 240 : 110, count: uv))
        }
        try clip.write(to: url)
    }

    private func displayed(_ layer: AVSampleBufferDisplayLayer) -> Primary? {
        guard let pixel = layer.sampleBufferRenderer.displayedPixelBuffer(),
              CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let p = CVPixelBufferGetBaseAddress(pixel)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let middle = (CVPixelBufferGetHeight(pixel) / 2) * CVPixelBufferGetBytesPerRow(pixel)
            + (CVPixelBufferGetWidth(pixel) / 2) * 4
        let blue = p[middle], red = p[middle + 2]
        if blue > 160 && red < 80 { return .blue }
        if red > 160 && blue < 80 { return .red }
        return nil
    }

    private func waitFor(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        } while ContinuousClock.now < deadline
        throw Failure(message: message)
    }

    func testCoveredSeekRestoresCurrentPictureAndPiPStillReceivesFrames() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FASTIO_WINDOW_SURFACE_TEST"] == "1",
                          "Requires a WindowServer and hardware GL.")
        _ = NSApplication.shared
        let window = Window(contentRect: NSRect(x: -30_000, y: -30_000, width: 320, height: 180),
                            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            throw Failure(message: "No safe offscreen position.")
        }
        let dir = FileManager.default.temporaryDirectory
        let name = "occlusion-" + UUID().uuidString.prefix(8)
        let socket = dir.appendingPathComponent(name + ".sock")
        let file = dir.appendingPathComponent(name + ".y4m")
        try makeMovie(at: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let player = EmbeddedMPV()
        let started = await player.start(ipcPath: socket.path, authenticated: true)
        guard started == .started else { throw Failure(message: "Player startup failed.") }
        defer { player.stop() }
        var landed: Double?
        player.onEvent = { event in
            if event.name == "playback-restart" { landed = event.value as? Double }
        }
        player.startEvents()
        let view = EmbeddedPlayerView(mpv: player)
        view.frame = try XCTUnwrap(window.contentView).bounds
        window.contentView = view
        let layer = try XCTUnwrap(view.layer?.sublayers?.compactMap { $0 as? AVSampleBufferDisplayLayer }.first)
        let clock = CMClockGetHostTimeClock()
        var timebase: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: clock, timebaseOut: &timebase) == noErr,
              let paused = timebase, CMTimebaseSetTime(paused, time: CMClockGetTime(clock)) == noErr,
              CMTimebaseSetRate(paused, rate: 0) == noErr else { throw Failure(message: "No display clock.") }
        layer.controlTimebase = paused
        window.orderBack(nil)
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            throw Failure(message: "Window moved onto a display.")
        }
        try await waitFor("Renderer did not initialise.") { player.rendererReady }
        player.setProperty("osd-level", "0")
        player.setProperty("pause", "yes")
        player.command(["loadfile", file.path, "replace"])
        try await waitFor("No initial red picture.") { landed != nil && self.displayed(layer) == .red }

        window.expose(false)
        player.command(["seek", "4", "absolute+exact"])
        try await waitFor("Hidden seek did not complete.") { (landed ?? 0) >= 3.9 }
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(displayed(layer), .red, "A covered window should keep its last picture.")

        let pip = PiPFrameSink(width: 160, height: 90)
        player.setPictureInPictureSink(pip)
        try await waitFor("Window occlusion blocked PiP.") { pip.stats.enqueued > 0 }
        player.setPictureInPictureSink(nil)
        window.expose(true)
        try await waitFor("Reveal did not redraw the current paused picture.") { self.displayed(layer) == .blue }
        window.expose(false)
        player.command(["seek", "1", "absolute+exact"])
        try await waitFor("Second hidden seek did not complete.") { (landed ?? 4) < 1.1 }
        window.expose(true)
        try await waitFor("Second reveal missed the seek.") { self.displayed(layer) == .red }
    }
}
