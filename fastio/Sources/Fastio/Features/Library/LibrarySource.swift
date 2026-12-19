import Foundation

enum LibrarySource: String, CaseIterable, Identifiable, Sendable {
    case local = "Local", trakt = "Trakt", simkl = "Simkl", mdblist = "MDBList"
    case plex = "Plex", jellyfin = "Jellyfin", emby = "Emby", silo = "Silo"
    var id: String { rawValue }
    var provider: TrackingProviderId? {
        switch self {
        case .trakt: return .trakt
        case .simkl: return .simkl
        case .mdblist: return .mdblist
        default: return nil
        }
    }
    var isMediaServer: Bool { self == .plex || self == .jellyfin || self == .emby || self == .silo }
}

struct RemoteLibraryList: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    var description: String?
    var privacy: String?
    var mediaType: String?
}

struct RemoteLibrarySnapshot: Codable, Sendable {
    var items: [LibraryItem] = []
    var lists: [RemoteLibraryList] = []
    var watchedKeys: Set<String> = []
    var fetchedAt: Date = Date()
}

struct LibraryFilters: Equatable {
    var query = ""
    var genre: String?
    var year: String?
    var watched: Bool?
    var listID: String?
    var count: Int {
        [!query.isEmpty, genre != nil, year != nil, watched != nil, listID != nil].filter { $0 }.count
    }
    func includes(_ item: LibraryItem, isWatched: @autoclosure () -> Bool) -> Bool {
        (query.isEmpty || item.name.localizedCaseInsensitiveContains(query))
            && (genre == nil || item.genres.contains(genre!))
            && (year == nil || item.releaseInfo?.contains(year!) == true)
            && (watched == nil || watched == isWatched())
            && (listID == nil || item.listKeys.contains(listID!))
    }
}

enum ProfileLibraryStorage {
    static func mayMigrate(to profileID: UUID?) -> Bool {
        guard let profileID else { return false }
        let file = StoreLocation.directory.appendingPathComponent("legacy-library-owner.json")
        if let data = try? Data(contentsOf: file), let owner = try? JSONDecoder().decode(UUID.self, from: data) {
            return owner == profileID
        }
        guard !FileManager.default.fileExists(atPath: file.path) else { return false }
        do {
            try FileManager.default.createDirectory(at: StoreLocation.directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(profileID).write(to: file, options: .atomic)
            return true
        } catch { return false }
    }

    static func file(_ name: String, profileID: UUID?) -> URL {
        guard let profileID else { return StoreLocation.directory.appendingPathComponent("\(name).json") }
        return StoreLocation.directory.appendingPathComponent("profiles/\(profileID.uuidString.lowercased())/\(name).json")
    }

    static func prepare(_ file: URL, legacyName: String, migrateLegacy: Bool) {
        guard !FileManager.default.fileExists(atPath: file.path), migrateLegacy else { return }
        let legacy = Self.file(legacyName, profileID: nil)
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: legacy, to: file)
        } catch { }
    }

    static func preserveUnreadable(_ file: URL) {
        let suffix = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.moveItem(at: file, to: URL(fileURLWithPath: file.path + ".bak-\(suffix)"))
    }
}
