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
                        .padding(.vertical, 16)
                        .frame(maxWidth: 720, alignment: .leading)
                        .overlay(alignment: .top) { Rectangle().fill(DetailPalette.line).frame(height: 1) }
                    }
                }
            }
        }
    }
}

struct DetailAboutSection<Ratings: View>: View {
    let item: MediaItem
    let extra: MetaExtra
    let crew: [MetaCrewMember]
    let showProduction: Bool
    let showDetails: Bool
    let onPerson: (Int) -> Void
    let onBrowse: (TMDBEntityCatalog) -> Void
    var title = "About"
    @ViewBuilder let ratings: () -> Ratings

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            MetaSectionHeader(title: title)
            ratings()
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 320), spacing: 16, alignment: .topLeading)],
                      alignment: .leading, spacing: 24) {
                if showProduction {
                    ForEach(crewGroups) { group in
                        fact(group.label) {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(group.people) { person in
                                    factLink(person.name, enabled: person.id > 0) { onPerson(person.id) }
                                }
                            }
                        }
                    }
                    if !extra.companies.isEmpty { entities("Studios", extra.companies, kind: .company) }
                    if !extra.networks.isEmpty { entities("Networks", extra.networks, kind: .network) }
                    if !extra.languages.isEmpty { fact("Language") { Text(extra.languages.joined(separator: ", ")) } }
                }
                if showDetails {
                    ForEach(Array(detailRows.enumerated()), id: \.offset) { _, row in
                        fact(row.0) {
                            Text(row.1).font(.system(size: 13, design: monoLabels.contains(row.0) ? .monospaced : .default))
                                .textSelection(.enabled)
                        }
                    }
                    if let homepage = extra.homepage, let url = URL(string: homepage),
                       ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                        fact("Homepage") { Link(destination: url) { Text(homepage).underline() } }
                    }
                }
                if (showProduction || showDetails) && !extra.countries.isEmpty {
                    fact("Countries") { Text(extra.countries.joined(separator: ", ")) }
                }
            }
        }
    }

    private struct CrewGroup: Identifiable {
        let label: String
        let people: [MetaCrewMember]
        var id: String { label }
    }

    private var crewGroups: [CrewGroup] {
        let jobs = [
            ("Director", ["Director"]), ("Writers", ["Writer", "Screenplay", "Story"]),
            ("Music", ["Original Music Composer"]), ("Cinematography", ["Director of Photography"]),
            ("Editor", ["Editor"]), ("Crew", [])
        ]
        let featured = Set(jobs.flatMap { $0.1 })
        return jobs.compactMap { label, roles in
            var ids = Set<Int>()
            let people = crew.filter { person in
                (roles.isEmpty ? !featured.contains(person.job) : roles.contains(person.job)) && ids.insert(person.id).inserted
            }
            return people.isEmpty ? nil : CrewGroup(label: label, people: people)
        }
    }

    private let monoLabels: Set<String> = ["Release date", "Runtime", "Budget", "Revenue", "IMDb", "TMDB", "Seasons", "Episodes"]

    private func fact<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 12)).foregroundStyle(DetailPalette.secondary)
            value().font(.system(size: 13)).foregroundStyle(DetailPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func factLink(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).underline(enabled, color: DetailPalette.muted).multilineTextAlignment(.leading)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func entities(_ label: String, _ companies: [MetaCompany], kind: TMDBEntityCatalog.Kind) -> some View {
        fact(label) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(companies) { company in
                    factLink(company.name, enabled: company.id > 0) { onBrowse(.init(entity: company, kind: kind)) }
                }
            }
        }
    }

    private var detailRows: [(String, String)] {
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
        if item.type == .series || item.type == .tv {
            add("Seasons", extra.seasonCount.map(String.init))
            add("Episodes", extra.episodeCount.map(String.init))
        }
        add("Certification", extra.certification)
        add("Budget", MetaFormat.money(extra.budget))
        add("Revenue", MetaFormat.money(extra.revenue))
        add("IMDb", extra.imdbID ?? item.imdbID)
        add("TMDB", extra.tmdbID.map(String.init))
        return rows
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
