import AVFoundation
import AppKit
import XCTest
@testable import Fastio

/// Opt-in hardware test with a seekable 24 fps, 3840x2160 HEVC Main 10
/// PQ / BT.2020 fixture at least 25 seconds long, differing frames at
/// 14 and 22 seconds and no captions. The fixture never leaves the host.
/// No control or production profile is used.
@MainActor final class WindowVideoSurfacePlaybackTests: XCTestCase {
    private final class Panel: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
    }

    private enum Failure: Error { case timeout(String), unsafeWindow, unavailable }
    // Inspect sparse P010 luma samples only in this hardware test. A
    // playback clock can advance even if the display reuses a stale frame.
    private func luma(_ buffer: CVPixelBuffer?) -> [UInt16]? {
        guard let buffer,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let pitch = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        var result: [UInt16] = []
        for y in stride(from: 20, to: CVPixelBufferGetHeightOfPlane(buffer, 0), by: 40) {
            let row = pixels.advanced(by: y * pitch).assumingMemoryBound(to: UInt16.self)
            for x in stride(from: 20, to: CVPixelBufferGetWidthOfPlane(buffer, 0), by: 40) {
                result.append(row[x] >> 6)
            }
        }
        return result
    }

    private func wait(_ label: String, _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !check() {
            try await Task.sleep(for: .milliseconds(25))
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for " + label)
                throw Failure.timeout(label)
            }
        }
    }

    func testOriginalPQFrameCaptionsFitZoomAndPiPReturn() async throws {
        guard let path = ProcessInfo.processInfo.environment["FASTIO_PQ_SURFACE_FIXTURE"] else {
            throw XCTSkip("Requires the Fastio libmpv extension, a PQ fixture and a WindowServer.")
        }
        let url = URL(fileURLWithPath: path)
        XCTAssertTrue(try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true)
        _ = NSApplication.shared
        let frame = NSRect(x: -30_000, y: -30_000, width: 960, height: 600)
        let window = Panel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            throw Failure.unsafeWindow
        }
        let dir = FileManager.default.temporaryDirectory
        let tag = UUID().uuidString.prefix(7)
        let socket = dir.appendingPathComponent("pq-\(tag).sock")
        let captions = dir.appendingPathComponent("pq-\(tag).srt")
        try Data("1\n00:00:10,000 --> 00:00:19,000\nFastio caption check\n\n".utf8).write(to: captions)
        defer { try? FileManager.default.removeItem(at: captions) }
        let player = EmbeddedMPV()
        guard await player.start(ipcPath: socket.path, authenticated: true) == .started else {
            throw Failure.unavailable
        }
        defer { player.stop() }
        var landed: Double?
        var controlsVisible = false
        player.onEvent = { event in
            if event.name == "playback-restart" { landed = event.value as? Double }
            if event.name == "user-data/fastio-osc-visible" { controlsVisible = event.value as? Bool ?? false }
        }
        player.startEvents()
        let view = EmbeddedPlayerView(mpv: player)
        view.frame = NSRect(origin: .zero, size: frame.size)
        window.contentView = view
        let layer = try XCTUnwrap(view.layer?.sublayers?.compactMap { $0 as? AVSampleBufferDisplayLayer }.first)
        let overlays = try XCTUnwrap(view.layer?.sublayers?.last)
        XCTAssertFalse(overlays === layer)
        let clock = CMClockGetHostTimeClock()
        var base: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: clock, timebaseOut: &base) == noErr,
              let paused = base, CMTimebaseSetTime(paused, time: CMClockGetTime(clock)) == noErr,
              CMTimebaseSetRate(paused, rate: 0) == noErr else { throw Failure.unavailable }
        layer.controlTimebase = paused
        window.orderBack(nil)
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            throw Failure.unsafeWindow
        }
        func current() -> CVPixelBuffer? { layer.sampleBufferRenderer.displayedPixelBuffer() }
        func matches(_ format: OSType) -> Bool { current().map(CVPixelBufferGetPixelFormatType) == format }
        let native = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        try await wait("render context") { player.rendererReady }
        player.setProperty("pause", "yes")
        player.setProperty("mute", "yes")
        player.setProperty("osd-level", "0")
        player.setProperty("sub-auto", "no")
        player.loadFile(url: url.path, start: 3)
        try await wait("10-bit window") { landed != nil && matches(native) }
        let pb = try XCTUnwrap(current())
        XCTAssertEqual(CVPixelBufferGetWidth(pb), 3840)
        XCTAssertEqual(CVPixelBufferGetHeight(pb), 2160)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(pb))
        XCTAssertEqual(CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String,
                       kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        XCTAssertEqual(CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil) as? String,
                       kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        XCTAssertEqual(CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String,
                       kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
        player.command(["sub-add", captions.path, "select"])
        player.command(["seek", "14", "absolute+exact"])
        try await wait("caption at 14 seconds") {
            abs((landed ?? 0) - 14) < 0.1 && overlays.sublayers?.contains { $0.contents != nil } == true
        }
        XCTAssertTrue(matches(native))
        let atFourteen = try XCTUnwrap(luma(current()))
        XCTAssertGreaterThan(Set(atFourteen).count, 1)
        for item in overlays.sublayers ?? [] {
            XCTAssertGreaterThan(item.frame.width, 0)
            XCTAssertLessThan(item.frame.midY, frame.height / 2)
            XCTAssertTrue(overlays.bounds.contains(item.frame))
        }
        player.command(["seek", "22", "absolute+exact"])
        try await wait("caption clear") {
            abs((landed ?? 0) - 22) < 0.1 && (overlays.sublayers?.isEmpty ?? true)
        }
        try await wait("different video after seek") {
            self.luma(current()).map { $0 != atFourteen } == true
        }
        // The exact same BGRA path renders the still under the pointer.
        // Confirm a synthetic red square survives the native caption pass.
        let thumbnail = dir.appendingPathComponent("pq-\(tag).bgra")
        var bytes = Data()
        for _ in 0..<(40 * 20) { bytes.append(contentsOf: [0, 0, 255, 255]) }
        try bytes.write(to: thumbnail)
        defer { try? FileManager.default.removeItem(at: thumbnail) }
        player.command(["overlay-add", "31", "16", "16", thumbnail.path, "0", "bgra", "40", "20", "160"])
        try await wait("native timeline overlay") {
            overlays.sublayers?.contains { layer in
                guard let contents = layer.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID,
                      let data = (contents as! CGImage).dataProvider?.data else { return false }
                return (data as Data).range(of: Data([0, 0, 255, 255, 0, 0, 255, 255])) != nil
            } == true
        }
        player.command(["overlay-remove", "31"])
        try await wait("timeline clear") { overlays.sublayers?.isEmpty ?? true }
        player.setProperty("video-zoom", "0.321928095")
        try await wait("zoom compositor") { matches(kCVPixelFormatType_32BGRA) }
        player.setProperty("video-zoom", "0")
        try await wait("fit original frame") { matches(native) }
        player.setProperty("panscan", "1")
        try await wait("fill compositor") { matches(kCVPixelFormatType_32BGRA) }
        player.setProperty("panscan", "0")
        try await wait("fit after fill") { matches(native) }
        player.setProperty("keepaspect", "no")
        try await wait("stretch compositor") { matches(kCVPixelFormatType_32BGRA) }
        player.setProperty("keepaspect", "yes")
        try await wait("fit after stretch") { matches(native) }
        let pip = PiPFrameSink(width: 320, height: 180)
        player.setPictureInPictureSink(pip)
        try await wait("PiP compositor") { pip.stats.enqueued > 0 }
        player.command(["seek", "12", "absolute+exact"])
        try await wait("PiP seek") { abs((landed ?? 0) - 12) < 0.1 }
        player.setPictureInPictureSink(nil)
        try await wait("caption on PiP return") {
            matches(native) && overlays.sublayers?.contains { $0.contents != nil } == true
        }
        player.command(["seek", "14", "absolute+exact"])
        try await wait("repeatable 10-bit frame after switching outputs") {
            abs((landed ?? 0) - 14) < 0.1 && self.luma(current()) == atFourteen
        }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/fastio_osc.lua")
        XCTAssertTrue(FileManager.default.fileExists(atPath: script.path))
        player.command(["load-script", script.path])
        try await wait("Lua controls script") { controlsVisible }
        player.scriptMessage("fastio-reset", "")
        player.scriptMessage("fastio-first-frame", "")
        player.scriptMessage("fastio-activity", "")
        player.command(["seek", "23", "absolute+exact"])
        try await wait("controls after seek") { abs((landed ?? 0) - 23) < 0.1 }
        try await wait("player controls over native video") {
            guard matches(native), controlsVisible, let tiles = overlays.sublayers else { return false }
            // mpv may split the timeline into adjacent rectangles. Verify
            // coverage from left to right rather than any one tile's width.
            let top = tiles.contains { $0.contents != nil && $0.frame.midY > overlays.bounds.height * 0.8 }
            let bottom = tiles.filter { $0.contents != nil && $0.frame.midY < overlays.bounds.height * 0.25 }
            var edge = overlays.bounds.width * 0.08
            for tile in bottom.sorted(by: { $0.frame.minX < $1.frame.minX }) where tile.frame.minX <= edge {
                edge = max(edge, tile.frame.maxX)
            }
            return top && edge >= overlays.bounds.width * 0.92
        }
    }
}
