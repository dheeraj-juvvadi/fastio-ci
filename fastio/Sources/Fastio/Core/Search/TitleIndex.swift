import Combine
import CryptoKit
import Foundation

/// Every title Fastio has already been shown, kept so search can answer before
/// any addon does. Rows remember which addon listed them and are only returned
/// to a profile that has that addon enabled.
final class TitleIndex: @unchecked Sendable {
    static let shared = TitleIndex(file: defaultFile)

    struct Row: Codable, Sendable {
        var item: MediaItem
        /// A hash, because a configured addon's address can hold its key.
        let source: String
        /// Best place the addon listed it: lower is more prominent.
        var rank: Int
    }

    static let capacity = 20_000
    static let searchRank = 5_000

    private struct Identity: Hashable, Sendable {
        let id: String
        let type: MediaType

        init(_ item: MediaItem) {
            id = item.id
            type = item.type
        }
    }

    private struct Place: Hashable {
        let source, group: UInt16
    }

    // Fold outside the lock. Even a full disk load keeps just one temporary
    // byte buffer, rather than a separate array alive for every title.
    private struct Batch {
        struct Entry {
            let row: Row
            let range: Range<Int>
            let start: UInt8
            let initials: UInt32
        }

        var entries: [Entry] = []
        var bytes: [UInt8] = []

        mutating func append(_ row: Row, skippingEmpty: Bool = false) {
            let key = TitleMatcher.fold(row.item.name)
            if skippingEmpty && key.count <= 1 { return }
            let offset = bytes.count
            bytes.append(contentsOf: key)
            entries.append(Entry(row: row, range: offset..<bytes.count,
                                 start: UInt8(TitleMatcher.start(of: key)), initials: TitleMatcher.initialMask(key)))
        }
    }

    private struct Catalog: Sendable {
        // Search touches the wide rows only when materializing results.
        var rows: [Row] = []
        var bytes: [UInt8] = []
        var offsets: [Int32] = []
        var lengths: [Int32] = []
        var starts: [UInt8] = []
        var initials: [UInt32] = []
        var sourceTable: [String: UInt16] = [:]
        var sourceIDs: [UInt16] = []
        var ranks: [Int] = []
        var years: [Int] = []

        // The first row for an identity is its stable group number. Link its
        // other sources so only selected titles need a second look for details.
        var firstRow: [Identity: UInt16] = [:]
        var groups: [UInt16] = []
        var next: [UInt16] = []

        func range(_ i: Int) -> Range<Int> {
            let start = Int(offsets[i])
            return start..<(start + Int(lengths[i]))
        }

        // A rename appends a replacement key without shifting later rows.
        // Reclaim dead ranges in bulk to keep repeated updates amortized linear.
        private var staleBytes = 0

        mutating func storeKey(_ entry: Batch.Entry, from batch: Batch, at i: Int) -> Bool {
            let length = entry.range.count
            guard length <= Int(Int32.max) - bytes.count else { return false }
            let offset = Int32(bytes.count)
            bytes.append(contentsOf: batch.bytes[entry.range])
            if i == offsets.count {
                offsets.append(offset)
                lengths.append(Int32(length))
                starts.append(entry.start)
                initials.append(entry.initials)
            } else {
                staleBytes += Int(lengths[i])
                offsets[i] = offset
                lengths[i] = Int32(length)
                starts[i] = entry.start
                initials[i] = entry.initials
                if staleBytes >= 4096, staleBytes >= bytes.count / 2 {
                    var packed: [UInt8] = []
                    packed.reserveCapacity(bytes.count - staleBytes)
                    for index in offsets.indices {
                        let old = range(index)
                        offsets[index] = Int32(packed.count)
                        packed.append(contentsOf: bytes[old])
                    }
                    bytes = packed
                    staleBytes = 0
                }
            }
            return true
        }
    }

    private struct SourceFilter {
        var mask: UInt64 = 0
        var extra: [Bool] = []

        init(_ sources: Set<String>, table: [String: UInt16]) {
            for source in sources {
                guard let id = table[source] else { continue }
                if id < 64 {
                    mask |= UInt64(1) << id
                } else {
                    if extra.isEmpty { extra = Array(repeating: false, count: table.count - 64) }
                    extra[Int(id) - 64] = true
                }
            }
        }

