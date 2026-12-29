// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. HomeContinueWatchingSection.kt, AirDateUtils.kt.
import SwiftUI

struct NuvioContinueMetrics: Equatable, Sendable {
    let scale: CGFloat
    let style: ContinueWatchingStyle
    let size: CGSize
    let radius: CGFloat
    let gap: CGFloat
    let strip: CGFloat
    let padding: CGFloat
    let title: CGFloat
    let meta: CGFloat
    let progress: CGFloat
    let captionHeight: CGFloat

    init(page: CGFloat, scale: CGFloat, poster: PosterCustomization, style: ContinueWatchingStyle) {
        self.scale = scale
        self.style = style
        let width = page / scale
        let band = width >= 1440 ? 3 : width >= 1024 ? 2 : width >= 768 ? 1 : 0
        let base = (min(196, max(72, poster.width)) * 1.4).rounded()
        radius = poster.desktopCornerRadius * scale
        gap = [16, 16, 18, 20][band] * scale
        strip = [80, 85, 90, 100][band] * scale
        padding = [12, 12, 14, 16][band] * scale
        title = [16, 17, 18, 20][band] * scale
        meta = [13, 14, 15, 16][band] * scale
        progress = [4, 4, 5, 6][band] * scale
        captionHeight = (band >= 2 ? 40 : 38) * scale
        switch style {
        case .card:
            let width = base * 180 / 110 * 1.2 * scale
            size = .init(width: width, height: width / 1.77)
        case .poster:
            size = .init(width: base * scale, height: base * scale / 0.675)
        case .wide:
            size = .init(width: [280, 320, 350, 400][band] * scale,
                         height: [120, 130, 140, 160][band] * scale)
        }
    }
}

enum NuvioContinueStatus: Equatable {
    case remaining(String), next, airs(String), premiere(String), episode, season

    init(entry: WatchHistoryEntry, release: Date?, now: Date = Date(), calendar: Calendar = .current) {
        let premiere = entry.season == 1 && entry.episode == 1 && entry.progress == 0
        if entry.progress > 0 {
            if entry.durationSeconds > 0 {
                let minutes = max(1, Int(max(0, entry.durationSeconds - entry.positionSeconds) / 60))
                self = .remaining(minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m left" : "\(minutes)m left")
            } else {
                self = .remaining("\(min(99, max(1, entry.percent)))% watched")
            }
        } else if let release, release > now {
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                               to: calendar.startOfDay(for: release)).day ?? 0
            switch days {
            case 0: self = premiere ? .premiere("Premieres Today") : .airs("Airs today")
            case 1: self = premiere ? .premiere("Premieres Tomorrow") : .airs("Airs tomorrow")
            case 2...7: self = premiere ? .premiere("Premieres in \(days) days") : .airs("Airs in \(days) days")
            default:
                let label = release.formatted(.dateTime.day().month(.abbreviated))
                self = premiere ? .premiere("Premieres \(label)") : .airs("Airs \(label)")
            }
        } else if premiere {
            self = .premiere("Premiere")
        } else if let release, release == entry.updatedAt, now.timeIntervalSince(release) < 60 * 86400 {
            self = entry.episode == 1 ? .season : .episode
        } else {
            self = .next
        }
    }

    var text: String {
        switch self {
        case .remaining(let text), .airs(let text), .premiere(let text): text
        case .next: "Next Up"
        case .episode: "New Episode"
        case .season: "New Season"
        }
    }

    var background: Color {
        switch self {
        case .premiere: Color(hex: "7C3AED")
        case .episode: Color(hex: "1D4ED8")
        case .season: Color(hex: "B45309")
        default: Theme.canvas.opacity(0.8)
        }
    }
}

struct NuvioContinueVisual<Artwork: View>: View {
    let metrics: NuvioContinueMetrics
    let entry: WatchHistoryEntry
    let episode: Video?
    let hovering: Bool
    let focused: Bool
    let launching: Bool
    var shuffle = false
    @ViewBuilder let artwork: () -> Artwork

