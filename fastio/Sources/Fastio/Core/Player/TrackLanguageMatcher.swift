import Foundation

/// One entry of mpv's `track-list`, reduced to what track matching needs.
struct MpvTrack: Equatable, Sendable {
    enum Kind: String, Sendable { case audio, sub, video }
    var id: Int
    var kind: Kind
    var lang: String? = nil
    var title: String? = nil
    var isDefault = false
    var forced = false
    var external = false
    var hearingImpaired = false
    var visualImpaired = false
    var channels: Int? = nil
    var selected = false

    /// Decodes the JSON value mpv sends for `track-list` (an array of objects).
    static func list(from value: Any?) -> [MpvTrack] {
        guard let raw = value as? [[String: Any]] else { return [] }
        return raw.compactMap { entry in
            guard let id = (entry["id"] as? NSNumber)?.intValue,
                  let type = entry["type"] as? String, let kind = Kind(rawValue: type) else { return nil }
            func flag(_ key: String) -> Bool { (entry[key] as? NSNumber)?.boolValue ?? false }
            func text(_ key: String) -> String? {
                guard let value = entry[key] as? String else { return nil }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return MpvTrack(id: id, kind: kind, lang: text("lang"), title: text("title"),
                            isDefault: flag("default"), forced: flag("forced"), external: flag("external"),
                            hearingImpaired: flag("hearing-impaired"), visualImpaired: flag("visual-impaired"),
                            channels: (entry["demux-channel-count"] as? NSNumber)?.intValue, selected: flag("selected"))
        }
    }
}

/// Language codes and names as they appear in real releases.
enum TrackLanguage {
    /// Canonical code (ISO 639-1 where one exists), its 3-letter forms and English/native names.
    private static let table: [(code: String, codes: [String], names: [String])] = [
        ("te", ["tel"], ["telugu", "తెలుగు"]), ("ta", ["tam"], ["tamil", "தமிழ்"]),
        ("hi", ["hin"], ["hindi", "हिन्दी", "हिंदी"]), ("ml", ["mal"], ["malayalam", "മലയാളം"]),
        ("kn", ["kan"], ["kannada", "ಕನ್ನಡ"]), ("bn", ["ben"], ["bengali", "bangla"]),
        ("mr", ["mar"], ["marathi"]), ("gu", ["guj"], ["gujarati"]), ("pa", ["pan"], ["punjabi", "panjabi"]),
        ("or", ["ori", "ory"], ["odia", "oriya"]), ("ur", ["urd"], ["urdu"]), ("si", ["sin"], ["sinhala", "sinhalese"]),
        ("ne", ["nep"], ["nepali"]), ("en", ["eng"], ["english"]), ("ja", ["jpn"], ["japanese"]),
        ("ko", ["kor"], ["korean"]), ("zh", ["zho", "chi", "cmn", "yue"], ["chinese", "mandarin", "cantonese"]),
        ("fr", ["fra", "fre"], ["french", "français", "francais"]), ("de", ["deu", "ger"], ["german", "deutsch"]),
        ("es", ["spa"], ["spanish", "español", "espanol", "castellano", "latino"]), ("it", ["ita"], ["italian", "italiano"]),
        ("pt", ["por"], ["portuguese", "português", "portugues"]), ("ru", ["rus"], ["russian"]),
        ("ar", ["ara"], ["arabic"]), ("tr", ["tur"], ["turkish"]), ("th", ["tha"], ["thai"]),
        ("id", ["ind"], ["indonesian"]), ("ms", ["msa", "may"], ["malay"]), ("vi", ["vie"], ["vietnamese"]),
        ("pl", ["pol"], ["polish"]), ("nl", ["nld", "dut"], ["dutch"]), ("sv", ["swe"], ["swedish"]),
        ("no", ["nor", "nob", "nno", "nb", "nn"], ["norwegian"]), ("da", ["dan"], ["danish"]), ("fi", ["fin"], ["finnish"]),
        ("el", ["ell", "gre"], ["greek"]), ("he", ["heb", "iw"], ["hebrew"]), ("fa", ["fas", "per"], ["persian", "farsi"]),
        ("uk", ["ukr"], ["ukrainian"]), ("cs", ["ces", "cze"], ["czech"]), ("hu", ["hun"], ["hungarian"]),
        ("ro", ["ron", "rum"], ["romanian"]), ("bg", ["bul"], ["bulgarian"]), ("hr", ["hrv"], ["croatian"]),
        ("sr", ["srp"], ["serbian"]), ("fil", ["tl", "tgl"], ["filipino", "tagalog"])
    ]
    private static let codes: [String: String] = {
        var map: [String: String] = [:]
        for row in table { map[row.code] = row.code; for code in row.codes { map[code] = row.code } }
        return map
    }()
    private static let names: [String: String] = {
        var map: [String: String] = [:]
        for row in table { for name in row.names { map[name] = row.code } }
        return map
    }()
    /// Tags that mean "no language information".
    private static let unknown: Set<String> = ["und", "unk", "mis", "zxx", "mul", "qaa", "none", "unknown", "undefined", "n/a", "xx"]
    /// 3-letter codes that are also ordinary words or format tags in titles.
    private static let ambiguousTitleCodes: Set<String> = ["may", "per", "sin", "mar", "ind", "ori", "pan", "nor"]

