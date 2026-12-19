import Foundation
import Combine

// MARK: - Library store (port of features/library/LibraryRepository.kt, local source)
//
// One JSON document at ~/Library/Application Support/fastio/library.json. Local
// membership is a flat saved-item list; sections are derived by grouping on
// `type` exactly like the source's LOCAL publish path (items sorted by
// `savedAtEpochMs` desc, then grouped by type, sections sorted by display title).

public final class LibraryStore: ObservableObject {
    public static let shared = LibraryStore()

    @Published public private(set) var items: [LibraryItem] = []

    public static var fileURL = ProfileLibraryStorage.file("library", profileID: nil)

    private let saveQueue = DispatchQueue(label: "com.fastio.library.save", qos: .utility)

    private init() { load() }

    public func syncProfile(_ profileID: UUID?, migrateLegacy: Bool) {
        let file = ProfileLibraryStorage.file("library", profileID: profileID)
        guard Self.fileURL != file else { return }
        ProfileLibraryStorage.prepare(file, legacyName: "library", migrateLegacy: migrateLegacy)
        Self.fileURL = file
        items = []
        load()
    }

    // MARK: Queries

    public var savedItems: [LibraryItem] {
        items.sorted { $0.savedAt > $1.savedAt }
    }

    public func isSaved(id: String, type: String) -> Bool {
        items.contains { $0.id == id && $0.type.lowercased() == type.lowercased() }
    }

    public func isSaved(id: String) -> Bool {
        items.contains { $0.id == id }
    }

    public func item(id: String, type: String? = nil) -> LibraryItem? {
        if let type {
            return items.first { $0.id == id && $0.type.lowercased() == type.lowercased() }
        }
        return items.first { $0.id == id }
    }

    /// `publish()` grouping: group by `type`, each section's items newest-first,
    /// sections ordered by display title.
    public func sections() -> [LibrarySection] {
        let grouped = Dictionary(grouping: savedItems, by: { $0.type })
        return grouped
            .map { key, value in
                LibrarySection(
                    type: key,
                    displayTitle: libraryDisplayTitle(key),
                    items: value.sorted { $0.savedAt > $1.savedAt }
                )
            }
            .sorted { $0.displayTitle < $1.displayTitle }
    }

    // MARK: Mutation

    @discardableResult
    public func toggle(_ item: MediaItem) -> Bool {
        if isSaved(id: item.id, type: item.type.rawValue) {
            remove(id: item.id, type: item.type.rawValue)
            return false
        }
        save(item)
        return true
    }

    public func save(_ item: MediaItem, notifyAddons: Bool = true) {
        let key = "\(item.type.rawValue.lowercased()):\(item.id)"
        if let index = items.firstIndex(where: { $0.displayKey == key }) {
            items[index].name = item.name
            items[index].poster = item.poster
        } else {
            items.append(item.toLibraryItem())
            if notifyAddons {
                AddonActivityCenter.record(.init(kind: .library, type: item.type.rawValue, id: item.id, action: "libraryAdd"),
                                           ownerFile: Self.fileURL, library: true)
            }
        }
        save()
    }

    public func remove(id: String, type: String? = nil, notifyAddons: Bool = true) {
        let removedTypes = Set(items.filter { $0.id == id && (type == nil || $0.type.lowercased() == type?.lowercased()) }.map(\.type))
        if let type {
            items.removeAll { $0.id == id && $0.type.lowercased() == type.lowercased() }
        } else {
            items.removeAll { $0.id == id }
        }
        if notifyAddons {
            for type in removedTypes {
                AddonActivityCenter.record(.init(kind: .library, type: type, id: id, action: "libraryRemove"),
                                           ownerFile: Self.fileURL, library: true)
            }
        }
        save()
    }

    /// Add missing imported memberships once; existing artwork, folder choices
    /// and save dates remain authoritative. Imports do not broadcast addon events.
    func importMissing(_ incoming: [LibraryItem]) -> Int {
        var known = Set(items.map(\.displayKey))
        let added = incoming.filter { known.insert($0.displayKey).inserted }
        guard !added.isEmpty else { return 0 }
        items.append(contentsOf: added)
        save()
        return added.count
    }

    // MARK: Collection membership

    public func setListKeys(_ listKeys: Set<String>, id: String, type: String) {
        guard let index = items.firstIndex(where: {
            $0.id == id && $0.type.lowercased() == type.lowercased()
        }) else { return }
        items[index].listKeys = listKeys
        save()
    }

    public func addToList(listKey: String, id: String, type: String) {
        guard let index = items.firstIndex(where: {
            $0.id == id && $0.type.lowercased() == type.lowercased()
        }) else { return }
        items[index].listKeys.insert(listKey)
        save()
    }

    public func removeFromList(listKey: String, id: String, type: String) {
        guard let index = items.firstIndex(where: {
            $0.id == id && $0.type.lowercased() == type.lowercased()
        }) else { return }
        items[index].listKeys.remove(listKey)
        save()
    }

    // MARK: Persistence

    private func save() {
        // Snapshot on the caller (main) but encode and write off it: a large
        // library must not stall a save/unsave tap.
        let snapshot = items.sorted { $0.savedAt > $1.savedAt }
        let url = Self.fileURL
        saveQueue.async {
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {
                print("[fastio] library save failed: \(error.localizedDescription)")
            }
        }
    }

    /// Test-only: waits until every queued save completed.
    func flushSavesForTests() {
        saveQueue.sync {}
    }

    private func load() {
        guard let raw = try? Data(contentsOf: LibraryStore.fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { items = try decoder.decode([LibraryItem].self, from: raw) }
        catch { ProfileLibraryStorage.preserveUnreadable(Self.fileURL) }
    }
}
