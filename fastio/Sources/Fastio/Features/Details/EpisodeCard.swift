import SwiftUI

struct EpisodeCardMetrics {
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat = 12
    var contentPadding: CGFloat
    var titleSize: CGFloat
    var bodySize: CGFloat
    var metaSize: CGFloat
    var overviewLines: Int

    static func desktop(width: CGFloat, scale: CGFloat, radius: CGFloat) -> Self {
        let dp = width / scale
        let i = dp >= 1300 ? 3 : dp >= 1000 ? 2 : dp >= 760 ? 1 : 0
        return Self(width: [296, 340, 384, 420][i] * scale, height: [184, 212, 236, 256][i] * scale,
                    radius: radius * scale, contentPadding: [10, 12, 14, 16][i] * scale,
                    titleSize: [14, 16, 17, 18][i] * scale, bodySize: [11, 12, 13, 14][i] * scale,
                    metaSize: [10, 11, 12, 12][i] * scale, overviewLines: i < 2 ? 2 : 3)
    }

    static func forWidth(_ width: CGFloat, windowHeight: CGFloat = 900) -> EpisodeCardMetrics {
        let cardWidth: CGFloat = width < 1124 ? 260 : (windowHeight > 1050 ? 360 : 316)
        return EpisodeCardMetrics(width: cardWidth, height: cardWidth * 9 / 16 + 100,
                                  contentPadding: 12, titleSize: 14, bodySize: 12,
                                  metaSize: 12, overviewLines: 2)
    }
}

struct EpisodeStillPlaceholder: View {
    var isLoading = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isLoading && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1 / 24)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                GeometryReader { geometry in
                    Theme.raised.overlay {
                        LinearGradient(colors: [.clear, Theme.ink.opacity(0.07), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: geometry.size.width * 0.5)
                            .offset(x: geometry.size.width * (phase * 2 - 1))
                    }
                    .clipped()
                }
            }
            .accessibilityLabel("Loading episode artwork")
        } else {
            Theme.raised.overlay {
                Image(systemName: "film")
                    .font(.system(size: 22))
                    .foregroundStyle(Theme.ink3)
            }
            .accessibilityLabel(isLoading ? "Loading episode artwork" : "Episode artwork unavailable")
        }
    }
}

extension ControlPreheat {
    static func episodeCard(_ video: Video, showID: String, progress: Double, watched: Bool,
                            autoplay: StreamAutoplayMode, history: [WatchHistoryEntry],
                            scope: PlaybackSourceAttempt.Scope) -> Self? {
        // An ordinary card opens the picker in manual mode. For autoplay,
        // cachedSource still verifies the remembered file and its fresh link.
        // Stop at this show's first episode, even when it's already finished.
        // Addons can reuse video identifiers across different series.
        guard autoplay != .manual, progress.isFinite, progress > 0, !watched,
              let saved = history.prefix(recentRows).first(where: {
                  $0.itemID == showID && $0.isEpisode && ($0.mediaType == "series" || $0.mediaType == "tv")
              }), !saved.isEffectivelyCompleted, saved.positionSeconds > 0,
              saved.season == video.season, saved.episode == video.episode,
              (saved.sourceVideoID ?? saved.id) == video.id else { return nil }
        return .resume(saved.mediaItem, on: "episode-card/" + saved.id, scope: scope)
    }
}

struct EpisodeCard: View {
    let video: Video
    let fallbackImage: String?
    let progress: Double
    let isWatched: Bool
    let metrics: EpisodeCardMetrics
    var blurred: Bool = false
    var isNextUp: Bool = false
    var isFocused: Bool = false
    var durationSeconds: Double? = nil
    let onPlay: () -> Void
    var onPlayManually: (() -> Void)? = nil
    var onToggleWatched: (() -> Void)? = nil
    var previousAction: () -> PreviousEpisodeAction? = { nil }

    var onMarkSeason: (() -> Void)? = nil
    var seasonWatched = false
    var ratings: NuvioEpisodeRatings = .hide
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @Environment(\.detailRestoring) private var restoring
    @ObservedObject private var warmer = PlaybackWarmer.shared
    @State private var hovering = false
    @State private var visible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var imageURL: String? { video.thumbnail ?? fallbackImage }

