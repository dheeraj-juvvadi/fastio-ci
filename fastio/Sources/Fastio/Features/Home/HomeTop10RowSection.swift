import AppKit
import SwiftUI

struct HomeTop10RowSection: View {
    let title: String
    let items: [MediaItem]
    var sectionPadding: CGFloat = 48
    var onSeeAll: (() -> Void)? = nil
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onPlay: ((MediaItem) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding? = nil
    var rowID: String? = nil

    private var identity: String { rowID ?? title }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            HomeHorizontalRow(id: identity,
                              itemIDs: items.prefix(10).map { "\(identity)/\($0.homeShelfID)" },
                              sectionPadding: sectionPadding, spacing: 22, rowFocus: rowFocus,
                              releasesPosters: true) { focus in
                    ForEach(items.prefix(10).enumerated(), id: \.element.homeShelfID) { offset, item in
                        Top10Item(rank: offset + 1, item: item, onOpenDetails: onOpenDetails,
                                  onPlay: onPlay, rowFocus: focus, focusID: "\(identity)/\(item.homeShelfID)")
                            .id("\(identity)/\(item.homeShelfID)")
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.artContext, false)
    }

    private var header: some View {
        RowHeader(title: title, action: onSeeAll)
            .padding(.horizontal, sectionPadding)
    }
}

private struct Top10Item: View {
    let rank: Int
    let item: MediaItem
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onPlay: ((MediaItem) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding
    let focusID: String
    @State private var hovering = false
    @ObservedObject private var settings = Settings.shared

    private var itemWidth: CGFloat {
        Top10Numeral.measure(rank).width - 16 + 150
    }

    @ViewBuilder
    private var poster: some View {
        let fallbackURL = (item.poster ?? item.background).flatMap(URL.init(string:))
        if settings.posters.artSource == .pictorium {
            PictoriumPosterArt(
                item: item,
                fallbackURL: fallbackURL,
                targetSize: CGSize(width: 150, height: 225),
                instance: settings.posters.pictoriumInstance,
                language: EnrichmentStore.shared.settings.tmdbLanguage
            )
        } else if let url = fallbackURL {
            CachedImage(
                url: url,
                contentMode: .fill,
                targetSize: CGSize(width: 150, height: 225),
                placeholder: { HomeShimmer(corner: 6) },
                failure: { missingPoster }
            )
        } else {
            missingPoster
        }
    }

    private var missingPoster: some View {
        ZStack {
            Theme.raised
            Text(item.name)
                .jbs(13, .regular)
                .foregroundStyle(Theme.ink3)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(8)
        }
    }

    var body: some View {
        Button {
            onOpenDetails?(item)
        } label: {
            ZStack(alignment: .bottomLeading) {
                Top10Numeral(rank: rank)
                    .frame(width: Top10Numeral.measure(rank).width, height: 225, alignment: .bottomLeading)

                poster
                    .customPoster(for: item, on: .home, size: CGSize(width: 150, height: 225))
                    .frame(width: 150, height: 225)
                .artCard(hovering: hovering, focused: rowFocus.wrappedValue == focusID, surface: .posters)
                .background(alignment: .leading) {
                    Color.black.opacity(0.3).frame(width: 12)
                        .blur(radius: 8).offset(x: -6)
                }
                .offset(x: itemWidth - 150)
            }
            .frame(width: itemWidth, height: 225, alignment: .bottomLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused(rowFocus, equals: focusID)
        .onHomeHover { if hovering != $0 { hovering = $0 } }
        .onKeyPress(.return) { onOpenDetails?(item); return .handled }
        .onKeyPress(.space) { (onPlay ?? onOpenDetails)?(item); return .handled }
        .contextMenu {
            Button("Play") { (onPlay ?? onOpenDetails)?(item) }
            Button("Details") { onOpenDetails?(item) }
            Button("Mark watched") {
                WatchHistory.shared.setWatched(true, itemID: item.id, mediaType: item.type,
                                               title: item.name, poster: item.poster)
            }
            Button(LibraryStore.shared.isSaved(id: item.id, type: item.type.rawValue)
                   ? "Remove from library" : "Add to library") { _ = LibraryStore.shared.toggle(item) }
        }
        .help(item.name)
        .accessibilityLabel("Number \(rank), \(item.name)")
    }
}

private struct Top10Numeral: NSViewRepresentable {
    let rank: Int

    // These ten labels use a fixed font and kerning at every window size.
    private static let sizes: [CGSize] = (1...10).map { rank in
        ("\(rank)" as NSString).size(withAttributes: [.font: font, .kern: -9.28])
    }

    static func measure(_ rank: Int) -> CGSize {
        sizes[rank - 1]
    }

    private static let font: NSFont = {
        let base = NSFont(name: JBSWeight.bold.postScriptName, size: 232)
            ?? .systemFont(ofSize: 232, weight: .bold)
        let size = 225 * 0.75 / max(base.capHeight, 1) * base.pointSize
        return NSFont(name: base.fontName, size: size) ?? .systemFont(ofSize: size, weight: .bold)
    }()

    func makeNSView(context: Context) -> NumeralView {
        let view = NumeralView()
        view.rank = rank
        return view
    }

    func updateNSView(_ view: NumeralView, context: Context) {
        guard view.rank != rank else { return }
        view.rank = rank
        view.needsDisplay = true
    }

    final class NumeralView: NSView {
        var rank = 1

        override var isFlipped: Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: Top10Numeral.font,
                .foregroundColor: NSColor(Theme.ink.opacity(0.02)),
                .strokeColor: NSColor(Theme.ink.opacity(0.4)),
                .strokeWidth: -(2.5 / Top10Numeral.font.pointSize * 100.0),
                .kern: -9.28
            ]
            NSAttributedString(string: "\(rank)", attributes: attributes)
                .draw(at: NSPoint(x: 0, y: -abs(Top10Numeral.font.descender)))
        }
    }
}
