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

    /// A complete output notification always supersedes the track hint.
    init?(parameters: mpv_node) {
        guard let values = Fields(parameters),
              let w = values.number("w"), let h = values.number("h"),
              let dw = values.number("dw"), let dh = values.number("dh"),
              let transfer = values.string("gamma") else { return nil }
        self.init(width: w, height: h, displayWidth: dw, displayHeight: dh,
                  rotation: values.number("rotate") ?? 0, transfer: transfer)
    }

    /// The first drawable can be allocated before video-out-params arrives.
    /// For square-pixel, 8-bit AVC use the selected track dimensions until
    /// then. Never guess using the source name, bitrate or file extension.
    init?(avcWidth: Int64, height: Int64, pixelAspect: Double, rotation: Int64, profile: String) {
        guard rotation == 0, pixelAspect == 1, (1...1920).contains(avcWidth), (1...1080).contains(height),
              ["Constrained Baseline", "Baseline", "Main", "High"].contains(profile) else { return nil }
    }

    static func initialTrack(_ handle: OpaquePointer) -> Self? {
        var track = mpv_node()
        guard mpv_get_property(handle, "current-tracks/video", MPV_FORMAT_NODE, &track) >= 0 else { return nil }
        defer { mpv_free_node_contents(&track) }
        guard let values = Fields(track), values.string("codec") == "h264",
              let w = values.number("demux-w"), let h = values.number("demux-h"),
              let profile = values.string("codec-profile"),
              let aspect = values.field("demux-par"), aspect.format == MPV_FORMAT_DOUBLE else { return nil }
        return Self(avcWidth: w, height: h, pixelAspect: aspect.u.double_,
                    rotation: values.number("demux-rotation") ?? 0, profile: profile)
    }

    /// mpv can post the first video reconfiguration before it coalesces the
    /// observed properties. Read only on the event pump, never in a render
    /// callback. A filtered or ambiguous output must use the full drawable.
    static func initialOutput(_ handle: OpaquePointer) -> Self? {
        var output = mpv_node()
        if mpv_get_property(handle, "video-out-params", MPV_FORMAT_NODE, &output) >= 0 {
            defer { mpv_free_node_contents(&output) }
            return Self(parameters: output)
        }
        // No output yet. Decoder dimensions are only a safe temporary hint
        // if the player has no video filters that could change them.
        var filters = mpv_node()
        guard mpv_get_property(handle, "vf", MPV_FORMAT_NODE, &filters) >= 0 else { return nil }
        defer { mpv_free_node_contents(&filters) }
        guard filters.format == MPV_FORMAT_NODE_ARRAY, filters.u.list?.pointee.num == 0 else { return nil }
        var decoded = mpv_node()
        guard mpv_get_property(handle, "video-params", MPV_FORMAT_NODE, &decoded) >= 0 else { return nil }
        defer { mpv_free_node_contents(&decoded) }
        return Self(parameters: decoded)
    }

    /// The pointers never escape the event callback or property read.
    private struct Fields {
        private let map: mpv_node_list

        init?(_ node: mpv_node) {
            guard node.format == MPV_FORMAT_NODE_MAP, let map = node.u.list?.pointee,
                  map.num > 0, map.keys != nil, map.values != nil else { return nil }
            self.map = map
        }

        func field(_ name: String) -> mpv_node? {
            guard let keys = map.keys, let values = map.values else { return nil }
            for i in 0..<Int(map.num) {
                if let key = keys[i], String(cString: key) == name { return values[i] }
            }
            return nil
        }

        func number(_ name: String) -> Int64? {
            guard let value = field(name), value.format == MPV_FORMAT_INT64 else { return nil }
            return value.u.int64
        }

        func string(_ name: String) -> String? {
            guard let value = field(name), value.format == MPV_FORMAT_STRING,
                  let text = value.u.string else { return nil }
            return String(cString: text)
        }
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
