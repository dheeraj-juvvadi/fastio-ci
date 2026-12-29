import Combine
import Dispatch
import Foundation
import os

/// Keep only the newest queued snapshot for each profile. A quick switch
/// back to a profile can read its edits before the atomic write finishes.
final class PendingLibrarySaves: Sendable {
    private struct Save: Sendable {
        let id: UUID
        let items: [LibraryItem]
    }

    private let files = OSAllocatedUnfairLock(initialState: [URL: Save]())

    func enqueue(_ items: [LibraryItem], at url: URL) -> UUID {
        let id = UUID()
        files.withLock { $0[url] = Save(id: id, items: items) }
        return id
    }

    func snapshot(at url: URL, matching id: UUID? = nil) -> [LibraryItem]? {
        files.withLock { files in
            guard let save = files[url], id == nil || save.id == id else { return nil }
            return save.items
        }
    }

    func finish(_ id: UUID, at url: URL) {
        files.withLock { files in
            if files[url]?.id == id { files[url] = nil }
        }
    }
}

// MARK: - Library store (port of features/library/LibraryRepository.kt, local source)
//
// One JSON document per profile under profiles/<uuid>/library.json. Local
// membership is a flat saved-item list; sections are derived by grouping on
// `type` exactly like the source's LOCAL publish path (items sorted by
// `savedAtEpochMs` desc, then grouped by type, sections sorted by display title).

public final class LibraryStore: ObservableObject {
    public static let shared = LibraryStore()

    @Published public private(set) var items: [LibraryItem] = []

    private let document = ProfileLibraryDocument("library", empty: [LibraryItem](), key: \.library)
    private var profileID: UUID?
    var currentFile: URL { document.file }
    var isHydrated: Bool { document.isHydrated }
    public static var fileURL: URL {
        get { shared.currentFile }
        set {
            if newValue == ProfileLibraryStorage.file("library", profileID: nil) {
                shared.bind(nil)
            } else {
                let id = UUID(uuidString: newValue.deletingLastPathComponent().lastPathComponent)
                shared.open(newValue, profileID: id, migrateLegacy: false)
            }
        }
    }

    private let saveQueue = DispatchQueue(label: "com.fastio.library.save", qos: .utility)
    let pending = PendingLibrarySaves()

    func bind(_ batch: ProfileLibraryBootstrap?) {
        profileID = batch?.profileID
        document.bind(batch)
        if !items.isEmpty { items = [] }
    }

    @discardableResult
    func hydrate(_ batch: ProfileLibraryBootstrap? = nil) -> Bool {
        document.hydrate(batch) { items = $0 }
    }

    public func syncProfile(_ profileID: UUID?, migrateLegacy: Bool) {
        guard let profileID else { bind(nil); return }
        open(ProfileLibraryStorage.file("library", profileID: profileID), profileID: profileID, migrateLegacy: migrateLegacy)
    }

    private func open(_ file: URL, profileID: UUID?, migrateLegacy: Bool) {
        self.profileID = profileID
        document.open(file, migrateLegacy: migrateLegacy, queued: pending.snapshot(at: file)) { items = $0 }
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
        guard hydrate() else { return false }
        if isSaved(id: item.id, type: item.type.rawValue) {
            remove(id: item.id, type: item.type.rawValue)
            return false
        }
        save(item)
        return true
    }

    public func save(_ item: MediaItem, notifyAddons: Bool = true) {
        guard hydrate() else { return }
        let key = "\(item.type.rawValue.lowercased()):\(item.id)"
        if let index = items.firstIndex(where: { $0.displayKey == key }) {
            items[index].name = item.name
            items[index].poster = item.poster
        } else {
            items.append(item.toLibraryItem())
            if notifyAddons, profileID != nil {
                AddonActivityCenter.record(.init(kind: .library, type: item.type.rawValue, id: item.id, action: "libraryAdd"),
                                           ownerFile: currentFile, library: true)
            }
        }
        save()
    }

    public func remove(id: String, type: String? = nil, notifyAddons: Bool = true) {
        guard hydrate() else { return }
        let removedTypes = Set(items.filter { $0.id == id && (type == nil || $0.type.lowercased() == type?.lowercased()) }.map(\.type))
        if let type {
            items.removeAll { $0.id == id && $0.type.lowercased() == type.lowercased() }
        } else {
            items.removeAll { $0.id == id }
        }
        if notifyAddons, profileID != nil {
            for type in removedTypes {
                AddonActivityCenter.record(.init(kind: .library, type: type, id: id, action: "libraryRemove"),
                                           ownerFile: currentFile, library: true)
            }
        }
        save()
    }

    /// Add missing imported memberships once; existing artwork, folder choices
    /// and save dates remain authoritative. Imports do not broadcast addon events.
    func importMissing(_ incoming: [LibraryItem]) -> Int {
        guard hydrate() else { return 0 }
        var known = Set(items.map(\.displayKey))
        let added = incoming.filter { known.insert($0.displayKey).inserted }
        guard !added.isEmpty else { return 0 }
        items.append(contentsOf: added)
        save()
        return added.count
    }

    func setStatus(_ value: LibraryWatchStatus?, for item: MediaItem, profile: UUID?) {
        guard profile == profileID, profile == Settings.shared.activeProfileID, hydrate(),
              let index = items.firstIndex(where: { $0.id == item.id && $0.type.lowercased() == item.type.rawValue }),
              value?.supports(item.type.rawValue) != false, items[index].status != value else { return }
        items[index].status = value
        save()
    }

    // MARK: Collection membership

    public func setListKeys(_ listKeys: Set<String>, id: String, type: String) {
        guard hydrate(), let index = items.firstIndex(where: {
            $0.id == id && $0.type.lowercased() == type.lowercased()
        }) else { return }
        items[index].listKeys = listKeys
        save()
    }

    public func addToList(listKey: String, id: String, type: String) {
        guard hydrate(), let index = items.firstIndex(where: {
            $0.id == id && $0.type.lowercased() == type.lowercased()
        }) else { return }
        items[index].listKeys.insert(listKey)
        save()
    }

    public func removeFromList(listKey: String, id: String, type: String) {
        guard hydrate(), let index = items.firstIndex(where: {
            $0.id == id && $0.type.lowercased() == type.lowercased()
        }) else { return }
        items[index].listKeys.remove(listKey)
        save()
    }

    // MARK: Persistence

    private func save() {
        // Snapshot on the caller (main) but encode and write off it: a large
        // library must not stall a save/unsave tap.
        guard document.isHydrated else { return }
        let url = currentFile
        let id = pending.enqueue(items, at: url)
        saveQueue.async { [pending] in
            guard let snapshot = pending.snapshot(at: url, matching: id) else { return }
            defer { pending.finish(id, at: url) }
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot.sorted { $0.savedAt > $1.savedAt })
                try data.write(to: url, options: .atomic)
            } catch {
                print("[fastio] library save failed: \(error.localizedDescription)")
            }
        }
    }

    /// Drain captured edits only. A pending launch read is never a save.
    func flushSaves() {
        saveQueue.sync {}
    }

    func flushSavesForTests() { flushSaves() }
}
