import SwiftUI

// MARK: - Language options
//
// Port of `features/player/PlayerLanguagePreferences.kt`: the same 80-ish
// language codes the source offers in the audio/subtitle pickers, plus the
// sentinel values (`default`, `device`, `original`, `none`, `forced`) that the
// source treats specially.

struct LanguageOption: Identifiable, Hashable {
    let code: String
    let label: String
    var id: String { code }
}

enum LanguageCatalog {
    static let audioSentinels: [LanguageOption] = [
        LanguageOption(code: "default", label: "Default"),
        LanguageOption(code: "device", label: "Device language"),
        LanguageOption(code: "original", label: "Original"),
    ]

    static let subtitleSentinels: [LanguageOption] = [
        LanguageOption(code: "none", label: "None"),
        LanguageOption(code: "device", label: "Device language"),
        LanguageOption(code: "forced", label: "Forced"),
    ]

    static let languages: [LanguageOption] = [
        ("af", "Afrikaans"), ("sq", "Albanian"), ("am", "Amharic"),
        ("ar", "Arabic"), ("hy", "Armenian"), ("az", "Azerbaijani"),
        ("eu", "Basque"), ("be", "Belarusian"), ("bn", "Bengali"),
        ("bs", "Bosnian"), ("bg", "Bulgarian"), ("my", "Burmese"),
        ("ca", "Catalan"), ("zh", "Chinese"), ("zh-CN", "Chinese (Simplified)"),
        ("zh-TW", "Chinese (Traditional)"), ("hr", "Croatian"), ("cs", "Czech"),
        ("da", "Danish"), ("nl", "Dutch"), ("en", "English"),
        ("et", "Estonian"), ("tl", "Filipino"), ("fi", "Finnish"),
        ("fr", "French"), ("gl", "Galician"), ("ka", "Georgian"),
        ("de", "German"), ("el", "Greek"), ("gu", "Gujarati"),
        ("he", "Hebrew"), ("hi", "Hindi"), ("hu", "Hungarian"),
        ("is", "Icelandic"), ("id", "Indonesian"), ("ga", "Irish"),
        ("it", "Italian"), ("ja", "Japanese"), ("kn", "Kannada"),
        ("kk", "Kazakh"), ("km", "Khmer"), ("ko", "Korean"),
        ("lo", "Lao"), ("lv", "Latvian"), ("lt", "Lithuanian"),
        ("mk", "Macedonian"), ("ms", "Malay"), ("ml", "Malayalam"),
        ("mt", "Maltese"), ("mr", "Marathi"), ("mn", "Mongolian"),
        ("ne", "Nepali"), ("no", "Norwegian"), ("pa", "Punjabi"),
        ("fa", "Persian"), ("pl", "Polish"), ("pt", "Portuguese (Portugal)"),
        ("pt-BR", "Portuguese (Brazil)"), ("ro", "Romanian"), ("ru", "Russian"),
        ("sr", "Serbian"), ("si", "Sinhala"), ("sk", "Slovak"),
        ("sl", "Slovenian"), ("es", "Spanish"), ("es-419", "Spanish (Latin America)"),
        ("sw", "Swahili"), ("sv", "Swedish"), ("ta", "Tamil"),
        ("te", "Telugu"), ("th", "Thai"), ("tr", "Turkish"),
        ("uk", "Ukrainian"), ("ur", "Urdu"), ("uz", "Uzbek"),
        ("vi", "Vietnamese"), ("cy", "Welsh"), ("zu", "Zulu"),
    ].map { LanguageOption(code: $0.0, label: $0.1) }

    static func label(for code: String) -> String {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty { return "None" }
        let lowered = normalized.lowercased()
        if let sentinel = (audioSentinels + subtitleSentinels)
            .first(where: { $0.code.lowercased() == lowered }) {
            return sentinel.label
        }
        if let match = languages.first(where: { $0.code.lowercased() == lowered }) {
            return match.label
        }
        return normalized.uppercased()
    }
}

// MARK: - Picker sheet

struct LanguagePickerSheet: View {
    let title: String
    let options: [LanguageOption]
    let selected: String
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var filtered: [LanguageOption] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return options }
        return options.filter {
            $0.label.localizedCaseInsensitiveContains(trimmed)
                || $0.code.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(title).jbs(28, .bold)
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close language picker") { dismiss() }
            }
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink3)
                TextField("Search languages", text: $query)
                    .textFieldStyle(.plain)
                    .font(FFont.body)
                    .focused($searchFocused)
                    .accessibilityLabel("Search languages")
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .fGlass(Capsule(), style: .flat)
            .fFocusRing(Capsule(), isFocused: searchFocused)

            ScrollView {
                LazyVStack(spacing: 0) {
                    if filtered.isEmpty {
                        Text("No matching languages. Try a name or language code.")
                            .font(FFont.body).foregroundStyle(Theme.ink2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 16)
                    }
                    ForEach(filtered) { option in
                        SettingsNavigationRow(
                            title: option.label,
                            systemImage: option.code == selected ? "checkmark" : nil,
                            showsChevron: false
                        ) {
                            onSelect(option.code)
                            dismiss()
                        }
                        .accessibilityAddTraits(option.code == selected ? .isSelected : [])
                    }
                }
                .padding(4)
            }
        }
        .padding(24)
        .frame(minWidth: 380, idealWidth: 460, maxWidth: 520, minHeight: 480, idealHeight: 600, maxHeight: 680)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .presentationBackground(.clear)
        .preferredColorScheme(.dark)
        .artContext(false)
        .onExitCommand { dismiss() }
    }
}
