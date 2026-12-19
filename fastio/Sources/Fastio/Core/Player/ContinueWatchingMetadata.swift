import Foundation

// MARK: - Continue Watching metadata fallback
//
// Tracking providers only report IMDb ids, so a pulled row can arrive with
// `title` set to "tt2298990" and no poster. Nuvio never shows the bare id: it
// resolves the title/poster from the installed meta addons (Cinemeta is the
// usual provider). This does the same, once per row per window.

@MainActor
final class ContinueWatchingMetadata {
    static let shared = ContinueWatchingMetadata()

    typealias MetaLoader = @MainActor (_ mediaType: String, _ itemID: String) async -> MediaItem?
    struct Owner: Equatable {
        let profile: UUID?
        let account: String?

        @MainActor static var current: Self {
            Self(profile: Settings.shared.activeProfileID, account: AuthStore.shared.state.userId)
        }
    }

    private let owner: @MainActor () -> Owner
    private let currentHistory: @MainActor () -> WatchHistory
    private var lastOwner: Owner?
    private var attempted: [String: Date] = [:]
    private let attemptWindow: TimeInterval = 10 * 60

    init(owner: @escaping @MainActor () -> Owner = { .current },
         history: @escaping @MainActor () -> WatchHistory = { .shared }) {
        self.owner = owner
        self.currentHistory = history
    }

    @discardableResult
    func enrich(_ entries: [WatchHistoryEntry], loader: MetaLoader? = nil) -> Task<Void, Never>? {
        let scope = owner()
        if scope != lastOwner {
            attempted.removeAll()
            lastOwner = scope
        }
        pruneAttempted()
        let pending = entries.filter { entry in
            Self.needsMetadata(entry) && attempted[entry.id] == nil
        }
        guard !pending.isEmpty else { return nil }
        for entry in pending { attempted[entry.id] = Date() }
        return Task {
            let load = loader ?? Self.loadAddonMeta
            for entry in pending {
                guard !Task.isCancelled, owner() == scope, lastOwner == scope else { return }
                guard let meta = await load(entry.mediaType, entry.itemID) else { continue }
                guard !Task.isCancelled, owner() == scope, lastOwner == scope else { return }
                let patched = Self.patched(entry, with: meta)
                currentHistory().applyMetadata(
                    itemID: patched.itemID, season: patched.season, episode: patched.episode,
                    title: patched.title, poster: patched.poster,
                    background: patched.background, still: patched.still)
            }
        }
    }

    /// A row needs a lookup when its title is still the id or it has no wide
    /// art yet. Keep watching cards are 16:9, so a poster alone is not enough.
    /// `attempted` stops a meta without a backdrop from being refetched.
    static func needsMetadata(_ entry: WatchHistoryEntry) -> Bool {
        let blank: (String?) -> Bool = { ($0?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty }
        return blank(entry.poster) || blank(entry.background) || looksLikeBareID(entry.title)
            || entry.title.trimmingCharacters(in: .whitespacesAndNewlines) == entry.itemID
    }

    static func looksLikeBareID(_ title: String) -> Bool {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count > 2, value.lowercased().hasPrefix("tt") else { return false }
        return value.dropFirst(2).allSatisfy(\.isNumber)
    }

    static func metaType(for entry: WatchHistoryEntry) -> String {
        if entry.isEpisode || entry.mediaType == "series" || entry.mediaType == "tv" {
            return "series"
        }
        return "movie"
    }

    static func patched(_ entry: WatchHistoryEntry, with meta: MediaItem) -> WatchHistoryEntry {
        var out = entry
        let name = meta.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, !looksLikeBareID(name) { out.title = name }
        if let poster = meta.poster, !poster.isEmpty { out.poster = poster }
        if let background = meta.background, !background.isEmpty { out.background = background }
        if entry.isEpisode,
           let video = meta.videos?.first(where: {
               $0.season == entry.season && $0.episode == entry.episode
           }),
           let still = video.thumbnail, !still.isEmpty {
            out.still = still
        }
        return out
    }

    static func loadAddonMeta(mediaType: String, itemID: String) async -> MediaItem? {
        let scope = Owner.current
        let entryType = MediaType(rawValue: mediaType) ?? .movie
        let type = entryType == .series || entryType == .tv ? "series" : "movie"
        let candidates = DetailAddonCapability.candidates(
            settings: Settings.shared, resource: "meta", type: type, id: itemID)
        for addon in candidates {
            guard !Task.isCancelled, Owner.current == scope else { return nil }
            guard let client = addon.makeClient() else { continue }
            if let response = try? await client.meta(type: type, id: itemID),
               let meta = response.meta {
                return meta
            }
        }
        return nil
    }

    private func pruneAttempted() {
        let cutoff = Date().addingTimeInterval(-attemptWindow)
        attempted = attempted.filter { $0.value > cutoff }
    }
}
