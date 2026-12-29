import Foundation

// MARK: - Meta screen settings (per profile)
//
// Mirrors `MetaScreenSettingsRepository`: optional sections can be disabled and
// reordered; ACTIONS and OVERVIEW stay pinned at the top. Also carries the
// episode card style, artwork treatment and ratings visibility.

enum MetaBackgroundMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case normal, cinematic, dominantColor
    var id: String { rawValue }
    var label: String {
        switch self {
        case .normal: return "Normal"
        case .cinematic: return "Cinematic"
        case .dominantColor: return "Dominant colour"
        }
    }
}

enum EpisodeCardStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case horizontal, list
    var id: String { rawValue }
    var label: String {
        switch self {
        case .horizontal: return "Horizontal"
        case .list: return "List"
        }
    }
}

enum MetaSectionKey: String, Codable, CaseIterable, Identifiable, Sendable {
    case actions, overview, episodes, cast, trailers, comments
    case production, details, collection, moreLikeThis

    var id: String { rawValue }

    var title: String {
        switch self {
        case .actions: return "Actions"
        case .overview: return "Overview"
        case .episodes: return "Episodes"
        case .cast: return "Cast"
        case .trailers: return "Trailers"
        case .comments: return "Comments"
        case .production: return "Production"
        case .details: return "Details"
        case .collection: return "Collection"
        case .moreLikeThis: return "More like this"
        }
    }

    var isPinned: Bool { self == .actions || self == .overview }
    var isTabbable: Bool { !isPinned }
}

struct MetaSectionSetting: Codable, Hashable, Identifiable, Sendable {
    var key: MetaSectionKey
    var enabled: Bool
    var tabGroup: Int?
    var id: String { key.rawValue }

    init(_ key: MetaSectionKey, enabled: Bool = true) {
        self.key = key
        self.enabled = enabled
    }
}

enum NuvioEpisodeRatings: String, CaseIterable, Identifiable, Sendable {
    case show, hide, hideUnwatched
    var id: String { rawValue }
    var label: String {
        switch self {
        case .show: "Show"
        case .hide: "Hide"
        case .hideUnwatched: "Hide Unwatched"
        }
    }

    func shows(watched: Bool) -> Bool { self == .show || (self == .hideUnwatched && watched) }
}

struct MetaScreenSettings: Codable, Hashable, Sendable {
    // MetaScreenSettingsRepository.kt. Older profile documents keep all
    // explicit choices, while a new profile starts in the desktop order.
    static let nuvioDefaults = Self(
        sections: [MetaSectionKey.actions, .overview, .episodes, .production, .cast, .comments, .trailers,
                   .details, .collection, .moreLikeThis].map { MetaSectionSetting($0) },
        backgroundMode: .dominantColor, episodeStyle: .horizontal, blurUnwatched: false,
        posterTransition: false, showOverallRatings: true, episodeRatingsVisible: true)
    var sections: [MetaSectionSetting]
    var usesTabs: Bool
    var desktopTabGrouping: Bool?
    var shuffleAvailable = false
    var shuffleShows: [String: NuvioShowShuffle] = [:]

    func shuffle(for id: String, type: MediaType) -> NuvioShowShuffle {
        guard shuffleAvailable, type == .series || type == .tv else { return NuvioShowShuffle() }
        return shuffleShows[id] ?? NuvioShowShuffle()
    }
    var backgroundMode: MetaBackgroundMode
    var episodeStyle: EpisodeCardStyle
    var blurUnwatched: Bool
    var posterTransition: Bool
    var externalRatingsEnabled: Bool?
    var externalRatingSources: Set<RatingProvider>?
    var showOverallRatings: Bool
    var episodeRatingsVisible: Bool
    var hideUnwatchedEpisodeRatings: Bool?
    var episodeRatings: NuvioEpisodeRatings {
        get { episodeRatingsVisible ? (hideUnwatchedEpisodeRatings == true ? .hideUnwatched : .show) : .hide }
        set {
            episodeRatingsVisible = newValue != .hide
            hideUnwatchedEpisodeRatings = newValue == .hideUnwatched
        }
    }
    var heroTrailer: Bool

