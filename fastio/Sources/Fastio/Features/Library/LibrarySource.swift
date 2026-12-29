import Dispatch
import Foundation
import os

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
    typealias Reader = @Sendable (URL) throws -> Data

    // The owner check and the four copies are one ordered operation, even if a
    // profile switch or the search-history migration arrives during launch.
    fileprivate static let queue = DispatchQueue(label: "com.fastio.profile.library", qos: .utility)

    static func mayMigrate(to profileID: UUID?) -> Bool {
        let directory = StoreLocation.directory
        return queue.sync { claimLegacyFiles(for: profileID, in: directory) }
    }

    fileprivate static func claimLegacyFiles(for profileID: UUID?, in directory: URL,
                                             read: Reader = { try Data(contentsOf: $0) }) -> Bool {
        guard let profileID else { return false }
        let file = directory.appendingPathComponent("legacy-library-owner.json")
        do {
            return try JSONDecoder().decode(UUID.self, from: read(file)) == profileID
        } catch where isMissing(error) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(profileID).write(to: file, options: .withoutOverwriting)
                return true
            } catch { return false }
        } catch { return false }
    }

    static func file(_ name: String, profileID: UUID?, in directory: URL = StoreLocation.directory) -> URL {
        guard let profileID else { return directory.appendingPathComponent("\(name).json") }
        return directory.appendingPathComponent("profiles/\(profileID.uuidString.lowercased())/\(name).json")
    }

    static func prepare(_ file: URL, legacyName: String, migrateLegacy: Bool) {
        guard migrateLegacy else { return }
        let legacy = Self.file(legacyName, profileID: nil)
        queue.sync { _ = try? copyIfAbsent(from: legacy, to: file) }
    }

    private static func copyIfAbsent(from legacy: URL, to file: URL) throws {
        let fm = FileManager.default
        guard legacy != file, !fm.fileExists(atPath: file.path), fm.fileExists(atPath: legacy.path) else { return }
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: legacy, to: file)
    }

    static func isMissing(_ error: Error) -> Bool {
        guard let error = error as? CocoaError else { return false }
        return error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }

    @discardableResult
    static func preserveUnreadable(_ file: URL) -> Bool {
        let suffix = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
        do {
            try FileManager.default.moveItem(at: file, to: URL(fileURLWithPath: file.path + ".bak-\(suffix)"))
            return true
        } catch { return false }
    }

    /// Only a missing file or a successfully rescued one authorizes a fresh
    /// document. A failed read, copy or rescue leaves the store read-only.
    fileprivate static func load<Value: Decodable>(_ file: URL, legacy: URL?, empty: Value,
                                                   read: Reader) -> Value? {
        if let legacy {
            do { try copyIfAbsent(from: legacy, to: file) }
            catch { return nil }
        }
        let data: Data
        do { data = try read(file) }
        catch { return isMissing(error) ? empty : nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return try decoder.decode(Value.self, from: data) }
        catch { return preserveUnreadable(file) ? empty : nil }
    }
}

/// One immutable selection and one read per profile document. Object identity
/// distinguishes A → B → A. The worker never waits on the UI, so an early edit
/// can join the same read without issuing another read or losing the edit.
final class ProfileLibraryBootstrap: Sendable {
    struct Snapshot: Sendable {
        let library: [LibraryItem]?
        let collections: [UserCollection]?
        let display: LibraryDisplaySettings.Stored?
        let watched: [WatchedItem]?
    }

    let profileID: UUID
    let directory: URL
    private let ready = DispatchGroup()
    private let result = OSAllocatedUnfairLock(initialState: Snapshot(library: nil, collections: nil, display: nil, watched: nil))

    init(profileID: UUID, directory: URL = StoreLocation.directory, pending: PendingLibrarySaves,
         read: @escaping ProfileLibraryStorage.Reader = { try Data(contentsOf: $0) }) {
        self.profileID = profileID
        self.directory = directory
        let queued = pending.snapshot(at: file("library"))
        ready.enter()
        ProfileLibraryStorage.queue.async { [self] in
            defer { ready.leave() }
            let migrate = ProfileLibraryStorage.claimLegacyFiles(for: profileID, in: directory, read: read)
            func load<T: Decodable>(_ name: String, empty: T) -> T? {
                let legacy = migrate ? ProfileLibraryStorage.file(name, profileID: nil, in: directory) : nil
                return ProfileLibraryStorage.load(self.file(name), legacy: legacy, empty: empty, read: read)
            }
            let snapshot = Snapshot(
                library: queued ?? load("library", empty: [LibraryItem]()),
                collections: load("collections", empty: [UserCollection]()),
                display: load("library-display", empty: LibraryDisplaySettings.Stored()),
                watched: load("watched", empty: [WatchedItem]())?.sorted { $0.markedAt > $1.markedAt }
            )
            result.withLock { $0 = snapshot }
        }
    }

    func file(_ name: String) -> URL {
        ProfileLibraryStorage.file(name, profileID: profileID, in: directory)
    }

    func whenReady(_ apply: @escaping @MainActor @Sendable (ProfileLibraryBootstrap) -> Void) {
        ready.notify(queue: .main) { MainActor.assumeIsolated { apply(self) } }
    }

    fileprivate func snapshot() -> Snapshot {
        ready.wait()
        return result.withLock { $0 }
    }
}

/// Store-side binding. Receiving a placeholder never grants write permission.
/// The synchronous path serves explicit file overrides and standalone stores.
final class ProfileLibraryDocument<Value: Decodable & Sendable> {
    private let name: String
    private let empty: Value
    private let key: KeyPath<ProfileLibraryBootstrap.Snapshot, Value?>
    private var pending: ProfileLibraryBootstrap?
    private var boundFile: URL?
    var file: URL { boundFile ?? ProfileLibraryStorage.file(name, profileID: nil) }
    private(set) var isHydrated = false

    init(_ name: String, empty: Value, key: KeyPath<ProfileLibraryBootstrap.Snapshot, Value?>) {
        self.name = name
        self.empty = empty
        self.key = key
    }

    func bind(_ batch: ProfileLibraryBootstrap?) {
        pending = batch
        isHydrated = false
        boundFile = batch?.file(name)
    }

    @discardableResult
    func hydrate(_ expected: ProfileLibraryBootstrap? = nil, publish: (Value) -> Void) -> Bool {
        if let expected, expected !== pending { return false }
        guard let batch = pending else { return isHydrated }
        let value = batch.snapshot()[keyPath: key]
        pending = nil
        if let value { publish(value) }
        isHydrated = value != nil && pending == nil && boundFile == batch.file(name)
        return isHydrated
    }

    func open(_ url: URL, migrateLegacy: Bool = false, queued: Value? = nil, publish: (Value) -> Void) {
        guard boundFile != url || !isHydrated else { return }
        if boundFile == url, pending != nil { hydrate(publish: publish); return }
        pending = nil
        isHydrated = false
        boundFile = url
        let legacy = migrateLegacy ? ProfileLibraryStorage.file(name, profileID: nil) : nil
        let value = queued ?? ProfileLibraryStorage.queue.sync {
            ProfileLibraryStorage.load(url, legacy: legacy, empty: empty, read: { try Data(contentsOf: $0) })
        }
        publish(value ?? empty)
        isHydrated = value != nil && pending == nil && boundFile == url
    }
}
