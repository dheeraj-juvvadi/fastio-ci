import SwiftUI

/// Card art, best first. Landscape art (a still, the saved backdrop, the
/// backdrop of already-loaded metadata, or the backdrop stored beside a Metahub
/// poster) fills the 16:9 card. A tall poster is only used when all of those are
/// missing or fail to load, and then as a composed edge-to-edge treatment.
enum ContinueWatchingArtwork {
    struct Source: Equatable {
        let url: String
        /// `false` is a tall poster, drawn as the composed treatment.
        let isLandscape: Bool
    }

    static func sources(for entry: WatchHistoryEntry, metadata: MediaItem? = nil,
                        thumbnail: String? = nil) -> [Source] {
        func present(_ value: String?) -> String? { (value ?? "").isEmpty ? nil : value }
        var urls: [String] = []
        if entry.isEpisode {
            if let still = present(entry.still) ?? present(thumbnail) { urls.append(still) }
        }
        for candidate in [present(entry.background), present(metadata?.background),
                          metahubBackdrop(poster: entry.poster)] {
            if let candidate, !urls.contains(candidate) { urls.append(candidate) }
        }
        var out = urls.map { Source(url: $0, isLandscape: true) }
        if let poster = present(entry.poster) ?? present(metadata?.poster) {
            out.append(Source(url: poster, isLandscape: false))
        }
        return out
    }

    /// Cinemeta serves a title's poster and backdrop from the same place, so a
    /// row that only kept its poster still identifies its backdrop.
    static func metahubBackdrop(poster: String?) -> String? {
        guard let poster, let url = URL(string: poster), url.host == "images.metahub.space" else { return nil }
        let parts = url.pathComponents
        guard parts.count == 5, parts[1] == "poster", parts[4] == "img" else { return nil }
        return "https://images.metahub.space/background/medium/\(parts[3])/img"
    }
}

