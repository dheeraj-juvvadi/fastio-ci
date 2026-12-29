import Foundation

/// Part of PlaybackSettings, so profile switches and backups use the same
/// persistence path as all other playback preferences.
struct NuvioPlaybackOptions: Codable, Hashable, Sendable {
    var streamDisplay = NuvioStreamDisplay()

    init() {}

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        streamDisplay = (try? fields.decode(NuvioStreamDisplay.self, forKey: .streamDisplay)) ?? .init()
    }
}

struct NuvioStreamDisplay: Codable, Hashable, Sendable {
    enum Placement: String, Codable, CaseIterable, Sendable { case top, bottom }
    enum Group: String, Codable, CaseIterable, Sendable {
        case resolution = "Resolution", source = "Source", range = "HDR", codec = "Codec", audio = "Audio"
    }

    var showSizeBadges = true
    var placement = Placement.bottom
    var showAddonLogo = true
    var showInPlayer = false
    var groups = Set(Group.allCases)
    var fusionBadgeURLs: [String] = []

    init() {}

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        showSizeBadges = (try? fields.decode(Bool.self, forKey: .showSizeBadges)) ?? showSizeBadges
        placement = (try? fields.decode(Placement.self, forKey: .placement)) ?? placement
        showAddonLogo = (try? fields.decode(Bool.self, forKey: .showAddonLogo)) ?? showAddonLogo
        showInPlayer = (try? fields.decode(Bool.self, forKey: .showInPlayer)) ?? showInPlayer
        groups = (try? fields.decode(Set<Group>.self, forKey: .groups)) ?? groups
        if let urls = try? fields.decode([String].self, forKey: .fusionBadgeURLs) {
            fusionBadgeURLs = urls.prefix(32).compactMap(Self.origin)
        }
    }

    // Match origins locally. Never keep a signed media link, a path containing
    // an addon key, or credentials from the URL field or an imported backup.
    static func origin(_ input: String) -> String? {
        guard input.utf8.count <= 512,
              let parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url else { return nil }
        return url.absoluteString.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    func allowsBadges(for url: URL?) -> Bool {
        guard !fusionBadgeURLs.isEmpty else { return true }
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        guard let site = parts.string.flatMap(Self.origin) else { return false }
        return fusionBadgeURLs.contains(site)
    }

    /// Resolve each group independently. A real track takes precedence over
    /// the advertised release name, and no free-form title becomes a badge.
    func badges(for facts: DetailSourceFacts, fallback: DetailSourceFacts? = nil) -> [String] {
        Group.allCases.compactMap { group -> String? in
            guard groups.contains(group) else { return nil }
            switch group {
            case .resolution: return facts.quality ?? fallback?.quality
            case .source: return facts.release ?? fallback?.release
            case .range: return facts.range ?? fallback?.range
            case .codec: return facts.codec ?? fallback?.codec
            case .audio: return facts.audio ?? fallback?.audio
            }
        }
    }
}
