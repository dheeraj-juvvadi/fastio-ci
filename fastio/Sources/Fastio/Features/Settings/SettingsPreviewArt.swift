import SwiftUI

/// A small offline view of the chosen Home layout. Uses the library's actual
/// titles. The bundled examples are metadata only, never a reason to fetch art.
struct SettingsPreviewArt: View {
    let items: [LibraryItem]
    let featured: LibraryItem
    let scale: CGFloat
    let gallery: Bool
    let logo: Bool

    static let defaults = [
        LibraryItem(id: "tmdb:693134", type: "movie", name: "Dune: Part Two",
            poster: "https://image.tmdb.org/t/p/w500/6izwz7rsy95ARzTR3poZ8H6c5pp.jpg",
            banner: "https://image.tmdb.org/t/p/w1280/eZ239CUp1d6OryZEBPnO2n87gMG.jpg",
            logo: "https://image.tmdb.org/t/p/w500/eYvF1LhPKuoBxOAmWjFTAK7EPWl.png", releaseInfo: "2024"),
        LibraryItem(id: "tmdb:569094", type: "movie", name: "Spider-Man: Across the Spider-Verse",
            poster: "https://image.tmdb.org/t/p/w500/8Vt6mWEReuy4Of61Lnj5Xj704m8.jpg", releaseInfo: "2023"),
        LibraryItem(id: "tmdb:438631", type: "movie", name: "Dune",
            poster: "https://image.tmdb.org/t/p/w500/v1tRXZ4JtD2Iv6fjkPvT4GiwslV.jpg", releaseInfo: "2021"),
        LibraryItem(id: "tmdb:105248", type: "series", name: "Cyberpunk: Edgerunners",
            poster: "https://image.tmdb.org/t/p/w500/v3JuB15WybKmxDeT1hWdK3j6eSJ.jpg", releaseInfo: "2022")
    ]

    static func cover(_ item: LibraryItem, wide: Bool = false) -> some View {
        let url = (wide ? item.banner ?? item.poster : item.poster).flatMap(URL.init(string:))
        let placeholder = LinearGradient(colors: [Color(white: 0.20), Color(white: 0.085)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
        return CachedImage(url: url, targetSize: CGSize(width: 168, height: 232), diskOnly: true) {
            placeholder
        } failure: {
            if wide && item.banner != nil {
                posterFallback(item)
            } else {
                titlePlate(item)
            }
        }
        .id(item.id)
    }

    private static func posterFallback(_ item: LibraryItem) -> some View {
        CachedImage(url: item.poster.flatMap(URL.init(string:)),
                    targetSize: CGSize(width: 168, height: 232), diskOnly: true) {
            Color(white: 0.13)
        } failure: {
            titlePlate(item)
        }
    }

    private static func titlePlate(_ item: LibraryItem) -> some View {
        Color(white: 0.115).overlay {
            Text(item.name).font(.system(size: 13, weight: .semibold)).lineLimit(3)
                .minimumScaleFactor(0.65).multilineTextAlignment(.center)
                .foregroundStyle(Theme.ink2).padding(8)
        }
    }

    var body: some View {
        if gallery {
            VStack(spacing: 8 * scale) {
                HStack(spacing: 10 * scale) {
                    if items.count > 2 { neighbour(items[2], left: true) }
                    Self.cover(featured).frame(width: 90 * scale, height: 135 * scale)
                        .clipShape(.rect(cornerRadius: 6 * scale))
                    if items.count > 1 { neighbour(items[1], left: false) }
                }
                Text(featured.name).font(.system(size: 16 * scale, weight: .semibold)).lineLimit(1)
                play
            }
            .padding(.top, 14 * scale)
            .frame(maxWidth: .infinity)
        } else {
            ZStack(alignment: .topLeading) {
                Self.cover(featured, wide: true)
                LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: .leading, endPoint: .trailing)
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 8 * scale) {
                    if logo, let raw = featured.logo, let url = URL(string: raw) {
                        CachedImage(url: url, contentMode: .fit, targetSize: CGSize(width: 180, height: 56),
                                    diskOnly: true) { title } failure: { title }
                            .frame(width: 180 * scale, height: 44 * scale, alignment: .leading)
                    } else { title }
                    if let year = featured.releaseInfo {
                        Text(year).font(.system(size: 11 * scale)).lineLimit(1)
                    }
                    play
                }
                .foregroundStyle(.white).padding(.leading, 40 * scale).padding(.top, 90 * scale)
            }.clipped()
        }
    }

    private var title: some View {
        Text(featured.name).font(.system(size: 25 * scale, weight: .bold)).lineLimit(2)
            .minimumScaleFactor(0.6).frame(maxWidth: 250 * scale, alignment: .leading)
    }

    private var play: some View {
        Text("Play").font(.system(size: 10 * scale, weight: .semibold))
            .foregroundStyle(.black).padding(.horizontal, 13 * scale).padding(.vertical, 5 * scale)
            .background(.white, in: Capsule())
    }

    private func neighbour(_ item: LibraryItem, left: Bool) -> some View {
        Self.cover(item).frame(width: 75 * scale, height: 113 * scale)
            .clipShape(.rect(cornerRadius: 6 * scale)).opacity(0.76)
            .rotation3DEffect(.degrees(left ? -28 : 28), axis: (x: 0, y: 1, z: 0), perspective: 0.42)
    }
}
