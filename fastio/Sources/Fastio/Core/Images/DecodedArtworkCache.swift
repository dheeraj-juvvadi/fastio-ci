import Foundation

/// Actor-owned, strictly bounded decoded images. A large slide can evict
/// another slide, never the thumbnail rows that sit underneath it.
struct DecodedArtworkCache {
    struct Usage: Equatable {
        let posters: Int
        let backdrops: Int
        let count: Int

        var bytes: Int { posters + backdrops }
    }

    private struct Entry {
        let box: CGImageBox
        var touched: ContinuousClock.Instant
    }

    private struct Pool {
        let byteLimit: Int
        let entryLimit: Int
        var bytes = 0
        var entries: [String: Entry] = [:]

        mutating func lookup(_ key: String, at now: ContinuousClock.Instant) -> CGImageBox? {
            guard let box = entries[key]?.box else { return nil }
            entries[key]?.touched = now
            return box
        }

        mutating func remove(_ key: String) {
            if let old = entries.removeValue(forKey: key) { bytes -= old.box.cost }
        }

        mutating func add(_ box: CGImageBox, key: String, at now: ContinuousClock.Instant) {
            guard box.cost <= byteLimit, entryLimit > 0 else { return }
            while entries.count >= entryLimit || bytes > byteLimit - box.cost {
                guard let oldest = entries.min(by: { $0.value.touched < $1.value.touched }) else { break }
                remove(oldest.key)
            }
            bytes += box.cost
            entries[key] = Entry(box: box, touched: now)
        }

        mutating func expire(before cutoff: ContinuousClock.Instant) {
            for key in entries.compactMap({ $0.value.touched <= cutoff ? $0.key : nil }) { remove(key) }
        }
    }

    private let posterThreshold: Int
    private var posters: Pool
    private var backdrops: Pool

    init(posterLimit: Int = 24 * 1024 * 1024, backdropLimit: Int = 24 * 1024 * 1024,
         posterThreshold: Int = 2 * 1024 * 1024, posterCount: Int = 128) {
        self.posterThreshold = posterThreshold
        posters = Pool(byteLimit: posterLimit, entryLimit: posterCount)
        backdrops = Pool(byteLimit: backdropLimit, entryLimit: 1)
    }

    var usage: Usage {
        Usage(posters: posters.bytes, backdrops: backdrops.bytes, count: posters.entries.count + backdrops.entries.count)
    }

    mutating func value(for key: String, at time: ContinuousClock.Instant = .now) -> CGImageBox? {
        posters.lookup(key, at: time) ?? backdrops.lookup(key, at: time)
    }

    mutating func insert(_ box: CGImageBox, for key: String, at time: ContinuousClock.Instant = .now) {
        posters.remove(key)
        backdrops.remove(key)
        if box.cost <= posterThreshold { posters.add(box, key: key, at: time) }
        else { backdrops.add(box, key: key, at: time) }
    }

    mutating func expire(before cutoff: ContinuousClock.Instant) {
        posters.expire(before: cutoff)
        backdrops.expire(before: cutoff)
    }

    mutating func removeAll() {
        posters.entries.removeAll()
        backdrops.entries.removeAll()
        posters.bytes = 0
        backdrops.bytes = 0
    }
}