struct HomeContinueWatchingSection: View {
    let entries: [WatchHistoryEntry]
    var sectionPadding: CGFloat = 48
    var itemSpacing: CGFloat = 20
    var onSeeAll: (() -> Void)? = nil
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var title = "Keep watching."
    var onPlay: ((WatchHistoryEntry, Bool) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding? = nil
    var rowID: String? = nil
    var expanded = false
    @ObservedObject private var settings = Settings.shared
    @FocusState private var gridFocus: String?

    private var identity: String { rowID ?? title }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RowHeader(title: title, note: "\(entries.count) in progress", action: onSeeAll)
                .padding(.horizontal, sectionPadding)

            if entries.isEmpty {
                Text("Your next watch starts here.")
                    .font(FFont.body)
                    .foregroundStyle(Theme.ink3)
                    .padding(.horizontal, sectionPadding)
            }

            if expanded {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 328, maximum: 328), spacing: 20)],
                          alignment: .leading, spacing: 24) {
                    ForEach(entries) { entry in
                        ContinueWatchingCard(entry: entry, preferences: settings.home,
                                             onOpen: onOpenDetails, onPlay: onPlay,
                                             rowFocus: $gridFocus, focusID: entry.id)
                    }
                }
                .padding(.horizontal, sectionPadding)
            } else {
                HomeHorizontalRow(id: identity, itemIDs: entries.map { "\(identity)/\($0.id)" },
                              sectionPadding: sectionPadding, spacing: itemSpacing, rowFocus: rowFocus) { focus in
                    ForEach(entries) { entry in
                        ContinueWatchingCard(entry: entry, preferences: settings.home,
                                             onOpen: onOpenDetails, onPlay: onPlay,
                                             rowFocus: focus, focusID: "\(identity)/\(entry.id)")
                            .id("\(identity)/\(entry.id)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.artContext, false)
    }
}

private struct ContinueWatchingCard: View {
    let entry: WatchHistoryEntry
    var preferences: HomePreferences
    var onOpen: ((MediaItem) -> Void)? = nil
    var onPlay: ((WatchHistoryEntry, Bool) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding
    let focusID: String
    @ObservedObject private var resumePlayback = ResumePlaybackCoordinator.shared
    @ObservedObject private var player = PlayerBridge.shared

    private let cardWidth: CGFloat = 328
    private let cardHeight: CGFloat = 185
    @State private var failedArt: Set<String> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var askingResume = false

    private var focused: Bool { rowFocus.wrappedValue == focusID }

    private var progress: Double { min(max(entry.progress, 0), 1) }
    private var isNextUp: Bool { progress <= 0 }
    private var launching: Bool {
        resumePlayback.startingKey == entry.id
            || (player.nowPlaying?.key == entry.id && (player.state == .launching || player.state == .buffering))
    }

    private var minutesLeft: Int? {
        guard entry.durationSeconds > 0 else { return nil }
        return Int((max(entry.durationSeconds - entry.positionSeconds, 0) / 60).rounded())
    }

    private var subtitle: String {
        guard let season = entry.season, let episode = entry.episode else { return timeTag }
        return "S\(season) E\(episode) · \(timeTag)"
    }

    /// The show or film leads; an episode's own name belongs to its page.
    private var headline: String { entry.title }
    private var displayTitle: String { homeEpisode(entry, preferences: preferences)?.title ?? entry.title }
    private var artworkSource: ContinueWatchingArtwork.Source? {
        ContinueWatchingArtwork.sources(
            for: entry, metadata: preferences.seriesMetadata[entry.itemID],
            thumbnail: preferences.useEpisodeThumbnails ? homeEpisode(entry, preferences: preferences)?.thumbnail : nil
        ).first { !failedArt.contains($0.url) }
    }
    private var mediaItem: MediaItem {
        if let metadata = preferences.seriesMetadata[entry.itemID] { return metadata }
        var item = entry.mediaItem
        item.background = entry.background
        return item
    }
    private var timeTag: String {
        if isNextUp { return entry.isEpisode ? "New episode" : "Not started" }
        if let minutesLeft {
            if minutesLeft >= 60 { return "\(minutesLeft / 60)h \(minutesLeft % 60)m left" }
            return "\(minutesLeft) min left"
        }
        return "\(entry.percent)% watched"
    }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 12) {
                ZStack {
                    artwork
                        .customPoster(for: mediaItem, on: .continueWatching, shape: .landscape, size: CGSize(width: cardWidth, height: cardHeight))
                        .blur(radius: isNextUp && preferences.blurNextUp && !hovering && !focused ? 12 : 0)
                    if launching {
                        Color.black.opacity(0.55)
                        StatusLine(label: "Starting", ink: .white.opacity(0.6), shine: .white)
                    } else if hovering || focused {
                        ArtPlayMark()
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.8).combined(with: .opacity))
                    }
                }
                .frame(width: cardWidth, height: cardHeight)
                .overlay(alignment: .bottom) {
                    if progress > 0 { progressTrack }
                }
                .artCard(14, hovering: hovering, focused: focused, surface: .resume)

                VStack(alignment: .leading, spacing: 3) {
                    Text(headline)
                        .jbs(15, .semibold)
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .jbs(13)
                        .monospacedDigit()
                        .foregroundStyle(isNextUp ? Theme.ink : Theme.ink2)
                        .lineLimit(1)
                }
            }
            .frame(width: cardWidth, alignment: .leading)
            .contentShape(Rectangle())
            .fMotion(Motion.lift, value: hovering || focused)
        }
        .buttonStyle(.plain)
        .environment(\.artContext, true)
        .focusEffectDisabled()
        .focused(rowFocus, equals: focusID)
        .onHover { hovering = $0 }
        .onKeyPress(.return) { onOpen?(mediaItem); return .handled }
        .onKeyPress(.space) { open(); return .handled }
        .help(displayTitle == entry.title ? entry.title : "\(entry.title): \(displayTitle)")
        .accessibilityLabel(displayTitle == entry.title ? "\(entry.title), \(subtitle)"
                            : "\(entry.title), \(displayTitle), \(subtitle)")
        .accessibilityValue(isNextUp ? "" : "\(entry.percent) percent watched")
        .contextMenu {
            Button("Details") { onOpen?(mediaItem) }
            Button("Play") { onPlay?(entry, false) }.disabled(unaired)
            if !isNextUp { Button("Start from beginning") { onPlay?(entry, true) } }
            Button("Mark watched") { markWatched() }
            Button(LibraryStore.shared.isSaved(id: mediaItem.id, type: mediaItem.type.rawValue)
                   ? "Remove from library" : "Add to library") { _ = LibraryStore.shared.toggle(mediaItem) }
            Button("Remove from Continue Watching") { Settings.shared.home.dismissedEntries[entry.id] = Date() }
        }
        .confirmationDialog("Resume \(entry.title)?", isPresented: $askingResume) {
            Button("Resume") { onPlay?(entry, false) }
            Button("Start over") { onPlay?(entry, true) }
            Button("Go to details") { onOpen?(mediaItem) }
        }
        .onDisappear { if hovering { hovering = false } }
        .modifier(HomeCardLifetime(axis: .horizontal, focused: focused || askingResume))
        .environment(\.customPosterSurface, .continueWatching)
    }

    private var unaired: Bool {
        homeReleaseDate(homeEpisode(entry, preferences: preferences)?.released).map { $0 > Date() } ?? false
    }

    private func open() {
        if !isNextUp && preferences.resumePrompt && onPlay != nil { askingResume = true }
        else if let onPlay { onPlay(entry, false) }
        else { onOpen?(mediaItem) }
    }

    private func markWatched() {
        if let season = entry.season, let episode = entry.episode {
            WatchHistory.shared.setEpisodeWatched(true, item: mediaItem, season: season,
                                                   episode: episode, title: displayTitle)
        } else {
            WatchHistory.shared.setWatched(true, itemID: mediaItem.id, mediaType: mediaItem.type,
                                          title: mediaItem.name, poster: mediaItem.poster)
        }
    }

    @ViewBuilder
    private var artwork: some View {
        if let source = artworkSource, let url = URL(string: source.url) {
            Group {
                if source.isLandscape {
                    CachedImage(
                        url: url, contentMode: .fill,
                        targetSize: CGSize(width: cardWidth, height: cardHeight),
                        placeholder: { HomeShimmer(corner: 14) },
                        // Move to the next candidate; never leave a hole.
                        failure: { Theme.raised.onAppear { failedArt.insert(source.url) } }
                    )
                } else {
                    PosterSpread(url: url, width: cardWidth, height: cardHeight,
                                 onFailure: { failedArt.insert(source.url) })
                }
            }
            .id(source.url)
        } else {
            missingArtwork
        }
    }

    private var missingArtwork: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [Theme.raised2, Theme.surface], startPoint: .topLeading, endPoint: .bottomTrailing)
            Text(entry.title)
                .jbs(22, .bold)
                .tracking(-0.4)
                .foregroundStyle(Theme.ink)
                .lineLimit(3)
                .padding(18)
        }
    }

    /// Sits on the art's bottom edge, over its own shade.
    private var progressTrack: some View {
        ProgressPill(fraction: progress)
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            .padding(.top, 34)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
            .accessibilityHidden(true)
    }
}
