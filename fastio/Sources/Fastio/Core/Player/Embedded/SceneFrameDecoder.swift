import CMPV
import CSceneDecode
import CoreGraphics
import Foundation

/// Owned by one ScenePreview actor. Keep the codec warm across independent
/// keyframes. The media engine is tried first for MP4 packets, and FFmpeg
/// reads whatever it declines. The separate mpv reader is only for local
/// movie seeks.
final class SceneFrameDecoder {
    // CSceneDecode.h fixes the caller-owned BGRA buffer at this stride.
    static let outputStride = 320 * 4
    static let outputCapacity = outputStride * 180
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private let hardware: HardwareSceneDecoder
    private var direct: OpaquePointer?
    private var handle: OpaquePointer?

    init(hardware: HardwareSceneDecoder = HardwareSceneDecoder()) { self.hardware = hardware }
    deinit { close() }

    func close() {
        hardware.reset()
        scene_decoder_free(direct)
        direct = nil
        if let handle { mpv_terminate_destroy(handle) }
        handle = nil
    }

    func decode(_ packet: Data, container: String? = nil) -> CGImage? {
        guard !Task.isCancelled, (8...8 * 1024 * 1024).contains(packet.count) else { return nil }
        // Older helpers supply no container hint. Never let a header override
        // the bytes or ask libavformat to try arbitrary demuxers.
        let kind: String
        if packet.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) { kind = "mkv" }
        else if packet.dropFirst(4).starts(with: "ftyp".utf8) { kind = "mp4" }
        else { return nil }
        guard container == nil || container == kind else { return nil }
        if kind == "mp4", let image = hardware.decode(packet) { return Task.isCancelled ? nil : image }
        // A declined packet costs a moment, and the pointer may have left.
        guard !Task.isCancelled else { return nil }
        if direct == nil { direct = scene_decoder_create() }
        guard let direct else { return nil }
        var pixels = Data(count: Self.outputCapacity)
        var width: Int32 = 0, height: Int32 = 0
        let decoded = packet.withUnsafeBytes { input in
            pixels.withUnsafeMutableBytes { output in
                scene_decode(direct, input.bindMemory(to: UInt8.self).baseAddress, input.count,
                             output.bindMemory(to: UInt8.self).baseAddress, output.count, &width, &height)
            }
        }
        guard decoded == 1, (1...320).contains(width), (1...180).contains(height), !Task.isCancelled,
              let provider = CGDataProvider(data: pixels as CFData), let space = Self.colorSpace else { return nil }
        return CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8,
                       bitsPerPixel: 32, bytesPerRow: Self.outputStride, space: space,
                       bitmapInfo: [CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue), .byteOrder32Little],
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    static func image(file: URL, at seconds: Double?) -> CGImage? {
        SceneFrameDecoder().load(file: file, at: seconds)
    }

    private func open(at seconds: Double?) -> OpaquePointer? {
        if let handle { return handle }
        guard let mpv = mpv_create() else { return nil }
        handle = mpv
        let options = [
            ("terminal", "no"), ("config", "no"), ("load-scripts", "no"),
            ("ytdl", "no"), ("access-references", "no"),
            ("stream-lavf-o", "protocol_whitelist=file"),
            ("video", "auto"), ("audio", "no"), ("sub", "no"),
            ("vo", "null"), ("idle", "yes"), ("pause", "yes"), ("keep-open", "yes"),
            ("cache", "no"), ("demuxer-readahead-secs", "0"),
            ("demuxer-max-bytes", "1048576"), ("demuxer-max-back-bytes", "0"),
            ("hwdec", "no"), ("vd-lavc-threads", "1"), ("vd-lavc-skipframe", "nonkey"),
            ("hr-seek", "no"),
            ("vf", "lavfi=[scale=320:180:force_original_aspect_ratio=decrease:force_divisible_by=2]")
        ]
        for (name, value) in options { _ = mpv_set_option_string(mpv, name, value) }
        if let seconds {
            if seconds > 0 { _ = mpv_set_option_string(mpv, "start", String(seconds)) }
        } else {
            // The daemon sends one packet in a streaming Matroska segment.
            // libavformat reads the packet without seeking or requiring Cues.
            guard mpv_set_option_string(mpv, "demuxer", "lavf") >= 0 else { return nil }
        }
        return mpv_initialize(mpv) >= 0 ? mpv : nil
    }

    func load(file: URL, at seconds: Double? = nil) -> CGImage? {
        guard file.isFileURL, !Task.isCancelled else { return nil }
        var succeeded = false
        defer { if !succeeded || seconds != nil { close() } }
        guard let mpv = open(at: seconds),
              EmbeddedMPV.runCommand(mpv, ["loadfile", file.path, "replace"]) >= 0 else { return nil }
        // Replacing a kept-open still emits END_FILE for the previous
        // sample first. Never read the old picture after a delayed restart.
        var started = false
        var loaded = false
        let deadline = ContinuousClock.now + .milliseconds(900)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            guard let event = mpv_wait_event(mpv, 0.02)?.pointee else { return nil }
            switch event.event_id {
            case MPV_EVENT_START_FILE: started = true
            case MPV_EVENT_FILE_LOADED where started: loaded = true
            case MPV_EVENT_PLAYBACK_RESTART where loaded:
                let image = Self.screenshot(mpv)
                succeeded = image != nil
                return image
            case MPV_EVENT_END_FILE where started, MPV_EVENT_SHUTDOWN: return nil
            default: break
            }
        }
        return nil
    }

    private static func screenshot(_ mpv: OpaquePointer) -> CGImage? {
        var value = mpv_node()
        guard EmbeddedMPV.runCommand(mpv, ["screenshot-raw", "video", "bgr0"], result: &value) >= 0 else {
            return nil
        }
        defer { mpv_free_node_contents(&value) }
        guard value.format == MPV_FORMAT_NODE_MAP, let fields = value.u.list?.pointee,
              let keys = fields.keys, let values = fields.values else { return nil }
        func field(_ name: String) -> mpv_node? {
            for index in 0..<Int(fields.num) {
                if let key = keys[index], String(cString: key) == name { return values[index] }
            }
            return nil
        }
        guard let w = field("w"), w.format == MPV_FORMAT_INT64, (1...320).contains(w.u.int64),
              let h = field("h"), h.format == MPV_FORMAT_INT64, (1...180).contains(h.u.int64),
              let stride = field("stride"), stride.format == MPV_FORMAT_INT64,
              (w.u.int64 * 4...2048).contains(stride.u.int64),
              let data = field("data"), data.format == MPV_FORMAT_BYTE_ARRAY,
              let bytes = data.u.ba?.pointee, let raw = bytes.data,
              bytes.size >= Int(stride.u.int64 * h.u.int64) else { return nil }
        let copy = Data(bytes: raw, count: Int(stride.u.int64 * h.u.int64))
        guard let provider = CGDataProvider(data: copy as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        return CGImage(width: Int(w.u.int64), height: Int(h.u.int64), bitsPerComponent: 8,
                       bitsPerPixel: 32, bytesPerRow: Int(stride.u.int64), space: space,
                       bitmapInfo: [CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue), .byteOrder32Little],
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
