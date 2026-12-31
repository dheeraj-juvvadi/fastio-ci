import Foundation
import Combine
import Darwin
import os

struct IPTVSourceList: Codable, Equatable {
    var sources: [IPTVSource] = []
    var selected: UUID?
    var favorites: [UUID: Set<String>] = [:]
}

/// Large lineup and guide storage is released on a utility queue, so the
/// thread that drops the last reference (often the main thread, inside
/// SwiftUI's view graph) pays O(1) instead of freeing 30k strings and URLs.
enum IPTVRetirement {
    private static let queue = DispatchQueue(label: "fastio.livetv.retire", qos: .utility)
    /// Counts where retired storage was finally released. Tests only.
    static let releases = OSAllocatedUnfairLock(initialState: (main: 0, background: 0))

    static func retire<Value: Sendable>(_ value: Value) {
        queue.async {
            withExtendedLifetime(value) {}
            releases.withLock {
                if Thread.isMainThread { $0.main += 1 } else { $0.background += 1 }
            }
        }
    }

    /// Waits for every retirement queued so far.
    static func drain() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in queue.async { done.resume() } }
    }
}

/// Lowercased printable ASCII, with one shared boundary between names.
/// A bit per row marks names that need the locale-aware matcher even
/// when a search of the entire block of folded bytes finds nothing.
private struct IPTVNameTable: Sendable {
    static let blockSize = UInt64.bitWidth
    private(set) var bytes: [UInt8] = []
    private(set) var offsets: [Int32] = [0]
    private(set) var fallback: [UInt64]
    private let englishLocale: Locale?

    init(count: Int) {
        // Resolve the language on the indexing worker, before the first
        // keystroke. Don't initialize locale data for the empty placeholder.
        let locale = count > 0 ? Locale.current : nil
        englishLocale = locale?.language.languageCode?.identifier == "en" ? locale : nil
        fallback = Array(repeating: 0, count: (count + Self.blockSize - 1) / Self.blockSize)
        offsets.reserveCapacity(count + 1)
    }

    func foldedQuery(_ query: String, locale: Locale) -> String {
        // Keep the original matcher for other languages and non-printable
        // or Unicode queries, including after a change of system locale.
        guard !query.isEmpty, englishLocale == locale || locale.language.languageCode?.identifier == "en",
              query.utf8.allSatisfy({ (32..<127).contains($0) }) else { return "" }
        return query.lowercased()
    }

    mutating func append(_ name: String) {
        // Fold while validating, in the same pass that builds the group
        // buckets. A non-ASCII name keeps the locale-aware search path.
        let start = bytes.count
        for byte in name.utf8 {
            guard byte >= 32, byte < 127 else {
                bytes.removeLast(bytes.count - start)
                let row = offsets.count - 1
                fallback[row / Self.blockSize] |= 1 << (row % Self.blockSize)
                break
            }
            bytes.append(byte >= 65 && byte <= 90 ? byte + 32 : byte)
        }
        offsets.append(Int32(bytes.count))
    }
}

/// Channels of one lineup, in lineup order. Immutable and built off the
/// main actor. Views keep `IPTVChannelRows` (this reference plus row
/// positions), never copies of the channel array.
final class IPTVChannelIndex: Sendable {
    static let empty = IPTVChannelIndex(channels: [])
    let id = UUID()
    let channels: [IPTVChannel]
    /// Group names, sorted for display.
    let groups: [String]
    /// Channel count per entry of `groups`.
    let groupCounts: [Int]
    private let members: [[Int32]]
    private let groupSlots: [String: Int]
    private let positions: [String: Int32]
    private let names: IPTVNameTable

    convenience init(channels: [IPTVChannel]) {
        self.init(channels: channels, checkCancellation: {})
    }

