import Foundation

/// Finds the longest stretch of the same audio in two fingerprints, at any
/// relative offset. O(a·b) popcounts: ~23 M for two 10-minute windows, run on
/// the detector actor, never on the main thread.
enum FingerprintMatcher {
    struct Run: Equatable, Sendable {
        var aStart: Double, aEnd: Double, bStart: Double, bEnd: Double
        var length: Double { aEnd - aStart }
    }

    static let maxBitErrors = 10
    static let window = 16          // ~2 s
    static let needInWindow = 10

    static func longestRun(_ a: AudioFingerprint, _ b: AudioFingerprint, minSeconds: Double,
                           maxSeconds: Double = .infinity) -> Run? {
        let ha = a.hashes, hb = b.hashes
        guard ha.count >= window, hb.count >= window else { return nil }
        let minFrames = Int((minSeconds / AudioFingerprint.frameDuration).rounded(.up))
        // counts[d + hb.count - 1]: matches when a[i] aligns with b[i - d].
        var counts = [Int](repeating: 0, count: ha.count + hb.count - 1)
        ha.withUnsafeBufferPointer { pa in
            hb.withUnsafeBufferPointer { pb in
                counts.withUnsafeMutableBufferPointer { c in
                    let shift = pb.count - 1
                    for i in 0..<pa.count {
                        let x = pa[i]
                        if x == 0 { continue }
                        for j in 0..<pb.count {
                            let y = pb[j]
                            if y != 0, (x ^ y).nonzeroBitCount <= maxBitErrors { c[i - j + shift] += 1 }
                        }
                    }
                }
            }
        }
        // Strongest offsets, neighbours suppressed (±3 frames is one alignment).
        var candidates: [Int] = []
        let order = counts.indices.filter { counts[$0] >= max(needInWindow, minFrames / 2) }
            .sorted { counts[$0] > counts[$1] }
        for index in order where !candidates.contains(where: { abs($0 - index) <= 3 }) {
            candidates.append(index)
            if candidates.count == 5 { break }
        }
        var best: (from: Int, to: Int, d: Int)?
        for index in candidates {
            let d = index - (hb.count - 1)
            guard let run = run(ha, hb, offset: d) else { continue }
            if best == nil || run.to - run.from > best!.to - best!.from { best = (run.from, run.to, d) }
        }
        guard let best, best.to - best.from >= minFrames else { return nil }
        // Hamming tolerance already admits frames whose window runs partly past
        // the shared audio, so the run's end frame is the edge; adding the full
        // hash span overshoots by about a second.
        let run = Run(aStart: a.time(ofFrame: best.from), aEnd: a.time(ofFrame: best.to),
                      bStart: b.time(ofFrame: best.from - best.d), bEnd: b.time(ofFrame: best.to - best.d))
        return run.length <= maxSeconds ? run : nil
    }

    /// Longest smoothed run at one alignment, in a-frame indices [from, to).
    private static func run(_ a: [UInt32], _ b: [UInt32], offset d: Int) -> (from: Int, to: Int)? {
        let lo = max(0, d), hi = min(a.count, b.count + d)
        guard hi - lo >= window else { return nil }
        var hit = [Bool](repeating: false, count: hi - lo)
        for i in lo..<hi {
            let x = a[i], y = b[i - d]
            hit[i - lo] = x != 0 && y != 0 && (x ^ y).nonzeroBitCount <= maxBitErrors
        }
        var sum = hit[0..<window].reduce(0) { $0 + ($1 ? 1 : 0) }
        var bestFrom = -1, bestTo = -1, runFrom = -1
        for k in 0...(hit.count - window) {
            if k > 0 { sum += (hit[k + window - 1] ? 1 : 0) - (hit[k - 1] ? 1 : 0) }
            if sum >= needInWindow {
                if runFrom < 0 { runFrom = k }
                let to = k + window
                if to - runFrom > bestTo - bestFrom { bestFrom = runFrom; bestTo = to }
            } else { runFrom = -1 }
        }
        guard bestFrom >= 0 else { return nil }
        // Trim the window's soft edges to the first and last real hit.
        while bestFrom < bestTo, !hit[bestFrom] { bestFrom += 1 }
        while bestTo > bestFrom, !hit[bestTo - 1] { bestTo -= 1 }
        return bestTo > bestFrom ? (lo + bestFrom, lo + bestTo) : nil
    }
}
