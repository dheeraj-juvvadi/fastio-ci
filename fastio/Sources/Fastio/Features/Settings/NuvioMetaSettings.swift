// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// MetaScreenSettingsPage.kt, RatingsSettings.kt and Platform.desktop.kt.
// See fastio/Notices/NuvioDesktop.
import SwiftUI

struct NuvioMetaSettings: View {
    @ObservedObject private var settings = Settings.shared
    private var meta: MetaScreenSettings { settings.metaScreen }

    private func binding<Value>(_ key: WritableKeyPath<MetaScreenSettings, Value>) -> Binding<Value> {
        Binding(get: { settings.metaScreen[keyPath: key] }, set: { value in
            var next = settings.metaScreen
            next[keyPath: key] = value
            if next != settings.metaScreen { settings.metaScreen = next }
        })
    }

    private var tabs: Binding<Bool> {
        Binding(get: { settings.metaScreen.usesTabs }, set: { value in
            var next = settings.metaScreen
            next.usesTabs = value
            next.desktopTabGrouping = true
            if next != settings.metaScreen { settings.metaScreen = next }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsControlSection(title: "Appearance") {
                NuvioBackgroundChoice(description: "Choose how artwork appears behind metadata pages.",
                                      value: binding(\.backgroundMode))
                // Desktop explicitly disables the mobile poster transition.
                SettingsSwitchRow(title: "Hero Trailer Playback",
                    subtitle: "Play trailer previews in the metadata hero when a trailer is available.",
                    isOn: binding(\.heroTrailer))
                SettingsSwitchRow(title: "Tab Layout",
                    subtitle: "Group sections into tabs like the TV app. Assign up to 3 sections per tab group.",
                    isOn: tabs)
                SettingsSwitchRow(title: "Overall Ratings",
                    subtitle: meta.showOverallRatings ? "Standard and TMDB ratings are shown." :
                        "Standard and TMDB ratings are hidden. MDBList provider settings take priority on detail pages.",
                    isOn: binding(\.showOverallRatings))
                episodeRatings
                SettingsSwitchRow(title: "Shuffle",
                    subtitle: "Shuffle episodes from any series. Turning this off pauses shuffle.",
                    isOn: binding(\.shuffleAvailable))
                NuvioEpisodeStyleSelector(selection: binding(\.episodeStyle))
                SettingsSwitchRow(title: "Blur Unwatched Episodes",
                    subtitle: "Blur episode thumbnails until watched to avoid spoilers.",
                    isOn: binding(\.blurUnwatched))
            }
            NuvioMetaSectionList()
        }
        .modifier(SettingsRowHighlight(title: "Detail Page"))
    }

    private var episodeRatings: some View {
        NuvioChoiceRow(title: "Episode Ratings", subtitle: "Choose which episode ratings are visible.") {
            ForEach(NuvioEpisodeRatings.allCases) { option in
                NuvioChoiceChip(label: option.label, selected: meta.episodeRatings == option) {
                    binding(\.episodeRatings).wrappedValue = option
                }
            }
        }
    }
}

struct NuvioBackgroundChoice: View {
    let description: String
    @Binding var value: MetaBackgroundMode

    private var detail: String {
        switch value {
        case .normal: "Use the standard app background."
        case .cinematic: "Show a soft blurred backdrop behind the page."
        case .dominantColor: "Match the page background to the main color from the backdrop."
        }
    }

