import SwiftUI

// MARK: - Comments, production and details table

struct MetaCommentsSection: View {
    let reviews: [MetaReview]
    let isLoading: Bool
    let message: String?
    var onRetry: (() -> Void)? = nil

    @State private var revealed: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MetaSectionHeader(title: "Comments", count: reviews.count)
            if isLoading {
                VStack(alignment: .leading, spacing: 12) {
                    DetailLoadingShape().frame(width: 180, height: 18)
                    DetailLoadingShape().frame(maxWidth: 520).frame(height: 32)
                }
                .accessibilityLabel("Loading reviews")
            } else if reviews.isEmpty {
                HStack(spacing: 10) {
                    Text(message ?? "No comments yet.")
                        .font(FFont.body)
                        .foregroundStyle(Theme.ink2)
                    if let onRetry {
                        PillButton(title: "Retry", height: 32, action: onRetry)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(reviews) { review in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(review.author)
                                    .font(FFont.body.weight(.semibold))
                                    .foregroundStyle(Theme.ink)
                                if let rating = review.rating {
                                    Text(String(format: "%.0f/10", rating))
                                        .font(FFont.caption.weight(.semibold))
                                        .foregroundStyle(Theme.ink2)
                                }
                                Spacer()
                                Text(review.date)
                                    .font(FFont.caption)
                                    .foregroundStyle(Theme.ink3)
                            }
                            if review.spoiler && !revealed.contains(review.id) {
                                HStack {
                                    Text("Contains spoilers")
                                        .font(FFont.caption)
                                        .foregroundStyle(Theme.ink2)
                                    PillButton(title: "Reveal", height: 32) { revealed.insert(review.id) }
                                }
                            } else {
                                Text(review.body)
                                    .font(FFont.body)
                                    .foregroundStyle(Theme.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            if review.likes > 0 {
                                Label("\(review.likes)", systemImage: "hand.thumbsup")
                                    .font(FFont.caption)
                                    .foregroundStyle(Theme.ink3)
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
            }
        }
    }
}

struct MetaProductionSection: View {
    let companies: [MetaCompany]
    let networks: [MetaCompany]
    let countries: [String]
    let languages: [String]

    let onBrowse: (TMDBEntityCatalog) -> Void

    private var entities: [TMDBEntityCatalog] {
        companies.map { .init(entity: $0, kind: .company) }
            + networks.map { .init(entity: $0, kind: .network) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MetaSectionHeader(title: "Production")
            if !entities.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(entities) { catalog in
                            let entity = catalog.entity
                            Button { onBrowse(catalog) } label: {
                                HStack(spacing: 12) {
                                    if let raw = entity.logoPath, let url = URL(string: raw) {
                                        CachedImage(url: url, contentMode: .fit, targetSize: CGSize(width: 40, height: 38),
                                                    placeholder: { Color.clear }, failure: { Color.clear })
                                            .frame(width: 40, height: 38)
                                    }
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(entity.name).font(FFont.body.weight(.semibold))
                                            .foregroundStyle(Theme.ink).lineLimit(2)
                                        Text([catalog.kind == .network ? "Network" : "Studio", entity.country]
                                            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                                            .font(FFont.caption).foregroundStyle(Theme.ink2)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.right").foregroundStyle(Theme.ink3)
                                }
                                .padding(14).frame(width: 206, alignment: .leading)
                                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                            .disabled(entity.id <= 0)
                            .accessibilityLabel("Browse \(entity.name)")
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            if !countries.isEmpty {
                Text("Countries: \(countries.joined(separator: ", "))")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
            }
            if !languages.isEmpty {
                Text("Languages: \(languages.joined(separator: ", "))")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
            }
        }
    }
}

struct MetaDetailsTable: View {
    let extra: MetaExtra
    let mediaType: MediaType

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MetaSectionHeader(title: "Details")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 320), spacing: 32, alignment: .topLeading)],
                      alignment: .leading, spacing: 22) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.0).jbs(12).foregroundStyle(Theme.ink2)
                        Text(row.1)
                            .jbs(14)
                            .monospacedDigit()
                            .foregroundStyle(Theme.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private var rows: [(String, String)] {
        var rows: [(String, String)] = []
        func add(_ label: String, _ value: String?) {
            if let value, !value.trimmingCharacters(in: .whitespaces).isEmpty {
                rows.append((label, value))
            }
        }
        add("Status", extra.status)
        add("Original title", extra.originalTitle)
        add("Original language", extra.originalLanguage?.uppercased())
        add("Release date", MetaFormat.date(extra.releaseDate))
        add("Genres", extra.genres.isEmpty ? nil : extra.genres.joined(separator: ", "))
        add("Runtime", MetaFormat.runtime(extra.runtimeMinutes))
        if mediaType == .series || mediaType == .tv {
            add("Seasons", extra.seasonCount.map(String.init))
            add("Episodes", extra.episodeCount.map(String.init))
        }
        add("Certification", extra.certification)
        add("Budget", MetaFormat.money(extra.budget))
        add("Revenue", MetaFormat.money(extra.revenue))
        add("Countries", extra.countries.isEmpty ? nil : extra.countries.joined(separator: ", "))
        add("Networks", extra.networks.isEmpty ? nil : extra.networks.map(\.name).joined(separator: ", "))
        add("IMDB", extra.imdbID)
        add("TMDB", extra.tmdbID.map(String.init))
        add("Homepage", extra.homepage)
        return rows
    }
}

struct MetaCollectionSection: View {
    let collection: MetaCollection
    let items: [MediaItem]
    var onOpen: ((MediaItem) -> Void)?
    var onViewCollection: (() -> Void)? = nil
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MetaSectionHeader(title: collection.name, count: items.count, action: onViewCollection)
            DetailRail(ids: items.map(\.id), focus: $focused) {
                ForEach(items) { item in
                    HomePosterCard(item: item, width: 148, onOpenDetails: onOpen, rowFocus: $focused, focusID: item.id)
                        .id(item.id)
                }
            }
        }
    }
}

struct MetaCollectionSheet: View {
    let collection: MetaCollection
    let items: [MediaItem]
    var onOpen: ((MediaItem) -> Void)?
    let onClose: () -> Void

    @ObservedObject private var settings = Settings.shared

    private var columns: [GridItem] {
        let width = settings.posters.width
        return [GridItem(.adaptive(minimum: width, maximum: width + 40), spacing: 16)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 12) {
                Text(collection.name.asTitle)
                    .font(FFont.page)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close collection", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                if items.isEmpty {
                    Text("No titles in this collection.")
                        .font(FFont.body)
                        .foregroundStyle(Theme.ink2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                        ForEach(items) { item in
                            HomePosterCard(item: item, onOpenDetails: { selected in
                                onClose()
                                onOpen?(selected)
                            })
                        }
                    }
                    .padding(4)
                }
            }
        }
        .padding(24)
        .frame(minWidth: 480, idealWidth: 760, maxWidth: .infinity, minHeight: 420, idealHeight: 620)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .presentationBackground(.clear)
        .artContext(false)
        .onExitCommand(perform: onClose)
        .environment(\.customPosterSurface, .details)
        .navigationTitle(collection.name)
    }
}