    init(channels: [IPTVChannel], checkCancellation: () throws -> Void) rethrows {
        self.channels = channels
        var names = IPTVNameTable(count: channels.count)
        var slots: [String: Int] = [:]
        var buckets: [[Int32]] = []
        var positions: [String: Int32] = [:]
        positions.reserveCapacity(channels.count)
        for (offset, channel) in channels.enumerated() {
            if offset & 255 == 0 { try checkCancellation() }
            let position = Int32(offset)
            names.append(channel.name)
            if positions[channel.id] == nil { positions[channel.id] = position }
            if let slot = slots[channel.group] { buckets[slot].append(position) }
            else { slots[channel.group] = buckets.count; buckets.append([position]) }
        }
        try checkCancellation()
        let order = slots.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        try checkCancellation()
        groups = order
        members = order.map { buckets[slots[$0]!] }
        groupCounts = members.map(\.count)
        groupSlots = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        self.positions = positions
        self.names = names
    }

    deinit {
        guard !channels.isEmpty else { return }
        IPTVRetirement.retire((channels, members, groupSlots, positions, names, groups, groupCounts))
    }

    func contains(id: String) -> Bool { positions[id] != nil }
    func channel(id: String) -> IPTVChannel? { position(of: id).map { channels[$0] } }
    /// Zero-based lineup position, the basis of the displayed channel number.
    func position(of id: String) -> Int? { positions[id].map(Int.init) }
    func groupPosition(_ name: String) -> Int? { groupSlots[name] }

    func channels(in group: String) -> IPTVChannelRows {
        if group.isEmpty { return IPTVChannelRows(index: self) }
        return IPTVChannelRows(index: self, positions: groupSlots[group].map { members[$0] } ?? [])
    }

    func favoriteCount(_ favorites: Set<String>) -> Int {
        favorites.reduce(0) { $0 + (positions[$1] == nil ? 0 : 1) }
    }

    // Async and nonisolated: runs on the global executor, off the main actor.
    func matches(group: String, query: String, favorites: Set<String>?) async throws -> IPTVChannelRows {
        if favorites?.isEmpty == true { return IPTVChannelRows(index: self, positions: []) }
        let candidates = channels(in: group)
        guard !candidates.isEmpty, !query.isEmpty || favorites != nil else { return candidates }
        let count = candidates.count
        let contiguous = group.isEmpty
        let locale = Locale.current
        var folded = names.foldedQuery(query, locale: locale)
        var found: [Int32] = []
        found.reserveCapacity(min(count, query.isEmpty ? favorites?.count ?? 0 : 16))
        try names.bytes.withUnsafeBufferPointer { haystack in
            try folded.withUTF8 { needle in
                func contains(_ start: Int, _ end: Int) -> Bool {
                    guard end - start >= needle.count, let base = haystack.baseAddress,
                          let key = needle.baseAddress else { return false }
                    return memmem(base + start, end - start, key, needle.count) != nil
                }

                let size = IPTVNameTable.blockSize
                for lower in stride(from: 0, to: count, by: size) {
                    try Task.checkCancellation()
                    let upper = min(lower + size, count)
                    // Group positions can be disjoint. Only the whole lineup
                    // has contiguous blocks that can be rejected in one call.
                    var mask = UInt64.max
                    if contiguous, !needle.isEmpty,
                       !contains(Int(names.offsets[lower]), Int(names.offsets[upper])) {
                        mask = names.fallback[lower / size]
                    }
                    while mask != 0 {
                        let slot = lower + mask.trailingZeroBitCount
                        guard slot < upper else { break }
                        mask &= mask - 1 // Remove the lowest set bit, preserving lineup order.
                        let position = contiguous ? slot : candidates.position(at: slot)
                        if let favorites, !favorites.contains(channels[position].id) { continue }
                        if !query.isEmpty {
                            let start = Int(names.offsets[position])
                            let end = Int(names.offsets[position + 1])
                            if !needle.isEmpty, start < end {
                                // A block hit can straddle two names.
                                guard contains(start, end) else { continue }
                            } else if channels[position].name.range(of: query, options: .caseInsensitive, locale: locale) == nil {
                                continue
                            }
                        }
                        found.append(Int32(position))
                    }
                }
            }
        }
        return IPTVChannelRows(index: self, positions: found)
    }
}

/// Prepare the localized metadata on the same worker that produced the
/// lineup or guide. Opening and resizing the page reuse the result.
struct IPTVLineupSummary: Equatable, Sendable {
    let count: Int
    let skipped: Int
    let fetchedAt: Date?
    private let locale = Locale.current
    private let zone = TimeZone.current
    private let formatted: String

