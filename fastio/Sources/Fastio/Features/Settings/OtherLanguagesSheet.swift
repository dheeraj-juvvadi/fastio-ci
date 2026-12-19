import SwiftUI

// MARK: - Other languages
//
// Ordered extra languages after the preferred and secondary audio picks. They
// extend audio (and subtitles, when subtitles are on) in this order; see
// `PlaybackTrackPreferences.options`. Same chrome as `LanguagePickerSheet`; the
// chosen languages sit on top, numbered where they rank in the whole order.

enum OtherLanguagesSummary {
    /// "Hindi, Tamil" or "Hindi, Tamil +2"; "None" when empty.
    static func label(_ codes: [String]) -> String {
        guard !codes.isEmpty else { return "None" }
        let names = codes.prefix(2).map(LanguageCatalog.label(for:))
        let rest = codes.count - names.count
        return names.joined(separator: ", ") + (rest > 0 ? " +\(rest)" : "")
    }

    static func toggled(_ code: String, in codes: [String]) -> [String] {
        codes.contains(code) ? codes.filter { $0 != code } : codes + [code]
    }

    static func moved(_ code: String, by offset: Int, in codes: [String]) -> [String] {
        guard let index = codes.firstIndex(of: code), codes.indices.contains(index + offset) else { return codes }
        var next = codes
        next.swapAt(index, index + offset)
        return next
    }

    /// Audio picks that already rank ahead of the other languages. Sentinels
    /// that name no language ("Default") take no place in the order.
    static func leading(_ settings: PlaybackSettings) -> [String] {
        var seen = Set<String>()
        return [settings.preferredAudioLanguage, settings.secondaryPreferredAudioLanguage].filter {
            let code = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !["", "default", "none"].contains(code) && seen.insert(code).inserted
        }
    }

    /// Languages the list can't repeat: the preferred and secondary audio languages.
    static func excluded(_ settings: PlaybackSettings) -> Set<String> {
        Set(leading(settings).map { $0.lowercased() })
    }
}

struct OtherLanguagesSheet: View {
    let selected: [String]
    /// Preferred/secondary audio picks, which already rank first and second.
    var leading: [String] = []
    let onChange: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var order: [String] = []
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var excluded: Set<String> { Set(leading.map { $0.lowercased() }) }

    private var available: [LanguageOption] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = LanguageCatalog.languages.filter { !excluded.contains($0.code.lowercased()) }
        guard !trimmed.isEmpty else { return options }
        return options.filter {
            $0.label.localizedCaseInsensitiveContains(trimmed) || $0.code.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("Other languages").jbs(28, .bold)
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close other languages") { dismiss() }
            }
            if !leading.isEmpty {
                // The order these extend: one plain fact, no prose.
                Text("After " + leading.map(LanguageCatalog.label(for:)).joined(separator: ", "))
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
                    .accessibilityLabel("Ranked after " + leading.map(LanguageCatalog.label(for:)).joined(separator: " and "))
            }
            if !order.isEmpty {
                SettingsGroup {
                    ForEach(Array(order.enumerated()), id: \.element) { index, code in
                        OrderedLanguageRow(position: leading.count + index + 1, label: LanguageCatalog.label(for: code),
                                           canMoveUp: index > 0, canMoveDown: index < order.count - 1,
                                           move: { update(OtherLanguagesSummary.moved(code, by: $0, in: order)) },
                                           remove: { update(order.filter { $0 != code }) })
                    }
                }
            }
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink3).accessibilityHidden(true)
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
                    if available.isEmpty {
                        Text("No matching languages")
                            .font(FFont.body).foregroundStyle(Theme.ink2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 16)
                    }
                    ForEach(available) { option in
                        let rank = order.firstIndex(of: option.code).map { leading.count + $0 + 1 }
                        SettingsNavigationRow(title: option.label, showsChevron: false, trailing: {
                            if let rank {
                                Text("\(rank)").font(FFont.caption.weight(.semibold)).monospacedDigit()
                                    .foregroundStyle(Theme.ink2)
                                Image(systemName: "checkmark").font(FFont.caption.weight(.semibold))
                                    .foregroundStyle(Theme.ink)
                            }
                        }) {
                            update(OtherLanguagesSummary.toggled(option.code, in: order))
                        }
                        .accessibilityValue(rank.map { "Selected, priority \($0)" } ?? "Not selected")
                        .accessibilityAddTraits(rank != nil ? .isSelected : [])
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
        // Sheet rows use the standard grouped style, never the ledger's flat rows.
        .environment(\.settingsLedger, nil)
        .onExitCommand { dismiss() }
        .onAppear { order = selected.filter { !excluded.contains($0.lowercased()) } }
    }

    private func update(_ next: [String]) {
        guard next != order else { return }
        order = next
        onChange(next)
    }
}

private struct OrderedLanguageRow: View {
    let position: Int
    let label: String
    let canMoveUp: Bool
    let canMoveDown: Bool
    let move: (Int) -> Void
    let remove: () -> Void

    var body: some View {
        // Same layout and type as every Settings row; the rank sits in the icon slot.
        SettingsStaticRow(title: label, systemImage: position <= 50 ? "\(position).circle" : nil) {
            HStack(spacing: 2) {
                icon("chevron.up", "Move \(label) up", enabled: canMoveUp) { move(-1) }
                icon("chevron.down", "Move \(label) down", enabled: canMoveDown) { move(1) }
                icon("minus.circle", "Remove \(label)", enabled: true, action: remove)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Priority \(position), \(label)")
        .accessibilityAction(named: "Move up") { if canMoveUp { move(-1) } }
        .accessibilityAction(named: "Move down") { if canMoveDown { move(1) } }
        .accessibilityAction(named: "Remove") { remove() }
    }

    private func icon(_ name: String, _ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? Theme.ink2 : Theme.ink3.opacity(0.4))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(title)
        .help(title)
    }
}
