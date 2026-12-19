import SwiftUI

/// The title's mark on its page: the same logo treatment as the Home hero.
struct DetailHeroHeader: View {
    let item: MediaItem
    let box: CGSize

    var body: some View {
        TitleLogo(title: item.name, logo: item.logo, box: box)
    }
}

/// Slides in once the hero has scrolled away: where you are, and Play.
struct DetailScrollBar: View {
    let item: MediaItem
    let shown: Bool
    let playLabel: String
    let playSubtitle: String?
    let source: DetailSplitSource
    let hasPlaybackTarget: Bool
    let showsActions: Bool
    let isStarting: Bool
    let sourcesOpen: Bool
    let acceptsReturn: Bool
    let trailing: CGFloat
    let onPlay: () -> Void
    let onSources: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.railWidth) private var railWidth

    var body: some View {
        HStack(spacing: 16) {
            TitleLogo(title: item.name, logo: item.logo, box: CGSize(width: 220, height: 34),
                      titleSize: 18, alignment: .leading)
            Spacer(minLength: 16)
            if showsActions {
                DetailSplitButton(title: playLabel, timestamp: playSubtitle, source: source,
                                  hasTarget: hasPlaybackTarget, isStarting: isStarting,
                                  sourcesOpen: sourcesOpen, acceptsReturn: acceptsReturn,
                                  onPlay: onPlay, onSources: onSources)
                    .equatable()
            }
        }
        .padding(.leading, 76)
        .padding(.trailing, trailing)
        .padding(.top, 12)
        .frame(height: 64, alignment: .center)
        .background(alignment: .top) {
            // An edge effect, not a bar: content dims as it passes beneath.
            LinearGradient(stops: [.init(color: Theme.canvas, location: 0),
                                   .init(color: Theme.canvas.opacity(0.97), location: 0.6),
                                   .init(color: Theme.canvas.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 112)
                .padding(.leading, -railWidth)
                .allowsHitTesting(false)
        }
        .opacity(shown ? 1 : 0)
        .offset(y: shown || reduceMotion ? 0 : -12)
        .allowsHitTesting(shown)
        .accessibilityHidden(!shown)
        .fMotion(Motion.sheet, value: shown)
    }
}