        var isEmpty: Bool { mask == 0 && extra.isEmpty }

        func allows(_ id: UInt16) -> Bool {
            if id < 64 { return mask & (UInt64(1) << id) != 0 }
            return !extra.isEmpty && extra[Int(id) - 64]
        }
    }

    private struct Hit {
        let score, rank, year, position, group: Int
        let owned: Bool

        func precedes(_ other: Hit) -> Bool {
            if score != other.score { return score < other.score }
            if owned != other.owned { return owned }
            if rank != other.rank { return rank < other.rank }
            if year != other.year { return year > other.year }
            return position < other.position // Preserve the old stable sort.
        }
    }

    /// A max-heap of distinct titles, with the worst visible hit at its root.
    /// Most matches for a common word fail the first comparison. Only a hit
    /// that can enter the result needs a group lookup or any heap work.
    private struct TopHits {
        let hits: UnsafeMutableBufferPointer<Hit>
        var count = 0
        var slots: [Int: Int] = [:]

        // Only the first count slots have been initialized. The short
        // preview fits in temporary storage without a heap-backed dictionary.
        var initialized: UnsafeMutableBufferPointer<Hit> {
            UnsafeMutableBufferPointer(rebasing: hits[..<count])
        }

        var prefixCutoff: Bool { count == hits.count && hits[0].score <= 1 }
        private var indexed: Bool { hits.count > 32 }

        private func slot(for group: Int) -> Int? {
            if indexed { return slots[group] }
            for i in 0..<count where hits[i].group == group { return i }
            return nil
        }

        func canEnter(_ hit: Hit) -> Bool {
            count < hits.count || hit.precedes(hits[0])
        }

        mutating func offer(_ hit: Hit) {
            guard canEnter(hit) else { return }
            if let i = slot(for: hit.group) {
                guard hit.precedes(hits[i]) else { return }
                hits[i] = hit
                siftDown(from: i)
            } else if count == hits.count {
                if indexed {
                    slots[hits[0].group] = nil
                    slots[hit.group] = 0
                }
                hits[0] = hit
                siftDown(from: 0)
            } else {
                var i = count
                hits.initializeElement(at: i, to: hit)
                count += 1
                if indexed { slots[hit.group] = i }
                while i > 0 {
                    let parent = (i - 1) / 2
                    guard hits[parent].precedes(hit) else { break }
                    swap(i, parent)
                    i = parent
                }
            }
        }

        private mutating func siftDown(from start: Int) {
            var i = start
            while 2 * i + 1 < count {
                var child = 2 * i + 1
                if child + 1 < count, hits[child].precedes(hits[child + 1]) { child += 1 }
                guard hits[i].precedes(hits[child]) else { break }
                swap(i, child)
                i = child
            }
        }

        private mutating func swap(_ a: Int, _ b: Int) {
            hits.swapAt(a, b)
            if indexed {
                slots[hits[a].group] = a
                slots[hits[b].group] = b
            }
        }
    }

    /// Immutable after publication. Dropping the cached reference before a
    /// write lets Swift update each column in place unless a reader still
    /// needs its old contents. Publishing again shares the array buffers.
    private final class Snapshot: Sendable {
        let catalog: Catalog
        init(_ catalog: Catalog) { self.catalog = catalog }

