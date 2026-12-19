import SwiftUI

/// The title's mark on its page: the same logo treatment as the Home hero.
struct DetailHeroHeader: View {
    let item: MediaItem
    let box: CGSize

    @Environment(\.displayScale) private var scale
    @VisibleArtworkRevision private var revision
    @ObservedObject private var appearance = AppearanceStore.shared
    @State private var prepared: TitleLogo.PreparedLogo?
    @State private var loaded: DirectArtworkRequest?

    var body: some View {
        let preferred = DetailArtworkChoice.url(appearance.settings.titleDisplay.artwork(item.logo))
        let remembered = loaded?.revision == revision ? loaded?.url : nil
        let url = appearance.settings.titleDisplay == .logo ? (remembered ?? preferred) : nil
        let requested = DirectArtworkRequest(url, revision: revision)
        ZStack(alignment: .bottomLeading) {
            if let requested, loaded == requested, let prepared {
                let size = CGSize(width: prepared.image.width, height: prepared.image.height)
                let fitted = TitleLogo.fit(size, in: box)
                Image(decorative: prepared.image, scale: 1)
                    .renderingMode(prepared.isDark ? .template : .original)
                    .resizable().interpolation(.high)
                    .frame(width: fitted.width, height: fitted.height)
                    .foregroundStyle(DetailPalette.ink)
            } else {
                Text(item.name)
                    .font(.system(size: 46, weight: .bold)).tracking(-1.15)
                    .foregroundStyle(DetailPalette.ink)
                    .lineLimit(2).minimumScaleFactor(0.5)
            }
        }
        .frame(width: box.width, height: box.height, alignment: .bottomLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(.isHeader)
        .task(id: requested) {
            guard !Task.isCancelled else { return }
            guard let requested else { release(); return }
            guard requested.isCurrent, prepared == nil || loaded != requested else { return }
            if loaded != requested { release() }
            let size = CGSize(width: box.width * 1.4, height: box.height)
            guard let box = await ImagePipeline.shared.imageBox(for: requested.url, targetSize: size, scale: scale),
                  requested.isCurrent else { return }
            let logo = await TitleLogo.prepareForDisplay(box)
            guard requested.isCurrent, let logo else { return }
            loaded = requested
            prepared = logo
        }
        .onDisappear(perform: release)
    }

    private func release() {
        if prepared != nil { prepared = nil }
    }
}

/// Keep the title and actions available after the hero scrolls away.
struct DetailScrollBar: View {
    let item: MediaItem
    let playLabel: String
    let playSubtitle: String?
    let source: DetailSplitSource
    let hasPlaybackTarget: Bool
    let showsActions: Bool
    let isStarting: Bool
    let sourcesOpen: Bool
    let acceptsReturn: Bool
    let leading: CGFloat
    let trailing: CGFloat
    let copyWidth: CGFloat
    let onPlay: () -> Void
    let onSources: () -> Void
    @Environment(\.railWidth) private var railWidth

    var body: some View {
        HStack(spacing: copyWidth < 440 ? 0 : 12) {
            if !showsActions || copyWidth >= 440 {
                Text(item.name).font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DetailPalette.ink).lineLimit(1)
                    .layoutPriority(1)
                if copyWidth >= 560, let year = item.year {
                    Text(String(year)).font(.system(size: 13)).foregroundStyle(DetailPalette.secondary)
                }
            }
            Spacer(minLength: 0)
            if showsActions {
                DetailSplitButton(title: playLabel, timestamp: playSubtitle, source: source,
                                  hasTarget: hasPlaybackTarget, isStarting: isStarting,
                                  sourcesOpen: sourcesOpen, acceptsReturn: acceptsReturn,
                                  onPlay: onPlay, onSources: onSources)
                    .equatable()
            }
        }
        .padding(.leading, leading + 52)
        .padding(.trailing, trailing)
        .padding(.top, 12)
        .frame(height: 64, alignment: .center)
        .background(alignment: .top) {
            // An edge effect, not a bar: content dims as it passes beneath.
            LinearGradient(stops: [.init(color: DetailPalette.canvas, location: 0),
                                   .init(color: DetailPalette.canvas.opacity(0.97), location: 0.6),
                                   .init(color: DetailPalette.canvas.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 112)
                .padding(.leading, -railWidth)
                .allowsHitTesting(false)
        }
    }
}

struct DetailHeroFacts: View {
    let item: MediaItem
    let details: MetaExtra
    let seasonCount: Int
    let episodeCount: Int
    let showRating: Bool
    let director: String?

    private var facts: [String] {
        let series = item.type == .series || item.type == .tv
        let runtime = DetailFormatting.runtimeLabel(item.runtime)
        let episodeFacts = episodeCount > 0 ? "\(seasonCount) \(seasonCount == 1 ? "season" : "seasons"), \(episodeCount) \(episodeCount == 1 ? "episode" : "episodes")" : runtime
        return [DetailFormatting.releaseLine(item), series ? episodeFacts : runtime,
                details.certification,
                item.genres?.prefix(2).map { $0 == "Science Fiction" ? "Sci-Fi" : $0 }.joined(separator: ", "),
                series ? details.networks.first?.name : director].compactMap { $0 }.filter { !$0.isEmpty }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                rating
                ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in Text(fact) }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    rating
                    Text(facts.prefix(3).joined(separator: " · ")).lineLimit(1)
                }
                if facts.count > 3 {
                    Text(facts.dropFirst(3).joined(separator: " · ")).lineLimit(1)
                }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(DetailPalette.ink.opacity(0.85))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var rating: some View {
        if showRating, let value = item.rating, value > 0 {
            Label(String(format: "%.1f", value), systemImage: "star.fill")
                .fontWeight(.semibold)
                .foregroundStyle(DetailPalette.ink)
        }
    }
}