    private var playPreheat: ControlPreheat? {
        guard !restoring, !isWatched, progress > 0, let item = warmer.activeDetailsItem,
              item.type == .series || item.type == .tv else { return nil }
        return ControlPreheat.episodeCard(video, showID: item.id, progress: progress, watched: isWatched,
            autoplay: Settings.shared.streamSelection.preheatAutoplayMode,
            history: WatchHistory.shared.entries, scope: .current)
    }

    private var accessibleTitle: String {
        let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode)
        let title = video.title ?? "Episode"
        return code.map { "\($0) \(title)" } ?? title
    }

    var body: some View {
        accessibleButton
            .contextMenu { nativeMenu }
    }

    private var button: some View {
        Button(action: onPlay) {
            if let desktopScale { desktopCard(desktopScale) }
            else { card }
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .preheatTarget(playPreheat)
        .onHomeHover { if hovering != $0 { hovering = $0 } }
        .onScrollVisibilityChange(threshold: 0.1) { if visible != $0 { visible = $0 } }
    }

    private var interactiveButton: some View {
        button
        .nuvioSecondary(hovered: hovering, focused: isFocused, radius: metrics.radius) {
            NuvioPosterOptions.episode(video: video, image: imageURL, watched: isWatched, blurred: blurred,
                                       previous: previousAction(), toggle: onToggleWatched, seasonWatched: seasonWatched,
                                       season: onMarkSeason, manual: onPlayManually)
        }
        .onKeyPress(.return) { onPlay(); return .handled }
        .onKeyPress(.space) {
            guard let onToggleWatched else { return .ignored }
            onToggleWatched()
            return .handled
        }
    }

    private var accessibleButton: some View {
        let title: String = "Play " + accessibleTitle
        let status: String = isWatched ? "Watched" : (isNextUp ? "Next episode" : "Unwatched")
        let toggle: String = isWatched ? "Mark unwatched" : "Mark watched"
        return interactiveButton
            .help(Text(title))
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(status))
            .accessibilityAction(named: Text(toggle)) { onToggleWatched?() }
            .accessibilityAction(named: Text("Play"), onPlay)
            .accessibilityAction(named: Text("Choose source"), playManually)
    }

    @ViewBuilder private var nativeMenu: some View {
        let previous = previousAction()
        ForEach(EpisodeMenu.entries(isWatched: isWatched, previousAreWatched: previous?.areWatched)) { entry in
            Button(entry.title) {
                switch entry.action {
                case .toggleWatched: onToggleWatched?()
                case .markPreviousWatched: previous?.perform()
                case .playManually: playManually()
                case .play: onPlay()
                }
            }
        }
    }

    private func playManually() {
        if let onPlayManually = onPlayManually { onPlayManually() } else { onPlay() }
    }

    private func desktopCard(_ dp: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: metrics.radius, style: .circular)
        let partial = !isWatched && progress > 0
        let size = CGSize(width: metrics.width, height: metrics.height)
        return ZStack(alignment: .bottomLeading) {
            desktopArtwork(dp, size: size)
            desktopCopy(dp, partial: partial)
            if partial { desktopProgress(dp) }
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .topTrailing) {
            desktopBadge(dp)
        }
        .clipShape(shape).contentShape(shape)
        .artLift(shape, hovering: hovering, focused: isFocused, surface: .episodes)
        .animation(NuvioDesktop.tween(220, reduced: reduceMotion), value: isWatched)
    }

    @ViewBuilder private func desktopArtwork(_ dp: CGFloat, size: CGSize) -> some View {
        Theme.raised.opacity(0.45)
        CachedImage(url: imageURL.flatMap(URL.init(string:)), targetSize: size) {
            Theme.raised
        } failure: {
            if let background = fallbackImage, background != imageURL {
                CachedImage(url: URL(string: background), targetSize: size) { Theme.raised } failure: { Theme.raised }
            } else { Theme.raised }
        }
        .frame(width: size.width, height: size.height)
        .blur(radius: blurred ? 18 * dp : 0)
        LinearGradient(stops: [
            .init(color: .clear, location: 0), .init(color: .clear, location: 0.42),
            .init(color: .black.opacity(0.20), location: 0.56), .init(color: .black.opacity(0.45), location: 0.70),
            .init(color: .black.opacity(0.68), location: 0.84), .init(color: .black.opacity(0.92), location: 1)
        ], startPoint: .top, endPoint: .bottom)
    }

    @ViewBuilder private func desktopCopy(_ dp: CGFloat, partial: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6 * dp) {
            if let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode) {
                Text(code).font(NuvioDesktop.font(max(9 * dp, metrics.metaSize - 2 * dp), .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, metrics.contentPadding / 2 + 2 * dp)
                    .padding(.vertical, max(3 * dp, metrics.contentPadding / 4))
                    .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: metrics.contentPadding / 2))
            }
            Text(video.title ?? "Episode \(video.episode ?? 1)").font(NuvioDesktop.font(metrics.titleSize, .bold))
                .foregroundStyle(.white).lineLimit(2)
            if let overview = video.overview, !overview.isEmpty {
                Text(overview).font(NuvioDesktop.font(metrics.bodySize)).foregroundStyle(.white.opacity(0.86))
                    .lineLimit(metrics.overviewLines)
            }
            desktopFacts(dp)
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, metrics.contentPadding)
        .padding(.top, metrics.contentPadding)
        .padding(.bottom, partial ? 18 * dp : metrics.contentPadding + 2 * dp)
    }

    @ViewBuilder private func desktopProgress(_ dp: CGFloat) -> some View {
        GeometryReader { proxy in
            Capsule().fill(.white.opacity(0.22))
            Capsule().fill(Theme.accentFill).frame(width: proxy.size.width * CGFloat(min(1, max(0, progress))))
        }
        .frame(height: 4 * dp).padding(.horizontal, metrics.contentPadding).padding(.bottom, 8 * dp)
    }

    @ViewBuilder private func desktopBadge(_ dp: CGFloat) -> some View {
        if isWatched {
            Image(systemName: "checkmark").font(.system(size: 10 * dp, weight: .bold))
                .foregroundStyle(Theme.palette.onSecondary)
                .frame(width: 20 * dp, height: 20 * dp)
                .background(Theme.accentFill, in: Circle()).padding(metrics.contentPadding)
                .transition(.opacity)
        } else if let date = homeReleaseDate(video.released), date > Date() {
            Text(NuvioText.string("Upcoming")).font(NuvioDesktop.font(11 * dp, .semibold))
                .foregroundStyle(.white).padding(.horizontal, 9 * dp).padding(.vertical, 4 * dp)
                .background(.black.opacity(0.56), in: Capsule()).padding(metrics.contentPadding)
        }
    }

    private func desktopFacts(_ dp: CGFloat) -> some View {
        let minutes = durationSeconds.flatMap { Int(exactly: ($0 / 60).rounded()) } ?? video.runtime
        return HStack(spacing: 12 * dp) {
            if let release = DetailFormatting.releaseDate(video.released) { Text(release) }
            if ratings.shows(watched: isWatched), let rating = video.rating, rating > 0, rating.isFinite {
                HStack(spacing: 4 * dp) {
                    Text("IMDb").font(NuvioDesktop.font(metrics.metaSize * 0.8, .bold)).foregroundStyle(.black)
                        .padding(.horizontal, 3 * dp).background(Color(hex: "F5C518"), in: RoundedRectangle(cornerRadius: 2 * dp))
                    Text(String(format: "%.1f", rating)).foregroundStyle(.white)
                }
            }
            if let runtime = DetailFormatting.episodeRuntime(minutes) { Text(runtime) }
        }
        .font(NuvioDesktop.font(metrics.metaSize)).lineLimit(1).foregroundStyle(.white.opacity(0.78))
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 11) {
            ZStack {
                artwork
                if hovering || isFocused {
                    ArtPlayMark(size: 42)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.8).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
            .frame(width: metrics.width, height: metrics.width * 9 / 16)
            .overlay(alignment: .topTrailing) {
                if isWatched {
                    watchedBadge.padding(metrics.contentPadding)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .overlay(alignment: .bottom) {
                if progress > 0 && !isWatched { progressBar }
            }
            .artCard(metrics.radius, hovering: hovering, focused: isFocused, surface: .episodes)
            metaBlock
        }
        .frame(width: metrics.width, height: metrics.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .artContext()
        .fMotion(Motion.lift, value: hovering)
        .fMotion(Motion.lift, value: isFocused)
        .fMotion(Motion.snap, value: isWatched)
    }

    @ViewBuilder
    private var artwork: some View {
        if let raw = imageURL, let url = URL(string: raw) {
            CachedImage(
                url: url,
                contentMode: .fill,
                targetSize: CGSize(width: metrics.width, height: metrics.width * 9 / 16),
                placeholder: { EpisodeStillPlaceholder() },
                failure: { EpisodeStillPlaceholder(isLoading: false) }
            )
            .blur(radius: blurred ? 16 : 0)
            .opacity(isWatched ? 0.55 : 1)
            .fMotion(.easeOut(duration: 0.18), value: isWatched)
        } else {
            EpisodeStillPlaceholder(isLoading: false)
        }
    }

    private var metaBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            // The number leads the name, so the still needs no badge over it.
            Text([video.episode.map { "\($0)." }, video.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Episode \(video.episode ?? 1)"]
                .compactMap { $0 }.joined(separator: " "))
                .jbs(metrics.titleSize, .semibold)
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(metaLabel)
                .font(FFont.caption)
                .foregroundStyle(Theme.ink2)
                .lineLimit(1)
            if let overview = video.overview, !overview.isEmpty {
                Text(overview)
                    .jbs(metrics.bodySize, .regular)
                    .foregroundStyle(Theme.ink2)
                    .lineLimit(metrics.overviewLines)
            }
        }
        .opacity(isWatched ? 0.55 : 1)
        .fMotion(.easeOut(duration: 0.18), value: isWatched)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metaLabel: String {
        EpisodeCardMetadata.label(video: video, duration: durationSeconds,
                                  progress: progress, isWatched: isWatched)
    }

    private var watchedBadge: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(Theme.canvas)
            .frame(width: 24, height: 24)
            .glassEffect(.regular.tint(Theme.ok), in: Circle())
            .accessibilityLabel("Watched")
    }

    private var progressBar: some View {
        ProgressPill(fraction: progress)
        .animation(visible ? Motion.animation(Motion.page, reduceMotion: reduceMotion) : nil, value: progress)
        .padding(.horizontal, metrics.contentPadding)
        .padding(.bottom, 8)
    }
}

enum EpisodeCardMetadata {
    static func label(video: Video, duration: Double?, progress: Double, isWatched: Bool) -> String {
        guard let duration, duration.isFinite, duration > 0 else {
            return DetailFormatting.releaseDate(video.released) ?? "Runtime unavailable"
        }
        let runtime = Int(ceil(duration / 60))
        if progress.isFinite, progress > 0, !isWatched {
            let remaining = max(1, Int(ceil(duration * (1 - min(1, max(0, progress))) / 60)))
            return "\(runtime) min · \(remaining) min left"
        }
        return "\(runtime) min"
    }
}


extension NuvioPosterOptions {
    static func episode(video: Video, image: String?, watched: Bool, blurred: Bool, previous: PreviousEpisodeAction?,
                        toggle: (() -> Void)?, seasonWatched: Bool, season: (() -> Void)?, manual: (() -> Void)?) -> Self {
        var actions = [Action]()
        if let toggle { actions.append(.watched(watched, perform: toggle)) }
        if let previous {
            actions.append(.init(label: previous.areWatched ? "Mark previous as unwatched" : "Mark previous as watched",
                                 symbol: "checkmark.circle", perform: previous.perform))
        }
        if let season {
            actions.append(.init(label: seasonWatched ? "Mark season unwatched" : "Mark season watched",
                                 symbol: "checkmark.circle", perform: season))
        }
        if let manual, Settings.shared.streamSelection.autoplayMode != .manual {
            actions.append(.init(label: "Play manually", symbol: "play.fill", perform: manual))
        }
        return Self(title: video.title ?? video.label,
                    subtitle: DetailFormatting.episodeCode(season: video.season, episode: video.episode),
                    image: image, marker: watched ? .watched : nil, blur: blurred, actions: actions)
    }
}