    /// Canonical language for a track's `lang` tag or a preference code.
    /// Accepts ISO 639-1/2 codes, locale forms (`te-IN`, `en_US`) and names (`Telugu`).
    static func canonical(_ value: String?) -> String? {
        guard let value else { return nil }
        let lowered = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty, !unknown.contains(lowered) else { return nil }
        if let name = names[lowered] { return name }
        let base = String(lowered.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "")
        guard !base.isEmpty, !unknown.contains(base) else { return nil }
        if let code = codes[base] { return code }
        guard base.unicodeScalars.allSatisfy({ (97...122).contains($0.value) }), (2...3).contains(base.count) else {
            // Free text such as "English (US)" or "Brazilian Portuguese".
            return named(in: lowered, allowCodes: false)
        }
        return base
    }

    /// A language named in a track title. Full names always count; 3-letter codes
    /// (`Tel`, `TAM`) only when `allowCodes`, and 2-letter tokens never do
    /// (`HI`, `AD`, `DD`, `CC` are flags and formats, not languages).
    static func named(in title: String?, allowCodes: Bool) -> String? {
        guard let title else { return nil }
        for token in tokens(title) {
            if let name = names[token] { return name }
            if allowCodes, token.count == 3, !ambiguousTitleCodes.contains(token), let code = codes[token] { return code }
        }
        return nil
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
    }
}

/// What a track really is once messy metadata is interpreted.
struct TrackTraits: Equatable, Sendable {
    var language: String?
    var commentary = false
    var descriptive = false
    var forced = false
    var sdh = false

    init(language: String?, commentary: Bool = false, descriptive: Bool = false, forced: Bool = false, sdh: Bool = false) {
        self.language = language; self.commentary = commentary; self.descriptive = descriptive
        self.forced = forced; self.sdh = sdh
    }

    init(_ track: MpvTrack) {
        let tagged = TrackLanguage.canonical(track.lang)
        // A language spelled out in the title beats a conflicting tag: multi-audio
        // Indian releases are often tagged `eng` on every track. Short codes in
        // titles are only trusted when the tag says nothing.
        language = TrackLanguage.named(in: track.title, allowCodes: false)
            ?? tagged ?? TrackLanguage.named(in: track.title, allowCodes: true)
        let words = Set(TrackLanguage.tokens(track.title ?? ""))
        let lowered = (track.title ?? "").lowercased()
        commentary = lowered.contains("commentary") || words.contains("commentaries")
        if track.kind == .audio {
            descriptive = track.visualImpaired || lowered.contains("descriptive") || lowered.contains("audio description")
                || lowered.contains("described") || words.contains("ad")
        }
        if track.kind == .sub {
            forced = track.forced || words.contains("forced") || words.contains("signs") || words.contains("songs")
            sdh = track.hearingImpaired || !words.isDisjoint(with: ["sdh", "cc", "hi", "hoh", "deaf"]) || lowered.contains("hearing")
        }
    }

    /// A track nobody wants by default: director commentary or audio description.
    var isExtra: Bool { commentary || descriptive }
}

/// A remembered track, described by what it is rather than its id, because ids
/// and order differ between releases of the next episode.
struct TrackDescriptor: Codable, Hashable, Sendable {
    var language: String?
    var commentary = false
    var descriptive = false
    var forced = false
    var sdh = false
    var title: String?

