import Foundation

public enum StreamSortMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case preferenceScore = "Preference score"
    case qualityFirst = "Quality first"
    case fileSize = "File size"
    case cachedFirst = "Cached / instant first"
    case providerOrder = "Provider order"
    public var id: String { rawValue }
}

public enum StreamAutoplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case manual = "Manual"
    case bestScore = "Highest preference score"
    case firstStream = "First stream"
    case regexMatch = "Regex match"
    public var id: String { rawValue }
}

enum StreamAutoplayScope: String, Codable, CaseIterable, Sendable {
    case all = "All sources", addons = "Installed addons", plugins = "Enabled plugins"
}

public struct StreamSelectionSettings: Codable, Hashable, Sendable {
    public var sortMode: StreamSortMode = .qualityFirst
    public var autoplayMode: StreamAutoplayMode = .manual
    public var autoplayRegex = ""
    public var cachedOnly = false
    public var excludedResolutions: Set<String> = []
    public var excludedTags = ""
    public var requiredLanguage = ""
    public var excludedAddonIDs: Set<UUID> = []
    public var resultLimit = 100
    public var externalPlayerApplicationPath: String?

    // Optional on disk so older selection documents retain their filters and sort.
    // A missing value on older profiles gets the upstream three-second
    // discovery window. -1 means wait for every configured source.
    var discoveryWaitSeconds: Int?
    static let discoveryWaitOptions = Array(0...10) + [15, 20, 25, 30, -1]
    var discoveryWait: Int {
        get {
            let value = discoveryWaitSeconds ?? 3
            return Self.discoveryWaitOptions.contains(value) ? value : 3
        }
        set { discoveryWaitSeconds = Self.discoveryWaitOptions.contains(newValue) ? newValue : 3 }
    }

    func canSelectSource(discoveryElapsed: Bool, loading: Bool, pendingPlugins: Int) -> Bool {
        guard autoplayMode != .manual else { return false }
        return (!loading && pendingPlugins == 0) || (discoveryWait >= 0 && discoveryElapsed)
    }

    var fallbackOnStartupFailure: Bool?
    var fallbackMaxSources: Int?
    var fallbackTimeoutSeconds: Int?
    var retriesStartup: Bool {
        get { fallbackOnStartupFailure ?? false }
        set { fallbackOnStartupFailure = newValue }
    }
    var maximumAttempts: Int {
        get { min(10, max(1, fallbackMaxSources ?? 3)) }
        set { fallbackMaxSources = min(10, max(1, newValue)) }
    }
    var startupTimeout: Int {
        get { min(45, max(5, fallbackTimeoutSeconds ?? 15)) }
        set { fallbackTimeoutSeconds = min(45, max(5, newValue)) }
    }
    var autoplaySourceScope: StreamAutoplayScope?
    var autoplayAddonIDs: Set<UUID>?
    var autoplayPluginIDs: Set<UUID>?
    var sourceScope: StreamAutoplayScope {
        get { autoplaySourceScope ?? .all }
        set { autoplaySourceScope = newValue }
    }

    func includesForAutoplay(_ row: ScoredStream) -> Bool {
        guard includes(row) else { return false }
        switch row.providerKind {
        case .addon: return sourceScope != .plugins && (autoplayAddonIDs.map { ids in row.addonID.map(ids.contains) ?? false } ?? true)
        case .plugin: return sourceScope != .addons && (autoplayPluginIDs.map { ids in row.addonID.map(ids.contains) ?? false } ?? true)
        case .server: return sourceScope == .all
        }
    }
    var scoring: StreamScoreProfile?
    var scoreProfile: StreamScoreProfile {
        get { scoring ?? StreamScoreProfile() }
        set { scoring = newValue }
    }
    var usesScore: Bool { sortMode == .preferenceScore || autoplayMode == .bestScore }

    public init() {}

    public var regexIsValid: Bool {
        !autoplayRegex.isEmpty && (try? NSRegularExpression(pattern: autoplayRegex)) != nil
    }

    public mutating func clearFilters() {
        if scoring != nil { scoring?.minimum = nil }
        cachedOnly = false
        excludedResolutions = []
        excludedTags = ""
        requiredLanguage = ""
        excludedAddonIDs = []
    }

