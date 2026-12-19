import Foundation
import Combine

// MARK: - Watched store (port of features/watched/WatchedRepository.kt)
//
// One JSON document at ~/Library/Application Support/fastio/watched.json.
// Records are keyed by "type:id:season:episode"; re-marking the same key
// replaces it in place. `watchedKeys` is the fast lookup set the poster badges
// and library filters consume.

public final class WatchedStore: ObservableObject {
    public static let shared = WatchedStore()

    @Published public private(set) var items: [WatchedItem] = []

    public static var fileURL = ProfileLibraryStorage.file("watched", profileID: nil)

    private init() { load() }

    public func syncProfile(_ profileID: UUID?, migrateLegacy: Bool) {
        let file = ProfileLibraryStorage.file("watched", profileID: profileID)
        guard Self.fileURL != file else { return }
        ProfileLibraryStorage.prepare(file, legacyName: "watched", migrateLegacy: migrateLegacy)
        Self.fileURL = file
        items = []
        load()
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
        let watched = isPosterWatched(id: item.id, type: item.type.rawValue)
        if watched {
            unmark(itemID: item.id, type: item.type.rawValue)
        } else {
            mark(item)
        }
        return !watched
    }

    public func mark(_ item: MediaItem) {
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
        if let item = items.first(where: { $0.id == id }) {
            WatchHistory.shared.remove(id: WatchHistory.key(itemID: item.itemID, season: item.season, episode: item.episode))
        }
        items.removeAll { $0.id == id }
        save()
    }

    public func clear() {
        items = []
        save()
    }

    // MARK: Persistence

    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: Self.fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(items.sorted { $0.markedAt > $1.markedAt })
            try data.write(to: WatchedStore.fileURL, options: .atomic)
        } catch {
            print("[fastio] watched store save failed: \(error.localizedDescription)")
        }
    }

    private func load() {
        guard let raw = try? Data(contentsOf: WatchedStore.fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { items = try decoder.decode([WatchedItem].self, from: raw) }
        catch { ProfileLibraryStorage.preserveUnreadable(Self.fileURL) }
        items.sort { $0.markedAt > $1.markedAt }
    }
}