    init(count: Int, skipped: Int, fetchedAt: Date? = nil) {
        self.count = count
        self.skipped = skipped
        self.fetchedAt = fetchedAt
        var line = count.formatted() + (count == 1 ? " channel" : " channels")
        if skipped > 0 { line += " · \(skipped.formatted()) unsupported skipped" }
        if let fetchedAt { line += " · guide " + liveTVTime(fetchedAt) }
        formatted = line
    }

    var label: String {
        guard locale == .current, zone == .current else {
            return Self(count: count, skipped: skipped, fetchedAt: fetchedAt).formatted
        }
        return formatted
    }
}

private extension IPTVProvider {
    /// Keep the raw lineup on the provider's executor. In particular an
    /// unchanged refresh must not release 30k duplicate URLs on the main actor.
    func indexedLineup(_ source: IPTVSource, connection: IPTVConnection, replacing current: IPTVChannelIndex,
                       guideURL: URL?, fetchedAt: Date?)
        async throws -> (index: IPTVChannelIndex?, guideURL: URL?, summary: IPTVLineupSummary) {
        let result = try await lineup(source, connection: connection)
        try Task.checkCancellation()
        let index: IPTVChannelIndex?
        if result.channels == current.channels { index = nil }
        else { index = try IPTVChannelIndex(channels: result.channels) { try Task.checkCancellation() } }
        let sameGuide = index == nil && result.guideURL == guideURL
        let summary = IPTVLineupSummary(count: result.channels.count, skipped: result.skipped,
                                        fetchedAt: sameGuide ? fetchedAt : nil)
        return (index, result.guideURL, summary)
    }
}

/// A view of some channels of one lineup. Holds the index reference and
/// trivial row positions, so releasing it anywhere is O(1).
struct IPTVChannelRows: RandomAccessCollection, Sendable {
    let index: IPTVChannelIndex
    private let positions: [Int32]?

    init(index: IPTVChannelIndex, positions: [Int32]? = nil) {
        self.index = index; self.positions = positions
    }

    var startIndex: Int { 0 }
    var endIndex: Int { positions?.count ?? index.channels.count }
    subscript(slot: Int) -> IPTVChannel { index.channels[position(at: slot)] }
    func position(at slot: Int) -> Int { positions.map { Int($0[slot]) } ?? slot }
}

/// XMLTV reads a 48-hour horizon. Refresh while the guide is open or
/// when returning to it. A failed refresh can keep still-valid listings.
struct IPTVGuideFreshness {
    let fetchedAt: Date?
    let lastStop: Date?
    let retryAfter: Date?

    func expired(at now: Date) -> Bool {
        guard let lastStop else { return false }
        guard let fetchedAt else { return true }
        return now >= lastStop || now.timeIntervalSince(fetchedAt) >= 48 * 3600
    }

    func needsRefresh(at now: Date) -> Bool {
        if let retryAfter { return now >= retryAfter }
        guard let fetchedAt else { return true }
        return expired(at: now) || now < fetchedAt || now.timeIntervalSince(fetchedAt) >= 3600
    }
}

@MainActor final class IPTVStore: ObservableObject {
    let profile: UUID
    @Published private(set) var document: IPTVSourceList
    @Published private(set) var channelIndex = IPTVChannelIndex.empty
    var channels: [IPTVChannel] { channelIndex.channels }
    var groups: [String] { channelIndex.groups }
    @Published private(set) var guide = IPTVGuide()
    @Published private(set) var loading = false
    @Published private(set) var guideLoading = false
    @Published private(set) var summary: IPTVLineupSummary?
    var skipped: Int { summary?.skipped ?? 0 }
    @Published private(set) var error: String?
    @Published private(set) var guideError: String?
    /// When the current programme guide was last fetched and parsed.
    var guideFetchedAt: Date? { summary?.fetchedAt }

