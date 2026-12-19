import CoreGraphics
import CMPV

/// AVFoundation can magnify the final SDR image in the same display pass.
/// Keep the whole source raster, including both axes of an anamorphic frame,
/// and give the OSC at least a 1080p canvas. Leave smaller windows, rotations,
/// unknown formats and higher resolution material at the drawable size.
struct WindowVideoRaster: Equatable, Sendable {
    typealias Size = SampleBufferFrameSink.Size
    init?(width: Int64, height: Int64, displayWidth: Int64, displayHeight: Int64,
          rotation: Int64, transfer: String) {
        guard rotation == 0, width > 0, height > 0, displayWidth > 0, displayHeight > 0,
              max(width, displayWidth) <= 1920, max(height, displayHeight) <= 1080,
              ["bt.1886", "bt.709", "srgb"].contains(transfer) else { return nil }
    }

    /// The node is borrowed from the current mpv event only. A single
    /// notification keeps the dimensions paired during source changes.
    init?(parameters: mpv_node) {
        guard parameters.format == MPV_FORMAT_NODE_MAP, let fields = parameters.u.list?.pointee,
              fields.num > 0, let keys = fields.keys, let values = fields.values else { return nil }
        var dimensions: [String: Int64] = [:]
        var transfer: String?
        for slot in 0..<Int(fields.num) {
            guard let key = keys[slot] else { continue }
            let field = String(cString: key), value = values[slot]
            if field == "gamma", value.format == MPV_FORMAT_STRING, let name = value.u.string {
                transfer = String(cString: name)
            } else if value.format == MPV_FORMAT_INT64 {
                dimensions[field] = value.u.int64
            }
        }
        guard let w = dimensions["w"], let h = dimensions["h"],
              let dw = dimensions["dw"], let dh = dimensions["dh"], let transfer else { return nil }
        self.init(width: w, height: h, displayWidth: dw, displayHeight: dh,
                  rotation: dimensions["rotate"] ?? 0, transfer: transfer)
    }

    func fit(_ drawable: Size) -> Size {
        let w = drawable.width, h = drawable.height
        guard w > 1920, h > 1080 else { return drawable }
        // Scale both axes by the same fraction, rounding outward. Never
        // magnify the OSC by more than 2x, even on a 5K or 6K display.
        let scale = max(1920 / Double(w), 1080 / Double(h), 0.5)
        return Size(width: Int(ceil(Double(w) * scale)), height: Int(ceil(Double(h) * scale))) ?? drawable
    }

    /// Mouse input and libmpv's OSC must be in the same pixel coordinates.
    /// AppKit is bottom-up, mpv is top-down. Clamp both outer edges.
    static func pointer(_ point: CGPoint, backing: CGSize, raster: Size?) -> (x: Int, y: Int)? {
        guard point.x.isFinite, point.y.isFinite, backing.width.isFinite, backing.height.isFinite,
              backing.width >= 1, backing.height >= 1,
              backing.width <= CGFloat(Int32.max), backing.height <= CGFloat(Int32.max) else { return nil }
        let w = raster?.width ?? Int(backing.width.rounded())
        let h = raster?.height ?? Int(backing.height.rounded())
        let x = max(0, min(1, point.x / backing.width))
        let y = max(0, min(1, (backing.height - point.y) / backing.height))
        return (min(w - 1, Int(x * CGFloat(w))), min(h - 1, Int(y * CGFloat(h))))
    }
}
