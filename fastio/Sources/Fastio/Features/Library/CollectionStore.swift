import Foundation
import Combine

// Local saved titles and upstream-compatible dynamic folders share profile storage.

public struct UserCollection: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var description: String?
    public var backdropImageUrl: String?
    public var pinToTop: Bool
    public var items: [LibraryItem]
    public var folders: [CollectionFolderDefinition] = []
    public var viewMode: String = "TABBED_GRID"
    public var showAllTab: Bool = true
    public var extraFields: [String: CollectionJSON] = [:]
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        description: String? = nil,
        backdropImageUrl: String? = nil,
        pinToTop: Bool = false,
        items: [LibraryItem] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.backdropImageUrl = backdropImageUrl
        self.pinToTop = pinToTop
        self.items = items
        self.createdAt = createdAt
    }

    public func encode(to encoder: Encoder) throws {
        var raw = extraFields
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        func value<T: Encodable>(_ v: T) throws -> CollectionJSON { try JSONDecoder().decode(CollectionJSON.self, from: e.encode(v)) }
        raw["id"] = .string(id); raw["title"] = .string(title)
        raw["description"] = description.map(CollectionJSON.string)
        raw["backdropImageUrl"] = backdropImageUrl.map(CollectionJSON.string)
        raw["pinToTop"] = .bool(pinToTop); raw["viewMode"] = .string(viewMode); raw["showAllTab"] = .bool(showAllTab)
        raw["folders"] = try value(folders); raw["items"] = try value(items); raw["createdAt"] = try value(createdAt)
        var c = encoder.singleValueContainer(); try c.encode(raw)
    }

    public func contains(id: String, type: String) -> Bool {
        items.contains { $0.id == id && $0.type.lowercased() == type.lowercased() }
    }

    enum CodingKeys: String, CodingKey {
        case id, title, description, backdropImageUrl, pinToTop, items, createdAt, folders, viewMode, showAllTab
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        title = (try? c.decode(String.self, forKey: .title)) ?? "Collection"
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        backdropImageUrl = try? c.decodeIfPresent(String.self, forKey: .backdropImageUrl)
        pinToTop = (try? c.decodeIfPresent(Bool.self, forKey: .pinToTop)) ?? false
        items = (try? c.decodeIfPresent([LibraryItem].self, forKey: .items)) ?? []
        folders = try c.decodeIfPresent([CollectionFolderDefinition].self, forKey: .folders) ?? []
        viewMode = try c.decodeIfPresent(String.self, forKey: .viewMode) ?? "TABBED_GRID"
        showAllTab = try c.decodeIfPresent(Bool.self, forKey: .showAllTab) ?? true
        extraFields = try decoder.singleValueContainer().decode([String: CollectionJSON].self)
        createdAt = (try? c.decode(Date.self, forKey: .createdAt)) ?? Date()
    }
}

public final class CollectionStore: ObservableObject {
    public static let shared = CollectionStore()

    @Published public private(set) var persistenceError: String?
    @Published public private(set) var collections: [UserCollection] = []

    public static var fileURL: URL { shared.currentFile }
    private let document = ProfileLibraryDocument("collections", empty: [UserCollection](), key: \.collections)
    var currentFile: URL { document.file }
    var isHydrated: Bool { document.isHydrated }
    private let storageDirectory: URL?

    init(storageDirectory: URL? = nil) {
        self.storageDirectory = storageDirectory
        if let storageDirectory { open(storageDirectory.appendingPathComponent("collections.json")) }
    }

    func bind(_ batch: ProfileLibraryBootstrap?) {
        document.bind(batch)
        if !collections.isEmpty { collections = [] }
        if persistenceError != nil { persistenceError = nil }
    }

    @discardableResult
    func hydrate(_ batch: ProfileLibraryBootstrap? = nil) -> Bool {
        document.hydrate(batch) { collections = $0 }
    }

    private func canEdit() -> Bool {
        guard hydrate() else {
            persistenceError = "Could not load collections. Check folder permissions before editing."
            return false
        }
        return true
    }