    private let file: URL
    private let client: IPTVProvider
    private let currentProfile: () -> UUID?
    private let readOverride: ((String) -> String?)?
    private let writeKey: (String, String) throws -> Void
    private let eraseKey: (String) -> Void
    private var generation = UUID()
    private var loaded: UUID?
    private var pendingLineup = false
    private var guideURL: URL?
    private var guideReady = false
    private var guideRetryAfter: Date?
    var usesGuideClock: Bool { !guide.schedules.isEmpty || (guideURL != nil && loaded != nil) }
    private var packing: Task<Void, Never>?
    private var archive: LiveTVArchive?
    var hasArchivedLineup: Bool { archive != nil }
    // A small archive can serve subsequent departures without re-encoding
    // 30,000 channels. It belongs to one exact index and guide revision.
    private static let reusableArchiveLimit = 2 * 1024 * 1024
    private var reusableArchive: LiveTVArchive?
    var selected: IPTVSource? { document.sources.first { $0.id == document.selected } }
    var favoriteIDs: Set<String> { document.selected.flatMap { document.favorites[$0] } ?? [] }
    /// Selecting a source clears the old index before SwiftUI starts its
    /// load task. An empty result is only meaningful after the task succeeds.
    var awaitingLineup: Bool {
        channels.isEmpty && (loading || hasArchivedLineup || (loaded == nil && selected != nil && error == nil))
    }

    init(profile: UUID, file: URL? = nil, client: IPTVProvider = .init(),
         currentProfile: @escaping () -> UUID? = { Settings.shared.activeProfileID },
         read: ((String) -> String?)? = nil,
         write: @escaping (String, String) throws -> Void = {
             guard StoreLocation.overrideDirectory == nil else { throw IPTVError.storage }
             try SourceCredentialVault.save($0, id: $1)
         },
         erase: @escaping (String) -> Void = { if StoreLocation.overrideDirectory == nil { SourceCredentialVault.remove($0) } }) {
        self.profile = profile; self.client = client; self.currentProfile = currentProfile
        self.readOverride = read; self.writeKey = write; self.eraseKey = erase
        self.file = file ?? ProfileLibraryStorage.file("live-tv", profileID: profile)
        if let data = try? Data(contentsOf: self.file) {
            do { document = try JSONDecoder().decode(IPTVSourceList.self, from: data) }
            catch { UnreadableFile.preserve(self.file, error: error); document = .init() }
        } else { document = .init() }
        if !document.sources.contains(where: { $0.id == document.selected }) { document.selected = document.sources.first?.id }
    }

    nonisolated static func clearCredentials(profile: UUID) {
        guard StoreLocation.overrideDirectory == nil, !SnapshotHarness.isActive else { return }
        let url = ProfileLibraryStorage.file("live-tv", profileID: profile)
        guard let bytes = try? Data(contentsOf: url), let doc = try? JSONDecoder().decode(IPTVSourceList.self, from: bytes) else { return }
        for source in doc.sources { SourceCredentialVault.remove("iptv/\(profile.uuidString)/\(source.id.uuidString)") }
    }

    private func key(_ id: UUID) -> String { "iptv/\(profile.uuidString)/\(id.uuidString)" }
    func connection(_ id: UUID) -> IPTVConnection? {
        guard currentProfile() == profile else { return nil }
        return Self.decodeConnection(readKey(key(id)))
    }

    private func readKey(_ entry: String) -> String? {
        if let readOverride { return readOverride(entry) }
        return StoreLocation.overrideDirectory == nil ? SourceCredentialVault.read(entry) : nil
    }

    private func loadConnection(_ id: UUID) async -> IPTVConnection? {
        let entry = key(id)
        if let readOverride { return Self.decodeConnection(readOverride(entry)) }
        guard StoreLocation.overrideDirectory == nil else { return nil }
        return await Self.readConnectionFromVault(entry)
    }

    private nonisolated static func readConnectionFromVault(_ entry: String) async -> IPTVConnection? {
        guard !Task.isCancelled else { return nil }
        return decodeConnection(SourceCredentialVault.read(entry))
    }

    private nonisolated static func decodeConnection(_ secret: String?) -> IPTVConnection? {
        secret.flatMap { try? JSONDecoder().decode(IPTVConnection.self, from: Data($0.utf8)) }
    }