    init(language: String?, commentary: Bool = false, descriptive: Bool = false, forced: Bool = false, sdh: Bool = false, title: String? = nil) {
        self.language = language; self.commentary = commentary; self.descriptive = descriptive
        self.forced = forced; self.sdh = sdh; self.title = title
    }

    init(_ track: MpvTrack) {
        let traits = TrackTraits(track)
        self.init(language: traits.language, commentary: traits.commentary, descriptive: traits.descriptive,
                  forced: traits.forced, sdh: traits.sdh, title: track.title.map { $0.lowercased() })
    }

    func matches(_ traits: TrackTraits) -> Bool {
        traits.language == language && traits.commentary == commentary && traits.descriptive == descriptive
            && traits.forced == forced && traits.sdh == sdh
    }
}

/// The user's remembered choice for one show or season. Nil fields were never changed.
struct RememberedTracks: Codable, Equatable, Sendable {
    var audio: TrackDescriptor?
    var subtitle: TrackDescriptor?
    var subtitlesOff = false

    var isEmpty: Bool { audio == nil && subtitle == nil && !subtitlesOff }
}

/// Language preferences resolved to canonical codes, in priority order.
struct TrackLanguagePreferences: Equatable, Sendable {
    enum SubtitleMode: Equatable, Sendable { case off, auto, forcedOnly }
    var audio: [String]
    var subtitles: [String]
    var subtitleMode: SubtitleMode
    var forcedWhenAudioMatches: Bool

    init(audio: [String], subtitles: [String], subtitleMode: SubtitleMode = .auto, forcedWhenAudioMatches: Bool = false) {
        self.audio = audio; self.subtitles = subtitles
        self.subtitleMode = subtitleMode; self.forcedWhenAudioMatches = forcedWhenAudioMatches
    }

    init(_ settings: PlaybackSettings, device: [String] = Locale.preferredLanguages, original: String? = nil) {
        func resolve(_ values: [String]) -> [String] {
            var seen = Set<String>()
            return values.flatMap { value -> [String] in
                switch value.lowercased() {
                case "device": return device
                case "original": return original.flatMap { $0.isEmpty ? nil : [$0] } ?? device
                case "none", "forced", "default", "": return []
                default: return [value]
                }
            }.compactMap { TrackLanguage.canonical($0) }.filter { seen.insert($0).inserted }
        }
        let others = settings.otherLanguages
        audio = resolve([settings.preferredAudioLanguage, settings.secondaryPreferredAudioLanguage] + others)
        let primarySubs = resolve([settings.preferredSubtitleLanguage, settings.secondaryPreferredSubtitleLanguage])
        let forcedOnly = settings.preferredSubtitleLanguage == "forced"
            || (primarySubs.isEmpty && settings.secondaryPreferredSubtitleLanguage == "forced")
        subtitleMode = forcedOnly ? .forcedOnly : primarySubs.isEmpty ? .off : .auto
        // Other languages extend a subtitle list the user turned on; they never turn subtitles on.
        subtitles = primarySubs.isEmpty ? [] : resolve([settings.preferredSubtitleLanguage, settings.secondaryPreferredSubtitleLanguage] + others)
        forcedWhenAudioMatches = settings.trackPreferences.forcedWhenAudioMatches
    }
}

enum TrackLanguageMatcher {
    enum SubtitlePick: Equatable, Sendable { case off, track(Int) }
    struct Pick: Equatable, Sendable {
        var audio: Int?
        var subtitle: SubtitlePick
        /// True when subtitles are off only because no suitable track exists yet
        /// (a later external track may still qualify).
        var subtitleMissing = false
    }

    static func pick(_ tracks: [MpvTrack], preferences: TrackLanguagePreferences, remembered: RememberedTracks? = nil) -> Pick {
        let audio = pickAudio(tracks, preferences: preferences, remembered: remembered?.audio)
        let audioLanguage = audio.flatMap { id in tracks.first { $0.id == id && $0.kind == .audio } }.map { TrackTraits($0).language } ?? nil
        let (subtitle, missing) = pickSubtitle(tracks, preferences: preferences, remembered: remembered, audioLanguage: audioLanguage)
        return Pick(audio: audio, subtitle: subtitle, subtitleMissing: missing)
    }

