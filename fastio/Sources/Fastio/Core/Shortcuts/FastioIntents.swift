import AppIntents
import Foundation

// MARK: - App Intents (Siri, Shortcuts, Spotlight actions)
//
// Every intent opens the app and hands one `ShortcutCommand` to
// `ShortcutRouter`. Intents do no work until they are invoked, and the entity
// query reads only in-memory rows (Continue Watching and Library). It makes no
// TMDB or addon calls.

struct TitleEntity: AppEntity, Hashable, Sendable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Title"
    static let defaultQuery = TitleEntityQuery()

    /// `TitleRef.stableID`, e.g. `series/tt0944947`.
    let id: String
    let name: String
    let subtitle: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(subtitle)")
    }

    var ref: TitleRef? { TitleRef(stableID: id) }
}

/// Pure catalog logic, unit-tested without App Intents runtime.
enum TitleCatalog {
    static let suggestionLimit = 12
    static let matchLimit = 20

    /// Continue Watching first (most relevant), then Library; one entity per title.
    static func entities(continueRows: [WatchHistoryEntry], library: [LibraryItem]) -> [TitleEntity] {
        var seen = Set<String>()
        var out: [TitleEntity] = []
        for row in continueRows.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            let type: MediaType = (row.mediaType == MediaType.movie.rawValue) ? .movie : .series
            guard row.mediaType != MediaType.channel.rawValue,
                  let ref = TitleRef(type: type, id: row.itemID), seen.insert(ref.stableID).inserted else { continue }
            let subtitle = row.isEpisode ? "Continue · S\(row.season ?? 0) E\(row.episode ?? 0)" : "Continue watching"
            out.append(TitleEntity(id: ref.stableID, name: row.title, subtitle: subtitle))
        }
        for item in library.sorted(by: { $0.savedAt > $1.savedAt }) {
            guard let type = MediaType(rawValue: item.type),
                  let ref = TitleRef(type: type, id: item.id), seen.insert(ref.stableID).inserted else { continue }
            out.append(TitleEntity(id: ref.stableID, name: item.name, subtitle: type == .movie ? "Movie · Library" : "Series · Library"))
        }
        return out
    }

    /// Case- and diacritic-insensitive. Prefix matches rank above substring matches.
    static func match(_ query: String, in all: [TitleEntity]) -> [TitleEntity] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        guard !needle.isEmpty else { return Array(all.prefix(suggestionLimit)) }
        var prefix: [TitleEntity] = [], contains: [TitleEntity] = []
        for entity in all {
            let name = entity.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if name.hasPrefix(needle) { prefix.append(entity) }
            else if name.contains(needle) { contains.append(entity) }
        }
        return Array((prefix + contains).prefix(matchLimit))
    }
}

struct TitleEntityQuery: EntityStringQuery {
    @MainActor private func all() -> [TitleEntity] {
        TitleCatalog.entities(continueRows: WatchHistory.shared.continueWatching, library: LibraryStore.shared.items)
    }

    @MainActor func entities(for identifiers: [String]) async throws -> [TitleEntity] {
        let known = Dictionary(all().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // A saved shortcut may name a title no longer in either list; keep it
        // usable by id so the router can still open its page.
        return identifiers.compactMap { id in
            known[id] ?? TitleRef(stableID: id).map { TitleEntity(id: $0.stableID, name: $0.id, subtitle: "") }
        }
    }

    @MainActor func entities(matching string: String) async throws -> [TitleEntity] {
        TitleCatalog.match(string, in: all())
    }

    @MainActor func suggestedEntities() async throws -> [TitleEntity] {
        Array(all().prefix(TitleCatalog.suggestionLimit))
    }
}

struct PlayTitleIntent: AppIntent {
    static let title: LocalizedStringResource = "Play in Fastio"
    static let description = IntentDescription("Resume a show or movie with its remembered source, or open its page.")
    static let openAppWhenRun = true

    @Parameter(title: "Title") var title: TitleEntity

    init() {}
    init(title: TitleEntity) { self.title = title }

    static var parameterSummary: some ParameterSummary { Summary("Play \(\.$title)") }

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let ref = title.ref else { return .result(dialog: "Fastio doesn't recognise that title.") }
        let outcome = await ShortcutRouter.shared.perform(.play(ref))
        return .result(dialog: "\(outcome.dialog)")
    }
}

struct PlayNextEpisodeIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Next Episode"
    static let description = IntentDescription("Continue the show you watched last, or a show you choose.")
    static let openAppWhenRun = true

    @Parameter(title: "Show") var show: TitleEntity?

    init() {}

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let ref = show?.ref
        if show != nil, ref?.type != .series { return .result(dialog: "Choose a series to play its next episode.") }
        let outcome = await ShortcutRouter.shared.perform(.playNext(ref))
        return .result(dialog: "\(outcome.dialog)")
    }
}

struct SearchFastioIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Fastio"
    static let description = IntentDescription("Search your Fastio catalogs.")
    static let openAppWhenRun = true

    @Parameter(title: "Search for", requestValueDialog: "What do you want to watch?") var query: String

    init() {}

    static var parameterSummary: some ParameterSummary { Summary("Search Fastio for \(\.$query)") }

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let command = ShortcutCommand.search(query: query) else { return .result(dialog: "Nothing to search for.") }
        let outcome = await ShortcutRouter.shared.perform(command)
        return .result(dialog: "\(outcome.dialog)")
    }
}

struct OpenForYouIntent: AppIntent {
    static let title: LocalizedStringResource = "Open For You"
    static let description = IntentDescription("Show your Fastio recommendations.")
    static let openAppWhenRun = true

    init() {}

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await ShortcutRouter.shared.perform(.openForYou)
        return .result(dialog: "\(outcome.dialog)")
    }
}

struct FastioShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayTitleIntent(), phrases: [
            "Play \(\.$title) in \(.applicationName)",
            "Resume \(\.$title) in \(.applicationName)",
            "Watch \(\.$title) on \(.applicationName)"
        ], shortTitle: "Play", systemImageName: "play")
        AppShortcut(intent: PlayNextEpisodeIntent(), phrases: [
            "Play the next episode in \(.applicationName)",
            "Continue watching in \(.applicationName)"
        ], shortTitle: "Next Episode", systemImageName: "forward.end")
        AppShortcut(intent: SearchFastioIntent(), phrases: [
            "Search \(.applicationName)",
            "Find something to watch in \(.applicationName)"
        ], shortTitle: "Search", systemImageName: "magnifyingglass")
        AppShortcut(intent: OpenForYouIntent(), phrases: [
            "Open For You in \(.applicationName)",
            "What should I watch in \(.applicationName)"
        ], shortTitle: "For You", systemImageName: "sparkles")
    }
}
