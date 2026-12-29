import Foundation

enum ContinueWatchingStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case card = "Card", wide = "Wide", poster = "Poster"
    var id: String { rawValue }
}

enum ContinueWatchingSort: String, Codable, CaseIterable, Identifiable, Sendable {
    case recent = "Default", streaming = "Streaming style", upcoming = "Split upcoming"
    var id: String { rawValue }
}

enum ContinueWatchingAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case stream, details, detailsForUpcoming
    var id: String { rawValue }
    var label: String {
        switch self {
        case .stream: "Open Stream"
        case .details: "Open Details"
        case .detailsForUpcoming: "Details for Upcoming Only"
        }
    }
    func opensDetails(unaired: Bool) -> Bool { self == .details || self == .detailsForUpcoming && unaired }
}

struct HomeShelfPreference: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var enabled = true
    var title = ""
    var hero = true
}

struct HomePreferences: Codable, Hashable, Sendable {
    static let nuvioDefaults: Self = {
        var value = HomePreferences()
        value.showTypeCaption = true
        value.upNextFromFurthest = true
        value.showUnairedNextUp = true
        return value
    }()

    var showHero = true
    var followAddons: Bool?
    var followAddonsOrder: Bool {
        get { followAddons ?? false }
        set { followAddons = newValue }
    }
    var includePremieres: Bool?
    var showPremieres: Bool {
        get { includePremieres ?? true }
        set { includePremieres = newValue }
    }
    var selectAction: ContinueWatchingAction?
    var continueWatchingAction: ContinueWatchingAction {
        get { selectAction ?? .stream }
        set { selectAction = newValue }
    }
    /// Nuvio Desktop puts the mode in its poster settings document. The
    /// Mac port keeps the optional value with the rest of this profile's Home.
    var desktopBackground: MetaBackgroundMode?
    var homeBackgroundMode: MetaBackgroundMode {
        get { desktopBackground ?? .normal }
        set { desktopBackground = newValue }
    }
    /// Optional for compatibility with profile documents written before previews.
    var autoplayBannerTrailers: Bool?
    var playsBannerTrailers: Bool {
        get { autoplayBannerTrailers ?? false }
        set { autoplayBannerTrailers = newValue }
    }
    var showTypeCaption = false
    var keepHomeFocused: Bool? = nil
    var hideUnreleased = false
    var shelves: [HomeShelfPreference] = []
    var showContinueWatching = true
    var continueWatchingStyle = ContinueWatchingStyle.card
    var continueWatchingSort = ContinueWatchingSort.recent
    var upNextFromFurthest = false
    var useEpisodeThumbnails = true
    var showUnairedNextUp = false
    var blurNextUp = false
    var resumePrompt = false
    var launchPrompt: Bool?
    var showResumePromptOnLaunch: Bool {
        get { launchPrompt ?? true }
        set { launchPrompt = newValue }
    }
    var dismissedEntries: [String: Date] = [:]
    var seriesMetadata: [String: MediaItem] = [:]
    /// Optional for compatibility: absent in older profiles, which keep the
    /// Classic hero. Read through `heroStyle` (HomeHeroStyle.swift).
    var heroStyleName: String? = nil

    func isDismissed(_ entry: WatchHistoryEntry) -> Bool {
        guard let dismissed = dismissedEntries[entry.id] else { return false }
        return dismissed >= entry.updatedAt
    }

    func ordered(_ available: [HomeCatalogSection], heroOnly: Bool = false) -> [HomeCatalogSection] {
        var catalogIDs = Set<String>()
        let unique = available.filter { catalogIDs.insert($0.id).inserted }
        let byID = Dictionary(uniqueKeysWithValues: unique.map { ($0.id, $0) })
        var chosen = Set<String>()
        let savedIDs = Set(shelves.map(\.id))
        let saved = shelves.compactMap { preference -> HomeCatalogSection? in
            guard preference.enabled, !heroOnly || preference.hero, chosen.insert(preference.id).inserted,
                  let section = byID[preference.id] else { return nil }
            return HomeCatalogSection(id: section.id,
                                      title: preference.title.isEmpty ? section.title : preference.title,
                                      addon: section.addon, catalog: section.catalog)
        }
        if heroOnly {
            // Only shelves explicitly marked hero feed the carousel. When none
            // are marked, fall back to the loader's priority order, first two.
            if !saved.isEmpty { return saved }
            return Array(unique.sorted { HomeHeroLoader.rank($0) < HomeHeroLoader.rank($1) }
                .prefix(2))
        }
        return saved + unique.filter { !savedIDs.contains($0.id) }
    }