    static func pickAudio(_ tracks: [MpvTrack], preferences: TrackLanguagePreferences, remembered: TrackDescriptor? = nil) -> Int? {
        let candidates = tracks.filter { $0.kind == .audio }.map { ($0, TrackTraits($0)) }
        guard !candidates.isEmpty else { return nil }
        if let remembered, let match = best(candidates.filter { remembered.matches($0.1) }, title: remembered.title) {
            return match.id
        }
        func rank(_ language: String?) -> Int { language.flatMap { preferences.audio.firstIndex(of: $0) } ?? Int.max }
        let ordered = candidates.sorted { a, b in
            let ka = (a.1.isExtra ? 1 : 0, rank(a.1.language), a.0.isDefault ? 0 : 1, -(a.0.channels ?? 0), a.0.id)
            let kb = (b.1.isExtra ? 1 : 0, rank(b.1.language), b.0.isDefault ? 0 : 1, -(b.0.channels ?? 0), b.0.id)
            return ka < kb
        }
        // With no preferred language present, channel count must not override the
        // release's default flag; keep mpv's notion of the main track instead.
        if rank(ordered[0].1.language) == Int.max {
            return candidates.sorted { a, b in
                (a.1.isExtra ? 1 : 0, a.0.isDefault ? 0 : 1, a.0.id) < (b.1.isExtra ? 1 : 0, b.0.isDefault ? 0 : 1, b.0.id)
            }.first?.0.id
        }
        return ordered.first?.0.id
    }

    static func pickSubtitle(_ tracks: [MpvTrack], preferences: TrackLanguagePreferences, remembered: RememberedTracks?,
                             audioLanguage: String?) -> (SubtitlePick, Bool) {
        let subs = tracks.filter { $0.kind == .sub }.map { ($0, TrackTraits($0)) }
        // An explicit Off for this show beats every preference.
        if remembered?.subtitlesOff == true { return (.off, false) }
        if let wanted = remembered?.subtitle, let match = best(subs.filter { wanted.matches($0.1) }, title: wanted.title) {
            return (.track(match.id), false)
        }
        // The remembered track may still arrive (addon or external captions load
        // late): fall back to preferences for now, but keep looking for it.
        let awaitingRemembered = remembered?.subtitle != nil
        let (pick, missing) = preferredSubtitle(subs, preferences: preferences, audioLanguage: audioLanguage)
        return (pick, missing || awaitingRemembered)
    }

    private static func preferredSubtitle(_ subs: [(MpvTrack, TrackTraits)], preferences: TrackLanguagePreferences,
                                          audioLanguage: String?) -> (SubtitlePick, Bool) {
        switch preferences.subtitleMode {
        case .off:
            return (.off, false)
        case .forcedOnly:
            let languages = (audioLanguage.map { [$0] } ?? []) + preferences.subtitles
            for language in languages {
                if let forced = best(subs.filter { $0.1.forced && $0.1.language == language }, title: nil) { return (.track(forced.id), false) }
            }
            return (.off, true)
        case .auto:
            for language in preferences.subtitles {
                let inLanguage = subs.filter { $0.1.language == language }
                if language == audioLanguage, preferences.forcedWhenAudioMatches {
                    if let forced = best(inLanguage.filter { $0.1.forced }, title: nil) { return (.track(forced.id), false) }
                    return (.off, false)
                }
                // Forced tracks only cover foreign-language parts; they are not subtitles
                // for a whole show in another language.
                let full = inLanguage.filter { !$0.1.forced }
                if let regular = best(full.filter { !$0.1.sdh }, title: nil) ?? best(full, title: nil) {
                    return (.track(regular.id), false)
                }
            }
            return (.off, true)
        }
    }

    /// Among equivalent tracks: same title as remembered, then default flag,
    /// embedded before external, more channels, then lowest id.
    private static func best(_ candidates: [(MpvTrack, TrackTraits)], title: String?) -> MpvTrack? {
        candidates.map(\.0).min { a, b in
            func key(_ t: MpvTrack) -> (Int, Int, Int, Int, Int) {
                (title != nil && t.title?.lowercased() == title ? 0 : 1, t.isDefault ? 0 : 1, t.external ? 1 : 0, -(t.channels ?? 0), t.id)
            }
            return key(a) < key(b)
        }
    }
}