    public func syncProfile(_ profileID: UUID?, migrateLegacy: Bool) {
        if let storageDirectory {
            open(storageDirectory.appendingPathComponent("profiles/\(profileID?.uuidString ?? "guest")/collections.json"))
        } else if let profileID {
            open(ProfileLibraryStorage.file("collections", profileID: profileID), migrateLegacy: migrateLegacy)
        } else {
            bind(nil)
        }
    }

    private func open(_ file: URL, migrateLegacy: Bool = false) {
        guard currentFile != file || !isHydrated else { return }
        persistenceError = nil
        document.open(file, migrateLegacy: migrateLegacy) { collections = $0 }
        if !isHydrated { persistenceError = "Could not load collections. Check folder permissions before editing." }
    }

    /// Pinned collections first, preserving explicit order within each group.
    public var ordered: [UserCollection] {
        collections.sorted { lhs, rhs in
            if lhs.pinToTop != rhs.pinToTop { return lhs.pinToTop }
            return false // Stable array order within the pinned/unpinned groups.
        }
    }

    public func collection(id: String) -> UserCollection? {
        collections.first { $0.id == id }
    }

    @discardableResult
    public func create(title: String, backdropImageUrl: String? = nil) -> UserCollection {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let collection = UserCollection(
            title: trimmed.isEmpty ? "New Collection" : trimmed,
            backdropImageUrl: backdropImageUrl
        )
        guard canEdit() else { return collection }
        collections.append(collection)
        save()
        return collection
    }

    public func rename(id: String, title: String) {
        guard canEdit(), let index = collections.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        collections[index].title = trimmed
        save()
    }

    public func describe(id: String, description: String) {
        guard canEdit(), let index = collections.firstIndex(where: { $0.id == id }) else { return }
        collections[index].description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        save()
    }

    public func setPinned(_ pinned: Bool, id: String) {
        guard canEdit(), let index = collections.firstIndex(where: { $0.id == id }) else { return }
        collections[index].pinToTop = pinned
        save()
    }

    public func delete(id: String) {
        guard canEdit() else { return }
        collections.removeAll { $0.id == id }
        // Drop the membership from every saved item.
        for item in LibraryStore.shared.items {
            if item.listKeys.contains(id) {
                LibraryStore.shared.removeFromList(listKey: id, id: item.id, type: item.type)
            }
        }
        save()
    }

    /// Commit a new draft in one write. Never create a placeholder while
    /// the editor is open, or write into a profile that replaced its owner.
    func createDefinition(_ collection: UserCollection, expectedFile: URL) throws {
        guard expectedFile == currentFile, canEdit() else {
            throw CollectionDefinitionError.invalid("The active profile changed. Reopen the editor.")
        }
        guard !collections.contains(where: { $0.id == collection.id }) else {
            throw CollectionDefinitionError.invalid("This collection already exists.")
        }
        try Self.validate([collection])
        collections.append(collection)
        save()
        if let persistenceError {
            collections.removeLast()
            throw CollectionDefinitionError.invalid(persistenceError)
        }
    }

    func updateDefinition(_ collection: UserCollection, expectedFile: URL) throws {
        guard expectedFile == currentFile, canEdit() else { throw CollectionDefinitionError.invalid("The active profile changed. Reopen the editor.") }
        guard let index = collections.firstIndex(where: { $0.id == collection.id }) else { throw CollectionDefinitionError.invalid("This collection was removed.") }
        try Self.validate([collection])
        // Keep membership changes made while the definition editor was open.
        var updated = collection
        updated.items = collections[index].items
        let previous = collections[index]
        collections[index] = updated
        save()
        if let persistenceError { collections[index] = previous; throw CollectionDefinitionError.invalid(persistenceError) }
    }

    func move(id: String, by offset: Int) {
        guard canEdit(), let index = collections.firstIndex(where: { $0.id == id }), collections.indices.contains(index + offset) else { return }
        collections.swapAt(index, index + offset); save()
    }