        func matches(_ query: TitleMatcher.Query, sources: Set<String>, own: [MediaItem],
                     heap: UnsafeMutableBufferPointer<Hit>) -> [MediaItem] {
            var top = TopHits(hits: heap)
            defer { top.initialized.deinitialize() }
            var literalCount = 0
            var ownGroups: [Identity: Int] = [:]
            var ownDetails: [Int: Hit] = [:]
            for (i, item) in own.enumerated() {
                let key = TitleMatcher.fold(item.name)
                guard let score = TitleMatcher.score(query, key: key, start: TitleMatcher.start(of: key)) else { continue }
                literalCount += 1
                let identity = Identity(item)
                // Negative IDs are reserved for titles absent from the catalog.
                let group: Int
                if let first = catalog.firstRow[identity] {
                    group = Int(first)
                } else {
                    group = ownGroups[identity] ?? (-1 - i)
                    ownGroups[identity] = group
                }
                let hit = Hit(score: score, rank: 0, year: item.year ?? 0, position: i, group: group, owned: true)
                top.offer(hit)
                if item.description != nil, ownDetails[group].map({ hit.precedes($0) }) ?? true {
                    ownDetails[group] = hit
                }
            }

            let allowed = SourceFilter(sources, table: catalog.sourceTable)
            return catalog.bytes.withUnsafeBufferPointer { bytes in
                func eligible(_ i: Int) -> Bool {
                    catalog.initials[i] & query.mask == query.mask && allowed.allows(catalog.sourceIDs[i])
                }
                func key(_ i: Int) -> UnsafeBufferPointer<UInt8> {
                    UnsafeBufferPointer(rebasing: bytes[catalog.range(i)])
                }
                func hit(_ i: Int, score: Int) -> Hit {
                    Hit(score: score, rank: catalog.ranks[i], year: catalog.years[i],
                        position: i, group: Int(catalog.groups[i]), owned: false)
                }
                func item(_ hit: Hit) -> MediaItem {
                    hit.owned ? own[hit.position] : catalog.rows[hit.position].item
                }

                let indices = catalog.initials.indices
                if !allowed.isEmpty {
                    for i in indices where eligible(i) {
                        // Once fuzzy fallback is ruled out, a title of the
                        // wrong length can do no better than a prefix. This
                        // skips even reading the bytes of most common hits.
                        if literalCount >= 3, top.prefixCutoff {
                            let length = Int(catalog.lengths[i])
                            let exact = length == query.key.count || length - Int(catalog.starts[i]) == query.key.count
                            if !top.canEnter(hit(i, score: exact ? 0 : 1)) { continue }
                        }
                        if let score = TitleMatcher.score(query, key: key(i), start: Int(catalog.starts[i])) {
                            literalCount += 1
                            top.offer(hit(i, score: score))
                        }
                    }
                }
                // The original threshold counts matches before deduplication
                // and before the result limit, including owned matches.
                let fuzzy = !allowed.isEmpty && literalCount < 3 && query.key.count > 4
                if fuzzy {
                    for i in indices where eligible(i) {
                        let candidate = hit(i, score: 4)
                        if top.canEnter(candidate), TitleMatcher.nearly(query, key: key(i)) { top.offer(candidate) }
                    }
                }

                var winners = top.initialized
                winners.sort { $0.precedes($1) }
                return winners.map { winner in
                    let first = item(winner)
                    guard first.description == nil else { return first }
                    // A richer match may have been below the cutoff, or even
                    // seen before this winner entered the heap. Revisit only
                    // this identity and choose its best matching full item.
                    var details = ownDetails[winner.group]
                    if winner.group >= 0, !allowed.isEmpty {
                        var sibling = UInt16(winner.group)
                        while sibling != .max {
                            let i = Int(sibling)
                            sibling = catalog.next[i]
                            if !winner.owned && i == winner.position { continue }
                            guard eligible(i), catalog.rows[i].item.description != nil else { continue }
                            let title = key(i)
                            var score = TitleMatcher.score(query, key: title, start: Int(catalog.starts[i]))
                            if score == nil, fuzzy, TitleMatcher.nearly(query, key: title) { score = 4 }
                            guard let score else { continue }
                            let candidate = hit(i, score: score)
                            if details.map({ candidate.precedes($0) }) ?? true { details = candidate }
                        }
                    }
                    return details.map(item) ?? first
                }
            }
        }
    }

    private let lock = NSLock()
    private let file: URL?
    private var catalog = Catalog()
    private var published: Snapshot?
    private var places: [Place: Int] = [:]
    private var loaded = false
    private var saveTask: Task<Void, Never>?
    /// Anything taken off disk after a clear would bring cleared titles back.
    private var epoch = 0

    init(file: URL?) { self.file = file }

    private static var defaultFile: URL? {
        // A test run must never write into the person's own index.
        if NSClassFromString("XCTestCase") != nil { return nil }
        return ResponseCache.diskDirectory?.deletingLastPathComponent().appendingPathComponent("titles.json")
    }

