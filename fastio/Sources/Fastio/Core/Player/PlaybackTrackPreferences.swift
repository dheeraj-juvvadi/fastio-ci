import Foundation

enum FastioAudioLayout: String, Codable, CaseIterable, Sendable {
    case stereo = "stereo", twoOne = "2.1", three = "3.0", threeOne = "3.1", four = "4.0",
         fourOne = "4.1", five = "5.0", fiveOne = "5.1", seven = "7.0", sevenOne = "7.1"
    var label: String { self == .stereo ? "Stereo (2.0)" : rawValue }

    /// A single mpv channel layout forces even stereo into surround. Offer
    /// smaller layouts too so the target is a downmix ceiling.
    var allowedLayouts: String {
        let count: [Self: Int] = [.stereo: 2, .twoOne: 3, .three: 3, .threeOne: 4, .four: 4,
                                  .fourOne: 5, .five: 5, .fiveOne: 6, .seven: 7, .sevenOne: 8]
        let smaller = Self.allCases.reversed().filter {
            (count[$0] ?? 0) < (count[self] ?? 0) && (rawValue.hasSuffix(".1") || !$0.rawValue.hasSuffix(".1"))
        }.map(\.rawValue)
        return ([rawValue] + smaller + ["mono"]).joined(separator: ",")
    }
}

struct PlaybackTrackPreferences: Codable, Hashable, Sendable {
    var downmix = false
    var layout = FastioAudioLayout.stereo
    var maintainVolume = true
    var forcedWhenAudioMatches = false
    var stripSDH = false
    var rememberDeviceDelay: Bool?
    var deviceDelays: [String: Double]?
    /// Further languages after primary/secondary, in order (e.g. Telugu users who also watch Tamil, Hindi).
    /// Optional so settings saved before this existed keep decoding.
    var otherLanguages: [String]?
    /// Remember mid-show audio/subtitle changes per show and season (default on).
    var rememberShowTracks: Bool?

    static func options(_ settings: PlaybackSettings, device: [String] = Locale.preferredLanguages, original: String? = nil) -> [String: String] {
        func languages(_ primary: String, _ secondary: String) -> [String] {
            var seen = Set<String>()
            return [primary, secondary].flatMap { value -> [String] in
                switch value.lowercased() {
                case "device": return device
                case "original": return original.flatMap { $0.isEmpty ? nil : [$0] } ?? device
                case "none", "forced", "default", "": return []
                default: return [value]
                }
            }.flatMap { value -> [String] in
                let full = value.replacingOccurrences(of: "_", with: "-")
                let base = String(full.prefix(while: { $0 != "-" })).lowercased()
                return [full, base, Locale.LanguageCode(base).identifier(.alpha3)].compactMap { $0 }
            }.compactMap { raw in
                let code = raw.replacingOccurrences(of: "_", with: "-").lowercased()
                guard !code.isEmpty, code.utf8.count <= 35,
                      code.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                      seen.insert(code).inserted else { return nil }
                return code
            }
        }
        let others = settings.otherLanguages.flatMap { languages($0, "") }
        let primaryAudio = languages(settings.preferredAudioLanguage, settings.secondaryPreferredAudioLanguage)
        let audio = primaryAudio + others.filter { !primaryAudio.contains($0) }
        let primarySubs = languages(settings.preferredSubtitleLanguage, settings.secondaryPreferredSubtitleLanguage)
        // Other languages extend subtitles only when subtitles are on at all.
        let subs = primarySubs.isEmpty ? [] : primarySubs + others.filter { !primarySubs.contains($0) }
        let forcedOnly = settings.preferredSubtitleLanguage == "forced"
            || (subs.isEmpty && settings.secondaryPreferredSubtitleLanguage == "forced")
        let noSubtitles = !forcedOnly && subs.isEmpty
        let preferences = settings.trackPreferences
        return [
            "aid": "auto", "alang": audio.joined(separator: ","),
            "sid": noSubtitles ? "no" : "auto", "slang": subs.joined(separator: ","),
            "subs-fallback": "no", "subs-match-os-language": "no",
            "subs-fallback-forced": forcedOnly ? "always" : preferences.forcedWhenAudioMatches ? "yes" : "no",
            "subs-with-matching-audio": preferences.forcedWhenAudioMatches || forcedOnly ? "forced" : "yes",
            "sub-filter-sdh": preferences.stripSDH ? "yes" : "no",
            "audio-channels": preferences.downmix ? preferences.layout.allowedLayouts : "auto-safe",
            "audio-normalize-downmix": preferences.downmix && !preferences.maintainVolume ? "yes" : "no",
            "user-data/fastio-forced-only": forcedOnly ? "1" : "0",
            "user-data/fastio-subs-only": settings.showPreferredSubtitlesOnly ? "1" : "0"
        ]
    }
}

extension PlaybackSettings {
    /// Ordered extra languages for audio (and subtitles when they are on). Per profile, like all playback settings.
    var otherLanguages: [String] {
        get { trackPreferences.otherLanguages ?? [] }
        set {
            var seen = Set<String>()
            let cleaned = newValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            let next = cleaned.isEmpty ? nil : cleaned
            if trackPreferences.otherLanguages != next { trackPreferences.otherLanguages = next }
        }
    }

    /// Whether this profile remembers mid-show track changes (default on).
    var rememberTrackChoices: Bool {
        get { trackPreferences.rememberShowTracks ?? true }
        set { if rememberTrackChoices != newValue { trackPreferences.rememberShowTracks = newValue } }
    }
}
