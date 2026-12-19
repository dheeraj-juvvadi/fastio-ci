import Foundation
import Darwin

/// Runs mpv as a low-priority side decoder over nvp's local URL in cache-only
/// mode. PCM is streamed into the fingerprinter and never stored. nvp answers a
/// non-resident range with 416, so a cache miss ends the read early; a window
/// that comes back short is no result, never a partial guess.
enum LocalSkipDecoder {
    static let cacheOnlyHeader = "X-Nvp-Cache-Only: 1"
    /// Share of the requested window that must decode for a result to count.
    static let minCoverage = 0.9

    /// Same lookup order as nvp (`which mpv`), with the usual Homebrew and
    /// /usr/local locations first because an app's PATH is often minimal.
    static func mpvPath(environment: [String: String] = ProcessInfo.processInfo.environment,
                        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        if let explicit = environment["FASTIO_MPV"], !explicit.isEmpty, isExecutable(explicit) { return explicit }
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin"]
            + (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in dirs where !dir.isEmpty {
            let candidate = (dir as NSString).appendingPathComponent("mpv")
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    private static func window(_ start: Double, _ length: Double) -> [String] {
        [String(format: "--start=%.3f", start), String(format: "--length=%.3f", length)]
    }

    static func audioArguments(input: String, start: Double, length: Double) -> [String] {
        ["--no-config", "--really-quiet", "--vid=no", "--sid=no",
         "--http-header-fields=\(cacheOnlyHeader)"] + window(start, length) +
        ["--af=lavfi=[aresample=11025,aformat=sample_fmts=s16:channel_layouts=mono]",
         "--o=-", "--of=s16le", "--oac=pcm_s16le", input]
    }

    static func keyframeArguments(input: String, start: Double, length: Double, metadata: String) -> [String] {
        ["--no-config", "--really-quiet", "--aid=no", "--sid=no", "--hwdec=no", "--vd-lavc-threads=1",
         "--vd-lavc-skipframe=nonkey", "--http-header-fields=\(cacheOnlyHeader)"] + window(start, length) +
        ["--vf=lavfi=[scale=64:36,format=gray,signalstats,metadata=mode=print:file=\(metadata)]",
         "--o=/dev/null", "--of=rawvideo", "--ovc=rawvideo", input]
    }

    /// Fingerprint of [start, start + length), or nil when less than
    /// `minCoverage` of it decoded (cache miss, cancel, mpv failure).
    static func fingerprint(mpv: String, input: String, start: Double, length: Double) async -> AudioFingerprint? {
        let sink = PCMSink(start: start)
        await run(mpv, audioArguments(input: input, start: start, length: length), output: sink)
        guard !Task.isCancelled else { return nil }
        let fingerprint = sink.finish()
        return fingerprint.end - start >= minCoverage * length ? fingerprint : nil
    }

    /// Keyframe luma statistics over the window, in absolute media time.
    static func keyframes(mpv: String, input: String, start: Double, length: Double) async -> [KeyframeStat]? {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-keyframes-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        await run(mpv, keyframeArguments(input: input, start: start, length: length, metadata: file.path), output: nil)
        guard !Task.isCancelled, let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        var frames = KeyframeSignals.parse(text, offset: 0)
        // mpv may report filter timestamps from the window start; keep them absolute.
        if let first = frames.first, start > 5, first.time + 5 < start {
            frames = KeyframeSignals.parse(text, offset: start)
        }
        guard let last = frames.last, last.time - start >= minCoverage * length - 4 else { return nil }
        return frames
    }

    private final class PCMSink: @unchecked Sendable {
        private let lock = NSLock()
        private let builder: AudioFingerprintBuilder
        init(start: Double) { builder = AudioFingerprintBuilder(start: start) }
        func append(_ data: Data) { lock.lock(); builder.append(pcm16: data); lock.unlock() }
        func finish() -> AudioFingerprint { lock.lock(); defer { lock.unlock() }; return builder.finish() }
    }

    private final class Job: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var cancelled = false
        /// Starts the process unless cancellation already happened.
        func start() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled, (try? process.run()) != nil else { return false }
            setpriority(PRIO_PROCESS, id_t(process.processIdentifier), 19)
            return true
        }
        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
            if process.isRunning { process.terminate() }
        }
    }

    private static func run(_ executable: String, _ arguments: [String], output: PCMSink?) async {
        let job = Job()
        job.process.executableURL = URL(fileURLWithPath: executable)
        job.process.arguments = arguments
        job.process.qualityOfService = .background
        job.process.standardInput = FileHandle.nullDevice
        job.process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        job.process.standardOutput = output == nil ? FileHandle.nullDevice : pipe
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .background).async {
                    guard job.start() else { done.resume(); return }
                    if let output {
                        let handle = pipe.fileHandleForReading
                        while case let chunk = handle.availableData, !chunk.isEmpty { output.append(chunk) }
                    }
                    job.process.waitUntilExit()
                    done.resume()
                }
            }
        } onCancel: { job.cancel() }
    }
}