    static func source(_ manifestURL: String) -> String {
        SHA256.hash(data: Data(manifestURL.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    var count: Int { lock.withLock { catalog.rows.count } }

    /// Reads the saved index once, off the main thread.
    func load() {
        load(read: { try Data(contentsOf: $0) })
    }

    func load(read: (URL) throws -> Data) {
        let (go, at) = lock.withLock { () -> (Bool, Int) in
            defer { loaded = true }
            return (!loaded, epoch)
        }
        guard go, let file, let data = try? read(file),
              let saved = try? JSONDecoder().decode([Row].self, from: data) else { return }
        var canonical = Set<String>()
        var batch = Batch()
        batch.entries.reserveCapacity(min(saved.count, Self.capacity))
        for row in saved.prefix(Self.capacity) {
            let source = canonical.insert(row.source).memberAfterInsert
            batch.append(Row(item: row.item, source: source, rank: row.rank))
        }
        lock.withLock {
            guard epoch == at else { return }
            _ = insert(batch)
        }
    }

    func ingest(_ items: [MediaItem], manifestURL: String, firstRank: Int) {
        guard !items.isEmpty else { return }
        let source = Self.source(manifestURL)
        var batch = Batch()
        batch.entries.reserveCapacity(items.count)
        for (offset, item) in items.enumerated() {
            batch.append(Row(item: Self.slim(item), source: source, rank: firstRank + offset), skippingEmpty: true)
        }
        if lock.withLock({ insert(batch) }) { scheduleSave() }
    }

    func clear() {
        lock.withLock {
            epoch += 1
            published = nil
            catalog = Catalog()
            places = [:]
            saveTask?.cancel(); saveTask = nil
        }
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    /// Best first. `own` is the profile's library and history: always allowed,
    /// and ahead of an equally good catalog title.
    func matches(_ text: String, sources: Set<String>, own: [MediaItem] = [], limit: Int = 18) -> [MediaItem] {
        let query = TitleMatcher.Query(text)
        guard !query.isEmpty, limit > 0 else { return [] }
        let snapshot = lock.withLock { () -> Snapshot in
            if let published { return published }
            let snapshot = Snapshot(catalog)
            published = snapshot
            return snapshot
        }
        let capacity = min(limit, snapshot.catalog.rows.count + own.count)
        guard capacity > 0 else { return [] }
        return withUnsafeTemporaryAllocation(of: Hit.self, capacity: capacity) { heap in
            snapshot.matches(query, sources: sources, own: own, heap: heap)
        }
    }

    // MARK: Storage

    /// Called under the lock once for the entire batch. A no-op keeps the
    /// existing snapshot, and an update still works at the capacity limit.
    private func insert(_ batch: Batch) -> Bool {
        var changed = false
        for entry in batch.entries {
            var row = entry.row
            let identity = Identity(row.item)
            let i = catalog.rows.count
            // IDs are issued only for accepted rows, so both fit in UInt16.
            let source = catalog.sourceTable[row.source] ?? UInt16(catalog.sourceTable.count)
            let group = catalog.firstRow[identity] ?? UInt16(i)
            let place = Place(source: source, group: group)
            if let index = places[place] {
                let old = catalog.rows[index]
                row.rank = min(row.rank, old.rank)
                guard row.rank != old.rank || row.item != old.item else { continue }
                published = nil
                if row.item.name != old.item.name, !catalog.storeKey(entry, from: batch, at: index) { continue }
                catalog.rows[index] = row
                catalog.ranks[index] = row.rank
                catalog.years[index] = row.item.year ?? 0
            } else {
                guard i < Self.capacity else { continue }
                published = nil
                guard catalog.storeKey(entry, from: batch, at: i) else { continue }
                if Int(source) == catalog.sourceTable.count { catalog.sourceTable[row.source] = source }
                if Int(group) == i {
                    catalog.firstRow[identity] = group
                    catalog.next.append(.max)
                } else {
                    let sibling = catalog.next[Int(group)]
                    catalog.next[Int(group)] = UInt16(i)
                    catalog.next.append(sibling)
                }
                places[place] = i
                catalog.rows.append(row)
                catalog.ranks.append(row.rank)
                catalog.years.append(row.item.year ?? 0)
                catalog.sourceIDs.append(source)
                catalog.groups.append(group)
            }
            changed = true
        }
        return changed
    }

    /// What a result needs to be drawn and opened; the page loads the rest.
    private static func slim(_ item: MediaItem) -> MediaItem {
        var copy = item
        copy.videos = nil; copy.trailers = nil; copy.trailerStreams = nil
        if let text = copy.description, text.count > 240 { copy.description = String(text.prefix(240)) }
        return copy
    }

    private func scheduleSave() {
        guard file != nil else { return }
        lock.withLock {
            saveTask?.cancel()
            saveTask = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                self?.save()
            }
        }
    }

    func save() {
        load() // Never replace a saved index that was not read yet.
        guard let file else { return }
        let (snapshot, at) = lock.withLock { (catalog.rows, epoch) }
        struct DiskRows: Encodable {
            let rows: [Row]
            func encode(to encoder: Encoder) throws {
                var container = encoder.unkeyedContainer()
                for row in rows {
                    if Task.isCancelled { throw CancellationError() }
                    try container.encode(row)
                }
            }
        }
        guard let data = try? JSONEncoder().encode(DiskRows(rows: snapshot)) else { return }
        guard lock.withLock({ epoch == at }) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

// The array entry points remain available to other search callers. These
// overloads borrow a single row of the arena for the duration of the scan.
private extension TitleMatcher {
    static func score(_ query: Query, key: UnsafeBufferPointer<UInt8>, start: Int) -> Int? {
        guard !query.isEmpty, let base = key.baseAddress else { return nil }
        let phrase = query.key.withUnsafeBufferPointer { needle -> Int? in
            guard key.count >= needle.count, let text = needle.baseAddress else { return nil }
            if memcmp(base, text, needle.count) == 0 { return key.count == needle.count ? 0 : 1 }
            if start > 0, key.count - start >= needle.count, memcmp(base + start, text, needle.count) == 0 {
                return key.count - start == needle.count ? 0 : 1
            }
            return memmem(base, key.count, text, needle.count) == nil ? nil : 2
        }
        if let phrase { return phrase }
        if query.words.count == 1, query.words[0].first == 0x20 { return nil }
        for word in query.words {
            let found = word.withUnsafeBufferPointer { needle in
                memmem(base, key.count, needle.baseAddress!, needle.count) != nil
            }
            if !found { return nil }
        }
        return 3
    }

    static func nearly(_ query: Query, key: UnsafeBufferPointer<UInt8>) -> Bool {
        for part in query.words {
            let word = part.dropFirst(part.first == 0x20 ? 1 : 0)
            var found = false
            var i = 1
            while i < key.count {
                let begin = i
                while i < key.count && key[i] != 0x20 { i += 1 }
                let title = key[begin..<i]
                i += 1
                if title.starts(with: word) { found = true; break }
                guard word.count >= 4, title.count + 1 >= word.count, title.first == word.first else { continue }
                for length in (word.count - 1)...min(title.count, word.count + 1) {
                    if oneSlip(word, title.prefix(length)) { found = true; break }
                }
                if found { break }
            }
            if !found { return false }
        }
        return true
    }

    // The caller tests only lengths within one byte of the query word.
    static func oneSlip(_ a: ArraySlice<UInt8>, _ b: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        var i = 0
        while i < a.count, i < b.count, a[a.startIndex + i] == b[b.startIndex + i] { i += 1 }
        if i == min(a.count, b.count) { return true }
        if a.count > b.count { return a.dropFirst(i + 1).elementsEqual(b.dropFirst(i)) }
        if b.count > a.count { return a.dropFirst(i).elementsEqual(b.dropFirst(i + 1)) }
        if a.dropFirst(i + 1).elementsEqual(b.dropFirst(i + 1)) { return true }
        let s = a.startIndex + i, t = b.startIndex + i
        return i + 1 < a.count && a[s] == b[t + 1] && a[s + 1] == b[t]
            && a.dropFirst(i + 2).elementsEqual(b.dropFirst(i + 2))
    }
}

/// Fills the index from catalogs the profile already uses, slowly and only when
/// nothing is playing, so common titles are known before they are searched for.
@MainActor
final class TitleIndexWarmer {
    static let shared = TitleIndexWarmer()
    static let pagesPerDay = 40, pagesPerCatalog = 8
    private var task: Task<Void, Never>?
    private var profileObservation: AnyCancellable?
    private var connections: [String: (date: Date, job: Task<Void, Never>)] = [:]

    private var disabled: Bool { SnapshotHarness.isActive || IsolatedRun.isActive }

    func start() {
        guard !disabled, profileObservation == nil else { return }
        Task.detached(priority: .utility) { TitleIndex.shared.load() }
        profileObservation = Settings.shared.$activeProfileID.removeDuplicates()
            .receive(on: DispatchQueue.main).sink { [weak self] profile in
                self?.schedule(profile: profile)
            }
    }

    private func schedule(profile: UUID?) {
        task?.cancel()
        for (_, entry) in connections { entry.job.cancel() }
        connections.removeAll()
        guard let profile else { return }
        task = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard Settings.shared.activeProfileID == profile else { return }
            await self?.run(profile: profile)
        }
    }

    private func run(profile: UUID) async {
        let catalogs = HomeCatalogSection.sections(from: Settings.shared).filter { $0.catalog.canPaginate }
        await Self.warm(profile: profile, catalogs: catalogs, defaults: .standard,
                        currentProfile: { Settings.shared.activeProfileID }, playing: { PlayerBridge.shared.nowPlaying != nil },
                        sleep: { try await Task.sleep(for: $0) }) { section, skip in
            guard Settings.shared.addons.contains(where: { $0.id == section.addon.id && $0.enabled
                && $0.manifestURL == section.addon.manifestURL && $0.isCatalogEnabled(section.catalog) }),
                  let client = AddonClient(urlString: section.addon.manifestURL) else { return [] }
            return try await client.catalog(type: section.catalog.type, id: section.requestCatalogID,
                                            skip: skip == 0 ? nil : skip).metas
        }
    }

    static func warm(profile: UUID, catalogs: [HomeCatalogSection], defaults: UserDefaults,
                     currentProfile: () -> UUID?, playing: () -> Bool,
                     sleep: (Duration) async throws -> Void,
                     fetch: (HomeCatalogSection, Int) async throws -> [MediaItem]) async {
        let key = "fastio.titleIndex.warmed.\(profile.uuidString)"
        if let last = defaults.object(forKey: key) as? Date, Date().timeIntervalSince(last) < 86_400 { return }
        // Preserve the budget even when the app quits or a profile switches
        // half-way through a sweep. Failed and empty requests still cost one.
        let attemptsKey = key + ".attempts"
        let stored = defaults.dictionary(forKey: attemptsKey)
        let since = stored?["since"] as? Date ?? .distantPast
        let window = Date().timeIntervalSince(since) < 86_400 ? since : Date()
        var attempts = window == since ? (stored?["count"] as? Int ?? 0) : 0
        for section in catalogs {
            var skip = 0, duplicates = 0
            var seen = Set<String>()
            for _ in 0..<Self.pagesPerCatalog {
                guard attempts < Self.pagesPerDay, currentProfile() == profile, !Task.isCancelled else { return }
                while playing() {
                    do { try await sleep(.seconds(30)) } catch { return }
                    guard currentProfile() == profile, !Task.isCancelled else { return }
                }
                attempts += 1
                defaults.set(["since": window, "count": attempts], forKey: attemptsKey)
                guard let page = try? await fetch(section, skip), !page.isEmpty else { break }
                guard currentProfile() == profile, !Task.isCancelled else { return }
                let before = seen.count
                for item in page { seen.insert("\(item.type.rawValue):\(item.id)") }
                duplicates = seen.count == before ? duplicates + 1 : 0
                guard duplicates < 3 else { break }
                skip += page.count
                do { try await sleep(.milliseconds(900)) } catch { return }
            }
        }
        if currentProfile() == profile && !Task.isCancelled { defaults.set(Date(), forKey: key) }
    }

    /// Opens the addons' connections while the query is still being typed.
    func warmConnections(_ addons: [InstalledAddon]) {
        guard !disabled else { return }
        let now = Date()
        connections = connections.filter { now.timeIntervalSince($0.value.date) < 45 }
        let profile = Settings.shared.activeProfileID
        for addon in addons where addon.enabled && (addon.manifest?.catalogs ?? []).contains(where: \.canSearch) {
            guard let client = AddonClient(urlString: addon.manifestURL), let host = client.manifestURL.host,
                  connections[host] == nil else { continue }
            let job = Task(priority: .userInitiated) {
                guard !Task.isCancelled, Settings.shared.activeProfileID == profile else { return }
                // Only the connection matters, so the answer never counts
                // against the addon.
                _ = try? await HTTP.shared.data(for: HTTP.request(url: client.manifestURL, method: "HEAD", timeout: 5))
            }
            connections[host] = (now, job)
        }
    }
}
