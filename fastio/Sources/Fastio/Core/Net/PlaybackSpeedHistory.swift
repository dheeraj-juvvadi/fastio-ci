import Foundation

struct PlaybackSpeedSnapshot: Equatable, Sendable {
    enum Problem: Equatable, Sendable { case read, write, clear }
    var plays: [PlaybackSpeedPlay] = []
    var liveID: UUID?
    var isPlaying = false
    var savedCount = 0
    var problem: Problem?
}

/// Profile-local diagnostics have their own bounded file. They never take
/// part in Settings decoding, backup documents, account sync or watch history.
actor PlaybackSpeedHistory {
    static let shared = PlaybackSpeedHistory()
    static let limit = 128
    static let lifetime: TimeInterval = 30 * 24 * 3600
    static let byteLimit = 1_048_576
    private let directory: URL
    private let now: @Sendable () -> Date
    private var completed: [UUID: [PlaybackSpeedPlay]] = [:]
    private var live: [UUID: [UUID: PlaybackSpeedAccumulator]] = [:]
    private var problems: [UUID: PlaybackSpeedSnapshot.Problem] = [:]
    private var unreadable: Set<UUID> = []
    private var removed: Set<UUID> = []

    private struct Listener {
        let profileID: UUID
        let continuation: AsyncStream<PlaybackSpeedSnapshot>.Continuation
    }
    private var listeners: [UUID: Listener] = [:]

    init(directory: URL = StoreLocation.directory, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
    }

    /// A single ordered stream per session. The actor reduces live events
    /// without touching disk until the first read or the end of a play.
    func capture(profileID: UUID, startedAt: Date, events: AsyncStream<PlaybackSpeedUpdate>) async {
        guard !removed.contains(profileID) else { return }
        let id = UUID()
        for await update in events {
            guard !removed.contains(profileID) else { return }
            live[profileID, default: [:]][id, default: PlaybackSpeedAccumulator(
                id: id, startedAt: startedAt, startupSeconds: update.startupSeconds
            )].append(update)
            publish(profileID)
        }
        guard let result = live[profileID]?.removeValue(forKey: id) else { return }
        if live[profileID]?.isEmpty == true { live[profileID] = nil }
        record(result.summary(), profileID: profileID)
    }

    func record(_ play: PlaybackSpeedPlay, profileID: UUID) {
        guard !removed.contains(profileID), play.valid else { return }
        load(profileID)
        var entries = completed[profileID] ?? []
        entries.removeAll { $0.id == play.id }
        entries.append(play)
        let next = recent(entries)
        if next != completed[profileID] {
            completed[profileID] = next
            persist(profileID)
        }
        publish(profileID)
    }

    func snapshot(profileID: UUID) -> PlaybackSpeedSnapshot {
        guard !removed.contains(profileID) else { return PlaybackSpeedSnapshot() }
        load(profileID)
        let saved = recent(completed[profileID] ?? [])
        let current = live[profileID]?.values.map { $0.summary() } ?? []
        let latest = current.max { $0.startedAt < $1.startedAt }
        let playing = latest.flatMap { live[profileID]?[$0.id]?.playing } ?? false
        return PlaybackSpeedSnapshot(plays: recent(saved + current), liveID: latest?.id, isPlaying: playing,
                                     savedCount: saved.count, problem: problems[profileID])
    }

    func snapshots(profileID: UUID) -> AsyncStream<PlaybackSpeedSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: PlaybackSpeedSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        continuation.yield(snapshot(profileID: profileID))
        if removed.contains(profileID) {
            continuation.finish()
        } else {
            listeners[id] = Listener(profileID: profileID, continuation: continuation)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.unsubscribe(id) }
            }
        }
        return stream
    }

    private func unsubscribe(_ id: UUID) { listeners[id] = nil }

    private func publish(_ profileID: UUID) {
        guard !listeners.isEmpty else { return }
        let recipients = listeners.values.filter { $0.profileID == profileID }
        guard !recipients.isEmpty else { return }
        let value = snapshot(profileID: profileID)
        for listener in recipients { listener.continuation.yield(value) }
    }

    /// User confirmation covers completed plays only. A concurrent live
    /// session keeps collecting until it ends.
    func clearCompleted(profileID: UUID) {
        guard !removed.contains(profileID) else { return }
        do {
            try deleteFile(profileID)
            completed[profileID] = []
            problems[profileID] = nil
            unreadable.remove(profileID)
        } catch {
            problems[profileID] = .clear
        }
        publish(profileID)
    }

    func profileRemoved(_ profileID: UUID) {
        removed.insert(profileID)
        completed[profileID] = nil
        live[profileID] = nil
        problems[profileID] = nil
        unreadable.remove(profileID)
        try? deleteFile(profileID)
        _ = rmdir(file(profileID).deletingLastPathComponent().path)
        for (id, listener) in listeners.filter({ $0.value.profileID == profileID }) {
            listener.continuation.yield(PlaybackSpeedSnapshot())
            listener.continuation.finish()
            listeners[id] = nil
        }
    }

    private func recent(_ entries: [PlaybackSpeedPlay]) -> [PlaybackSpeedPlay] {
        let date = now()
        var seen: Set<UUID> = []
        let ordered = entries.filter {
            let age = date.timeIntervalSince($0.startedAt)
            return age >= 0 && age <= Self.lifetime && $0.valid
        }.sorted {
            $0.startedAt != $1.startedAt ? $0.startedAt > $1.startedAt : $0.id.uuidString < $1.id.uuidString
        }
        return Array(ordered.filter { seen.insert($0.id).inserted }.prefix(Self.limit))
    }

    private func file(_ profileID: UUID) -> URL {
        directory.appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
            .appendingPathComponent("playback-speeds-v1.json")
    }

    private func deleteFile(_ profileID: UUID) throws {
        let url = file(profileID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.removeItem(at: url)
    }

    private func load(_ profileID: UUID) {
        guard completed[profileID] == nil else { return }
        completed[profileID] = []
        let url = file(profileID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= Self.byteLimit else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let rows = try decoder.decode([PlaybackSpeedPlay].self, from: data)
            let kept = recent(rows)
            completed[profileID] = kept
            if rows.count != kept.count { persist(profileID) }
        } catch {
            // Keep the unreadable file intact until the user explicitly clears it.
            unreadable.insert(profileID)
            problems[profileID] = .read
        }
    }

    private func persist(_ profileID: UUID) {
        guard !unreadable.contains(profileID), !removed.contains(profileID) else { return }
        let url = file(profileID)
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            let data = try encoder.encode(completed[profileID] ?? [])
            guard data.count <= Self.byteLimit else { throw CocoaError(.fileWriteOutOfSpace) }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            problems[profileID] = nil
        } catch {
            problems[profileID] = .write
        }
    }
}
