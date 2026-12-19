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

    @State private var hovering = false
    @State private var visible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var imageURL: String? { video.thumbnail ?? fallbackImage }

    private var accessibleTitle: String {
        let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode)
        let title = video.title ?? "Episode"
        return code.map { "\($0) \(title)" } ?? title
    }

    var body: some View {
        Button(action: onPlay) {
            card
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .onScrollVisibilityChange(threshold: 0.1) { visible = $0 }
        .onKeyPress(.return) { onPlay(); return .handled }
        .onKeyPress(.space) {
            guard let onToggleWatched else { return .ignored }
            onToggleWatched()
            return .handled
        }
        .help("Play \(accessibleTitle)")
        .accessibilityLabel("Play \(accessibleTitle)")
        .accessibilityValue(isWatched ? "Watched" : (isNextUp ? "Next episode" : "Unwatched"))
        .accessibilityAction(named: isWatched ? "Mark unwatched" : "Mark watched") {
            onToggleWatched?()
        }
        .accessibilityAction(named: "Play") { onPlay() }
        .accessibilityAction(named: "Choose source") { playManually() }
        .contextMenu {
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
    }

    private func playManually() {
        if let onPlayManually = onPlayManually { onPlayManually() } else { onPlay() }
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
