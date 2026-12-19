import Foundation
import Combine

// MARK: - Viewing ledger
//
// Watch history keeps the latest position of a title. It cannot say how long
// anyone watched, so nothing here is derived from it. The ledger counts genuine
// playback from the moment it first runs, per profile, and every figure on the
// Stats page says where counting began.

/// One hour of one day, for one title or episode.
struct ViewingSlice: Codable, Hashable, Sendable {
    /// Local calendar day, "2026-12-01".
    var day: String
    var hour: Int
    var itemID: String
    var mediaType: String
    var title: String
    var poster: String?
    var season: Int?
    var episode: Int?
    var seconds: Double

    var mediaKey: String { WatchHistory.key(itemID: itemID, season: season, episode: episode) }
    var isEpisode: Bool { season != nil && episode != nil }
}

/// Playback that genuinely reached the end of a title.
struct ViewingFinish: Codable, Hashable, Sendable {
    var day: String
    var mediaKey: String
    var itemID: String
    var title: String
    var isEpisode: Bool
}

struct ViewingDocument: Codable, Equatable, Sendable {
    static let currentVersion = 1
    var version = ViewingDocument.currentVersion
    /// The first instant counting was possible for this profile.
    var since: Date
    var slices: [ViewingSlice] = []
    var finishes: [ViewingFinish] = []
}

/// Turns player samples into seconds actually watched.
///
/// Credit needs two consecutive samples of the same session and title, both
/// playing, close together on the monotonic clock (which stops while the Mac
/// sleeps), with the picture moving forward by a plausible amount. The credit is
/// the smaller of clock time and picture time, so seeks, pauses, buffering,
/// stalls, sleep and repeated samples all count for nothing extra.
struct ViewingMeter {
    static let maximumGap: TimeInterval = 5
    /// The player's fastest speed, plus room for one late sample.
    static let maximumRate = 4.2

    private struct Last {
        var session: UUID
        var key: String
        var position: Double
        var uptime: TimeInterval
        var playing: Bool
    }
    private var last: Last?

    mutating func credit(for sample: PlaybackTelemetry, uptime: TimeInterval) -> Double {
        let key = WatchHistory.key(itemID: sample.itemID, season: sample.season, episode: sample.episode)
        let playing = !sample.paused && !sample.buffering && sample.position.isFinite && sample.position >= 0
        defer {
            last = Last(session: sample.sessionID, key: key, position: sample.position, uptime: uptime, playing: playing)
        }
        guard let last, last.session == sample.sessionID, last.key == key, last.playing, playing else { return 0 }
        let clock = uptime - last.uptime
        let picture = sample.position - last.position
        guard clock > 0, clock <= Self.maximumGap, picture > 0 else { return 0 }
        guard picture <= clock * Self.maximumRate + 1 else { return 0 }
        return min(clock, picture)
    }

    mutating func reset() { last = nil }
}

@MainActor
final class ViewingLedger: ObservableObject {
    static let shared = ViewingLedger()

    @Published private(set) var document: ViewingDocument? {
        didSet { revision &+= 1 }
    }
    private(set) var revision: UInt64 = 0
    @Published private(set) var loadFailed = false

    private(set) var profileID: UUID?
    private var meter = ViewingMeter()
    /// A session belongs to the profile that started it, whoever is active later.
    private var sessionOwner: (session: UUID, profile: UUID)?
    private var creditedInSession: [String: Double] = [:]
    private var subscriptions: Set<AnyCancellable> = []
    private var dirty = false
    private var lastSave = Date.distantPast
    private var generation = 0
    private let calendar: Calendar

    init(calendar: Calendar = .current) { self.calendar = calendar }

    nonisolated static func fileURL(profileID: UUID) -> URL {
        StoreLocation.directory.appendingPathComponent("stats", isDirectory: true)
            .appendingPathComponent("\(profileID.uuidString.lowercased()).json")
    }

