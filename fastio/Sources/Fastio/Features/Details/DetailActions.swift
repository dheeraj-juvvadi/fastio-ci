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
    @FocusState private var overflowFocused: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { play; secondaryActions }.fixedSize()
            VStack(alignment: .leading, spacing: 10) { play; secondaryActions }
        }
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
        FGlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                PillButton(title: "Trailer", icon: "play.circle", height: 48) { onTrailer?() }
                    .disabled(onTrailer == nil)
                    .help(onTrailer == nil ? "No trailer available" : "Play trailer")
                Droplet(icon: isSaved ? "bookmark.fill" : "bookmark", size: 48,
                        accessibilityTitle: isSaved ? "Remove from library" : "Add to library", action: onSave)
                    .burst(when: isSaved)
                Droplet(
                    icon: "checkmark", size: 48, isOn: isWatched,
                    accessibilityTitle: isWatched ? "Mark unwatched" : "Mark watched",
                    action: onWatched
                )
                .disabled(!watchedEnabled)
                .fMotion(Motion.snap, value: isWatched)
                .burst(when: isWatched)
                Menu { overflowItems } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17))
                        .foregroundStyle(Theme.ink2)
                        .frame(width: 48, height: 48)
                }
                .menuStyle(.button)
                .buttonStyle(FButtonStyle())
                .menuIndicator(.hidden)
                .fixedSize()
                .focused($overflowFocused)
                .environment(\.fButtonFocused, overflowFocused)
                .focusEffectDisabled()
                .help("More actions")
                .accessibilityLabel("More actions")
            }
        }
    }

    @ViewBuilder
    private var overflowItems: some View {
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
        if let onShuffle { Button("Play random episode", action: onShuffle) }
        if let onMarkEarlierSeasons { Button("Mark earlier seasons watched", action: onMarkEarlierSeasons) }
        if let onToggleSeasonWatched { Button(seasonWatchedLabel, action: onToggleSeasonWatched) }
        if let onToggleAllWatched { Button(allWatchedLabel, action: onToggleAllWatched) }
    }
}

struct DetailBestSourceLine: View {
    let source: ScoredStream?
    let additionalCount: Int
    let isLoading: Bool
    let message: String?
    var onRetry: (() -> Void)? = nil

    var body: some View {
        Group {
            if let source {
                HStack(spacing: 8) {
                    Circle().fill(Theme.ok).frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    if let quality = source.stream.quality {
                        FTag(quality == "2160p" ? "4K" : quality, style: .quality)
                    }
                    ForEach(Array(source.stream.technicalBadges.prefix(2)), id: \.self) { tag in FTag(tag) }
                    Text(additionalCount > 0 ? "Best source ready · \(additionalCount) more" : "Best source ready")
                        .font(FFont.body)
                        .foregroundStyle(Theme.ink.opacity(0.74))
                        .lineLimit(1)
                }
            } else if isLoading {
                DetailLoadingShape().frame(width: 280, height: 22)
            } else {
                HStack(spacing: 10) {
                    Text(message ?? "No sources yet.")
                        .font(FFont.body)
                        .foregroundStyle(Theme.ink.opacity(0.74))
                        .lineLimit(2)
                    if let onRetry { PillButton(title: "Retry", height: 32, action: onRetry) }
                }
            }
        }
        .frame(minHeight: 32, alignment: .leading)
    }
}

struct DetailLoadingShape: View {
    var isRound = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.screenIsActive) private var screenIsActive

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: reduceMotion || !screenIsActive)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate * .pi / 0.6
            Group {
                if isRound { Circle().fill(Theme.raised) }
                else { Capsule().fill(Theme.raised) }
            }
            .opacity(reduceMotion ? 1 : 0.85 + 0.15 * cos(phase))
        }
        .accessibilityHidden(true)
    }
}
