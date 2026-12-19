import Foundation

// MARK: - App language options
//
// Port of `settings/AppLanguage.kt`: the source's UI-language list (device plus
// 26 locales) and its `device` sentinel. The language only changes the UI
// language; playback language preferences are separate.

enum AppLanguageOption {
    static let all: [LanguageOption] = [
        LanguageOption(code: "device", label: "Device language"),
        LanguageOption(code: "ar", label: "Arabic"),
        LanguageOption(code: "bn", label: "Bengali"),
        LanguageOption(code: "bg", label: "Bulgarian"),
        LanguageOption(code: "hr", label: "Croatian"),
        LanguageOption(code: "cs", label: "Czech"),
        LanguageOption(code: "nl", label: "Dutch"),
        LanguageOption(code: "en", label: "English"),
        LanguageOption(code: "fr", label: "French"),
        LanguageOption(code: "de", label: "German"),
        LanguageOption(code: "el", label: "Greek"),
        LanguageOption(code: "he", label: "Hebrew"),
        LanguageOption(code: "hu", label: "Hungarian"),
        LanguageOption(code: "id", label: "Indonesian"),
        LanguageOption(code: "it", label: "Italian"),
        LanguageOption(code: "ja", label: "Japanese"),
        LanguageOption(code: "no", label: "Norwegian"),
        LanguageOption(code: "pl", label: "Polish"),
        LanguageOption(code: "pt-BR", label: "Portuguese (Brazil)"),
        LanguageOption(code: "pt", label: "Portuguese (Portugal)"),
        LanguageOption(code: "ro", label: "Romanian"),
        LanguageOption(code: "ru", label: "Russian"),
        LanguageOption(code: "sk", label: "Slovak"),
        LanguageOption(code: "es", label: "Spanish"),
        LanguageOption(code: "tr", label: "Turkish"),
        LanguageOption(code: "ur", label: "Urdu"),
        LanguageOption(code: "vi", label: "Vietnamese"),
    ]

    static func label(for code: String) -> String {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.first { $0.code.lowercased() == normalized.lowercased() }?.label ?? "Device language"
    }
}
