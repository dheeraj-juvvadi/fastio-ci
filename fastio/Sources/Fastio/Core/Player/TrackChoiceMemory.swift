import Foundation

/// Track choices for one show: the latest choice, plus per-season choices so a
/// season that needed different tracks keeps them.
struct ShowTrackMemory: Codable, Equatable, Sendable {
    var itemID: String
    var show: RememberedTracks
    var seasons: [String: RememberedTracks]
    var updatedAt: Date
}

enum TrackChange: Equatable, Sendable {
    case audio(TrackDescriptor)
    case subtitle(TrackDescriptor)
    case subtitlesOff

    func applied(to tracks: RememberedTracks) -> RememberedTracks {
        var next = tracks
        switch self {
        case .audio(let descriptor): next.audio = descriptor
        case .subtitle(let descriptor): next.subtitle = descriptor; next.subtitlesOff = false
        case .subtitlesOff: next.subtitle = nil; next.subtitlesOff = true
        }
        return next
    }
}

/// Per-profile memory of mid-show audio/subtitle changes, persisted as JSON next
/// to the profile's other stores. All file I/O happens on this actor, off the main thread.
actor TrackChoiceMemory {
    static let shared = TrackChoiceMemory()
    private let lifetime: TimeInterval = 365 * 24 * 3600
    private let limit = 500
    private var loaded: Set<UUID> = []
    private var profiles: [UUID: [ShowTrackMemory]] = [:]
    /// Deleted profiles: a session that started on one may still try to
    /// record a change after the deletion; it must not recreate the file.
    private var removed: Set<UUID> = []
    private let directory: URL
    private let now: @Sendable () -> Date

    init(directory: URL = StoreLocation.directory, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
    }

    private static func seasonKey(_ season: Int?) -> String { String(season ?? 0) }

    /// The choice to apply: this season's if it has one, otherwise the show's latest.
    func remembered(itemID: String, season: Int?, profileID: UUID) -> RememberedTracks? {
        guard !removed.contains(profileID) else { return nil }
        load(profileID)
        guard let entry = profiles[profileID]?.first(where: { $0.itemID == itemID }),
              now().timeIntervalSince(entry.updatedAt) < lifetime else { return nil }
        let choice = entry.seasons[Self.seasonKey(season)] ?? entry.show
        return choice.isEmpty ? nil : choice
    }

    func record(_ change: TrackChange, itemID: String, season: Int?, profileID: UUID) {
        guard !removed.contains(profileID) else { return }
        load(profileID)
        let date = now()
        var entries = (profiles[profileID] ?? []).filter { date.timeIntervalSince($0.updatedAt) < lifetime }
        let key = Self.seasonKey(season)
        var entry = entries.first(where: { $0.itemID == itemID })
            ?? ShowTrackMemory(itemID: itemID, show: RememberedTracks(), seasons: [:], updatedAt: date)
        // The season starts from what it was actually playing with (its own choice or the show's).
        let seasonBase = entry.seasons[key] ?? entry.show
        let nextSeason = change.applied(to: seasonBase)
        let nextShow = change.applied(to: entry.show)
        guard nextSeason != entry.seasons[key] || nextShow != entry.show else { return }
        entry.seasons[key] = nextSeason
        entry.show = nextShow
        entry.updatedAt = date
        entries.removeAll { $0.itemID == itemID }
        entries.insert(entry, at: 0)
        profiles[profileID] = Array(entries.prefix(limit))
        persist(profileID)
    }

    func count(profileID: UUID) -> Int {
        load(profileID)
        let date = now()
        return profiles[profileID]?.filter { date.timeIntervalSince($0.updatedAt) < lifetime }.count ?? 0
    }

    /// Drops one show's choices so it follows the language preferences again.
    func forget(itemID: String, profileID: UUID) {
        load(profileID)
        guard var entries = profiles[profileID], entries.contains(where: { $0.itemID == itemID }) else { return }
        entries.removeAll { $0.itemID == itemID }
        profiles[profileID] = entries
        persist(profileID)
    }

    /// Removes everything remembered for a profile, including its file
    /// (Forget action, or the profile itself was deleted).
    func forgetAll(profileID: UUID) {
        // No load first: an unreadable file must still go.
        loaded.insert(profileID)
        profiles[profileID] = []
        try? FileManager.default.removeItem(at: file(profileID))
    }

    /// The profile itself was deleted. Removes only this store's file, then
    /// the profile's folder if (and only if) nothing else is left in it, and
    /// refuses later writes for that profile for the rest of the app run.
    func profileRemoved(_ profileID: UUID) {
        removed.insert(profileID)
        forgetAll(profileID: profileID)
        // rmdir refuses a folder that is not empty, so a file another store
        // writes there at the same moment is never removed with it.
        _ = rmdir(file(profileID).deletingLastPathComponent().path)
    }

    private func file(_ profileID: UUID) -> URL {
        directory.appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
            .appendingPathComponent("track-choices.json")
    }

    private func load(_ profileID: UUID) {
        guard loaded.insert(profileID).inserted else { return }
        guard let data = try? Data(contentsOf: file(profileID)),
              let entries = try? Self.decoder.decode([ShowTrackMemory].self, from: data) else { return }
        profiles[profileID] = entries
    }

    private func persist(_ profileID: UUID) {
        let url = file(profileID)
        guard let data = try? Self.encoder.encode(profiles[profileID] ?? []) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970; encoder.outputFormatting = .sortedKeys
        return encoder
    }()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}
