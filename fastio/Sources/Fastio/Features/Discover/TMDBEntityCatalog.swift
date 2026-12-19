import SwiftUI

struct TMDBEntityCatalog: Hashable, Identifiable {
    enum Kind: String { case company, network }
    enum Sort: String, CaseIterable {
        case popular = "Popular", topRated = "Top rated", recent = "Newest"
    }
    let entity: MetaCompany
    let kind: Kind
    var id: String { "\(kind.rawValue)-\(entity.id)" }

    func source(series: Bool, sort: Sort, country: String) -> CollectionSourceDefinition {
        let television = series || kind == .network
        var definition = CollectionSourceDefinition(provider: "tmdb")
        definition["tmdbSourceType"] = kind.rawValue.uppercased()
        definition["tmdbId"] = String(entity.id)
        definition["mediaType"] = television ? "tv" : "movie"
        switch sort {
        case .popular: definition["sortBy"] = "popularity.desc"
        case .topRated:
            definition["sortBy"] = "vote_average.desc"
            definition.filters["voteCountGte"] = .number(200)
        case .recent:
            definition["sortBy"] = television ? "first_air_date.desc" : "primary_release_date.desc"
        }
        if !country.isEmpty { definition.filters["withOriginCountry"] = .string(country) }
        return definition
    }
}

struct TMDBEntityCatalogScreen: View {
    let catalog: TMDBEntityCatalog
    let onClose: () -> Void
    @State private var series: Bool
    @State private var sort: TMDBEntityCatalog.Sort = .popular
    @State private var country = ""
    @State private var path: [MediaItem] = []
    @State private var header: Header?

    private struct Header: Decodable {
        let name: String?
        let headquarters: String?
        let description: String?
        let origin_country: String?
        let logo_path: String?
    }

    init(catalog: TMDBEntityCatalog, initialMedia: MediaType, onClose: @escaping () -> Void) {
        self.catalog = catalog
        self.onClose = onClose
        _series = State(initialValue: catalog.kind == .network || initialMedia == .series || initialMedia == .tv)
    }

    private static let regions: [(code: String, name: String)] = Locale.Region.isoRegions.compactMap { region in
        let code = region.identifier
        guard code.count == 2, let name = Locale.current.localizedString(forRegionCode: code) else { return nil }
        return (code, name)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top, spacing: 16) {
                    if let raw = TMDBImage.logo(header?.logo_path) ?? catalog.entity.logoPath,
                       let url = URL(string: raw) {
                        CachedImage(url: url, contentMode: .fit, targetSize: CGSize(width: 88, height: 56),
                                    placeholder: { Color.clear }, failure: { Color.clear })
                            .frame(width: 88, height: 56)
                    }
                    ScreenChrome(title: header?.name ?? catalog.entity.name,
                                 subtitle: [catalog.kind == .network ? "Television network" : "Production company",
                                            header?.headquarters ?? header?.origin_country ?? catalog.entity.country]
                                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    Spacer()
                    Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close catalog", action: onClose)
                }
                if let description = header?.description, !description.isEmpty {
                    Text(description).font(FFont.body).foregroundStyle(Theme.ink2)
                        .lineLimit(3).help(description)
                }
                HStack(spacing: 14) {
                    if catalog.kind == .company {
                        Picker("Type", selection: $series) {
                            Text("Movies").tag(false)
                            Text("Series").tag(true)
                        }
                        .labelsHidden().pickerStyle(.segmented).fixedSize()
                    }
                    Picker("Sort", selection: $sort) {
                        ForEach(TMDBEntityCatalog.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Country", selection: $country) {
                        Text("All countries").tag("")
                        ForEach(Self.regions, id: \.code) { Text($0.name).tag($0.code) }
                    }
                }
                let source = catalog.source(series: series, sort: sort, country: country)
                EntityCatalogResults(source: source, onOpen: { path.append($0) })
                    .id(source)
            }
            .padding(28)
            .task(id: catalog.id) {
                let client = TmdbClient(settings: EnrichmentStore.shared.settings)
                let value: Header? = try? await client.get("\(catalog.kind.rawValue)/\(catalog.entity.id)")
                if !Task.isCancelled { header = value }
            }
            .navigationDestination(for: MediaItem.self) { item in
                DetailScreen(item: item).environment(\.pushTitle, PushTitleAction { path.append($0) })
            }
            .onExitCommand(perform: onClose)
        }
        .frame(minWidth: 660, idealWidth: 900, minHeight: 440, idealHeight: 640)
        .background(Theme.canvas)
        .preferredColorScheme(.dark)
    }
}

private struct EntityCatalogResults: View {
    let source: CollectionSourceDefinition
    let onOpen: (MediaItem) -> Void
    @StateObject private var loader = CollectionSourceLoader()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if !loader.items.isEmpty {
                    DiscoverPosterGrid(items: loader.items, onOpenDetails: onOpen)
                        .environment(\.customPosterSurface, .details)
                }
                if loader.loading {
                    FLoader(label: "Loading titles")
                } else if let error = loader.error {
                    DiscoverEmptyCard(title: "Couldn’t load titles", message: error, actionLabel: "Retry") {
                        Task { await loader.load(source) }
                    }
                } else if loader.hasMore {
                    PillButton(title: "Load more", icon: "chevron.down") { Task { await loader.load(source) } }
                } else if loader.items.isEmpty {
                    DiscoverEmptyCard(title: "No titles found", message: "Try another country or media type.")
                }
            }
        }
        .task { await loader.load(source) }
    }
}