    /// A pinned collection can only move past a sibling in the same group.
    /// Respect the displayed order even when the stored groups are interleaved.
    func moveWithinGroup(id: String, by step: Int) {
        guard canEdit(), let index = collections.firstIndex(where: { $0.id == id }), step == 1 || step == -1 else { return }
        let group = collections.indices.filter { collections[$0].pinToTop == collections[index].pinToTop }
        guard let slot = group.firstIndex(of: index), group.indices.contains(slot + step) else { return }
        let other = group[slot + step]
        collections.swapAt(index, other)
        save()
        if persistenceError != nil { collections.swapAt(index, other) }
    }

    static func validate(_ values: [UserCollection]) throws {
        var ids = Set<String>()
        for collection in values {
            guard !collection.id.isEmpty, !collection.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ids.insert(collection.id).inserted else { throw CollectionDefinitionError.invalid("Collections need unique IDs and nonempty names.") }
            var folderIDs = Set<String>()
            for folder in collection.folders {
                guard !folder.id.isEmpty, !folder.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      folderIDs.insert(folder.id).inserted else { throw CollectionDefinitionError.invalid("Folders need unique IDs and nonempty names.") }
                for source in folder.sources { try source.validate() }
            }
        }
    }

    func importDefinitions(_ data: Data, expectedFile: URL) throws {
        guard expectedFile == currentFile, canEdit() else { throw CollectionDefinitionError.invalid("The active profile changed.") }
        guard data.count <= 5_000_000 else { throw CollectionDefinitionError.invalid("Collection import is limited to 5 MB.") }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let raw = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              raw.allSatisfy({ ($0["id"] as? String)?.isEmpty == false && ($0["title"] as? String)?.isEmpty == false }) else {
            throw CollectionDefinitionError.invalid("Import must be an array of collections with IDs and titles.")
        }
        let incoming = try decoder.decode([UserCollection].self, from: data)
        try Self.validate(incoming)
        let previous = collections
        // Import adds copies; existing collections and memberships are never overwritten.
        for var value in incoming {
            if collections.contains(where: { $0.id == value.id }) { value.id = UUID().uuidString }
            collections.append(value)
        }
        save()
        if let persistenceError { collections = previous; throw CollectionDefinitionError.invalid(persistenceError) }
    }

    func exportDefinitions() throws -> Data {
        guard hydrate() else { throw CollectionDefinitionError.invalid("Could not load collections.") }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(collections)
    }

    // MARK: Membership

    public func contains(collectionID: String, id: String, type: String) -> Bool {
        collection(id: collectionID)?.contains(id: id, type: type) ?? false
    }

    public func add(_ item: MediaItem, to collectionID: String) {
        guard canEdit(), let index = collections.firstIndex(where: { $0.id == collectionID }) else { return }
        guard !collections[index].contains(id: item.id, type: item.type.rawValue) else { return }
        collections[index].items.append(item.toLibraryItem())
        LibraryStore.shared.addToList(listKey: collectionID, id: item.id, type: item.type.rawValue)
        save()
    }

    public func remove(id: String, type: String, from collectionID: String) {
        guard canEdit(), let index = collections.firstIndex(where: { $0.id == collectionID }) else { return }
        collections[index].items.removeAll { $0.id == id && $0.type.lowercased() == type.lowercased() }
        LibraryStore.shared.removeFromList(listKey: collectionID, id: id, type: type)
        save()
    }

    @discardableResult
    public func toggle(_ item: MediaItem, in collectionID: String) -> Bool {
        guard canEdit() else { return false }
        if contains(collectionID: collectionID, id: item.id, type: item.type.rawValue) {
            remove(id: item.id, type: item.type.rawValue, from: collectionID)
            return false
        }
        add(item, to: collectionID)
        return true
    }

    // MARK: Persistence

    private func save() {
        guard isHydrated else { return }
        do {
            try FileManager.default.createDirectory(at: currentFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(collections)
            try data.write(to: currentFile, options: .atomic)
            persistenceError = nil
        } catch {
            persistenceError = "Could not save collections. Check available disk space and folder permissions."
        }
    }

}
