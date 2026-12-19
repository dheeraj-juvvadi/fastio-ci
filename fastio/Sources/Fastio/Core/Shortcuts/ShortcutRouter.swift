import Foundation

// MARK: - Shortcut router
//
// The single place that acts on a `ShortcutCommand`. It goes through the same
// controllers the app's own buttons use (AppNavigator, downloads, the resume
// coordinator), so Siri can do nothing a person at the current profile cannot.
// Policy matches AgentRouter.play: a finished download, then the remembered
// source, otherwise the title page opens and a person chooses the first source.

enum ShortcutOutcome: Equatable, Sendable {
    enum Source: Equatable, Sendable { case download, rememberedSource }
    enum PageReason: Equatable, Sendable { case requested, noHistory, needsSource }

    case playing(Source)
    case openedTitle(PageReason)
    case searched
    case openedForYou
    /// No profile yet; the command runs once the profile gate opens.
    case queued
    case nothingToPlay

    /// Spoken/shown by Siri and Shortcuts.
    var dialog: String {
        switch self {
        case .playing: return "Starting playback in Fastio."
        case .openedTitle(.needsSource): return "Pick a source in Fastio to start watching."
        case .openedTitle(.noHistory): return "Opened it in Fastio. Pick a source to start watching."
        case .openedTitle(.requested): return "Opened in Fastio."
        case .searched: return "Searching in Fastio."
        case .openedForYou: return "Opened For You."
        case .queued: return "Fastio will continue once a profile is chosen."
        case .nothingToPlay: return "Nothing to continue in Fastio yet."
        }
    }
}

@MainActor
protocol ShortcutActions: AnyObject {
    var hasProfile: Bool { get }
    /// Continue Watching rows, including synthesized Next Up rows.
    func continueRows() -> [WatchHistoryEntry]
    func historyRows() -> [WatchHistoryEntry]
    func mediaItem(for ref: TitleRef) -> MediaItem?
    func playDownload(_ ref: TitleRef, season: Int?, episode: Int?) -> Bool
    func resume(_ entry: WatchHistoryEntry, item: MediaItem) async -> Bool
    func openTitle(_ item: MediaItem)
    func search(_ query: String)
    func openForYou()
}

@MainActor
final class ShortcutRouter {
    static let shared = ShortcutRouter(actions: LiveShortcutActions())

    private let actions: ShortcutActions
    /// Only the newest command waits for the gate; older ones are stale intent.
    private(set) var pending: ShortcutCommand?

    init(actions: ShortcutActions) { self.actions = actions }

    @discardableResult
    func perform(_ command: ShortcutCommand) async -> ShortcutOutcome {
        guard actions.hasProfile else {
            pending = command
            return .queued
        }
        pending = nil
        switch command {
        case .play(let ref): return await play(ref)
        case .playNext(let show): return await playNext(show)
        case .open(let ref):
            actions.openTitle(item(for: ref))
            return .openedTitle(.requested)
        case .search(let query):
            actions.search(query)
            return .searched
        case .openForYou:
            actions.openForYou()
            return .openedForYou
        }
    }

    /// Called by the gate when a profile becomes active.
    @discardableResult
    func deliverPending() async -> ShortcutOutcome? {
        guard actions.hasProfile, let command = pending else { return nil }
        return await perform(command)
    }

    /// A profile switch drops a command meant for the previous profile.
    func discardPending() { pending = nil }

    // MARK: Play

    private func item(for ref: TitleRef) -> MediaItem {
        actions.mediaItem(for: ref) ?? MediaItem(id: ref.id, type: ref.type, name: ref.id)
    }

    private func matches(_ row: WatchHistoryEntry, _ ref: TitleRef) -> Bool {
        let type = ref.type == .series ? [MediaType.series.rawValue, MediaType.tv.rawValue] : [ref.type.rawValue]
        return row.itemID == ref.id && type.contains(row.mediaType)
            && (ref.season == nil || row.season == ref.season)
            && (ref.episode == nil || row.episode == ref.episode)
    }

