import Foundation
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
    var onChooseSource: ((WatchHistoryEntry) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding? = nil
    var rowID: String? = nil
    var expanded = false
    var pageWidth: CGFloat = 1280
    var premieres: [String: Video] = [:]
    var firstShelf = true
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @Environment(\.catalogCardStyle) private var style
    private var desktopMetrics: NuvioContinueMetrics? {
        desktopScale.map { NuvioContinueMetrics(page: pageWidth, scale: $0, poster: style,
                                                style: settings.home.continueWatchingStyle) }
    }
    private var desktopTitle: String {
        switch title {
        case "Keep watching.": NuvioText.string("Continue Watching")
        case "Upcoming.": NuvioText.string("Upcoming")
        default: title
        }
    }
    @ObservedObject private var settings = Settings.shared
    @FocusState private var gridFocus: String?

    private var identity: String { rowID ?? title }

    var body: some View {
        let metrics = desktopMetrics
        let width = metrics?.size.width ?? 328
        let spacing = metrics?.gap ?? itemSpacing
        // One short lookup for the shelf, not one for each card.
        let scope = PlaybackSourceAttempt.Scope.current
        let resumable = Set(ControlPreheat.resumable(in: WatchHistory.shared.entries).map(\.id))
            .subtracting(ControlPreheat.prefetched(WatchHistory.shared.continueWatching))
        VStack(alignment: .leading, spacing: desktopScale.map { $0 * 10 } ?? 12) {
            if let desktopScale {
                // Desktop keeps the heading's trailing slot empty. The
                // title still opens Fastio's expanded keyboard-accessible grid.
                NuvioShelfHeader(title: desktopTitle, scale: desktopScale, onSeeAll: nil,
                                 onTitleClick: onSeeAll, compact: false)
                    .padding(.horizontal, sectionPadding)
            } else {
                RowHeader(title: title, note: "\(entries.count) in progress", action: onSeeAll)
                    .padding(.horizontal, sectionPadding)
            }

            if entries.isEmpty {
                Text("Your next watch starts here.")
                    .font(FFont.body)
                    .foregroundStyle(Theme.ink3)
                    .padding(.horizontal, sectionPadding)
            }

            if expanded {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: width, maximum: width), spacing: spacing)],
                          alignment: .leading, spacing: 24) {
                    ForEach(entries) { entry in
                        ContinueWatchingCard(entry: entry, preferences: settings.home, metrics: metrics,
                                             premiere: premieres[entry.itemID], onOpen: onOpenDetails, onPlay: onPlay,
                                             onChooseSource: onChooseSource, rowFocus: $gridFocus, focusID: entry.id,
                                             resumeScope: resumable.contains(entry.id) ? scope : nil)
                    }
                }
                .padding(.horizontal, sectionPadding)
            } else {
                HomeHorizontalRow(id: identity, itemIDs: entries.map { "\(identity)/\($0.id)" },
                              sectionPadding: sectionPadding, spacing: spacing, rowFocus: rowFocus,
                              trailingPadding: metrics == nil ? nil : sectionPadding,
                              desktopOverdraw: desktopScale.map { 12 * $0 }) { focus in
                    ForEach(entries) { entry in
                        ContinueWatchingCard(entry: entry, preferences: settings.home, metrics: metrics,
                                             premiere: premieres[entry.itemID], onOpen: onOpenDetails, onPlay: onPlay,
                                             onChooseSource: onChooseSource, rowFocus: focus, focusID: "\(identity)/\(entry.id)",
                                             resumeScope: resumable.contains(entry.id) ? scope : nil)
                            .id("\(identity)/\(entry.id)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.artContext, false)
        .modifier(HomeShelfDemand(id: identity, first: firstShelf))
    }
}

private struct ContinueWatchingCard: View {
    let entry: WatchHistoryEntry
    var preferences: HomePreferences
    let metrics: NuvioContinueMetrics?
    let premiere: Video?
    var onOpen: ((MediaItem) -> Void)? = nil
    var onPlay: ((WatchHistoryEntry, Bool) -> Void)? = nil
    var onChooseSource: ((WatchHistoryEntry) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding
    let focusID: String
    /// Set when a warm would prepare the source this card resumes.
    let resumeScope: PlaybackSourceAttempt.Scope?
    @ObservedObject private var resumePlayback = ResumePlaybackCoordinator.shared
    @ObservedObject private var player = PlayerBridge.shared

    private var cardWidth: CGFloat {
        guard let metrics else { return 328 }
        return metrics.style == .wide ? metrics.strip : metrics.size.width
    }
    private var cardHeight: CGFloat { metrics?.size.height ?? 185 }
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
    private var displayTitle: String { (premiere ?? homeEpisode(entry, preferences: preferences))?.title ?? entry.title }
    private var artworkSource: ContinueWatchingArtwork.Source? {
        if let metrics, metrics.style != .card {
            let still = preferences.useEpisodeThumbnails ? ((premiere ?? homeEpisode(entry, preferences: preferences))?.thumbnail ?? entry.still) : nil
            let candidates = metrics.style == .poster ? [entry.poster, entry.background] : [still, entry.poster, entry.background]
            if let url = candidates.compactMap({ $0 }).first(where: { !$0.isEmpty && !failedArt.contains($0) }) {
                return .init(url: url, isLandscape: true)
            }
        }
        var choice = entry
        let preferStill = preferences.useEpisodeThumbnails && metrics?.style != .poster && !(metrics != nil && unaired && isNextUp)
        if !preferStill { choice.still = nil }
        return ContinueWatchingArtwork.sources(
            for: choice, metadata: preferences.seriesMetadata[entry.itemID],
            thumbnail: preferStill ? (premiere ?? homeEpisode(entry, preferences: preferences))?.thumbnail : nil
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
            if let metrics {
                NuvioContinueVisual(metrics: metrics, entry: entry, episode: (premiere ?? homeEpisode(entry, preferences: preferences)),
                                    hovering: hovering, focused: focused, launching: launching,
                                    shuffle: Settings.shared.metaScreen.shuffle(for: entry.itemID, type: mediaItem.type).enabled) {
                    artwork
                        .frame(width: cardWidth, height: cardHeight)
                        .customPoster(for: mediaItem, on: .continueWatching,
                                      shape: metrics.style == .card ? .landscape : .poster,
                                      size: CGSize(width: cardWidth, height: cardHeight))
                        .blur(radius: blurEpisode ? 18 * metrics.scale : 0)
                        .clipped()
                }
            } else {
                legacyContent
            }
        }
        .buttonStyle(.plain)
        .preheatTarget(cardPreheat)
        .environment(\.artContext, true)
        .focusEffectDisabled()
        .focused(rowFocus, equals: focusID)
        .onHomeHover { if hovering != $0 { hovering = $0 } }
        .onKeyPress(.return) {
            if metrics != nil { open() } else { onOpen?(mediaItem) }
            return .handled
        }
        .onKeyPress(.space) { open(); return .handled }
        .help(displayTitle == entry.title ? entry.title : "\(entry.title): \(displayTitle)")
        .accessibilityLabel(displayTitle == entry.title ? "\(entry.title), \(subtitle)"
                            : "\(entry.title), \(displayTitle), \(subtitle)")
        .accessibilityValue(isNextUp ? "" : "\(entry.percent) percent watched")
        .nuvioSecondary(hovered: hovering, focused: focused, size: metrics?.size, radius: metrics?.radius ?? 14) {
            var actions = [NuvioPosterOptions.Action]()
            if let onOpen {
                actions.append(.init(label: "Go to details", symbol: "info.circle") { onOpen(mediaItem) })
            }
            if let onChooseSource, !unaired, Settings.shared.streamSelection.autoplayMode != .manual {
                actions.append(.init(label: "Play manually", symbol: "play.fill") { onChooseSource(entry) })
            }
            if !isNextUp, !unaired, let onPlay {
                actions.append(.init(label: "Start from beginning", symbol: "arrow.counterclockwise") { onPlay(entry, true) })
            }
            if !unaired {
                actions.append(.init(label: "Mark as watched", symbol: "checkmark.circle", perform: markWatched))
            }
            actions.append(.init(label: "Remove", symbol: "trash", destructive: true) {
                Settings.shared.home.dismissedEntries[entry.id] = Date()
            })
            return NuvioPosterOptions(title: entry.title, subtitle: subtitle, image: artworkSource?.url ?? entry.poster,
                                       blur: blurEpisode, actions: actions)
        }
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

    private var legacyContent: some View {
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

    private var blurEpisode: Bool {
        guard entry.isEpisode, preferences.blurNextUp, preferences.useEpisodeThumbnails,
              !entry.isEffectivelyCompleted, let source = artworkSource else { return false }
        return entry.still == source.url || (premiere ?? homeEpisode(entry, preferences: preferences))?.thumbnail == source.url
    }

    private var unaired: Bool {
        homeReleaseDate((premiere ?? homeEpisode(entry, preferences: preferences))?.released).map { $0 > Date() } ?? false
    }

    private enum Opening { case details, prompt, play }

    /// What a click on the card does. The preheat reads this too, so a card
    /// that opens Details can never warm playback.
    private var opening: Opening {
        if metrics != nil, onOpen != nil,
           preferences.continueWatchingAction.opensDetails(unaired: unaired) { return .details }
        if onPlay == nil { return .details }
        return !isNextUp && preferences.resumePrompt ? .prompt : .play
    }

    private func open() {
        switch opening {
        case .details: onOpen?(mediaItem)
        case .prompt: askingResume = true
        case .play: onPlay?(entry, false)
        }
    }

    /// Only a click that resumes at once may warm playback. Any other click
    /// opens the title's page, or can end there, so that is read instead.
    private var cardPreheat: ControlPreheat? {
        if launching { return nil }
        if let resumeScope, opening == .play {
            return .resume(mediaItem, on: focusID, scope: resumeScope)
        }
        return .details(mediaItem, on: focusID)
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