    func save(id: UUID?, name: String, kind: IPTVKind, connection: IPTVConnection) throws {
        guard currentProfile() == profile else { throw IPTVError.owner }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw IPTVError.address }
        _ = try connection.validate(for: kind)
        let source = IPTVSource(id: id ?? UUID(), name: name, kind: kind)
        let entry = key(source.id), previous = readKey(entry)
        let changedConnection = Self.decodeConnection(previous) != connection
        var next = document
        if let index = next.sources.firstIndex(where: { $0.id == id }) { next.sources[index] = source }
        else if id == nil { next.sources.append(source) }
        else { throw IPTVError.owner }
        next.selected = source.id
        let changedSource = document.selected != source.id || selected?.kind != kind
        if changedConnection {
            let secret = String(decoding: try JSONEncoder().encode(connection), as: UTF8.self)
            try writeKey(secret, entry)
        }
        do { try persist(next) } catch {
            if changedConnection {
                if let previous { try writeKey(previous, entry) } else { eraseKey(entry) }
            }
            throw IPTVError.storage
        }
        if changedConnection || changedSource { clearLineup() }
    }

    func remove(_ id: UUID) throws {
        guard currentProfile() == profile else { throw IPTVError.owner }
        var next = document
        next.sources.removeAll { $0.id == id }; next.favorites[id] = nil
        let removedSelected = next.selected == id
        if removedSelected { next.selected = next.sources.first?.id }
        try persist(next)
        eraseKey(key(id))
        if removedSelected { clearLineup() }
    }

    func select(_ id: UUID) throws {
        guard currentProfile() == profile, document.sources.contains(where: { $0.id == id }) else { throw IPTVError.owner }
        guard id != document.selected else { return }
        var next = document; next.selected = id
        try persist(next)
        clearLineup()
    }

    func toggleFavorite(_ channel: IPTVChannel) throws {
        guard let source = selected, isCurrent(channel) else { throw IPTVError.owner }
        var next = document
        if next.favorites[source.id, default: []].contains(channel.id) { next.favorites[source.id]?.remove(channel.id) }
        else { next.favorites[source.id, default: []].insert(channel.id) }
        try persist(next)
    }

    func isCurrent(_ channel: IPTVChannel) -> Bool {
        currentProfile() == profile && channelIndex.channel(id: channel.id) == channel
    }

    private func persist(_ next: IPTVSourceList) throws {
        guard next != document else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            document = next
        } catch { throw IPTVError.storage }
    }

    private func update<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<IPTVStore, Value>, to value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    func cancelLoads() {
        invalidateLoads(pending: false)
    }

    /// Briefly retain the interactive index for an immediate switch back.
    /// Start reclaiming the largest lineups first.
    static func indexGracePeriod(channelCount: Int) -> Duration {
        switch channelCount {
        case 20_000...: .milliseconds(750)
        case 10_000...: .seconds(2)
        default: .seconds(4)
        }
    }

    typealias ArchivePacker = @Sendable (IPTVChannelIndex, IPTVGuide) async throws -> LiveTVArchive

    /// Pack during the grace period. The live index remains authoritative
    /// until both the archive is ready and the return window has elapsed.
    @discardableResult
    func retireLargeLineup(after delay: Duration? = nil,
                           pack: @escaping ArchivePacker = { try LiveTVArchive.pack(index: $0, guide: $1) },
                           releaseRows: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        // An unavailable guide must not pin the entire lineup in memory.
        // Its retry state survives packing and is checked on restoration.
        guard packing == nil, archive == nil, let source = loaded, source == document.selected,
              !loading, !guideLoading, error == nil, channels.count >= 5_000 else { return nil }
        let run = generation
        let deadline = ContinuousClock.now.advanced(by: delay ?? Self.indexGracePeriod(channelCount: channels.count))
        let identity = channelIndex.id
        packing = Task(priority: .utility) { [weak self] in
            defer { if !Task.isCancelled { self?.packing = nil } }
            guard self?.valid(run) == true, self?.loaded == source, self?.channelIndex.id == identity,
                  let result = await self?.archiveForDeparture(using: pack), self?.valid(run) == true else { return }
            if result.byteCount <= Self.reusableArchiveLimit { self?.reusableArchive = result }
            if ContinuousClock.now < deadline {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
            guard let self, self.valid(run), self.loaded == source, self.channelIndex.id == identity,
                  !self.loading, !self.guideLoading else { return }
            self.archive = result
            self.reusableArchive = nil
            releaseRows()
            self.channelIndex = .empty
            if !self.guide.schedules.isEmpty { self.guide = .init() }
            // The index and guide release their buffers on the utility queue.
            // A process-wide allocator sweep cannot be cancelled on return.
            await IPTVRetirement.drain()
        }
        return packing
    }

    private func archiveForDeparture(using pack: @escaping ArchivePacker) async -> LiveTVArchive? {
        if let reusableArchive { return reusableArchive }
        guard !Task.isCancelled, !loading, !guideLoading else { return nil }
        let job = Task.detached(priority: .utility) { [index = channelIndex, guide] in
            try await pack(index, guide)
        }
        return await withTaskCancellationHandler { try? await job.value } onCancel: { job.cancel() }
    }

    private func cancelPacking() {
        packing?.cancel()
        packing = nil
    }

    private func restore(_ value: LiveTVArchive, source: UUID) async -> Bool {
        let run = UUID()
        generation = run
        update(\.loading, to: true)
        defer { if run == generation { update(\.loading, to: false) } }
        let job = Task.detached(priority: .userInitiated) { try value.unpack() }
        let result = await withTaskCancellationHandler { try? await job.value } onCancel: { job.cancel() }
        // A cancelled return should leave the saved data for a later visit.
        guard valid(run), document.selected == source, loaded == source else { return false }
        archive = nil
        if let result {
            if value.byteCount <= Self.reusableArchiveLimit { reusableArchive = value }
            channelIndex = result.index
            if !result.guide.schedules.isEmpty { guide = result.guide }
        } else {
            // The provider remains authoritative if a local decode fails.
            loaded = nil
            guideReady = false
        }
        return true
    }

    private func invalidateLoads(pending: Bool) {
        cancelPacking()
        generation = UUID()
        pendingLineup = pending
        update(\.loading, to: pending)
        update(\.guideLoading, to: false)
    }

    private func clearLineup() {
        // Publish the new source and its loading state in the same turn.
        // Starting its task should not redraw the empty guide a second time.
        invalidateLoads(pending: document.selected != nil)
        archive = nil
        reusableArchive = nil
        loaded = nil
        guideURL = nil
        guideReady = false
        guideRetryAfter = nil
        // The index and guide retire their own storage when the last reader
        // releases it, including readers still held by the outgoing view.
        if !channels.isEmpty { channelIndex = .empty }
        if !guide.schedules.isEmpty { guide = .init() }
        update(\.summary, to: nil)
        update(\.error, to: nil)
        update(\.guideError, to: nil)
    }

    func load(force: Bool = false) async {
        guard !Task.isCancelled, (force || !loading || pendingLineup), currentProfile() == profile, let source = selected else { return }
        cancelPacking()
        if let archive, loaded == source.id {
            guard await restore(archive, source: source.id) else { return }
        }
        pendingLineup = false
        if !force && loaded == source.id {
            await maintainGuide(at: Date())
            return
        }
        if guideURL != nil { discardExpiredGuide(at: Date()) }
        let run = UUID()
        generation = run
        loaded = nil
        update(\.loading, to: true)
        reusableArchive = nil
        update(\.error, to: nil)
        update(\.guideLoading, to: false)
        update(\.guideError, to: nil)
        defer { if run == generation { update(\.loading, to: false) } }
        let saved = await loadConnection(source.id)
        guard valid(run) else { return }
        guard let saved else {
            update(\.error, to: "Edit this source and re-enter its provider details on this Mac.")
            return
        }
        do {
            let result = try await client.indexedLineup(source, connection: saved, replacing: channelIndex,
                                                        guideURL: guideURL, fetchedAt: guideFetchedAt)
            guard valid(run) else { return }
            if let index = result.index { channelIndex = index }
            if (result.index != nil || result.guideURL != guideURL), !guide.schedules.isEmpty {
                guide = .init()
            }
            update(\.summary, to: result.summary)
            guideURL = result.guideURL
            guideReady = false
            guideRetryAfter = nil
            loaded = source.id
            update(\.loading, to: false)
            await loadGuide()
        } catch {
            if valid(run) {
                update(\.error, to: (error as? IPTVError)?.errorDescription ?? "Could not load the channel list. Verify the source, then retry.")
            }
        }
    }

    private var guideFreshness: IPTVGuideFreshness {
        IPTVGuideFreshness(fetchedAt: guideFetchedAt, lastStop: guide.lastStop, retryAfter: guideRetryAfter)
    }

    private func discardExpiredGuide(at now: Date) {
        guard guideFreshness.expired(at: now) else { return }
        // An in-flight conversion may still contain the expired schedules.
        cancelPacking()
        reusableArchive = nil
        guide = IPTVGuide()
        guideReady = false
        update(\.summary, to: IPTVLineupSummary(count: channels.count, skipped: skipped))
    }

    func maintainGuide(at now: Date) async {
        guard !Task.isCancelled, archive == nil, !loading, !guideLoading, currentProfile() == profile,
              guideURL != nil else { return }
        discardExpiredGuide(at: now)
        guard loaded != nil, loaded == document.selected else { return }
        if (!guideReady && guideRetryAfter == nil) || guideFreshness.needsRefresh(at: now) {
            await loadGuide()
        }
    }

    func loadGuide() async {
        guard !Task.isCancelled, archive == nil, !loading, !guideLoading, currentProfile() == profile,
              loaded != nil, loaded == document.selected, let url = guideURL else { return }
        cancelPacking()
        discardExpiredGuide(at: Date())
        let run = generation
        update(\.guideLoading, to: true)
        update(\.guideError, to: nil)
        defer { if run == generation { update(\.guideLoading, to: false) } }
        do {
            let bytes = try await client.fetch(url)
            guard valid(run) else { return }
            let index = channelIndex, previous = guide, skippedCount = skipped
            let work = Task.detached(priority: .utility) {
                let fetchedAt = Date()
                let feed = try autoreleasepool { try IPTVGuide.read(bytes, channels: index.channels, now: fetchedAt) }
                // Past-only feeds should follow the empty-feed refresh
                // interval instead of requesting the same data every tick.
                let parsed = feed.lastStop.map { $0 <= fetchedAt } == true ? IPTVGuide() : feed
                let replacement = parsed.matches(previous) ? nil : Optional(parsed)
                let summary = IPTVLineupSummary(count: index.channels.count, skipped: skippedCount, fetchedAt: fetchedAt)
                return (replacement, summary)
            }
            let (parsed, summary) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            if valid(run) {
                if let parsed {
                    reusableArchive = nil
                    guide = parsed
                }
                guideReady = true
                guideRetryAfter = nil
                update(\.summary, to: summary)
            }
        } catch {
            if valid(run) {
                let now = Date()
                discardExpiredGuide(at: now)
                guideRetryAfter = now.addingTimeInterval(15 * 60)
                update(\.guideError, to: "The programme guide could not be loaded. Channels are still available.")
            }
        }
    }

    /// Shows a fixed lineup without network, credentials or persistence.
    /// For SnapshotHarness and tests only (see `LiveTVPreviewFixture`).
    func installPreview(sources: IPTVSourceList, index: IPTVChannelIndex, guide: IPTVGuide, fetchedAt: Date?,
                        loading: Bool = false) {
        cancelLoads()
        archive = nil
        reusableArchive = nil
        self.loading = loading
        guideURL = nil
        guideRetryAfter = nil
        update(\.error, to: nil)
        update(\.guideError, to: nil)
        document = sources
        channelIndex = index
        self.guide = guide
        summary = loading ? nil : IPTVLineupSummary(count: index.channels.count, skipped: 0, fetchedAt: fetchedAt)
        loaded = sources.selected
        guideReady = true
    }

    private func valid(_ id: UUID) -> Bool { !Task.isCancelled && generation == id && profile == currentProfile() }
}