    private var dp: CGFloat { metrics.scale }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: metrics.radius, style: .circular) }
    private var status: NuvioContinueStatus {
        NuvioContinueStatus(entry: entry, release: homeReleaseDate(episode?.released))
    }
    private var code: String? {
        guard let season = entry.season, let number = entry.episode else { return nil }
        return "S\(season) E\(number)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8 * dp) {
            Group {
                switch metrics.style {
                case .card: card
                case .wide: wide
                case .poster: poster
                }
            }
            .frame(width: metrics.size.width, height: metrics.size.height)
            .background(Theme.surface.opacity(0.92))
            .overlay {
                if launching {
                    Color.black.opacity(0.55)
                    StatusLine(label: "Starting", ink: .white.opacity(0.6), shine: .white)
                }
            }
            .clipShape(shape)
            .overlay {
                if metrics.style == .wide { shape.strokeBorder(.white.opacity(0.15), lineWidth: 1.5 * dp) }
            }
            .overlay(alignment: .topLeading) {
                if shuffle {
                    Image(systemName: "shuffle").font(.system(size: 12 * dp, weight: .bold))
                        .foregroundStyle(Theme.palette.onSecondary)
                        .frame(width: 24 * dp, height: 24 * dp)
                        .background(Theme.accentFill, in: Circle()).padding(8 * dp)
                        .accessibilityLabel(NuvioText.string("Episode shuffle enabled"))
                }
            }
            .artLift(shape, hovering: hovering, focused: focused, surface: .resume)
            if metrics.style == .poster { caption }
        }
        .frame(width: metrics.size.width, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func progress(_ height: CGFloat, track: Color) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(Theme.accentFill).frame(width: proxy.size.width * min(1, max(0, entry.progress)))
            }
        }
        .frame(height: height).accessibilityHidden(true)
    }

    private var badge: some View {
        let state = status
        return Text(NuvioText.string(state.text)).homeLabel(.remaining, scale: dp, weight: .semibold)
            .foregroundStyle(.white).padding(.horizontal, 7 * dp).padding(.vertical, 3 * dp)
            .background(state.background, in: RoundedRectangle(cornerRadius: 4 * dp, style: .circular))
    }

    private var card: some View {
        ZStack(alignment: .bottomLeading) {
            artwork()
            LinearGradient(stops: [.init(color: .clear, location: 0.45),
                                   .init(color: Theme.canvas.opacity(0.7), location: 0.78),
                                   .init(color: Theme.canvas.opacity(0.95), location: 1)],
                           startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 2 * dp) {
                if let code { Text(code).homeLabel(.episodeCode, scale: dp, weight: .semibold) }
                Text(entry.title).homeLabel(.title, scale: dp, weight: .semibold)
                if let note = episode?.title, !note.isEmpty {
                    Text(note).homeLabel(.episodeName, scale: dp).foregroundStyle(Theme.ink.opacity(0.72))
                }
            }
            .foregroundStyle(Theme.ink).lineLimit(1).padding(10 * dp)
            if entry.progress > 0 {
                progress(3 * dp, track: .black.opacity(0.30))
                    .padding(.horizontal, 9 * dp).padding(.bottom, 4 * dp)
            }
        }
        .overlay(alignment: .topTrailing) { badge.padding(7 * dp) }
    }

    private var wide: some View {
        HStack(spacing: 0) {
            artwork().frame(width: metrics.strip, height: metrics.size.height).clipped()
            VStack(alignment: .leading, spacing: 6 * dp) {
                HStack(alignment: .top, spacing: 4 * dp) {
                    Text(entry.title).font(NuvioDesktop.font(metrics.title, .bold)).foregroundStyle(Theme.ink)
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    if entry.progress == 0 { badge }
                }
                Text(code ?? (entry.mediaType == "movie" ? "Movie" : "Series"))
                    .font(NuvioDesktop.font(metrics.meta))
                if let episode = episode?.title {
                    Text(episode).font(NuvioDesktop.font(metrics.meta)).lineLimit(1)
                }
                Spacer(minLength: 0)
                if entry.progress > 0 {
                    progress(metrics.progress, track: .white.opacity(0.10))
                    Text("\(min(99, max(1, entry.percent)))% watched")
                        .font(NuvioDesktop.font(metrics.meta - 2 * dp))
                }
            }
            .foregroundStyle(Theme.ink2).padding(metrics.padding)
        }
    }

    private var poster: some View {
        artwork()
            .overlay(alignment: .topTrailing) {
                if entry.progress == 0 { badge.padding(8 * dp) }
            }
            .overlay(alignment: .bottom) {
                if entry.progress > 0 {
                    progress(metrics.progress, track: Theme.accent.opacity(0.16))
                        .padding(6 * dp).background(Theme.surface, in: Capsule()).padding(10 * dp)
                }
            }
    }

    private var caption: some View {
        HStack(alignment: .top, spacing: 6 * dp) {
            Text(entry.title).font(NuvioDesktop.font(max(14 * dp, metrics.meta), .semibold)).lineLimit(2)
                .foregroundStyle(Theme.ink).frame(maxWidth: .infinity, alignment: .leading)
            if let code {
                Text(code).font(NuvioDesktop.font(max(12 * dp, metrics.meta - 2 * dp), .semibold))
                    .foregroundStyle(Theme.ink2).fixedSize()
            }
        }
        .padding(.horizontal, 4 * dp).frame(height: metrics.captionHeight, alignment: .top)
    }
}