    func includes(_ scored: ScoredStream) -> Bool {
        let stream = scored.stream
        if usesScore, scored.canRankForPlayback, let minimum = scoreProfile.minimum,
           scoreProfile.total(for: stream) < minimum { return false }
        if cachedOnly && !stream.isCached { return false }
        if let quality = stream.quality, excludedResolutions.contains(quality) { return false }
        if let addonID = scored.addonID, excludedAddonIDs.contains(addonID) { return false }
        let excluded = excludedTags.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty }
        if excluded.contains(where: { stream.hintTokens.contains($0) }) { return false }
        let language = requiredLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return language.isEmpty || stream.hintTokens.contains(language)
    }

    func sorted(_ streams: [ScoredStream]) -> [ScoredStream] {
        if sortMode == .preferenceScore { return scoreProfile.ranked(streams) }
        if sortMode == .providerOrder { return streams.sorted { $0.sourceOrder < $1.sourceOrder } }
        // Quality and size are parsed from the title text, so read them once
        // per stream. Parsing inside the comparator re-split every title on
        // each compare and froze the source picker for seconds.
        let keyed = streams.map { scored in
            (scored: scored, playable: scored.stream.availability.canStartAutomatically, cached: scored.stream.isCached,
             quality: StreamOrdering.qualityRank(scored.stream.quality),
             size: scored.stream.sizeBytes ?? 0)
        }
        return keyed.sorted { left, right in
            if left.playable != right.playable { return left.playable }
            if sortMode == .cachedFirst, left.cached != right.cached { return left.cached }
            if sortMode != .fileSize, left.quality != right.quality { return left.quality > right.quality }
            if left.size != right.size { return left.size > right.size }
            return left.scored.sourceOrder < right.scored.sourceOrder
        }.map(\.scored)
    }
}

extension Settings {
    var streamSelection: StreamSelectionSettings {
        get {
            if let saved = activeProfileData.streamSelection { return saved }
            var defaults = StreamSelectionSettings()
            if playback.autoPlayStreams { defaults.autoplayMode = .firstStream }
            return defaults
        }
        set {
            guard let profileID = activeProfileID else { return }
            var profile = activeProfileData
            profile.streamSelection = newValue
            perProfile[profileID.uuidString] = profile
        }
    }
}

extension Stream {
    var hintTokens: Set<String> {
        StreamHintCache.shared.hints(for: hintText).tokens
    }

    var technicalBadges: [String] {
        ["hdr", "hdr10", "dv", "hevc", "h265", "h264", "av1", "atmos", "dts", "aac", "ddp", "5.1", "7.1"]
            .filter { tag in
                if tag == "5.1" || tag == "7.1" { return hintText.contains(tag) }
                return hintTokens.contains(tag)
            }
            .map { $0.uppercased() }
    }
}

struct StreamRegexPreset: Identifiable {
    let title: String
    let pattern: String
    var id: String { title }

    static let all: [Self] = [
        .init(title: "1080p and higher", pattern: #"(2160p|4k|1080p)"#),
        .init(title: "4K or remux", pattern: #"(2160p|4k|remux)"#),
        .init(title: "1080p or Full HD", pattern: #"(1080p|full\s*hd)"#),
        .init(title: "720p or web releases", pattern: #"(720p|webrip|web-dl)"#),
        .init(title: "Web releases", pattern: #"(web[-\s]?dl|webrip)"#),
        .init(title: "Blu-ray releases", pattern: #"(bluray|b[dr]rip|remux)"#),
        .init(title: "HEVC / H.265", pattern: #"(hevc|x265|h\.265)"#),
        .init(title: "AVC / H.264", pattern: #"(x264|h\.264|avc)"#),
        .init(title: "HDR or Dolby Vision", pattern: #"(hdr|hdr10\+?|dv|dolby\s*vision)"#),
        .init(title: "Atmos, TrueHD or DTS", pattern: #"(atmos|truehd|dts[-\s]?hd|dtsx?)"#),
        .init(title: "English", pattern: #"(\beng\b|english)"#),
        .init(title: "Exclude camera recordings", pattern: #"^(?!.*\b(cam|hdcam|ts|telesync)\b).*$"#),
        .init(title: "Exclude HDR, HEVC and remux", pattern: #"(?is)^(?!.*\b(hdr|hdr10|dv|dolby|vision|hevc|remux|2160p)\b).+$"#)
    ]
}