    var body: some View {
        NuvioChoiceRow(title: "Background Mode", subtitle: description, footer: detail) {
            ForEach(MetaBackgroundMode.allCases) { mode in
                NuvioChoiceChip(label: mode == .dominantColor ? "Dominant Color" : mode.label,
                                selected: value == mode) {
                    if value != mode { value = mode }
                }
            }
        }
    }
}

private struct NuvioChoiceRow<Content: View>: View {
    let title: String
    let subtitle: String
    var footer: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            NuvioChoiceCaption(title: title, subtitle: subtitle)
            NuvioPresetFlow { content() }
            if let footer {
                Text(NuvioText.string(footer)).font(NuvioDesktop.font(12)).tracking(0.48)
                    .lineSpacing(3).foregroundStyle(Theme.ink3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(SettingsRowHighlight(title: title))
    }
}

private struct NuvioChoiceCaption: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(NuvioText.string(title)).font(NuvioDesktop.font(15).weight(.medium)).foregroundStyle(Theme.ink)
            Text(NuvioText.string(subtitle)).font(NuvioDesktop.font(14)).foregroundStyle(Theme.ink3).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct NuvioEpisodeStyleSelector: View {
    @Binding var selection: EpisodeCardStyle
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            NuvioChoiceCaption(title: "Episode Cards",
                                subtitle: "Choose how episodes are rendered on the metadata screen.")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { choices }.frame(minWidth: 384)
                VStack(spacing: 12) { choices }
            }
        }
        .modifier(SettingsRowHighlight(title: "Episode Cards"))
    }

    private var choices: some View {
        ForEach(EpisodeCardStyle.allCases) { style in
            let selected = style == selection
            let subtitle = style == .horizontal ? "Backdrop-style row cards" : "Detail-first stacked cards"
            Button {
                if selection != style { selection = style }
            } label: {
                VStack(spacing: 8) {
                    preview(style)
                        .frame(maxWidth: .infinity).frame(height: 148)
                        .overlay(alignment: .topTrailing) {
                            if selected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 24)).foregroundStyle(Theme.accentFill)
                                    .transition(.opacity)
                            }
                        }
                        .accessibilityHidden(true)
                    Text(NuvioText.string(style.label)).font(NuvioDesktop.font(14, .semibold))
                        .foregroundStyle(selected ? Theme.accent : Theme.ink)
                    Text(NuvioText.string(subtitle)).font(NuvioDesktop.font(12)).tracking(0.48).lineSpacing(3)
                        .foregroundStyle(Theme.ink3).multilineTextAlignment(.center)
                }
                .padding(.horizontal, 12).padding(.vertical, 16)
                .frame(maxWidth: .infinity)
                .background(selected ? Theme.accent.opacity(0.08) : Theme.surface,
                            in: RoundedRectangle(cornerRadius: 12, style: .circular))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .animation(NuvioDesktop.standard(150, reduced: reduced), value: selected)
        }
    }

    private func preview(_ style: EpisodeCardStyle) -> some View {
        Group {
            if style == .horizontal {
                Theme.raised.opacity(0.85).frame(width: 128, height: 80)
                    .overlay(alignment: .bottom) { Color.black.opacity(0.36).frame(height: 26) }
                    .overlay(alignment: .topLeading) { bar(42, 7, 0.26).padding(6) }
                    .overlay(alignment: .bottomLeading) { bar(72, 6, 0.18).padding(8) }
            } else {
                HStack(spacing: 0) {
                    Theme.border.opacity(0.65).frame(width: 48)
                    VStack(alignment: .leading, spacing: 5) {
                        bar(59, 8, 0.2)
                        bar(37, 6, 0.16)
                        Capsule().fill(Theme.accent.opacity(0.55)).frame(height: 4)
                    }
                    .padding(6).frame(maxHeight: .infinity, alignment: .top)
                }
                .frame(width: 132, height: 78).background(Theme.raised.opacity(0.78))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .circular))
        .padding(.horizontal, 12).padding(.vertical, 16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .circular))
    }

    private func bar(_ width: CGFloat, _ height: CGFloat, _ alpha: Double) -> some View {
        RoundedRectangle(cornerRadius: 3).fill(Theme.ink.opacity(alpha)).frame(width: width, height: height)
    }
}

/// Neighbour centres are the thresholds, so wrapped translations and tab
/// controls do not cause a dragged item to jump over a short row.
struct NuvioSectionDrag: Equatable {
    let key: MetaSectionKey
    let translation: CGFloat

    func destination(in order: [MetaSectionKey], heights: [MetaSectionKey: CGFloat]) -> MetaSectionKey {
        guard translation.isFinite, let source = order.firstIndex(of: key) else { return key }
        let direction = translation > 0 ? 1 : -1
        var target = source
        var remaining = abs(translation)
        while order.indices.contains(target + direction) {
            let height = max(1, heights[order[target + direction]] ?? 106)
            guard remaining >= height / 2 else { break }
            remaining -= height
            target += direction
        }
        return order[target]
    }

    func offset(for row: MetaSectionKey, in order: [MetaSectionKey],
                heights: [MetaSectionKey: CGFloat], reduced: Bool) -> CGFloat {
        if row == key { return translation }
        guard !reduced, let source = order.firstIndex(of: key), let position = order.firstIndex(of: row),
              let target = order.firstIndex(of: destination(in: order, heights: heights)) else { return 0 }
        let height = heights[key] ?? 106
        if source < position && position <= target { return -height }
        if source > position && position >= target { return height }
        return 0
    }
}

private struct NuvioMetaSectionList: View {
    @ObservedObject private var settings = Settings.shared
    @Environment(\.accessibilityReduceMotion) private var reduced
    @GestureState private var drag: NuvioSectionDrag?
    @State private var heights = [MetaSectionKey: CGFloat]()
    @State private var space = UUID()
    private var meta: MetaScreenSettings { settings.metaScreen }

    private func update(_ change: (inout MetaScreenSettings) -> Void) {
        var next = settings.metaScreen
        change(&next)
        if next != settings.metaScreen { settings.metaScreen = next }
    }

