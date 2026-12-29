import Foundation
import Combine

// MARK: - Watched store (port of features/watched/WatchedRepository.kt)
//
// One JSON document per profile under profiles/<uuid>/watched.json.
// Records are keyed by "type:id:season:episode"; re-marking the same key
// replaces it in place. `watchedKeys` is the fast lookup set the poster badges
// and library filters consume.

public final class WatchedStore: ObservableObject {
    public static let shared = WatchedStore()

    @Published public private(set) var items: [WatchedItem] = []

    private let document = ProfileLibraryDocument("watched", empty: [WatchedItem](), key: \.watched)
    var currentFile: URL { document.file }
    var isHydrated: Bool { document.isHydrated }
    public static var fileURL: URL {
        get { shared.currentFile }
        set { shared.open(newValue, migrateLegacy: false) }
    }

    func bind(_ batch: ProfileLibraryBootstrap?) {
        document.bind(batch)
        if !items.isEmpty { items = [] }
    }

    @discardableResult
    func hydrate(_ batch: ProfileLibraryBootstrap? = nil) -> Bool {
        document.hydrate(batch) { items = $0 }
    }

    public func syncProfile(_ profileID: UUID?, migrateLegacy: Bool) {
        guard let profileID else { bind(nil); return }
        open(ProfileLibraryStorage.file("watched", profileID: profileID), migrateLegacy: migrateLegacy)
    }

    private func open(_ file: URL, migrateLegacy: Bool) {
        document.open(file, migrateLegacy: migrateLegacy) { rows in
            items = rows.sorted { $0.markedAt > $1.markedAt }
        }
    }

    // MARK: Lookup

    /// Set of all watched keys, including explicit progress completions so the
    /// UI reflects both stores in one set (source `WatchedUiState.watchedKeys`).
    public var watchedKeys: Set<String> {
        var keys = Set(items.map(\.id))
        for entry in WatchHistory.shared.entries where entry.isEffectivelyCompleted {
            keys.insert(watchedKey(
                type: entry.mediaType,
                id: entry.itemID,
                season: entry.season,
                episode: entry.episode
            ))
        }
        return keys
    }

    /// Poster-level watched test (source `WatchingState.isPosterWatched`):
    /// movie key, series poster key, or any completed episode of the title.
    public func isPosterWatched(id: String, type: String) -> Bool {
        let posterKeys = watchedKeySet(type: type, id: id)
        if !posterKeys.isDisjoint(with: watchedKeys) { return true }
        // Any episode of the title being watched also lights the poster.
        let alias = Set(watchedTypeAliases(type))
        return items.contains { $0.itemID == id && alias.contains($0.type.lowercased()) && $0.isEpisode }
            || WatchHistory.shared.entries.contains {
                $0.itemID == id && $0.isEffectivelyCompleted
            }
    }

    public func isEpisodeWatched(itemID: String, type: String, season: Int, episode: Int) -> Bool {
        watchedKeySet(type: type, id: itemID, season: season, episode: episode)
            .isDisjoint(with: watchedKeys) == false
    }

    // MARK: Mutation

    /// Returns the resulting watched state. Marking watched removes any progress
    /// rows for the title (source `clearProgress`); unmarking removes every
    /// record for the title.
    @discardableResult
    public func toggle(_ item: MediaItem) -> Bool {
        guard hydrate() else { return false }
        let watched = isPosterWatched(id: item.id, type: item.type.rawValue)
        if watched {
            unmark(itemID: item.id, type: item.type.rawValue)
        } else {
            mark(item)
        }
        return !watched
    }

    public func mark(_ item: MediaItem) {
        guard hydrate() else { return }
        items.removeAll { $0.itemID == item.id }
        items.append(
            WatchedItem(
                id: watchedKey(type: item.type.rawValue, id: item.id),
                itemID: item.id,
                type: item.type.rawValue,
                name: item.name,
                poster: item.poster
            )
        )
        WatchHistory.shared.setWatched(true, itemID: item.id, mediaType: item.type, title: item.name, poster: item.poster)
        for row in WatchHistory.shared.entries(forItem: item.id) where row.season != nil {
            WatchHistory.shared.remove(id: row.id)
        }
        save()
    }

    public func unmark(itemID: String, type: String) {
        guard hydrate() else { return }
        let previous = items.first { $0.itemID == itemID }
        items.removeAll { $0.itemID == itemID }
        WatchHistory.shared.setWatched(false, itemID: itemID, mediaType: MediaType(rawValue: type) ?? .movie,
                                       title: previous?.name ?? itemID, poster: previous?.poster)
        save()
    }

    public func unmark(_ item: MediaItem) {
        unmark(itemID: item.id, type: item.type.rawValue)
    }

    public func remove(id: String) {
        guard hydrate() else { return }
        if let item = items.first(where: { $0.id == id }) {
            WatchHistory.shared.remove(id: WatchHistory.key(itemID: item.itemID, season: item.season, episode: item.episode))
        }
        items.removeAll { $0.id == id }
        save()
    }

    public func clear() {
        guard hydrate() else { return }
        items = []
        save()
    }

    // MARK: Persistence

    private func save() {
        guard isHydrated else { return }
        do {
            try FileManager.default.createDirectory(
                at: currentFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(items.sorted { $0.markedAt > $1.markedAt })
            try data.write(to: currentFile, options: .atomic)
        } catch {
            print("[fastio] watched store save failed: \(error.localizedDescription)")
        }
    }

}
