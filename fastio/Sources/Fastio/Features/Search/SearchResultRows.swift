import SwiftUI

struct SearchSectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased())
            .jbs(11, .semibold).tracking(1.1)
            .foregroundStyle(Theme.ink2)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Row and inspector derive their play action and status from the same value.
struct SearchTitleState {
    let item: MediaItem
    let facts: SearchTitleFacts
    let progress: PlayProgress
    let watched: Bool
    let saved: Bool

    var status: SearchListModel.RowStatus {
        SearchListModel.status(for: item, progress: progress, watched: watched)
    }

    var meta: String {
        SearchListModel.meta(for: item, language: facts.languageCode, seasons: facts.seasonCount)
    }

    var action: String {
        if progress.hasStarted { return joined(["Resume", status.text]) ?? "Resume" }
        if let season = progress.nextSeason, let episode = progress.nextEpisode { return "Play S\(season) E\(episode)" }
        return "Play"
    }

    var watchedAction: String { watched ? "Mark unwatched" : "Mark watched" }
    var savedAction: String { saved ? "Remove from library" : "Add to library" }
}

struct SearchResultRow: View {
    let state: SearchTitleState
    let selected: Bool
    let focused: Bool
    let select: () -> Void
    let open: () -> Void
    let play: () -> Void
    @Environment(\.artworkPhase) private var artwork
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: select) {
            HStack(spacing: 14) {
                poster
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.item.name).jbs(15, .semibold).lineLimit(1)
                        .foregroundStyle(Theme.ink)
                    Text(state.meta).jbs(12, .regular).foregroundStyle(Theme.ink2)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let text = state.status.text {
                    VStack(alignment: .trailing, spacing: 5) {
                        Text(text).jbs(12, .regular).monospacedDigit()
                            .foregroundStyle(state.status.watched ? Theme.ok : Theme.ink2)
                            .lineLimit(1).minimumScaleFactor(0.85)
                        if let fraction = state.status.fraction {
                            SearchProgressLine(fraction: fraction)
                        }
                    }
                    .frame(maxWidth: 120, alignment: .trailing)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 64)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .background(selected ? Theme.raised : hovered ? Theme.fill : Color.clear, in: shape)
        .overlay(shape.strokeBorder(selected ? (focused ? Theme.ink2 : Theme.fill2) : .clear))
        .onHover { hovered = $0 }
        .simultaneousGesture(TapGesture(count: 2).onEnded { open() })
        .contextMenu {
            Button(state.action, systemImage: "play.fill", action: play)
            Button(state.savedAction, systemImage: state.saved ? "minus" : "plus", action: save)
            Button(state.watchedAction, systemImage: "checkmark", action: toggleWatched)
            Button("Details", systemImage: "info.circle", action: open)
        }
        .accessibilityLabel(joined([state.item.name, state.meta, state.status.text]) ?? state.item.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: Text(state.action), play)
        .accessibilityAction(named: Text("Details"), open)
        .accessibilityAction(named: Text(state.savedAction), save)
        .accessibilityAction(named: Text(state.watchedAction), toggleWatched)
        .help(state.item.name)
    }

    private func save() { LibraryStore.shared.toggle(state.item) }
    private func toggleWatched() { WatchedStore.shared.toggle(state.item) }

    @ViewBuilder private func posterArt(size: CGSize) -> some View {
        let fallback = (state.item.poster ?? state.item.background).flatMap(URL.init(string:))
        let preferences = Settings.shared.posters
        if preferences.artSource == .pictorium {
            PictoriumPosterArt(item: state.item, fallbackURL: fallback, targetSize: size,
                               instance: preferences.pictoriumInstance,
                               language: EnrichmentStore.shared.settings.tmdbLanguage)
        } else {
            CachedImage(url: fallback, targetSize: size, placeholder: { Theme.raised2 }, failure: {
                Text(String(state.item.name.prefix(1))).jbs(15, .bold).foregroundStyle(Theme.ink2)
            })
        }
    }

    private var poster: some View {
        let size = CGSize(width: 36, height: 54)
        return Theme.raised2
            .frame(width: size.width, height: size.height)
            .overlay {
                if artwork != .released {
                    posterArt(size: size).customPoster(for: state.item, on: .search, size: size)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .accessibilityHidden(true)
    }
}

struct SearchProgressLine: View {
    let fraction: Double
    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(Theme.fill2)
                .overlay(alignment: .leading) {
                    Capsule().fill(Theme.lamp)
                        .frame(width: geometry.size.width * min(1, max(0, fraction)))
                }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

struct SearchPersonRow: View {
    let person: SearchPerson
    let selected: Bool
    let creditTitle: String?
    let select: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 9) {
                SearchPortrait(person: person, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.name).jbs(13, .regular).foregroundStyle(Theme.ink)
                    if let role = joined([person.role, creditTitle]) {
                        Text(role).jbs(12, .regular).foregroundStyle(Theme.ink2)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: creditTitle == nil ? 164 : .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .background(selected ? Theme.raised : hovered ? Theme.fill : Color.clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Theme.ink2 : .clear))
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SearchPortrait: View {
    let person: SearchPerson
    let size: CGFloat
    @Environment(\.artworkPhase) private var artwork

    var body: some View {
        Circle().fill(Theme.raised2)
            .frame(width: size, height: size)
            .overlay {
                if artwork != .released {
                    CachedImage(url: person.photo, targetSize: CGSize(width: size, height: size),
                                diskOnly: true, placeholder: { initials }, failure: { initials })
                }
            }
            .clipShape(Circle())
            .accessibilityHidden(true)
    }

    private var initials: some View {
        Text(person.initials).jbs(size * 0.34, .regular).foregroundStyle(Theme.ink2)
    }
}
