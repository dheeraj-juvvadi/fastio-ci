import Foundation

/// A position is eligible only for the half-open interval in the source
/// index. Preparation order never changes which cue is returned.
struct SceneTimeline: Decodable, Sendable {
    let times: [Double]
    let duration: Double
    let small: Bool

    var valid: Bool {
        !times.isEmpty && times.count <= 65_536 && duration.isFinite && duration > 1 &&
            duration <= 604800 && times[0] >= 0 && times.last! < duration &&
            zip(times, times.dropFirst()).allSatisfy { $0 < $1 }
    }

    func index(at time: Double) -> Int? {
        guard let first = times.first, first >= 0, first <= time, time < duration,
              duration.isFinite, duration <= 604800 else { return nil }
        var left = 0, right = times.count
        while left + 1 < right {
            let mid = (left + right) / 2
            if times[mid] <= time { left = mid } else { right = mid }
        }
        return left
    }

    func cue(_ index: Int) -> Range<Double>? {
        guard times.indices.contains(index) else { return nil }
        let start = times[index], end = index + 1 == times.count ? duration : times[index + 1]
        guard end <= duration else { return nil }
        return Self.interval(from: start, to: end, containing: start)
    }

    func cue(at time: Double) -> Range<Double>? {
        guard let index = index(at: time), let span = cue(index), span.contains(time) else { return nil }
        return span
    }

    /// Validate before constructing a Range. A malformed packet or archive
    /// entry must never silently become an unindexed, single-position hit.
    static func interval(from start: Double, to end: Double, containing time: Double) -> Range<Double>? {
        guard start >= 0, start <= time, time < end, end <= 604800, end - start <= 15 else { return nil }
        return start..<end
    }

    // Split the widest remaining regions across the whole movie. Give one
    // of the first four positions in each group to the current neighborhood.
    func order(around time: Double) -> [Int] {
        guard valid else { return [] }
        var regions = [0..<times.count]
        var wide = [Int](), nearby = [Int]()
        var head = 0
        while head < regions.count {
            let r = regions[head]
            head += 1
            let mid = r.lowerBound + r.count / 2
            wide.append(mid)
            if mid > r.lowerBound { regions.append(r.lowerBound..<mid) }
            if mid + 1 < r.upperBound { regions.append((mid + 1)..<r.upperBound) }
        }
        let center = index(at: time) ?? 0
        for distance in 0..<times.count {
            if center + distance < times.count { nearby.append(center + distance) }
            if distance > 0 && distance <= center { nearby.append(center - distance) }
        }
        var seen = Set<Int>(), result = [Int]()
        var local = 0, far = 0
        while result.count < times.count {
            let near = result.count < 256 && result.count % 4 == 0
            if near {
                while seen.contains(nearby[local]) { local += 1 }
                result.append(nearby[local])
            } else {
                while seen.contains(wide[far]) { far += 1 }
                result.append(wide[far])
            }
            seen.insert(result.last!)
        }
        return result
    }
}