    init(
        sections: [MetaSectionSetting] = MetaSectionKey.allCases.map { MetaSectionSetting($0) },
        usesTabs: Bool = false,
        backgroundMode: MetaBackgroundMode = .normal,
        episodeStyle: EpisodeCardStyle = .horizontal,
        blurUnwatched: Bool = true,
        posterTransition: Bool = true,
        showOverallRatings: Bool = true,
        episodeRatingsVisible: Bool = false,
        heroTrailer: Bool = false
    ) {
        self.sections = sections
        self.usesTabs = usesTabs
        self.backgroundMode = backgroundMode
        self.episodeStyle = episodeStyle
        self.blurUnwatched = blurUnwatched
        self.posterTransition = posterTransition
        self.showOverallRatings = showOverallRatings
        self.episodeRatingsVisible = episodeRatingsVisible
        self.heroTrailer = heroTrailer
    }

    enum CodingKeys: String, CodingKey {
        case shuffleAvailable, shuffleShows
        case sections, usesTabs, desktopTabGrouping, backgroundMode, episodeStyle, blurUnwatched
        case externalRatingsEnabled, externalRatingSources
        case posterTransition, showOverallRatings, episodeRatingsVisible, hideUnwatchedEpisodeRatings, heroTrailer
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let saved = (try? c.decodeIfPresent([MetaSectionSetting].self, forKey: .sections)) ?? []
        sections = MetaScreenSettings.normalised(saved)
        usesTabs = (try? c.decodeIfPresent(Bool.self, forKey: .usesTabs)) ?? false
        desktopTabGrouping = try? c.decodeIfPresent(Bool.self, forKey: .desktopTabGrouping)
        shuffleAvailable = (try? c.decodeIfPresent(Bool.self, forKey: .shuffleAvailable)) ?? false
        shuffleShows = (try? c.decodeIfPresent([String: NuvioShowShuffle].self, forKey: .shuffleShows)) ?? [:]
        backgroundMode = (try? c.decodeIfPresent(MetaBackgroundMode.self, forKey: .backgroundMode)) ?? .normal
        episodeStyle = (try? c.decodeIfPresent(EpisodeCardStyle.self, forKey: .episodeStyle)) ?? .horizontal
        blurUnwatched = (try? c.decodeIfPresent(Bool.self, forKey: .blurUnwatched)) ?? true
        posterTransition = (try? c.decodeIfPresent(Bool.self, forKey: .posterTransition)) ?? true
        externalRatingsEnabled = try? c.decodeIfPresent(Bool.self, forKey: .externalRatingsEnabled)
        externalRatingSources = try? c.decodeIfPresent(Set<RatingProvider>.self, forKey: .externalRatingSources)
        showOverallRatings = (try? c.decodeIfPresent(Bool.self, forKey: .showOverallRatings)) ?? true
        episodeRatingsVisible = (try? c.decodeIfPresent(Bool.self, forKey: .episodeRatingsVisible)) ?? false
        hideUnwatchedEpisodeRatings = try? c.decodeIfPresent(Bool.self, forKey: .hideUnwatchedEpisodeRatings)
        heroTrailer = (try? c.decodeIfPresent(Bool.self, forKey: .heroTrailer)) ?? false
    }

    /// Keeps pinned sections first, drops duplicates/unknown keys and appends
    /// newly introduced sections so a document written by an older build still
    /// exposes every surface.
    static func normalised(_ saved: [MetaSectionSetting]) -> [MetaSectionSetting] {
        var seen = Set<MetaSectionKey>()
        var pinned: [MetaSectionSetting] = []
        var rest: [MetaSectionSetting] = []
        for setting in saved where !seen.contains(setting.key) && MetaSectionKey.allCases.contains(setting.key) {
            seen.insert(setting.key)
            if setting.key.isPinned { pinned.append(setting) } else { rest.append(setting) }
        }
        for key in MetaSectionKey.allCases where !seen.contains(key) {
            let setting = MetaSectionSetting(key)
            if key.isPinned { pinned.append(setting) } else { rest.append(setting) }
        }
        pinned.sort { lhs, rhs in
            MetaSectionKey.allCases.firstIndex(of: lhs.key)! < MetaSectionKey.allCases.firstIndex(of: rhs.key)!
        }
        return pinned + rest
    }

    var orderedKeys: [MetaSectionKey] {
        sections.filter(\.enabled).map(\.key)
    }

    func isEnabled(_ key: MetaSectionKey) -> Bool {
        sections.first(where: { $0.key == key })?.enabled ?? false
    }

    mutating func setEnabled(_ enabled: Bool, for key: MetaSectionKey) {
        guard let index = sections.firstIndex(where: { $0.key == key }) else { return }
        sections[index].enabled = enabled
    }

