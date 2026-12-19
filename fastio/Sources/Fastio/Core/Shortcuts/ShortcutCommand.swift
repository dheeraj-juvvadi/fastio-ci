import Foundation

// MARK: - Shortcut commands
//
// Value types shared by App Intents, Spotlight and the Play notification. They
// have no framework dependencies and can be fully unit-tested. Every external
// entry point (Siri, Shortcuts, a Spotlight tap, a notification button)
// becomes one `ShortcutCommand`, and `ShortcutRouter` is the only thing that
// acts on it.

/// A stable reference to a title, optionally pinned to an episode.
struct TitleRef: Hashable, Codable, Sendable {
    var type: MediaType
    var id: String
    var season: Int?
    var episode: Int?

    init?(type: MediaType, id: String, season: Int? = nil, episode: Int? = nil) {
        guard type == .movie || type == .series, Self.validID(id) else { return nil }
        if let season, season < 0 { return nil }
        if let episode, episode < 0 { return nil }
        self.type = type
        self.id = id
        self.season = season
        self.episode = episode
    }

    /// `movie/tt0816692` or `series/tt0944947`, the same form the agent API uses.
    var stableID: String { "\(type.rawValue)/\(id)" }

    init?(stableID: String) {
        let parts = stableID.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let type = MediaType(rawValue: parts[0]) else { return nil }
        self.init(type: type, id: parts[1])
    }

    /// Same character rules as `TitleDeepLink`, so nothing that could not arrive
    /// as a link can arrive through Siri, Spotlight or a notification.
    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && value != "." && value != ".."
            && value.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) && $0.isASCII || "-_:.".unicodeScalars.contains($0)
            }
    }
}

enum ShortcutCommand: Equatable, Sendable {
    /// Play or resume. A first source is never picked automatically: without a
    /// remembered source or a download, the title page opens instead.
    case play(TitleRef)
    /// The next episode of `show`, or of the most recently watched show when nil.
    case playNext(TitleRef?)
    /// Open the details page (Spotlight taps), never autoplay.
    case open(TitleRef)
    case search(String)
    case openForYou

    static let maxQueryLength = 200

    /// Trims and caps a spoken or typed query; nil when nothing is left.
    static func search(query raw: String) -> ShortcutCommand? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).joined(separator: " ")
        guard !trimmed.isEmpty else { return nil }
        return .search(String(trimmed.prefix(maxQueryLength)))
    }

    // MARK: userInfo (notifications)

    private enum Key {
        static let action = "fastio.shortcut"
        static let title = "fastio.title"
        static let season = "fastio.season"
        static let episode = "fastio.episode"
        static let query = "fastio.query"
    }

    var userInfo: [String: Any] {
        func ref(_ name: String, _ ref: TitleRef?) -> [String: Any] {
            var out: [String: Any] = [Key.action: name]
            if let ref {
                out[Key.title] = ref.stableID
                if let season = ref.season { out[Key.season] = season }
                if let episode = ref.episode { out[Key.episode] = episode }
            }
            return out
        }
        switch self {
        case .play(let title): return ref("play", title)
        case .playNext(let show): return ref("playNext", show)
        case .open(let title): return ref("open", title)
        case .search(let query): return [Key.action: "search", Key.query: query]
        case .openForYou: return [Key.action: "forYou"]
        }
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let action = userInfo[Key.action] as? String else { return nil }
        func ref() -> TitleRef? {
            guard let raw = userInfo[Key.title] as? String, var ref = TitleRef(stableID: raw) else { return nil }
            let season = userInfo[Key.season] as? Int, episode = userInfo[Key.episode] as? Int
            if let season, season < 0 { return nil }
            if let episode, episode < 0 { return nil }
            ref.season = season
            ref.episode = episode
            return ref
        }
        switch action {
        case "play": guard let title = ref() else { return nil }; self = .play(title)
        case "open": guard let title = ref() else { return nil }; self = .open(title)
        case "playNext":
            if userInfo[Key.title] != nil, ref() == nil { return nil }
            self = .playNext(ref())
        case "search":
            guard let query = userInfo[Key.query] as? String, let command = Self.search(query: query) else { return nil }
            self = command
        case "forYou": self = .openForYou
        default: return nil
        }
    }

    // MARK: Spotlight identifiers

    static let spotlightPrefix = "fastio.title."

    static func spotlightIdentifier(_ ref: TitleRef) -> String { spotlightPrefix + ref.stableID }

    /// A Spotlight tap opens the title's page, matching the deep-link policy.
    init?(spotlightIdentifier identifier: String) {
        guard identifier.hasPrefix(Self.spotlightPrefix),
              let ref = TitleRef(stableID: String(identifier.dropFirst(Self.spotlightPrefix.count))) else { return nil }
        self = .open(ref)
    }
}
