import Foundation

enum SubtitleOffsetAligner {
    struct Match: Sendable { let delay: Double; let count: Int }
    private struct Fit { let delay: Double; let residuals: [(Double, Int)] }

    /// Constant shifts only. Ambiguous peaks, different cuts and frame-rate drift fail closed.
    static func align(starts: [Double], references: [[Double]]) throws -> Match {
        let source = sample(clean(starts), maximum: 1_200)
        guard source.count >= 40 else { throw SubtitleSyncError.noMatch }
        let fits = try references.prefix(3).compactMap { reference -> Fit? in
            try Task.checkCancellation()
            let reference = clean(reference)
            guard reference.count >= 40 else { return nil }
            var bins = [Int](repeating: 0, count: 12_001)
            var lower = 0
            for time in sample(source, maximum: 400) {
                while lower < reference.count, reference[lower] < time - 600 { lower += 1 }
                var cursor = lower
                while cursor < reference.count, reference[cursor] <= time + 600 {
                    let bin = Int(((reference[cursor] - time) * 10).rounded()) + 6_000
                    if bins.indices.contains(bin) { bins[bin] += 1 }
                    cursor += 1
                }
            }
            var peaks: [(Int, Int)] = []
            for index in bins.indices {
                let votes = bins[max(0, index - 4)...min(12_000, index + 4)].reduce(0, +)
                if votes >= 15 { peaks.append((index, votes)) }
            }
            peaks.sort { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
            var candidates: [Fit] = []
            var chosen: [Int] = []
            for peak in peaks {
                guard !chosen.contains(where: { abs($0 - peak.0) <= 15 }) else { continue }
                chosen.append(peak.0)
                let initial = Double(peak.0 - 6_000) / 10
                let first = fit(source, reference, delay: initial)
                if !first.residuals.isEmpty {
                    let refined = initial + median(first.residuals.map(\.0))
                    candidates.append(fit(source, reference, delay: refined))
                }
                if chosen.count == 12 { break }
            }
            candidates.sort { $0.residuals.count > $1.residuals.count }
            guard let best = candidates.first, reliable(best, sourceCount: source.count) else { return nil }
            if let second = candidates.dropFirst().first,
               Double(second.residuals.count) >= Double(best.residuals.count) * 0.85 { return nil }
            return best
        }
        guard let best = fits.max(by: { $0.residuals.count < $1.residuals.count }),
              !fits.contains(where: { abs($0.delay - best.delay) > 0.4 }) else { throw SubtitleSyncError.noMatch }
        return Match(delay: abs(best.delay) < 0.15 ? 0 : (best.delay * 10).rounded() / 10,
                     count: best.residuals.count)
    }

    private static func fit(_ source: [Double], _ reference: [Double], delay: Double) -> Fit {
        var cursor = 0
        var residuals: [(Double, Int)] = []
        for (index, time) in source.enumerated() {
            let shifted = time + delay
            while cursor < reference.count, reference[cursor] < shifted - 0.4 { cursor += 1 }
            guard cursor < reference.count else { break }
            if cursor + 1 < reference.count,
               abs(reference[cursor + 1] - shifted) < abs(reference[cursor] - shifted) { cursor += 1 }
            if abs(reference[cursor] - shifted) <= 0.4 {
                residuals.append((reference[cursor] - shifted, min(2, index * 3 / source.count)))
                cursor += 1 // One reference cue must not match multiple source cues.
            }
        }
        return Fit(delay: delay, residuals: residuals)
    }

    private static func reliable(_ fit: Fit, sourceCount: Int) -> Bool {
        guard abs(fit.delay) <= 600, fit.residuals.count >= 25,
              Double(fit.residuals.count) / Double(sourceCount) >= 0.6,
              median(fit.residuals.map { abs($0.0) }) <= 0.18 else { return false }
        var thirds: [Double] = []
        for third in 0..<3 {
            let residuals = fit.residuals.filter { $0.1 == third }.map(\.0)
            guard residuals.count >= max(5, sourceCount / 6) else { return false }
            thirds.append(median(residuals))
        }
        return (thirds.max() ?? 0) - (thirds.min() ?? 0) <= 0.25
    }

    private static func clean(_ times: [Double]) -> [Double] {
        var result: [Double] = []
        for time in times.filter({ $0.isFinite && $0 >= 0 && $0 <= 360_000 }).sorted() {
            if time - (result.last ?? -1) >= 0.05 { result.append(time) }
        }
        return result
    }

    private static func sample(_ times: [Double], maximum: Int) -> [Double] {
        guard times.count > maximum else { return times }
        return (0..<maximum).map { times[$0 * (times.count - 1) / (maximum - 1)] }
    }

    private static func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
}