    mutating func move(from source: IndexSet, to destination: Int) {
        var rest = sections.filter { !$0.key.isPinned }
        guard let from = source.first, rest.indices.contains(from) else { return }
        let item = rest.remove(at: from)
        let target = min(max(destination > from ? destination - 1 : destination, 0), rest.count)
        rest.insert(item, at: target)
        let pinned = sections.filter { $0.key.isPinned }
        sections = pinned + rest
    }
}

extension Settings {
    var metaScreen: MetaScreenSettings {
        get { activeProfileData.meta ?? (appearance.interfaceTheme == .nuvio ? .nuvioDefaults : MetaScreenSettings()) }
        set {
            guard let profileID = activeProfileID else { return }
            var profile = activeProfileData
            guard profile.meta != newValue else { return }
            profile.meta = newValue
            perProfile[profileID.uuidString] = profile
        }
    }
}


extension MetaScreenSettings {
    func usesExternalRatings(_ legacy: EnrichmentSettings) -> Bool {
        externalRatingsEnabled ?? legacy.mdblistEnabled
    }

    func ratingProviders(_ legacy: EnrichmentSettings) -> Set<RatingProvider> {
        if let externalRatingSources { return externalRatingSources }
        if legacy.mdblistEnabled { return Set(legacy.ratingSources.compactMap(RatingProvider.init(wire:))) }
        return Set(RatingProvider.allCases)
    }
}


/// Desktop MetaScreenSettingsRepository.kt supports three independent tab
/// groups, each with up to three sections. List episodes stay outside a group
/// without losing the saved choice when switching back to horizontal cards.
extension MetaScreenSettings {
    struct Group: Identifiable, Equatable {
        let id: String
        var sections: [MetaSectionKey]
    }

    /// Desktop owns the overview and main actions in its always-present
    /// hero. They cannot be disabled, moved or assigned to another tab.
    var desktopSections: [MetaSectionSetting] { sections.filter { !$0.key.isPinned } }

    /// The upstream Shuffle repository and external rating providers have
    /// separate lifecycles. Resetting the detail layout leaves both intact.
    mutating func resetDesktopLayout() {
        var defaults = Self.nuvioDefaults
        defaults.shuffleAvailable = shuffleAvailable
        defaults.shuffleShows = shuffleShows
        defaults.externalRatingsEnabled = externalRatingsEnabled
        defaults.externalRatingSources = externalRatingSources
        self = defaults
    }

    @discardableResult
    mutating func moveDesktop(_ key: MetaSectionKey, to target: MetaSectionKey) -> Bool {
        let rows = desktopSections
        guard key != target, let source = rows.firstIndex(where: { $0.key == key }),
              let destination = rows.firstIndex(where: { $0.key == target }) else { return false }
        move(from: IndexSet(integer: source), to: destination > source ? destination + 1 : destination)
        return true
    }

    func canGroup(_ section: MetaSectionKey, in group: Int?) -> Bool {
        guard section.isTabbable else { return false }
        guard let group else { return true }
        return (1...3).contains(group) && sections.filter { $0.key != section && $0.tabGroup == group }.count < 3
    }

    mutating func assign(_ key: MetaSectionKey, to group: Int?) {
        guard canGroup(key, in: group), let index = sections.firstIndex(where: { $0.key == key }) else { return }
        desktopTabGrouping = true
        sections[index].tabGroup = group
    }

    func desktopGroups(available: [MetaSectionKey]) -> [Group] {
        let visible = Set(available)
        let enabled = sections.filter { $0.enabled && !$0.key.isPinned }
        if usesTabs && desktopTabGrouping == nil && !enabled.contains(where: { $0.tabGroup != nil }) {
            // A profile saved by the original Fastio all-in-one tab setting.
            let keys = enabled.map(\.key).filter { visible.contains($0) }
            return keys.isEmpty ? [] : [Group(id: "legacy", sections: keys)]
        }
        var groups = [Group]()
        var byID = [Int: Int]()
        for item in enabled {
            if usesTabs, let id = item.tabGroup, (1...3).contains(id),
               item.key != .episodes || episodeStyle == .horizontal {
                let index = byID[id] ?? groups.count
                if byID[id] == nil {
                    byID[id] = index
                    groups.append(Group(id: "group-\(id)", sections: []))
                }
                if !visible.contains(item.key) { continue }
                if groups[index].sections.count < 3 {
                    groups[index].sections.append(item.key)
                    continue
                }
            }
            if visible.contains(item.key) { groups.append(Group(id: item.id, sections: [item.key])) }
        }
        return groups.filter { !$0.sections.isEmpty }
    }
}
