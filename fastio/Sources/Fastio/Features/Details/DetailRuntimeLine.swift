import SwiftUI

struct DetailRuntimeLine: View {
    let entry: WatchHistoryEntry?
    let runtime: Int?
    let isWatched: Bool
    var availableWidth: CGFloat = 0
    let onStartOver: () -> Void
    @Environment(\.detailFocus) private var pageFocus
    @FocusState private var localFocus: DetailFocus?

    private var progress: Double {
        let value = entry?.progress ?? 0
        return isWatched ? 1 : (value.isFinite ? min(1, max(0, value)) : 0)
    }
    private var duration: Double {
        let value = entry.flatMap { $0.durationSeconds > 0 ? $0.durationSeconds : nil } ?? Double(runtime ?? 0) * 60
        return value.isFinite && value / 60 < Double(Int.max) ? value : 0
    }

    var body: some View {
        if duration > 0 || progress > 0 {
            let clamped = min(1, max(0, progress))
            let width = max(0, availableWidth)
            VStack(alignment: .leading, spacing: 5) {
                if width > 0 {
                    bar(width: width, clamped: clamped)
                    labels(width: width, clamped: clamped)
                } else {
                    GeometryReader { geometry in
                        VStack(alignment: .leading, spacing: 5) {
                            bar(width: geometry.size.width, clamped: clamped)
                            labels(width: geometry.size.width, clamped: clamped)
                        }
                    }
                    .frame(height: 41)
                }
            }
        }
    }

    private func bar(width: CGFloat, clamped: Double) -> some View {
        let position = width * clamped
        return ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.20)).frame(height: 4)
            Capsule().fill(DetailPalette.progress).frame(width: position, height: 4)
            if entry != nil {
                Circle().fill(.white).frame(width: 12, height: 12)
                    .offset(x: min(max(0, position - 6), max(0, width - 12)))
            }
        }
        .frame(height: 20)
        .accessibilityHidden(true)
    }

    private func labels(width: CGFloat, clamped: Double) -> some View {
        ZStack(alignment: .leading) {
            HStack {
                if entry != nil || isWatched {
                    Button("Start over", action: onStartOver).buttonStyle(.plain)
                        .focused(pageFocus ?? $localFocus, equals: .startOver)
                }
                Spacer()
                if duration > 0 {
                    if isWatched {
                        Text("Watched")
                    } else if let remaining = DetailFormatting.episodeRuntime(Int(ceil(duration * (1 - progress) / 60))) {
                        Text(entry == nil ? remaining : "\(remaining) left").monospacedDigit()
                    }
                }
            }
            if let entry, entry.positionSeconds > 0, width > 230 {
                Text(DetailTimestamp.label(entry.positionSeconds))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(DetailPalette.ink)
                    .position(x: min(max(98, width * clamped), width - 100), y: 8)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(DetailPalette.secondary)
        .frame(height: 16)
    }
}

struct DetailEpisodeTimeline: View {
    let episodes: [Video]
    let snapshot: DetailEpisodeSnapshot
    let selectedID: String?
    let availableWidth: CGFloat
    let select: (Video) -> Void
    @Environment(\.detailFocus) private var pageFocus
    @Environment(\.detailRestoring) private var restoring
    @FocusState private var localFocus: DetailFocus?

    var body: some View {
        let space = CGFloat(max(0, episodes.count - 1)) * 3
        let segment = max(28, (availableWidth - space) / CGFloat(max(1, episodes.count)))
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 3) {
                    ForEach(episodes) { video in
                        let watched = snapshot.isWatched(video)
                        let progress = watched ? 0 : (snapshot.entry(for: video)?.progress ?? 0)
                        Button { select(video) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                GeometryReader { geometry in
                                    Capsule().fill(.white.opacity(watched ? 0.62 : 0.20))
                                        .overlay(alignment: .leading) {
                                            Capsule().fill(DetailPalette.progress)
                                                .frame(width: geometry.size.width * min(1, max(0, progress)))
                                        }
                                }
                                .frame(height: 4)
                                Text(video.episode.map(String.init) ?? "–")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(selectedID == video.id ? DetailPalette.ink : DetailPalette.muted)
                            }
                            .frame(width: segment, alignment: .leading)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focused(pageFocus ?? $localFocus, equals: .timeline(video.id))
                        .help(video.title ?? video.label)
                        .accessibilityLabel([DetailFormatting.episodeCode(season: video.season, episode: video.episode),
                                             video.title].compactMap { $0 }.joined(separator: " "))
                        .accessibilityHint("Choose a source for this episode")
                        .id(video.id)
                        .accessibilityValue(watched ? "Watched" : (progress > 0 ? "\(Int(progress * 100)) percent watched" : "Unwatched"))
                        .accessibilityAddTraits(selectedID == video.id ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: selectedID, initial: true) { _, id in
                if !restoring, let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .frame(height: 34)
    }
}