    func start() {
        guard subscriptions.isEmpty else { return }
        PlayerBridge.shared.telemetryPublisher
            .sink { [weak self] sample in self?.ingest(sample) }
            .store(in: &subscriptions)
        Settings.shared.$activeProfileID.removeDuplicates()
            .sink { [weak self] id in self?.activate(id) }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .init("NSApplicationWillTerminateNotification"))
            .sink { [weak self] _ in self?.save(force: true) }
            .store(in: &subscriptions)
    }

    func activate(_ id: UUID?) {
        guard id != profileID || document == nil else { return }
        save(force: true)
        profileID = id
        document = nil
        loadFailed = false
        meter.reset()
        generation += 1
        guard let id else { return }
        let token = generation
        let url = Self.fileURL(profileID: id)
        PersistenceWriter.shared.enqueue {
            let loaded = Self.read(url)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, token == self.generation else { return }
                    switch loaded {
                    case .success(let document): self.adopt(document ?? ViewingDocument(since: Date()))
                    case .failure: self.loadFailed = true
                    }
                }
            }
        }
    }

    func adopt(_ document: ViewingDocument) {
        self.document = document
        // The start of counting is itself a fact worth keeping.
        if document.slices.isEmpty { dirty = true; save(force: true) }
    }

    func ingest(_ sample: PlaybackTelemetry?, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
                now: Date = Date()) {
        guard let sample else {
            meter.reset()
            sessionOwner = nil
            creditedInSession = [:]
            save(force: true)
            return
        }
        if sessionOwner?.session != sample.sessionID {
            sessionOwner = profileID.map { (sample.sessionID, $0) }
            creditedInSession = [:]
        }
        let seconds = meter.credit(for: sample, uptime: uptime)
        guard seconds > 0, let profileID, sessionOwner?.profile == profileID, document != nil else { return }
        record(sample, seconds: seconds, now: now)
        save(force: false)
    }

    private func record(_ sample: PlaybackTelemetry, seconds: Double, now: Date) {
        guard var document else { return }
        let parts = calendar.dateComponents([.year, .month, .day, .hour], from: now)
        let day = ViewingStats.dayKey(parts)
        let hour = parts.hour ?? 0
        let key = WatchHistory.key(itemID: sample.itemID, season: sample.season, episode: sample.episode)
        // The newest slices are last; the match is nearly always the final one.
        if let index = document.slices.lastIndex(where: { $0.day == day && $0.hour == hour && $0.mediaKey == key }) {
            document.slices[index].seconds += seconds
            document.slices[index].title = sample.title
            if let poster = sample.poster, !poster.isEmpty { document.slices[index].poster = poster }
        } else {
            document.slices.append(ViewingSlice(day: day, hour: hour, itemID: sample.itemID, mediaType: sample.mediaType,
                title: sample.title, poster: sample.poster, season: sample.season, episode: sample.episode,
                seconds: seconds))
        }
        let total = (creditedInSession[key] ?? 0) + seconds
        creditedInSession[key] = total
        // Dragging to the credits is not watching: a finish needs a minute of
        // counted playback in this session as well as the position.
        if total >= 60, WatchHistory.isProgressComplete(positionSeconds: sample.position,
                                                       durationSeconds: sample.duration, isEnded: false),
           !document.finishes.contains(where: { $0.mediaKey == key && $0.day == day }) {
            document.finishes.append(ViewingFinish(day: day, mediaKey: key, itemID: sample.itemID, title: sample.title,
                                                   isEpisode: sample.season != nil && sample.episode != nil))
        }
        self.document = document
        dirty = true
    }

    func save(force: Bool) {
        guard dirty, let document, let profileID,
              force || Date().timeIntervalSince(lastSave) > 15 else { return }
        dirty = false
        lastSave = Date()
        let url = Self.fileURL(profileID: profileID)
        PersistenceWriter.shared.enqueue {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(document).write(to: url, options: .atomic)
            } catch {
                print("[fastio] viewing stats save failed: \(error.localizedDescription)")
            }
        }
    }

    enum ReadError: Error { case unreadable }

    /// nil when there is no file yet. An unreadable file is set aside, never
    /// overwritten, and this run counts nothing rather than starting a new total.
    nonisolated static func read(_ url: URL) -> Result<ViewingDocument?, ReadError> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .success(nil) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url),
              let document = try? decoder.decode(ViewingDocument.self, from: data),
              document.version <= ViewingDocument.currentVersion else {
            return .failure(.unreadable)
        }
        return .success(document)
    }
}
