import CryptoKit
import Darwin
import Foundation

/// The disk record never includes a title, filename, URL, service identifier,
/// provider key or raw sample. The same media in two profiles hashes differently.
struct ResumeMatchKey: Equatable, Sendable {
    let profile: UUID
    let media: Data
    let copy: Data

    init?(profile: UUID, item: String, type: MediaType, season: Int?, episode: Int?, input: SeekAudioInput) {
        guard !item.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, item.utf8.count <= 1024 else { return nil }
        switch type {
        case .movie:
            guard season == nil, episode == nil else { return nil }
        case .series, .tv:
            guard let season, let episode, season >= 0, episode > 0 else { return nil }
        default: return nil
        }
        func digest(_ value: String) -> Data {
            Data(SHA256.hash(data: Data("\(profile.uuidString)|\(value)".utf8)).prefix(16))
        }
        self.profile = profile
        media = digest("media|\(type.rawValue)|\(season ?? -1)|\(episode ?? -1)|\(item)")
        if let key = input.cacheKey { copy = digest("cache|\(key)") }
        else if let file = input.file { copy = digest("file|\(file.standardizedFileURL.path)") }
        else { return nil }
    }
}

/// Require the exact progress row that produced the sample. History's ISO
/// dates have whole-second precision when the app restarts.
struct ResumeMatchProgress: Equatable, Codable, Sendable {
    let position: Double
    let duration: Double
    let recorded: Date

    init?(entry: WatchHistoryEntry, requested: Double) {
        guard !entry.isEffectivelyCompleted, entry.remoteProgressPercent == nil,
              requested.isFinite, abs(entry.positionSeconds - requested) <= 0.25,
              Self.interior(requested, duration: entry.durationSeconds),
              entry.updatedAt.timeIntervalSince1970.isFinite else { return nil }
        position = entry.positionSeconds
        duration = entry.durationSeconds
        recorded = Date(timeIntervalSince1970: floor(entry.updatedAt.timeIntervalSince1970))
    }

    static func interior(_ position: Double, duration: Double, excluding segments: [SkipSegment] = []) -> Bool {
        guard duration.isFinite, (600...43_200).contains(duration), position.isFinite,
              position >= min(600, max(300, duration * 0.12)), position < duration * 0.85,
              position + 17 < duration - 240 else { return false }
        // Include a small margin for timing jitter at either segment boundary.
        return !segments.contains { $0.isValid && $0.end >= position - 2 && $0.start <= position + 19 }
    }
}

actor ResumeMatchStore {
    static let shared = ResumeMatchStore(directory: StoreLocation.directory)
    static let lifetime: TimeInterval = 30 * 24 * 3600
    static let capacity = 32
    private static let byteLimit = 64 * 1024

    private struct Row: Codable {
        let media: Data
        let copy: Data
        let progress: ResumeMatchProgress
        let print: ResumeMatchPrint
    }

    private let directory: URL
    private let now: @Sendable () -> Date
    private var removed = Set<UUID>()

    init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
    }

    private func file(_ profile: UUID) -> URL {
        directory.appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(profile.uuidString, isDirectory: true)
            .appendingPathComponent("resume-match-v1.plist")
    }

    func profileRemoved(_ profile: UUID) {
        removed.insert(profile)
        let url = file(profile)
        try? FileManager.default.removeItem(at: url)
        _ = rmdir(url.deletingLastPathComponent().path)
    }

    func previous(for key: ResumeMatchKey, progress: ResumeMatchProgress) -> ResumeMatchPrint? {
        guard !removed.contains(key.profile), !Task.isCancelled,
              let row = load(key.profile).first(where: { $0.media == key.media }),
              row.copy != key.copy, row.progress == progress, row.print.usable else { return nil }
        return row.print
    }

    @discardableResult
    func save(_ print: ResumeMatchPrint, for key: ResumeMatchKey, progress: ResumeMatchProgress) -> Bool {
        guard !removed.contains(key.profile), !Task.isCancelled, print.usable,
              fresh(progress), ResumeMatchProgress.interior(progress.position, duration: progress.duration) else { return false }
        var rows = load(key.profile)
        guard !rows.contains(where: { $0.media == key.media && $0.progress.recorded > progress.recorded }) else { return false }
        rows.removeAll { $0.media == key.media }
        rows.insert(Row(media: key.media, copy: key.copy, progress: progress, print: print), at: 0)
        return persist(Array(rows.prefix(Self.capacity)), for: key.profile)
    }

    private func fresh(_ progress: ResumeMatchProgress) -> Bool {
        let age = now().timeIntervalSince(progress.recorded)
        return age >= 0 && age < Self.lifetime
    }

    private func load(_ profile: UUID) -> [Row] {
        let url = file(profile)
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= Self.byteLimit else { return [] }
        let size = Int(info.st_size)
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Int in
            guard let destination = bytes.baseAddress else { return -1 }
            return Darwin.read(fd, destination, size)
        }
        guard count == size, let rows = try? PropertyListDecoder().decode([Row].self, from: data),
              rows.count <= Self.capacity else { return [] }
        let active = rows.filter {
            $0.media.count == 16 && $0.copy.count == 16 && fresh($0.progress)
                && $0.print.reference.count == 42 && $0.print.confirmation.count == 18
        }
        if active.count != rows.count { _ = persist(active, for: profile) }
        return active
    }

    private func persist(_ rows: [Row], for profile: UUID) -> Bool {
        let url = file(profile), fm = FileManager.default
        guard !Task.isCancelled, !removed.contains(profile) else { return false }
        if rows.isEmpty { try? fm.removeItem(at: url); return true }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(rows), data.count <= Self.byteLimit else { return false }
        let folder = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { return false }
        let temp = folder.appendingPathComponent(".resume-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]),
              !Task.isCancelled else { return false }
        return Darwin.rename(temp.path, url.path) == 0
    }
}
