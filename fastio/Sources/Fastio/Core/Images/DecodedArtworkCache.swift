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
        var older: String?
        var newer: String?
    }

    private struct Pool {
        let byteLimit: Int
        let entryLimit: Int
        var bytes = 0
        var entries: [String: Entry] = [:]
        private var oldest: String?
        private var newest: String?

        init(byteLimit: Int, entryLimit: Int) {
            self.byteLimit = byteLimit
            self.entryLimit = entryLimit
        }

        mutating func lookup(_ key: String, at now: ContinuousClock.Instant) -> CGImageBox? {
            guard let entry = entries[key] else { return nil }
            if newest == key {
                entries[key]?.touched = now
            } else {
                unlink(entry)
                append(key, box: entry.box, at: now)
            }
            return entry.box
        }

        // Link by key, so touches and evictions stay constant-time without
        // an object per node or a retain cycle between neighboring images.
        private mutating func unlink(_ entry: Entry) {
            if let older = entry.older { entries[older]?.newer = entry.newer }
            else { oldest = entry.newer }
            if let newer = entry.newer { entries[newer]?.older = entry.older }
            else { newest = entry.older }
        }

        private mutating func append(_ key: String, box: CGImageBox, at now: ContinuousClock.Instant) {
            if let newest { entries[newest]?.newer = key }
            else { oldest = key }
            entries[key] = Entry(box: box, touched: now, older: newest, newer: nil)
            newest = key
        }

        mutating func remove(_ key: String) {
            guard let old = entries.removeValue(forKey: key) else { return }
            unlink(old)
            bytes -= old.box.cost
        }

        func hasRoom(for box: CGImageBox) -> Bool {
            entries.count < entryLimit && box.cost <= byteLimit - bytes
        }

        mutating func add(_ box: CGImageBox, key: String, at now: ContinuousClock.Instant) {
            guard box.cost <= byteLimit, entryLimit > 0 else { return }
            while entries.count >= entryLimit || bytes > byteLimit - box.cost {
                guard let oldest else { break }
                remove(oldest)
            }
            bytes += box.cost
            append(key, box: box, at: now)
        }

        mutating func expire(before cutoff: ContinuousClock.Instant) {
            while let oldest, let entry = entries[oldest], entry.touched <= cutoff { remove(oldest) }
        }

        mutating func removeAll() {
            entries.removeAll(keepingCapacity: false)
            bytes = 0
            oldest = nil
            newest = nil
        }
    }

    private let posterThreshold: Int
    private var posters: Pool
    private var backdrops: Pool

    // At most 32 MiB while browsing, enough for a 2560×1440 RGBA backdrop
    // plus a separate poster pool. Larger images remain view-owned only.
    init(posterLimit: Int = 16 * 1024 * 1024, backdropLimit: Int = 16 * 1024 * 1024,
         posterThreshold: Int = 2 * 1024 * 1024, posterCount: Int = 96) {
        self.posterThreshold = posterThreshold
        posters = Pool(byteLimit: posterLimit, entryLimit: posterCount)
        backdrops = Pool(byteLimit: backdropLimit, entryLimit: 1)
    }

    var usage: Usage {
        Usage(posters: posters.bytes, backdrops: backdrops.bytes, count: posters.entries.count + backdrops.entries.count)
    }

    func contains(_ key: String) -> Bool {
        posters.entries[key] != nil || backdrops.entries[key] != nil
    }

    mutating func value(for key: String, at time: ContinuousClock.Instant = .now) -> CGImageBox? {
        posters.lookup(key, at: time) ?? backdrops.lookup(key, at: time)
    }

    mutating func insert(_ box: CGImageBox, for key: String, at time: ContinuousClock.Instant = .now,
                         prefetch: Bool = false) {
        // A nearby row can retain its own frame without evicting a visible
        // poster or the single decoded backdrop from the shared pool.
        if prefetch {
            let room = box.cost <= posterThreshold ? posters.hasRoom(for: box) : backdrops.hasRoom(for: box)
            guard room, !contains(key) else { return }
        }
        posters.remove(key)
        backdrops.remove(key)
        if box.cost <= posterThreshold { posters.add(box, key: key, at: time) }
        else { backdrops.add(box, key: key, at: time) }
    }

    mutating func expire(before cutoff: ContinuousClock.Instant) {
        posters.expire(before: cutoff)
        backdrops.expire(before: cutoff)
    }

    /// ImagePipeline.purgeDecoded calls this on playback suspension and
    /// memory pressure. Release both pools, including their index storage.
    mutating func removeAll() {
        posters.removeAll()
        backdrops.removeAll()
    }
}