    /// Preserve Home's scroll position when returning to the tab. Older
    /// profiles have no stored value and keep the historical behaviour.
    var preservesHomeFocus: Bool { keepHomeFocused ?? true }

    func permits(_ item: MediaItem, now: Date = Date()) -> Bool {
        guard hideUnreleased else { return true }
        if let released = item.releaseInfo, let date = homeReleaseDate(released) { return date <= now }
        if let year = item.year { return year <= Calendar.current.component(.year, from: now) }
        return true
    }

    /// Append newly available shelves without touching the user's hero choices.
    /// Hero sources are an explicit whitelist, so a shelf that merely appeared
    /// in a manifest is enabled but never promoted to a hero source.
    func registeringShelves(ids: [String]) -> HomePreferences {
        var next = self
        var registered = Set(shelves.map(\.id))
        for id in ids where registered.insert(id).inserted {
            next.shelves.append(HomeShelfPreference(id: id, hero: false))
        }
        return next
    }
}

private final class ReleaseDates: @unchecked Sendable {
    static let shared = ReleaseDates()
    private final class Parsed: NSObject {
        let date: Date?
        init(_ date: Date?) { self.date = date }
    }
    private let values = NSCache<NSString, Parsed>()
    private let lock = NSLock()
    private let iso = ISO8601DateFormatter()
    private let year = formatter("yyyy")
    private let day = formatter("yyyy-MM-dd")

    private static func formatter(_ pattern: String) -> DateFormatter {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = pattern
        return parser
    }

    private init() { values.countLimit = 4096 }

    func parse(_ string: String) -> Date? {
        let key = string as NSString
        if let cached = values.object(forKey: key) { return cached.date }
        return lock.withLock {
            if let cached = values.object(forKey: key) { return cached.date }
            let timestamp = string.utf8.count > 10 ? iso.date(from: string) : nil
            let date = timestamp ?? (string.count == 4 ? year.date(from: string) : day.date(from: String(string.prefix(10))))
            values.setObject(Parsed(date), forKey: key)
            return date
        }
    }
}

func homeReleaseDate(_ value: String?) -> Date? {
    value.flatMap { ReleaseDates.shared.parse($0) }
}

extension Settings {
    var home: HomePreferences {
        get { activeProfileData.home ?? (appearance.interfaceTheme == .nuvio ? .nuvioDefaults : HomePreferences()) }
        set {
            guard let profileID = activeProfileID, activeProfileData.home != newValue else { return }
            var profile = activeProfileData
            profile.home = newValue
            perProfile[profileID.uuidString] = profile
        }
    }
}

/// One projection for the shelf body, including keyboard navigation. Rows use
/// the dictionaries rather than sorting and searching all sections again.
struct HomeShelfLayout {
    let ids: [String]
    let catalogs: [String: HomeCatalogSection]
    let collections: [String: UserCollection]
    let top10: String?

    init(_ preferences: HomePreferences, available: [HomeCatalogSection], pinned: [UserCollection]) {
        let ordered = preferences.ordered(available)
        let catalogIDs = ordered.map(\.id)
        let collectionIDs = pinned.map { "collection/\($0.id)" }
        catalogs = Dictionary(uniqueKeysWithValues: zip(catalogIDs, ordered))
        collections = Dictionary(zip(collectionIDs, pinned), uniquingKeysWith: { first, _ in first })
        top10 = HomeCatalogSection.top10ID(among: ordered)
        let availableIDs = catalogIDs + collectionIDs
        let availableSet = Set(availableIDs)
        let saved = Set(preferences.shelves.map(\.id))
        let preferred = preferences.shelves.filter(\.enabled).map(\.id).filter(availableSet.contains)
        var seen = Set<String>()
        let manual = (preferred + availableIDs.filter { !saved.contains($0) }).filter { seen.insert($0).inserted }
        if preferences.followAddonsOrder {
            let enabled = Set(manual)
            ids = NuvioCatalogOrder.follow(addons: available.map(\.id).filter(enabled.contains),
                                            collections: collectionIDs.filter(enabled.contains), reference: manual)
        } else { ids = manual }
    }
}
