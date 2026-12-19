import Foundation

/// mpv keeps compressed packets in addition to nvp's hot and disk caches.
/// Limit that second copy per file, without changing decoder or GPU options.
struct EmbeddedPlaybackMemory: Equatable, Sendable {
    private static let readAheadSeconds = 10
    private static let mebibyte = 1_048_576.0
    private let forwardMiB: Int?
    private let backMiB: Int?

    init(sizeBytes: Int64?, durationSeconds: Double?) {
        guard let sizeBytes, sizeBytes > 0, let durationSeconds, durationSeconds.isFinite,
              durationSeconds > 0 else {
            forwardMiB = nil
            backMiB = nil
            return
        }
        let bytesPerSecond = Double(sizeBytes) / durationSeconds
        // Follow the helper's 9 Mbps boundary. Allow more rewind history
        // than the 4 MiB experiment, which slowed short backward seeks.
        if bytesPerSecond >= 1 && bytesPerSecond <= 9_000_000 / 8 {
            forwardMiB = 12
            backMiB = 8
            return
        }
        // A fixed 24 MiB forward cache can hold less than four seconds
        // of a remux. Keep ten seconds ahead and four behind at its average
        // rate. Leave very high and untrustworthy rates at mpv's byte limits.
        let mibPerSecond = bytesPerSecond / Self.mebibyte
        guard bytesPerSecond >= 1, mibPerSecond <= 12 else {
            forwardMiB = nil
            backMiB = nil
            return
        }
        forwardMiB = max(24, Int(ceil(mibPerSecond * Double(Self.readAheadSeconds))))
        backMiB = max(20, Int(ceil(mibPerSecond * 4)))
    }

    private var options: [String] {
        // Keep mpv's default donation of unused forward capacity to rewinds.
        // With incomplete source hints, limit time only and retain headroom.
        var values = ["cache=yes", "cache-secs=\(Self.readAheadSeconds)"]
        if let forwardMiB, let backMiB {
            values.append("demuxer-max-bytes=\(forwardMiB)MiB")
            values.append("demuxer-max-back-bytes=\(backMiB)MiB")
        }
        return values
    }

    static func loadCommand(url: String, start: Double, proxyMemory: Self?) -> [String] {
        var options: [String] = []
        if start.isFinite, start >= 1 {
            options.append(String(format: "start=%.3f", locale: Locale(identifier: "en_US_POSIX"), start))
        }
        // Only the owning session supplies a policy. Also require the
        // exact endpoint emitted by nvp. Direct and authenticated streams
        // (including other loopback services) keep their existing defaults.
        if let proxyMemory, let port = URLComponents(string: url)?.port, (1...65535).contains(port),
           url == "http://127.0.0.1:\(port)/stream" {
            options += proxyMemory.options
        }
        var command = ["loadfile", url, "replace"]
        if !options.isEmpty { command += ["-1", options.joined(separator: ",")] }
        return command
    }
}
