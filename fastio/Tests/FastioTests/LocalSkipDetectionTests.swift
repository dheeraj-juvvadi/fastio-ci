import XCTest
@testable import Fastio

/// Synthetic fixtures: deterministic chord sequences (not pure tones, so chroma
/// changes the way music does), spliced so episodes share an intro or outro.
final class LocalSkipDetectionTests: XCTestCase {
    private struct RNG {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 33
        }
        mutating func unit() -> Float { Float(next() % 1_000_000) / 1_000_000 }
    }

    private static let rate = AudioFingerprint.sampleRate

    private static func music(_ seconds: Double, seed: UInt64, gain: Float = 0.3) -> [Float] {
        var rng = RNG(state: seed)
        let n = Int(seconds * rate), chord = Int(0.5 * rate)
        var out = [Float](repeating: 0, count: n)
        var i = 0
        while i < n {
            let freqs = (0..<3).map { _ in 440 * pow(2, Double(Int(rng.next() % 36) + 48 - 69) / 12) }
            let end = min(n, i + chord)
            for k in i..<end {
                let t = Double(k) / rate
                var v = 0.0
                for f in freqs { v += sin(2 * .pi * f * t) + 0.3 * sin(4 * .pi * f * t) }
                out[k] = Float(v / 4) * gain
            }
            i = end
        }
        return out
    }

    private static func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * rate)) }

    private static func noisy(_ samples: [Float], gain: Float, noise: Float, seed: UInt64) -> [Float] {
        var rng = RNG(state: seed)
        return samples.map { $0 * gain + (rng.unit() * 2 - 1) * noise }
    }

    private static func fingerprint(_ samples: [Float], start: Double = 0) -> AudioFingerprint {
        let builder = AudioFingerprintBuilder(start: start)
        // Feed in uneven chunks, the way a pipe delivers them.
        var i = 0, chunk = 3001
        while i < samples.count {
            builder.append(samples: Array(samples[i..<min(samples.count, i + chunk)]))
            i += chunk; chunk = chunk == 3001 ? 7919 : 3001
        }
        return builder.finish()
    }

    func testSharedIntroIsFoundAtDifferentOffsets() {
        let intro = Self.music(30, seed: 99)
        let a = Self.fingerprint(Self.music(20, seed: 1) + intro + Self.music(60, seed: 2))
        let b = Self.fingerprint(Self.music(45, seed: 3) + intro + Self.music(40, seed: 4))
        let found = LocalSkipAnalysis.intro(episode: a, others: [b])
        XCTAssertNotNil(found)
        XCTAssertEqual(found?.lowerBound ?? -1, 20, accuracy: 1.0)
        XCTAssertEqual(found?.upperBound ?? -1, 50, accuracy: 1.0)
        let reverse = LocalSkipAnalysis.intro(episode: b, others: [a])
        XCTAssertEqual(reverse?.lowerBound ?? -1, 45, accuracy: 1.0)
        XCTAssertEqual(reverse?.upperBound ?? -1, 75, accuracy: 1.0)
    }

    func testIntroSurvivesGainChangeAndNoise() {
        let intro = Self.music(40, seed: 7)
        let a = Self.fingerprint(Self.music(10, seed: 11) + intro + Self.music(50, seed: 12))
        let b = Self.fingerprint(Self.music(70, seed: 13) + Self.noisy(intro, gain: 0.5, noise: 0.01, seed: 5)
                                 + Self.music(20, seed: 14))
        let found = LocalSkipAnalysis.intro(episode: a, others: [b])
        XCTAssertEqual(found?.lowerBound ?? -1, 10, accuracy: 1.5)
        XCTAssertEqual(found?.upperBound ?? -1, 50, accuracy: 1.5)
    }

    func testEpisodesWithoutSharedAudioHaveNoIntro() {
        let a = Self.fingerprint(Self.music(90, seed: 21))
        let b = Self.fingerprint(Self.music(90, seed: 22))
        XCTAssertNil(LocalSkipAnalysis.intro(episode: a, others: [b]))
    }

    func testSharedSilenceIsNotAnIntro() {
        let a = Self.fingerprint(Self.music(20, seed: 31) + Self.silence(40) + Self.music(30, seed: 32))
        let b = Self.fingerprint(Self.music(35, seed: 33) + Self.silence(40) + Self.music(30, seed: 34))
        XCTAssertNil(LocalSkipAnalysis.intro(episode: a, others: [b]))
    }

    func testThreeEpisodesAgreeOnTheMedianEdges() {
        let intro = Self.music(25, seed: 41)
        let a = Self.fingerprint(Self.music(5, seed: 42) + intro + Self.music(40, seed: 43))
        let b = Self.fingerprint(Self.music(30, seed: 44) + intro + Self.music(20, seed: 45))
        let c = Self.fingerprint(intro + Self.music(50, seed: 46))
        let found = LocalSkipAnalysis.intro(episode: a, others: [b, c])
        XCTAssertEqual(found?.lowerBound ?? -1, 5, accuracy: 1.0)
        XCTAssertEqual(found?.upperBound ?? -1, 30, accuracy: 1.0)
    }

    func testRepeatedOutroAudioMarksCredits() {
        let outro = Self.music(30, seed: 51)
        // Tail windows start at different media times; times stay absolute.
        let tail = Self.fingerprint(Self.music(40, seed: 52) + outro + Self.music(5, seed: 53), start: 1200)
        let other = Self.fingerprint(Self.music(15, seed: 54) + outro, start: 1300)
        let start = LocalSkipAnalysis.creditsStart(tail: tail, otherTails: [other], keyframes: [], duration: 1275)
        XCTAssertEqual(start ?? -1, 1240, accuracy: 1.0)
    }

    func testFingerprintEncodingRoundTripsAndRejectsCorruption() {
        let fp = Self.fingerprint(Self.music(12, seed: 61), start: 33.5)
        XCTAssertFalse(fp.hashes.isEmpty)
        let data = fp.encoded()
        XCTAssertEqual(AudioFingerprint(encoded: data), fp)
        XCTAssertNil(AudioFingerprint(encoded: data.dropLast(3)))
        var wrong = data; wrong[3] = 99
        XCTAssertNil(AudioFingerprint(encoded: wrong))
    }

    func testPCMAndFloatInputsAgree() {
        let samples = Self.music(8, seed: 71)
        var pcm = Data(capacity: samples.count * 2)
        for s in samples {
            let v = Int16(max(-32768, min(32767, (s * 32768).rounded())))
            pcm.append(UInt8(truncatingIfNeeded: v)); pcm.append(UInt8(truncatingIfNeeded: v >> 8))
        }
        let builder = AudioFingerprintBuilder()
        builder.append(pcm16: pcm.prefix(10001)); builder.append(pcm16: pcm.dropFirst(10001))
        let fromPCM = builder.finish().hashes, fromFloat = Self.fingerprint(samples).hashes
        XCTAssertEqual(fromPCM.count, fromFloat.count)
        let close = zip(fromPCM, fromFloat).filter { ($0 ^ $1).nonzeroBitCount <= 2 }.count
        XCTAssertGreaterThan(Double(close), 0.95 * Double(fromFloat.count))
    }

    func testKeyframeMetadataParses() {
        let text = """
        frame:0    pts:0       pts_time:0
        lavfi.signalstats.YMIN=16
        lavfi.signalstats.YAVG=121.96
        lavfi.signalstats.YMAX=233
        lavfi.signalstats.YDIF=0
        frame:1    pts:2000000 pts_time:2
        lavfi.signalstats.YAVG=0
        lavfi.signalstats.YMAX=0
        lavfi.signalstats.YDIF=9.9375
        frame:2    pts:4000000 pts_time:4
        """
        let frames = KeyframeSignals.parse(text, offset: 100)
        XCTAssertEqual(frames.map(\.time), [100, 102])
        XCTAssertEqual(frames[0].yavg, 121.96, accuracy: 0.001)
        XCTAssertFalse(frames[0].isCreditLike)
        XCTAssertTrue(frames[1].isBlack)
    }

    private static func frames(from: Double, to: Double, credits: Double, every interrupt: Int = 0) -> [KeyframeStat] {
        var out: [KeyframeStat] = []
        var index = 0
        for t in stride(from: from, to: to, by: 2) {
            let inCredits = t >= credits && !(interrupt > 0 && index % interrupt == 0)
            out.append(inCredits ? KeyframeStat(time: t, yavg: 20, ymax: 235, ydif: 3)
                                 : KeyframeStat(time: t, yavg: 110, ymax: 230, ydif: 12))
            index += 1
        }
        return out
    }

    func testTextHeavyTailMarksCredits() {
        let start = LocalSkipAnalysis.creditsStart(tail: nil, otherTails: [],
            keyframes: Self.frames(from: 1000, to: 1300, credits: 1210), duration: 1300)
        XCTAssertEqual(start ?? -1, 1210, accuracy: 0.01)
    }

    func testCreditsTolerateOccasionalBrightCards() {
        let start = LocalSkipAnalysis.creditsStart(tail: nil, otherTails: [],
            keyframes: Self.frames(from: 1000, to: 1300, credits: 1210, every: 5), duration: 1300)
        XCTAssertNotNil(start)
        XCTAssertEqual(start ?? -1, 1212, accuracy: 2.01)
    }

    func testNoCreditsWhenTooCloseToTheEndOrNeverDark() {
        XCTAssertNil(LocalSkipAnalysis.creditsStart(tail: nil, otherTails: [],
            keyframes: Self.frames(from: 1000, to: 1300, credits: 1290), duration: 1300))
        XCTAssertNil(LocalSkipAnalysis.creditsStart(tail: nil, otherTails: [],
            keyframes: Self.frames(from: 1000, to: 1300, credits: 9999), duration: 1300))
    }

    private func segment(_ start: Double, _ end: Double, _ kind: String, _ provider: String = "introdb") -> SkipSegment {
        SkipSegment(start: start, end: end, kind: kind, provider: provider)
    }

    func testLocalSegmentsFromAnalysis() {
        let local = SkipSegment.local(intro: (start: 20, end: 50), creditsStart: 1240, duration: 1300)
        XCTAssertEqual(local, [segment(20, 50, "intro", "local"), segment(1240, 1300, "outro", "local")])
        XCTAssertEqual(local.map(\.label), ["Intro", "Outro"])
        XCTAssertTrue(SkipSegment.local(intro: nil, creditsStart: 1400, duration: 1300).isEmpty)
        XCTAssertTrue(SkipSegment.local(intro: (start: 50, end: 20), creditsStart: nil, duration: 1300).isEmpty)
    }

    func testOnlineSegmentsWinPerKind() {
        let online = [segment(30, 60, "intro"), segment(0, 25, "recap")]
        let local = SkipSegment.local(intro: (start: 31, end: 59), creditsStart: 1240, duration: 1300)
        let merged = SkipSegment.merging(online: online, local: local)
        XCTAssertEqual(merged, [segment(0, 25, "recap"), segment(30, 60, "intro"), segment(1240, 1300, "outro", "local")])
    }

    func testLocalFillsGapsButNeverOverlaps() {
        let online = [segment(1200, 1300, "recap")]
        let local = SkipSegment.local(intro: (start: 20, end: 50), creditsStart: 1240, duration: 1300)
        XCTAssertEqual(SkipSegment.merging(online: online, local: local),
                       [segment(20, 50, "intro", "local"), segment(1200, 1300, "recap")])
        XCTAssertEqual(SkipSegment.merging(online: [], local: local), local)
    }

    func testLocalDetectionSettingDefaultsOnAndKeepsStoredEncoding() throws {
        let stored = try JSONEncoder().encode(SkipSourceSettings())
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("localDetection"))
        let decoded = try JSONDecoder().decode(SkipSourceSettings.self,
            from: Data(#"{"introDBAddress":"","animeSkipEnabled":false,"animeSkipClientID":""}"#.utf8))
        XCTAssertTrue(decoded.localDetection)
        var off = decoded; off.localDetectionEnabled = false
        XCTAssertFalse(off.localDetection)
    }
}
