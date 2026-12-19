import SwiftUI

/// Only public artwork from the approved Connect design. The welcome screen
/// never inspects a user's library or initiates a network request.
struct OnboardingPoster: Sendable {
    let name: String
    let resource: String
    let tint: String
    let light: String

    static let covers: [Self] = [
        .init(name: "Dune", resource: "w342_v1tRXZ4JtD2Iv6fjkPvT4GiwslV", tint: "294143", light: "D18C55"),
        .init(name: "Project Hail Mary", resource: "w342_iOb2fjXLbpJgyQXe46n1WtGCnaa", tint: "133642", light: "94CCD1"),
        .init(name: "The Odyssey", resource: "w342_5rhTDKUhPYvpdQIijFIs5VoWsON", tint: "182237", light: "A04D33"),
        .init(name: "The Apothecary Diaries", resource: "w342_sJZcy8QsOPuRPiCfoCWVB3r9Ohg", tint: "454A74", light: "F3C376"),
        .init(name: "Spider-Man\nAcross the Spider-Verse", resource: "w342_8Vt6mWEReuy4Of61Lnj5Xj704m8", tint: "351834", light: "EB5D42"),
        .init(name: "Severance", resource: "w500_pPHpeI2X1qEd1CS1SeyrdhZ4qnT", tint: "182F38", light: "78A0A6")
    ]

    var publicURL: URL? {
        let parts = resource.split(separator: "_", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/\(parts[0])/\(parts[1]).jpg")
    }
}

private actor OnboardingCoverReader {
    func read(_ poster: OnboardingPoster) async -> CGImageBox? {
        guard !Task.isCancelled else { return nil }
        let file = Bundle.module.url(forResource: poster.resource, withExtension: "jpg") ??
            Bundle.module.url(forResource: poster.resource, withExtension: "jpg", subdirectory: "Onboarding")
        if let file, let data = try? Data(contentsOf: file, options: .mappedIfSafe),
           let image = ImagePipeline.decodeArtwork(data: data, maxPixel: 540) { return image }
        guard let url = poster.publicURL, !Task.isCancelled else { return nil }
        return await ImagePipeline.shared.diskArtwork(for: url, targetSize: CGSize(width: 180, height: 270), scale: 2)
    }
}

struct OnboardingMosaic: View {
    @State private var images: [Int: CGImageBox] = [:]

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let unit = min(208, max(120, size.width / 4 - 10))
            let spacing = unit * 16 / 180
            VStack(spacing: spacing) {
                ForEach(0..<4, id: \.self) { row in
                    HStack(spacing: spacing) {
                        ForEach(0..<4, id: \.self) { column in
                            tile(row * 4 + column, width: unit)
                        }
                    }
                }
            }
            .offset(x: unit * 0.22, y: -unit / 3)
            .rotationEffect(.degrees(-8))
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.30)],
                                 startPoint: .leading, endPoint: .trailing))
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.16)],
                                 startPoint: .top, endPoint: .bottom))
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task {
            let reader = OnboardingCoverReader()
            var local: [Int: CGImageBox] = [:]
            for (index, poster) in OnboardingPoster.covers.enumerated() {
                guard !Task.isCancelled else { return }
                local[index] = await reader.read(poster)
            }
            if !Task.isCancelled && !local.isEmpty { images = local }
        }
        .onDisappear { if !images.isEmpty { images.removeAll() } }
    }

    private func tile(_ slot: Int, width: CGFloat) -> some View {
        let index = slot % OnboardingPoster.covers.count
        return Group {
            if let image = images[index]?.image {
                Image(decorative: image, scale: 2).resizable().scaledToFill()
            } else {
                OnboardingTitlePlate(poster: OnboardingPoster.covers[index], index: index)
            }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(.rect(cornerRadius: 12))
        .opacity(0.25 + Double((slot * 7) % 5) / 10)
    }
}

/// Empty installations without packaged artwork keep the same silhouette
/// with locally drawn title plates.
private struct OnboardingTitlePlate: View {
    let poster: OnboardingPoster
    let index: Int

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let tint = Color(hex: poster.tint)
            let light = Color(hex: poster.light)
            ZStack {
                LinearGradient(colors: [tint, light, tint], startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle().fill(.white.opacity(0.38))
                    .frame(width: size.width * (index.isMultiple(of: 2) ? 0.76 : 0.46))
                    .offset(x: size.width * (index.isMultiple(of: 2) ? 0.18 : -0.24), y: -size.height * 0.13)
                ForEach(0..<4, id: \.self) { depth in
                    Ellipse().fill(tint.opacity(0.42 + 0.13 * Double(depth)))
                        .frame(width: size.width * 2.3, height: size.height * 0.88)
                        .rotationEffect(.degrees(Double((index + depth) % 3 - 1) * 24))
                        .offset(y: size.height * (0.46 + CGFloat(depth) * 0.09))
                }
                Text(poster.name.uppercased())
                    .font(.system(size: size.width * 0.105, weight: .semibold))
                    .tracking(1.4)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3).minimumScaleFactor(0.7)
                    .frame(width: size.width * 0.86)
                    .offset(y: size.height * 0.26)
            }
            .frame(width: size.width, height: size.height)
        }
    }
}
