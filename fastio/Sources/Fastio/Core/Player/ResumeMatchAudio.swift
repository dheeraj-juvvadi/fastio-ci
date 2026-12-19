import Foundation

/// The reference spans six seconds, plus a separate three-second confirmation.
/// Both clips are inside the same playback, away from the opening and credits.
/// The PCM buffers exist only while building the two compact chroma sequences.
struct ResumeMatchPrint: Codable, Equatable, Sendable {
    let reference: [UInt32]
    let confirmation: [UInt32]

    var usable: Bool {
        guard reference.count == 42, confirmation.count == 18,
              ResumeMatchAudio.distinct(reference), ResumeMatchAudio.distinct(confirmation) else { return false }
        // A repeating motif across the two clips cannot verify its own offset.
        return ResumeMatchAudio.candidates(reference, sample: confirmation, start: 0).isEmpty
    }
}

enum ResumeMatchAudio {
    typealias Read = @Sendable (_ start: Double) async -> Data?
    static let referenceStart = 2.5
    static let confirmationStart = 14.0
    private static let hop = AudioFingerprint.frameDuration

    /// Match a stable container track on both copies. This never changes the
    /// player's selected track. A reordered or dubbed track may fail to match.
    static func reader(_ source: SeekAudioInput) -> Read {
        { start in
            await SeekAudioReader.read(source, track: 1, start: start)
        }
    }

    /// Only accept the exact mono, PCM16, three-second WAV written by
    /// SeekAudioReader. Average the covered source samples on downsampling.
    static func samples(_ wav: Data) -> [Float]? {
        guard (48044...288044).contains(wav.count), !Task.isCancelled else { return nil }
        return wav.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Float]? in
            func word(_ i: Int) -> Int { Int(raw[i]) | (Int(raw[i + 1]) << 8) }
            func field(_ i: Int) -> Int { word(i) | (word(i + 2) << 16) }
            let rate = field(24)
            guard field(0) == 0x46464952, field(4) == raw.count - 8,
                  field(8) == 0x45564157, field(12) == 0x20746d66, field(16) == 16,
                  word(20) == 1, word(22) == 1, (8000...48000).contains(rate),
                  field(28) == rate * 2, word(32) == 2, word(34) == 16,
                  field(36) == 0x61746164, field(40) == raw.count - 44,
                  raw.count == 44 + rate * 6 else { return nil }
            let n = 3 * Int(AudioFingerprint.sampleRate)
            let scale = Double(rate) / AudioFingerprint.sampleRate
            var samples = [Float](repeating: 0, count: n)
            for i in 0..<n {
                if i % 2048 == 0, Task.isCancelled { return nil }
                let low = Double(i) * scale, high = Double(i + 1) * scale
                let stop = min(3 * rate, Int(high.rounded(.up)))
                var sum = 0.0
                for index in Int(low)..<stop {
                    let overlap = min(high, Double(index + 1)) - max(low, Double(index))
                    let pcm = Int16(truncatingIfNeeded: word(44 + index * 2))
                    sum += Double(pcm) * overlap
                }
                samples[i] = Float(sum / (scale * 32768))
            }
            return samples
        }
    }

    private static func fingerprint(_ start: Double, blocks: Int = 1, read: Read) async -> [UInt32]? {
        let builder = AudioFingerprintBuilder()
        for block in 0..<blocks {
            guard !Task.isCancelled, let wav = await read(start + Double(block * 3)),
                  let signal = samples(wav), !Task.isCancelled else { return nil }
            builder.append(samples: signal)
        }
        return builder.finish().hashes
    }

    static func capture(at position: Double, read: Read) async -> ResumeMatchPrint? {
        guard let reference = await fingerprint(position + referenceStart, blocks: 2, read: read),
              distinct(reference),
              let confirmation = await fingerprint(position + confirmationStart, read: read) else { return nil }
        let print = ResumeMatchPrint(reference: reference, confirmation: confirmation)
        return print.usable && !Task.isCancelled ? print : nil
    }

    /// Three overlapping searches cover local shifts of about six seconds
    /// either way. An optional duration difference is a fourth hypothesis only.
    /// The second independent clip must measure the same shift within one hop.
    static func offset(_ print: ResumeMatchPrint, at position: Double, durationHint: Double?,
                       read: Read) async -> Double? {
        guard print.usable, position.isFinite, position > 0 else { return nil }
        var probes = [0.0, -4, 4]
        if let delta = durationHint, delta.isFinite, (6...60).contains(abs(delta)) { probes.append(delta) }
        var matches: [Candidate] = []
        for probe in probes {
            let relative = 4 + probe
            guard let sample = await fingerprint(position + relative, read: read) else { return nil }
            matches += candidates(print.reference, sample: sample, start: relative - referenceStart)
        }
        guard let shift = unique(matches), abs(shift) >= 0.5, abs(shift) <= 60,
              let sample = await fingerprint(position + confirmationStart + shift, read: read),
              let verified = unique(candidates(print.confirmation, sample: sample, start: shift)),
              abs(verified - shift) <= hop + 0.001, !Task.isCancelled else { return nil }
        return (shift + verified) / 2
    }

    struct Candidate: Sendable {
        let offset: Double
        let cost: Double
    }

    /// Silence is encoded as zero by AudioFingerprintBuilder. Require changing
    /// pitch classes across the clip, including within every matched overlap.
    static func distinct(_ hashes: [UInt32]) -> Bool {
        let audible = hashes.filter { $0 != 0 }
        guard audible.count >= 12, audible.count * 5 >= hashes.count * 4,
              Set(audible).count >= 8 else { return false }
        var change = 0
        for i in 4..<audible.count { change += (audible[i] ^ audible[i - 4]).nonzeroBitCount }
        return change >= (audible.count - 4) * 6
    }

    /// Compare every feasible alignment, including partial edge overlaps. A
    /// loose pool also retains near competitors for the ambiguity check below.
    static func candidates(_ reference: [UInt32], sample: [UInt32], start: Double) -> [Candidate] {
        guard (18...42).contains(reference.count), sample.count == 18, distinct(sample) else { return [] }
        var result = [Candidate]()
        for shift in (12 - sample.count)...(reference.count - 12) {
            let lower = max(0, -shift), upper = min(sample.count, reference.count - shift)
            var errors = 0, strong = 0
            var overlap = [UInt32]()
            for i in lower..<upper {
                let old = reference[i + shift], new = sample[i]
                guard old != 0, new != 0 else { continue }
                let distance = (old ^ new).nonzeroBitCount
                errors += distance
                if distance <= 6 { strong += 1 }
                overlap.append(old)
            }
            guard distinct(overlap), strong * 4 >= overlap.count * 3 else { continue }
            let mean = Double(errors) / Double(overlap.count)
            guard mean <= 5.5 else { continue }
            let cost = mean + Double(sample.count - overlap.count) * 0.075
            result.append(Candidate(offset: start - Double(shift) * hop, cost: cost))
        }
        return result
    }

    static func unique(_ candidates: [Candidate]) -> Double? {
        guard let best = candidates.min(by: { $0.cost < $1.cost }), best.cost <= 3.75 else { return nil }
        guard !candidates.contains(where: {
            abs($0.offset - best.offset) > 2 * hop + 0.001 && $0.cost <= max(3.75, best.cost + 2)
        }) else { return nil }
        return best.offset
    }
}
