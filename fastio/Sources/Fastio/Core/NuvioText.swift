// Source labels from Nuvio Desktop 0.1.44-beta, GPL-3.0.
// Fastio adaptation, 2026-12-21. See Notices/NuvioDesktop.
import SwiftUI

enum NuvioLanguage {
    static let supported = ["ar", "bn", "bg", "hr", "cs", "nl", "en", "fr", "de", "el", "he", "hu",
                            "id", "it", "pl", "pt-BR", "pt", "ro", "ru", "sk", "es", "ta", "tr", "uk",
                            "ur", "nb", "ja", "vi", "zh", "zh-Hant"]

    static func resolve(_ value: String, preferred: [String] = Locale.preferredLanguages) -> String {
        let raw = value == "device" ? preferred.first ?? "en" : value
        let parts = raw.lowercased().split(whereSeparator: { $0 == "_" || $0 == "-" })
        guard let primary = parts.first else { return "en" }
        switch primary {
        case "zh": return parts.contains("hant") || parts.contains("tw") || parts.contains("hk") || parts.contains("mo")
            ? "zh-Hant" : "zh"
        case "pt": return parts.contains("br") ? "pt-BR" : "pt"
        case "no": return "nb"
        case "iw": return "he"
        case "in": return "id"
        default: return supported.contains(String(primary)) ? String(primary) : "en"
        }
    }

    static func isRTL(_ code: String) -> Bool { code == "ar" || code == "he" || code == "ur" }

    static func load(_ code: String, bundle: Bundle? = nil) -> [String: String] {
        guard supported.contains(code), code != "en", code != "ta" else { return [:] }
        let resource = "nuvio-" + code
        let bases = bundle.map { [$0.resourceURL ?? $0.bundleURL] }
        guard let file = FontRegistrar.bundledResourceURL(resource, ext: "json", subdirectory: "NuvioStrings",
                                                         searchBases: bases),
              let bytes = try? Data(contentsOf: file, options: .mappedIfSafe),
              let labels = try? JSONDecoder().decode([String: String].self, from: bytes) else { return [:] }
        return labels
    }
}

/// One selected language in memory. English is the SwiftUI source text and
/// needs no file access. Only static labels pass through this lookup.
@MainActor @Observable final class NuvioText {
    private static let shared = NuvioText()
    private var labels: [String: String] = [:]
    @ObservationIgnored private var active = "en"
    @ObservationIgnored private var requested = "en"

    static func string(_ source: String) -> String {
        guard Theme.isNuvio else { return source }
        return shared.labels[source] ?? source
    }

    static func activate(_ code: String) async {
        shared.requested = code
        guard code != shared.active else { return }
        let labels: [String: String]
        if code == "en" { labels = [:] }
        else { labels = await Task.detached(priority: .userInitiated) { NuvioLanguage.load(code) }.value }
        guard !Task.isCancelled, shared.requested == code, shared.active != code else { return }
        shared.active = code
        if shared.labels != labels { shared.labels = labels }
    }
}

struct NuvioLanguageHost: ViewModifier {
    @ObservedObject private var appearance = AppearanceStore.shared
    @Environment(\.locale) private var inheritedLocale
    @Environment(\.layoutDirection) private var inheritedDirection
    func body(content: Content) -> some View {
        let desktop = appearance.settings.interfaceTheme == .nuvio
        let preference = appearance.settings.appLanguage
        let code = desktop ? NuvioLanguage.resolve(preference) : "en"
        let locale = desktop && preference != "device" ? Locale(identifier: code) : inheritedLocale
        let direction: LayoutDirection = desktop ? (NuvioLanguage.isRTL(code) ? .rightToLeft : .leftToRight) : inheritedDirection
        content.environment(\.locale, locale).environment(\.layoutDirection, direction)
            .task(id: code) { await NuvioText.activate(code) }
    }
}
