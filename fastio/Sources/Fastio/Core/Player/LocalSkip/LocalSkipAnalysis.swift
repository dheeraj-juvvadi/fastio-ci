import Foundation

/// Pure decisions on top of fingerprints and keyframe stats. No I/O.
enum LocalSkipAnalysis {
    static let introMin = 15.0, introMax = 150.0
    static let outroMin = 10.0
    static let minTailAfterCredits = 20.0

    /// The intro of `episode`: audio it shares with other episodes of the season.
    /// Candidates are clustered around the longest; the median edges win.
    static func intro(episode: AudioFingerprint, others: [AudioFingerprint]) -> ClosedRange<Double>? {
        let runs = others.compactMap {
            FingerprintMatcher.longestRun(episode, $0, minSeconds: introMin, maxSeconds: introMax)
        }
        return cluster(runs.map { $0.aStart...$0.aEnd })
    }

    /// Where credits start, from repeated outro audio first, then keyframe looks.
    static func creditsStart(tail: AudioFingerprint?, otherTails: [AudioFingerprint],
                             keyframes: [KeyframeStat], duration: Double) -> Double? {
        guard duration.isFinite, duration > minTailAfterCredits else { return nil }
        var audio: Double?
        if let tail {
            let runs = otherTails.compactMap { FingerprintMatcher.longestRun(tail, $0, minSeconds: outroMin) }
            audio = cluster(runs.map { $0.aStart...$0.aEnd })?.lowerBound
        }
        let video = videoCreditsStart(keyframes, duration: duration)
        let start: Double?
        switch (audio, video) {
        // Audio repeats are the stronger evidence; an earlier credit-looking
        // card within 30 s is the same credits, so take the earlier edge.
        case let (a?, v?): start = abs(a - v) <= 30 ? min(a, v) : a
        case let (a?, nil): start = a
        case let (nil, v?): start = v
        default: start = nil
        }
        guard let start, start.isFinite, start >= 0, duration - start >= minTailAfterCredits else { return nil }
        return start
    }

    /// Earliest credit-like keyframe after which >= 70% of keyframes stay credit-like to the end.
    static func videoCreditsStart(_ frames: [KeyframeStat], duration: Double) -> Double? {
        guard frames.count >= 5 else { return nil }
        var creditLike = 0
        var best: Double?
        for index in stride(from: frames.count - 1, through: 0, by: -1) {
            if frames[index].isCreditLike { creditLike += 1 }
            let count = frames.count - index
            if frames[index].isCreditLike, count >= 5, Double(creditLike) >= 0.7 * Double(count),
               duration - frames[index].time >= minTailAfterCredits {
                best = frames[index].time
            }
        }
        return best
    }

    private static func cluster(_ ranges: [ClosedRange<Double>]) -> ClosedRange<Double>? {
        guard let longest = ranges.max(by: { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }) else { return nil }
        let agreeing = ranges.filter { r in
            let overlap = min(r.upperBound, longest.upperBound) - max(r.lowerBound, longest.lowerBound)
            return overlap >= 0.5 * (longest.upperBound - longest.lowerBound)
        }
        func median(_ values: [Double]) -> Double {
            let s = values.sorted(); return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        let lo = median(agreeing.map(\.lowerBound)), hi = median(agreeing.map(\.upperBound))
        return hi > lo ? lo...hi : nil
    }
}
