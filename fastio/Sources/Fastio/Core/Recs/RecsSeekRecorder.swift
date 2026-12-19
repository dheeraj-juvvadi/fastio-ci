import FastioRecs
import Foundation

struct SeekAudioWindow: Sendable, Equatable {
    let input: SeekAudioInput
    let track: Int32
    let start: Double

    /// Mirror PlaybackLearning.boredomMap. Sample the interior of the actual
    /// skipped or replayed interval, never audio at the new playhead.
    init?(from: Double, to: Double, duration: Double, input: SeekAudioInput?, audio: String?) {
        guard let input, let audio, let track = Int32(audio), (1...64).contains(track),
              from.isFinite, to.isFinite, duration.isFinite, (0...604800).contains(duration),
              min(from, to) >= 60, max(from, to) < duration - 120,
              (8...150).contains(abs(to - from)) else { return nil }
        self.input = input
        self.track = track
        start = (from + to - 3) / 2
    }
}

struct SeekAudioLabel: Sendable, Equatable {
    let kind: SegmentKind
    let confidence: Double

    init?(_ kind: SegmentKind, confidence: Double) {
        guard confidence.isFinite, (0.6...1).contains(confidence) else { return nil }
        self.kind = kind
        self.confidence = confidence
    }
}

/// One analysis at a time across players, including while a cancelled
/// SoundAnalysis request drains. No helper, microphone or remote recognition.
actor SeekAudioClassifier {
    static let shared = SeekAudioClassifier()
    private var busy = false

    func classify(_ window: SeekAudioWindow) async -> SeekAudioLabel? {
        guard !busy, !Task.isCancelled else { return nil }
        busy = true
        defer { busy = false }
        guard let data = await SeekAudioReader.read(window.input, track: window.track, start: window.start),
              !Task.isCancelled else { return nil }
        return await Self.withPrivateSample(data) { url in
            guard let prediction = try? await AudioSegmentClassifier().classify(file: url),
                  !Task.isCancelled else { return nil }
            return SeekAudioLabel(prediction.kind, confidence: prediction.confidence)
        }
    }

    /// The engine accepts an audio file. Give it only the bounded 3 s mono
    /// PCM sample and unlink it on every exit, including cancellation.
    static func withPrivateSample(_ data: Data, directory: URL = FileManager.default.temporaryDirectory,
                                  classify: @Sendable (URL) async -> SeekAudioLabel?) async -> SeekAudioLabel? {
        guard !Task.isCancelled, directory.isFileURL, (45...288044).contains(data.count) else { return nil }
        let folder = directory.appendingPathComponent("seek-\(UUID())", isDirectory: true)
        let file = folder.appendingPathComponent("sample.wav")
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        defer { try? fm.removeItem(at: folder) }
        guard fm.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return nil }
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return nil }
            let label = await classify(file)
            return Task.isCancelled ? nil : label
        } onCancel: {
            // The classifier may still have an open descriptor. Remove its
            // directory entry immediately instead of waiting for a callback.
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// One pending seek per playback. Preserve the original timestamp and
/// direction, and deliver the ordinary unlabelled event on any interruption.
@MainActor
final class RecsSeekRecorder {
    typealias Analyze = @Sendable (SeekAudioWindow) async -> SeekAudioLabel?
    typealias Publish = @MainActor (_ date: Date, _ duration: Double, _ telemetry: PlayerTelemetry) -> Void

    private struct Pending {
        let id = UUID()
        let date: Date
        let duration: Double
        let from: Double
        let to: Double
    }

    private let current: @MainActor () -> Bool
    private let analyze: Analyze
    private let publish: Publish
    private let settle: Duration
    private let timeout: Duration
    private var pending: Pending?
    private var analysis: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var previous = -Double.infinity
    private var lastRun = -Double.infinity
    private var attempts = 0

    init(settle: Duration = .milliseconds(750), timeout: Duration = .seconds(5),
         current: @escaping @MainActor () -> Bool,
         analyze: @escaping Analyze = { await SeekAudioClassifier.shared.classify($0) },
         publish: @escaping Publish) {
        self.settle = settle
        self.timeout = timeout
        self.current = current
        self.analyze = analyze
        self.publish = publish
    }

    func submit(from: Double, to: Double, duration: Double, input: SeekAudioInput?, audio: String?,
                date: Date = .now, now: Double = ProcessInfo.processInfo.systemUptime) {
        flush()
        guard current(), from.isFinite, to.isFinite, from >= 0, to >= 0, abs(to - from) >= 1 else { return }
        let event = Pending(date: date, duration: duration, from: from, to: to)
        let gap = now - previous
        previous = now
        pending = event
        // Rapid scrubs, uncertain sources and brief skips remain plain
        // telemetry. Never start a decoder for each step of a key repeat.
        guard gap >= 4, now - lastRun >= 12, attempts < 12,
              let window = SeekAudioWindow(from: from, to: to, duration: duration, input: input, audio: audio) else {
            flush()
            return
        }
        analysis = Task(priority: .background) { [weak self, settle, analyze] in
            do { try await Task.sleep(for: settle) } catch { return }
            guard self?.begin(event.id, now: now) == true else { return }
            let result = await analyze(window)
            guard !Task.isCancelled else { return }
            self?.complete(event.id, label: result)
        }
        deadline = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.complete(event.id, label: nil)
        }
    }

    private func begin(_ id: UUID, now: Double) -> Bool {
        guard pending?.id == id else { return false }
        guard current() else { flush(); return false }
        lastRun = now
        attempts += 1
        return true
    }

    func flush() {
        if let pending { complete(pending.id, label: nil) }
    }

    func discard() {
        pending = nil
        deadline?.cancel()
        deadline = nil
        analysis?.cancel()
        analysis = nil
    }

    private func complete(_ id: UUID, label: SeekAudioLabel?) {
        guard let pending, pending.id == id else { return }
        discard()
        guard current() else { return }
        publish(pending.date, pending.duration,
                PlayerTelemetry(fromSeconds: pending.from, toSeconds: pending.to,
                                segment: label?.kind, segmentConfidence: label?.confidence))
    }

    deinit {
        analysis?.cancel()
        deadline?.cancel()
    }
}