    var body: some View {
        let rows = meta.desktopSections
        let order = rows.map(\.key)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(NuvioText.string("Sections").uppercased()).font(NuvioDesktop.font(12, .bold))
                    .tracking(0.864).foregroundStyle(Theme.ink3).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { update { $0.resetDesktopLayout() } } label: {
                    Text(NuvioText.string("Reset to Default")).font(NuvioDesktop.font(15, .semibold))
                        .foregroundStyle(Theme.accentFill)
                }
                .buttonStyle(.plain).modifier(SettingsRowHighlight(title: "Reset"))
            }
            .padding(.horizontal, 20)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    section(row, order: order)
                }
            }
            .coordinateSpace(name: space)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 24, style: .circular))
        }
        .modifier(SettingsRowHighlight(title: "Sections"))
    }

    private func section(_ row: MetaSectionSetting, order: [MetaSectionKey]) -> some View {
        let key = row.key
        let isMoving = drag?.key == key
        let offset = drag?.offset(for: key, in: order, heights: heights, reduced: reduced) ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    NuvioChoiceCaption(title: key.title, subtitle: key.explanation)
                    HStack(spacing: 8) {
                        Text(NuvioText.string(row.enabled ? "Visible" : "Hidden"))
                        if meta.usesTabs, let number = row.tabGroup {
                            Circle().fill(Theme.ink3.opacity(0.4)).frame(width: 4, height: 4)
                            Text(NuvioText.string("Tab Group \(number)")).foregroundStyle(Theme.accent)
                        }
                    }
                    .font(NuvioDesktop.font(12)).foregroundStyle(Theme.ink2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                NuvioToggle(enabled: Binding(get: { meta.isEnabled(key) }, set: { state in
                    update { $0.setEnabled(state, for: key) }
                }))
                .accessibilityLabel(NuvioText.string(key.title))
                handle(key, in: order)
            }
            if meta.usesTabs && row.enabled {
                groups(for: row)
                    .transition(reduced ? .identity : .opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 18)
        .overlay(alignment: .top) {
            if key != order.first { Rectangle().fill(Theme.line).frame(height: 0.5).padding(.leading, 20) }
        }
        .background(isMoving ? Theme.raised : Theme.surface, in: RoundedRectangle(cornerRadius: 20))
        .shadow(color: isMoving ? .black.opacity(0.38) : .clear, radius: 4)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if height > 0 && heights[key] != height { heights[key] = height }
        }
        .modifier(SettingsRowHighlight(title: key.title))
        .animation(NuvioDesktop.standard(175, reduced: reduced), value: meta.usesTabs && row.enabled)
        .offset(y: offset)
        .animation(isMoving ? nil : NuvioDesktop.standard(145, reduced: reduced), value: offset)
        .zIndex(isMoving ? 2 : 0)
    }

    private func groups(for row: MetaSectionSetting) -> some View {
        NuvioPresetFlow { choices(for: row) }
    }

    private func choices(for row: MetaSectionSetting) -> some View {
        ForEach(0...3, id: \.self) { number in
            let id = number > 0 ? number : nil
            let label = number == 0 ? NuvioText.string("None") : NuvioText.string("Group \(number)")
            NuvioChoiceChip(label: label, selected: row.tabGroup == id) {
                update { $0.assign(row.key, to: id) }
            }
            .disabled(!meta.canGroup(row.key, in: id))
            .accessibilityLabel("\(NuvioText.string(row.key.title)), \(label)")
        }
    }

    private func handle(_ key: MetaSectionKey, in order: [MetaSectionKey]) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 20)).foregroundStyle(Theme.ink2)
            .frame(width: 40, height: 40).contentShape(Rectangle())
            .focusable()
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named(space))
                .updating($drag) { value, state, _ in
                    state = NuvioSectionDrag(key: key, translation: value.translation.height)
                }
                .onEnded { value in
                    let gesture = NuvioSectionDrag(key: key, translation: value.translation.height)
                    let destination = gesture.destination(in: order, heights: heights)
                    move(key, to: destination)
                })
            .onKeyPress(.upArrow) { step(key, in: order, by: -1) }
            .onKeyPress(.downArrow) { step(key, in: order, by: 1) }
            .contextMenu {
                Button(NuvioText.string("Move up")) { _ = step(key, in: order, by: -1) }.disabled(key == order.first)
                Button(NuvioText.string("Move down")) { _ = step(key, in: order, by: 1) }.disabled(key == order.last)
            }
            .accessibilityLabel("\(NuvioText.string("Reorder")) \(NuvioText.string(key.title))")
            .accessibilityAdjustableAction { direction in
                _ = step(key, in: order, by: direction == .increment ? 1 : -1)
            }
    }

    private func step(_ key: MetaSectionKey, in order: [MetaSectionKey], by amount: Int) -> KeyPress.Result {
        guard let index = order.firstIndex(of: key), order.indices.contains(index + amount) else { return .ignored }
        move(key, to: order[index + amount])
        return .handled
    }

    private func move(_ key: MetaSectionKey, to target: MetaSectionKey) {
        guard key != target else { return }
        withAnimation(NuvioDesktop.standard(180, reduced: reduced)) {
            update { _ = $0.moveDesktop(key, to: target) }
        }
    }
}

private extension MetaSectionKey {
    var explanation: String {
        switch self {
        case .actions: "Play and save controls."
        case .overview: "Synopsis, ratings, genres, and core credits."
        case .episodes: "Seasons and episode list for series."
        case .production: "Studios and networks."
        case .cast: "Principal cast list."
        case .comments: "Reviews from Trakt"
        case .trailers: "Trailer rail and playback shortcuts."
        case .details: "Runtime, status, release, language, and related info."
        case .collection: "Related collection or franchise rail."
        case .moreLikeThis: "TMDB recommendation backdrops on detail page"
        }
    }
}
