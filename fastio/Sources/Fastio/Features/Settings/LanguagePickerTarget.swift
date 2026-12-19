import Foundation

// MARK: - Language picker target
//
// Identifies which of the four language preferences a picker sheet edits.

enum LanguagePickerTarget: String, Identifiable {
    case audioPrimary
    case audioSecondary
    case subtitlePrimary
    case subtitleSecondary

    var id: String { rawValue }

    var title: String {
        switch self {
        case .audioPrimary: return "Preferred audio language"
        case .audioSecondary: return "Secondary audio language"
        case .subtitlePrimary: return "Preferred subtitle language"
        case .subtitleSecondary: return "Secondary subtitle language"
        }
    }

    var options: [LanguageOption] {
        switch self {
        case .audioPrimary:
            return LanguageCatalog.audioSentinels + LanguageCatalog.languages
        case .audioSecondary:
            return [LanguageOption(code: "", label: "None")]
                + [LanguageOption(code: "original", label: "Original")]
                + LanguageCatalog.languages
        case .subtitlePrimary:
            return LanguageCatalog.subtitleSentinels + LanguageCatalog.languages
        case .subtitleSecondary:
            return [LanguageOption(code: "", label: "None")]
                + [LanguageOption(code: "forced", label: "Forced")]
                + LanguageCatalog.languages
        }
    }

    func current(in playback: PlaybackSettings) -> String {
        switch self {
        case .audioPrimary: return playback.preferredAudioLanguage
        case .audioSecondary: return playback.secondaryPreferredAudioLanguage
        case .subtitlePrimary: return playback.preferredSubtitleLanguage
        case .subtitleSecondary: return playback.secondaryPreferredSubtitleLanguage
        }
    }

    func apply(_ code: String, to playback: inout PlaybackSettings) {
        switch self {
        case .audioPrimary: playback.preferredAudioLanguage = code
        case .audioSecondary: playback.secondaryPreferredAudioLanguage = code
        case .subtitlePrimary: playback.preferredSubtitleLanguage = code
        case .subtitleSecondary: playback.secondaryPreferredSubtitleLanguage = code
        }
    }
}
