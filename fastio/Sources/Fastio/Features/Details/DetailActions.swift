import SwiftUI

struct DetailActionRow: View {
    var playLabel: String = "Play"
    var playSubtitle: String? = nil
    let source: DetailSplitSource
    var sourcesOpen = false
    var hasPlaybackTarget = true
    var acceptsReturn = true
    var watchedEnabled: Bool = true
    var isStarting: Bool = false
    var isSaved: Bool = false
    var isWatched: Bool = false
    var onPlay: () -> Void = {}
    var onSources: () -> Void = {}
    var onSave: () -> Void = {}
    var onWatched: () -> Void = {}
    var onShuffle: (() -> Void)? = nil
    var shuffleEnabled = false
    var onTrailer: (() -> Void)? = nil
    var onMarkEarlierSeasons: (() -> Void)? = nil
    var onToggleSeasonWatched: (() -> Void)? = nil
    var onToggleAllWatched: (() -> Void)? = nil
    var seasonWatchedLabel: String = "Mark season watched"
    var allWatchedLabel: String = "Mark all episodes watched"
    var collections: [UserCollection] = []
    var isInCollection: (String) -> Bool = { _ in false }
    var onToggleCollection: (String) -> Void = { _ in }
    var onCreateCollection: () -> Void = {}

    @Environment(\.nuvioDesktopScale) private var desktopScale

    var body: some View {
        if let desktopScale {
            NuvioDetailActions(actions: self, scale: desktopScale)
        } else { legacyButtons }
    }

    private var legacyButtons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { play; secondaryActions }
            VStack(alignment: .leading, spacing: 8) { play; secondaryActions }
        }
        .environment(\.darkGlass, true)
    }

    private var play: some View {
        DetailSplitButton(title: playLabel, timestamp: playSubtitle, source: source,
                          hasTarget: hasPlaybackTarget, isStarting: isStarting,
                          sourcesOpen: sourcesOpen, acceptsReturn: acceptsReturn,
                          onPlay: onPlay, onSources: onSources)
            .equatable()
            .contextMenu { overflowItems }
    }

    private var secondaryActions: some View {
        HStack(spacing: 0) {
            iconButton("play.rectangle", title: "Play trailer") { onTrailer?() }
                .disabled(onTrailer == nil)
                .help(onTrailer == nil ? "No trailer available" : "Play trailer")
            iconButton(isSaved ? "bookmark.fill" : "bookmark", title: isSaved ? "Remove from library" : "Add to library", action: onSave)
            iconButton(isWatched ? "checkmark.circle.fill" : "checkmark",
                       title: isWatched ? "Mark unwatched" : "Mark watched", action: onWatched)
                .disabled(!watchedEnabled)
            Menu { overflowItems } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More actions")
            .accessibilityLabel("More actions")
        }
        .foregroundStyle(DetailPalette.ink)
        .padding(.horizontal, 4)
        .frame(height: 52)
        .background(.black.opacity(0.25), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.10)).allowsHitTesting(false) }
        .fGlass(Capsule())
        .fixedSize()
    }

    private func iconButton(_ icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    @ViewBuilder
    var overflowItems: some View {
        Button(isSaved ? "Remove from library" : "Add to library", action: onSave)
        Button(isWatched ? "Mark unwatched" : "Mark watched", action: onWatched)
            .disabled(!watchedEnabled)
        Menu("Add to collection") {
            ForEach(collections) { collection in
                Button { onToggleCollection(collection.id) } label: {
                    Label(collection.title, systemImage: isInCollection(collection.id) ? "checkmark" : "plus")
                }
            }
            Button("New Collection…", action: onCreateCollection)
        }
        if let onTrailer { Button("Play trailer", action: onTrailer) }
        if let onShuffle {
            Button(NuvioText.string(shuffleEnabled ? "Stop shuffle" : (Theme.isNuvio ? "Shuffle" : "Play random episode")),
                   action: onShuffle)
        }
        if let onMarkEarlierSeasons { Button("Mark earlier seasons watched", action: onMarkEarlierSeasons) }
        if let onToggleSeasonWatched { Button(seasonWatchedLabel, action: onToggleSeasonWatched) }
        if let onToggleAllWatched { Button(allWatchedLabel, action: onToggleAllWatched) }
    }
}

struct DetailPlayButton: View {
    let title: String
    var subtitle: String? = nil
    var height: CGFloat
    var isLoading = false
    var white = true
    var icon = "play.fill"
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: height > 40 ? 11 : 8) {
                if isLoading {
                    FLoader(tint: white ? DetailPalette.canvas : DetailPalette.ink)
                } else {
                    Image(systemName: icon).font(.system(size: height > 40 ? 15 : 12, weight: .semibold))
                }
                Text(isLoading ? "Finding source…" : title)
                    .font(.system(size: height > 40 ? 15 : 13, weight: .semibold))
                if !isLoading, let subtitle {
                    Text(subtitle)
                        .font(.system(size: height > 40 ? 13 : 11, design: .monospaced))
                        .foregroundStyle(white ? .black.opacity(0.65) : DetailPalette.secondary)
                }
            }
            .padding(.horizontal, height > 40 ? 22 : 15)
            .frame(height: height)
            .foregroundStyle(white ? DetailPalette.canvas : DetailPalette.ink)
            .background(white ? Color.white : .white.opacity(0.13), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .fFocusRing(Capsule(), isFocused: focused)
        .disabled(isLoading)
        .fixedSize()
    }
}

/// Stable geometry while metadata arrives. No timer per placeholder.
struct DetailLoadingShape: View {
    var isRound = false

    var body: some View {
        Group {
            if isRound { Circle().fill(DetailPalette.ink.opacity(0.09)) }
            else { Capsule().fill(DetailPalette.ink.opacity(0.09)) }
        }
        .accessibilityHidden(true)
    }
}
