import Accelerate
import Foundation

/// A chromaprint-like audio fingerprint computed on this Mac. One 32-bit
/// sub-fingerprint per hop (~0.124 s) from 12-bin chroma; 0 marks silence and
/// never matches, so shared silence between episodes cannot look like an intro.
struct AudioFingerprint: Codable, Equatable, Sendable {
    static let sampleRate = 11025.0
    static let frameSize = 4096
    static let hop = 1365
    static let frameDuration = Double(hop) / sampleRate
    static let version = 1

    /// Media time of sub-fingerprint 0.
    var start: Double
    var hashes: [UInt32]

    func time(ofFrame index: Int) -> Double { start + Double(index) * Self.frameDuration }
    var end: Double { time(ofFrame: hashes.count) }

    /// Compact on-disk form: magic, version, start, count, little-endian hashes.
    func encoded() -> Data {
        var data = Data("FPv".utf8)
        data.append(UInt8(Self.version))
        var s = start.bitPattern.littleEndian
        withUnsafeBytes(of: &s) { data.append(contentsOf: $0) }
        var n = UInt32(hashes.count).littleEndian
        withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }
        hashes.withUnsafeBufferPointer { buffer in
            for h in buffer { var v = h.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        }
        return data
    }

    init(start: Double, hashes: [UInt32]) { self.start = start; self.hashes = hashes }

    init?(encoded data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 16, bytes[0] == 0x46, bytes[1] == 0x50, bytes[2] == 0x76,
              Int(bytes[3]) == Self.version else { return nil }
        func u64(_ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(bytes[at + $1]) << (8 * UInt64($1)) } }
        func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[at + $1]) << (8 * UInt32($1)) } }
        let start = Double(bitPattern: u64(4))
        let count = Int(u32(12))
        guard start.isFinite, start >= 0, count <= 200_000, bytes.count == 16 + count * 4 else { return nil }
        self.start = start
        self.hashes = (0..<count).map { u32(16 + $0 * 4) }
    }
}

/// Streams mono 11025 Hz samples into sub-fingerprints. Memory is bounded: one
/// frame of pending samples, five chroma vectors, and the output hashes.
final class AudioFingerprintBuilder {
    private static let n = AudioFingerprint.frameSize
    private static let silenceRMS: Float = 0.003   // about -50 dBFS
    private let setup: FFTSetup
    private let window: [Float]
    private let binChroma: [Int]                   // -1 when outside 28–3520 Hz
    private var pending: [Float] = []
    private var carry: UInt8?
    private var frame: [Float]
    private var real: [Float]
    private var imag: [Float]
    private var power: [Float]
    private var ring: [[Float]] = []               // last 5 chroma vectors
    private var ringSilent: [Bool] = []
    private(set) var hashes: [UInt32] = []
    let start: Double

    init(start: Double = 0) {
        let n = Self.n
        self.start = start
        setup = vDSP_create_fftsetup(vDSP_Length(12), FFTRadix(kFFTRadix2))!
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        frame = [Float](repeating: 0, count: n)
        real = [Float](repeating: 0, count: n / 2)
        imag = [Float](repeating: 0, count: n / 2)
        power = [Float](repeating: 0, count: n / 2)
        binChroma = (0..<(n / 2)).map { bin in
            let f = Double(bin) * AudioFingerprint.sampleRate / Double(n)
            guard f >= 28, f <= 3520 else { return -1 }
            let note = 12 * log2(f / 440) + 69
            return ((Int(note.rounded()) % 12) + 12) % 12
        }
        pending.reserveCapacity(n + 16384)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Appends signed 16-bit little-endian mono PCM. Pipe reads can split a
    /// sample, so an odd trailing byte is carried into the next chunk;
    /// dropping it would put every later sample a byte out of phase.
    func append(pcm16 data: Data) {
        data.withUnsafeBytes { raw in
            var i = 0
            if let lo = carry, raw.count > 0 {
                pending.append(Float(Int16(bitPattern: UInt16(lo) | UInt16(raw[0]) << 8)) / 32768)
                carry = nil
                i = 1
            }
            while i + 1 < raw.count {
                let lo = UInt16(raw[i]), hi = UInt16(raw[i + 1])
                pending.append(Float(Int16(bitPattern: lo | hi << 8)) / 32768)
                i += 2
            }
            if i < raw.count { carry = raw[i] }
        }
        drain()
    }

    func append(samples: [Float]) { pending.append(contentsOf: samples); drain() }

    func finish() -> AudioFingerprint { AudioFingerprint(start: start, hashes: hashes) }

    private func drain() {
        let n = Self.n, hop = AudioFingerprint.hop
        var offset = 0
        while pending.count - offset >= n {
            process(at: offset)
            offset += hop
        }
        if offset > 0 { pending.removeFirst(offset) }
    }

    private func process(at offset: Int) {
        let n = Self.n
        pending.withUnsafeBufferPointer { p in
            frame.withUnsafeMutableBufferPointer { f in
                vDSP_vmul(p.baseAddress! + offset, 1, window, 1, f.baseAddress!, 1, vDSP_Length(n))
            }
        }
        var rms: Float = 0
        pending.withUnsafeBufferPointer { p in vDSP_rmsqv(p.baseAddress! + offset, 1, &rms, vDSP_Length(n)) }
        real.withUnsafeMutableBufferPointer { r in
            imag.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                frame.withUnsafeBufferPointer { f in
                    f.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, vDSP_Length(12), FFTDirection(FFT_FORWARD))
                power.withUnsafeMutableBufferPointer { pw in vDSP_zvmags(&split, 1, pw.baseAddress!, 1, vDSP_Length(n / 2)) }
            }
        }
        var chroma = [Float](repeating: 0, count: 12)
        for bin in 1..<(n / 2) where binChroma[bin] >= 0 { chroma[binChroma[bin]] += power[bin] }
        let norm = sqrt(chroma.reduce(0) { $0 + $1 * $1 })
        if norm > 0 { for b in 0..<12 { chroma[b] /= norm } }
        ring.append(chroma)
        ringSilent.append(rms < Self.silenceRMS || norm == 0)
        if ring.count > 5 { ring.removeFirst(); ringSilent.removeFirst() }
        if ring.count == 5 { hashes.append(hash()) }
    }

    private func hash() -> UInt32 {
        if ringSilent.contains(true) { return 0 }
        var s = [Float](repeating: 0, count: 12), s2 = s
        for b in 0..<12 {
            s[b] = (ring[0][b] + ring[1][b] + ring[2][b]) / 3
            s2[b] = (ring[2][b] + ring[3][b] + ring[4][b]) / 3
        }
        var h: UInt32 = 0
        for b in 0..<12 where s[b] > s[(b + 1) % 12] { h |= 1 << UInt32(b) }
        for b in 0..<12 where s2[b] > s[b] + 0.02 { h |= 1 << UInt32(12 + b) }
        for b in 0..<8 where s[b] + s[(b + 4) % 12] > s[(b + 2) % 12] + s[(b + 7) % 12] { h |= 1 << UInt32(24 + b) }
        return h == 0 ? 1 : h
    }
}
