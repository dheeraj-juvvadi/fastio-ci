import CMPV
import CoreVideo
import Foundation
import QuartzCore

/// The window can present the decoder's IOSurface directly. mpv owns frame
/// timing, demux, subtitle layout and the playback clock in both paths.
/// The GL renderer stays available for software decode, transforms and PiP.
final class WindowVideoSurface: @unchecked Sendable {
    typealias Size = SampleBufferFrameSink.Size

    /// Seconds of scheduling lead, never a change to the media clock.
    /// At 48–60 fps the decoder needs a little more notice but a lead
    /// longer than a frame can cause a persistent display queue backlog.
    static func lead(for fps: Double?) -> String {
        guard let fps, fps.isFinite, (47.9...60.1).contains(fps) else { return "0.006" }
        return "0.012"
    }

    struct Tile {
        let image: CGImage
        let frame: CGRect
    }

    struct Update {
        let generation: Int64
        let size: Size
        let tiles: [Tile]
    }

    struct Frame {
        let pixelBuffer: CVPixelBuffer
        let update: Update?
    }

    // Only used inside the serial render gate. A sink never migrates
    // between render contexts, including during PiP.
    private var supported: Bool?
    private var lastSize: Size?
    private var generation: Int64 = -1
    private var visible = false
    var isPresenting: Bool { lastSize != nil }
    private let lock = NSLock()
    private var pending: Update?
    let overlay = CALayer()

    init() {
        overlay.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        overlay.masksToBounds = true
    }

    func read(_ context: OpaquePointer, size: Size) -> Frame? {
        if supported == nil { supported = fastio_surface_supported(context) != 0 }
        guard supported == true else { return nil }
        var surface = FastioSurface()
        surface.width = Int32(size.width)
        surface.height = Int32(size.height)
        surface.last_overlay = lastSize == size ? generation : -1
        let status = fastio_render_surface(context, &surface)
        guard status >= 0, let pointer = surface.pixel_buffer else { return nil }
        let buffer = Unmanaged<CVPixelBuffer>.fromOpaque(pointer).takeRetainedValue()
        // An invalid overlay still permits a redraw of mpv's current frame
        // through GL. Never submit a frame with missing subtitles.
        if surface.count == -1 { return Frame(pixelBuffer: buffer, update: nil) }
        guard let update = Self.copyOverlay(&surface, size: size) else { return nil }
        return Frame(pixelBuffer: buffer, update: update)
    }

    static func copyOverlay(_ surface: inout FastioSurface, size: Size) -> Update? {
        guard (0...Int32(FASTIO_SURFACE_RECTS)).contains(surface.count) else { return nil }
        var tiles: [Tile] = []
        for i in 0..<surface.count {
            let r = fastio_overlay_rect(&surface, i)
            let x = Int(r.x), y = Int(r.y), w = Int(r.width), h = Int(r.height)
            let stride = Int(surface.stride)
            guard let pixels = surface.pixels, stride >= size.width * 4,
                  x >= 0, y >= 0, w > 0, h > 0, x + w <= size.width, y + h <= size.height,
                  w * h <= 24 * 1024 * 1024 else { return nil }
            // The mpv overlay is borrowed. Copy just the nontransparent
            // runs on a change, never any decoded video pixels.
            let start = pixels.advanced(by: y * stride + x * 4)
            var data = Data(count: w * h * 4)
            data.withUnsafeMutableBytes { out in
                guard let ptr = out.baseAddress else { return }
                for row in 0..<h {
                    memcpy(ptr.advanced(by: row * w * 4), start.advanced(by: row * stride), w * 4)
                }
            }
            guard let provider = CGDataProvider(data: data as CFData),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { return nil }
            tiles.append(Tile(image: image, frame: CGRect(x: x, y: size.height - y - h, width: w, height: h)))
        }
        return Update(generation: surface.overlay, size: size, tiles: tiles)
    }

    func presented(_ frame: Frame) {
        guard let update = frame.update else { return }
        lastSize = update.size
        generation = update.generation
        if visible || !update.tiles.isEmpty { publish(update) }
        visible = !update.tiles.isEmpty
    }

    func clear() {
        if let lastSize, visible { publish(Update(generation: -1, size: lastSize, tiles: [])) }
        lastSize = nil
        generation = -1
        visible = false
    }

    /// Keep a single pending overlay even when AppKit is behind. A clear
    /// supersedes any unpresented subtitle on a seek or a renderer switch.
    private func publish(_ change: Update) {
        let schedule = lock.withLock {
            let empty = pending == nil
            pending = change
            return empty
        }
        if schedule {
            DispatchQueue.main.async { [weak self] in self?.applyLatest() }
        }
    }

    @MainActor private func applyLatest() {
        guard let change = lock.withLock({ defer { pending = nil }; return pending }) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let old = overlay.sublayers ?? []
        let sx = overlay.bounds.width / CGFloat(change.size.width)
        let sy = overlay.bounds.height / CGFloat(change.size.height)
        for (i, tile) in change.tiles.enumerated() {
            let layer: CALayer
            if i < old.count {
                layer = old[i]
            } else {
                layer = CALayer()
                overlay.addSublayer(layer)
            }
            layer.frame = tile.frame.applying(CGAffineTransform(scaleX: sx, y: sy))
            layer.contents = tile.image
        }
        for layer in old.dropFirst(change.tiles.count) { layer.removeFromSuperlayer() }
    }
}
