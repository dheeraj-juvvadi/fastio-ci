import SwiftUI

/// Hero corner badges (v3): a small, faint studio watermark beside the quality
/// tags at top-right. Only real data: the studio comes from the same cached
/// TMDB details request Details makes; quality only from the source this profile
/// last played for the title. Nothing shows when either is unknown.
struct HomeHeroBadges: View {
    let item: MediaItem

    @ObservedObject private var settings = Settings.shared
    @State private var studio: MetaCompany?
    @State private var quality: [String] = []

    var body: some View {
        // One quiet row at top-right: the title column owns the left side, so
        // a studio mark there overlapped title logos (v3 QA, 2026-10-23).
        HStack(spacing: 12) {
            if let raw = studio?.logoPath, let url = URL(string: raw) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit()
                            .grayscale(1).colorInvert()
                            .blendMode(.screen)
                            .opacity(0.22)
                    }
                }
                .frame(maxWidth: 64, maxHeight: 18)
                .accessibilityLabel(studio?.name ?? "")
            }
            ForEach(quality, id: \.self) { tag in
                FTag(tag, style: tag == "4K" ? .quality : .standard)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .padding(.trailing, 56)
        .padding(.top, 56)
        .allowsHitTesting(false)
        .task(id: item.id) { await load() }
    }

    private func load() async {
        studio = nil
        quality = []
        if let profileID = settings.activeProfileID,
           let saved = await StreamSourceMemory.shared.source(itemID: item.id,
               mediaType: item.type.rawValue, profileID: profileID) {
            guard !Task.isCancelled else { return }
            quality = Self.tags(for: saved.stream)
        }
        let client = TmdbClient(settings: EnrichmentStore.shared.settings)
        guard let enrichment = try? await client.enrichment(
            imdbID: item.imdbID, tmdbID: item.tmdbID, mediaType: item.type),
              !Task.isCancelled else { return }
        // Series credit the network first (HBO, Apple TV+); films the lead studio.
        let extra = enrichment.extra
        let candidates = item.type == .movie ? extra.companies : extra.networks + extra.companies
        studio = candidates.first { $0.logoPath != nil }
    }

    static func tags(for stream: Stream) -> [String] {
        var out: [String] = []
        if stream.quality == "2160p" { out.append("4K") }
        let badges = Set(stream.technicalBadges)
        if badges.contains("dv") { out.append("Dolby Vision") }
        else if badges.contains("hdr") || badges.contains("hdr10") { out.append("HDR") }
        if badges.contains("atmos") { out.append("Atmos") }
        return out
    }
}