    private func play(_ ref: TitleRef) async -> ShortcutOutcome {
        let item = item(for: ref)
        // Continue Watching first: it already resolves in-progress vs Next Up.
        let entry = actions.continueRows().first { matches($0, ref) }
            ?? actions.historyRows().filter { matches($0, ref) }.max { $0.updatedAt < $1.updatedAt }
        if actions.playDownload(ref, season: ref.season ?? entry?.season, episode: ref.episode ?? entry?.episode) {
            return .playing(.download)
        }
        guard let entry else {
            actions.openTitle(item)
            return .openedTitle(.noHistory)
        }
        if await actions.resume(entry, item: item) { return .playing(.rememberedSource) }
        actions.openTitle(item)
        return .openedTitle(.needsSource)
    }

    /// The newest series row in Continue Watching: an unfinished episode resumes,
    /// a finished one has already been turned into its Next Up episode there.
    private func playNext(_ show: TitleRef?) async -> ShortcutOutcome {
        let series = [MediaType.series.rawValue, MediaType.tv.rawValue]
        let rows = actions.continueRows().filter {
            series.contains($0.mediaType) && $0.isEpisode && (show == nil || $0.itemID == show?.id)
        }
        guard let row = rows.max(by: { $0.updatedAt < $1.updatedAt }),
              let ref = TitleRef(type: .series, id: row.itemID, season: row.season, episode: row.episode) else {
            if let show {
                actions.openTitle(item(for: show))
                return .openedTitle(.noHistory)
            }
            return .nothingToPlay
        }
        return await play(ref)
    }
}

// MARK: - Live actions

@MainActor
final class LiveShortcutActions: ShortcutActions {
    /// Set by AppGate: the profile whose shell is on screen, nil behind the gate.
    static var gateProfile: UUID?
    var hasProfile: Bool { Self.gateProfile != nil }

    func continueRows() -> [WatchHistoryEntry] { WatchHistory.shared.continueWatching }
    func historyRows() -> [WatchHistoryEntry] { WatchHistory.shared.entries }

    func mediaItem(for ref: TitleRef) -> MediaItem? {
        if let meta = Settings.shared.home.seriesMetadata[ref.id], meta.type == ref.type { return meta }
        if let saved = LibraryStore.shared.items.first(where: { $0.id == ref.id && $0.type == ref.type.rawValue }) {
            return saved.mediaItem
        }
        return WatchHistory.shared.entries.first { $0.itemID == ref.id }?.mediaItem
    }

    func playDownload(_ ref: TitleRef, season: Int?, episode: Int?) -> Bool {
        guard let download = DownloadManager.shared.playableDownload(
            itemID: ref.id, mediaType: ref.type.rawValue, season: season, episode: episode) else { return false }
        DownloadManager.shared.play(download.id)
        return true
    }

    /// Same wait as AgentRouter.play: the coordinator reports a missing source
    /// through its callback, success through `nowPlaying`. Polling is bounded
    /// to this one invocation and stops at 25 s.
    func resume(_ entry: WatchHistoryEntry, item: MediaItem) async -> Bool {
        await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Bool, Never>? = continuation
            ResumePlaybackCoordinator.shared.play(entry, startOver: false, item: item) {
                waiting?.resume(returning: false)
                waiting = nil
            }
            Task { @MainActor in
                let deadline = Date().addingTimeInterval(25)
                while waiting != nil, Date() < deadline, ResumePlaybackCoordinator.shared.startingKey == entry.id {
                    try? await Task.sleep(for: .milliseconds(60))
                }
                waiting?.resume(returning: PlayerBridge.shared.nowPlaying?.key == entry.id)
                waiting = nil
            }
        }
    }

    func openTitle(_ item: MediaItem) {
        AppNavigator.shared.requestedTab = .home
        AppNavigator.shared.requestedTitle = .init(item: item)
    }

    func search(_ query: String) {
        SearchFocusState.shared.request()
        AppNavigator.shared.requestedTab = .search
        AppNavigator.shared.requestedQuery = query
    }

    /// For You lives on Home (recs). Single seam: recs changes only this line.
    func openForYou() { AppNavigator.shared.requestedTab = .home }
}
