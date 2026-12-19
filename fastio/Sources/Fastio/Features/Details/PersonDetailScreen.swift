import SwiftUI

// MARK: - Person detail (cast rail destination)
//
// Port of upstream PersonDetailScreen: portrait, biography, known-for credits.
// Data comes from TMDB when configured; the sheet shows an explicit hint rather
// than an empty page when it is not.

@MainActor
private final class PersonLoader: ObservableObject {
    @Published private(set) var profile: PersonProfile?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    func load(id: Int) async {
        guard profile?.id != id else { return }
        let configuration = TmdbConfiguration(settings: EnrichmentStore.shared.settings)
        guard configuration.isConfigured else {
            errorMessage = "Add a TMDB key in Settings → Integrations to see people."
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            profile = try await TmdbClient(settings: EnrichmentStore.shared.settings).person(id: id)
        } catch {
            errorMessage = "Couldn't load this person."
        }
    }
}

struct PersonDetailScreen: View {
    let personID: Int
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onClose: () -> Void = {}

    @StateObject private var loader = PersonLoader()
    @ObservedObject private var history = WatchHistory.shared
    @State private var creditOrder = PersonCreditOrder.popular
    @State private var playbackItem: MediaItem?
    @State private var width: CGFloat = 0
    @State private var biographyExpanded = false
    @State private var biographyCollapsedHeight: CGFloat = 0
    @State private var biographyFullHeight: CGFloat = 0

    private var trailingPadding: CGFloat { width < 1280 ? 32 : 48 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    if let profile = loader.profile {
                        intro(profile)
                        if let biography = profile.biography, !biography.isEmpty {
                            biographySection(biography)
                        } else {
                            Text("No biography available.").font(FFont.body).foregroundStyle(Theme.ink3)
                        }
                        knownFor(profile.credits[creditOrder] ?? [])
                    } else if loader.isLoading {
                        HStack(spacing: 20) {
                            DetailLoadingShape(isRound: true).frame(width: 132, height: 132)
                            VStack(alignment: .leading, spacing: 12) {
                                DetailLoadingShape().frame(maxWidth: 300).frame(height: 36)
                                DetailLoadingShape().frame(width: 180, height: 16)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Loading person details")
                        DiscoverSkeletonGrid(count: 6)
                    } else if let error = loader.errorMessage {
                        DiscoverEmptyCard(title: "Person unavailable.", message: error,
                                          actionLabel: "Retry",
                                          onAction: { Task { await loader.load(id: personID) } })
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 24)
                .padding(.trailing, trailingPadding)
                .padding(.top, 12)
                .padding(.bottom, 44)
            }
        }
        .frame(minWidth: 640, minHeight: 560)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background(Theme.canvas)
        .environment(\.customPosterSurface, .details)
        .artContext(loader.profile?.profileURL != nil)
        .task { await loader.load(id: personID) }
        .accessibilityAction(.escape) { onClose() }
        .onExitCommand(perform: onClose)
        .sheet(item: $playbackItem) { item in
            DetailSheetPage { NavigationStack { DetailScreen(item: item, autoPlay: true) } }
        }
    }

    private var header: some View {
        HStack {
            Spacer()
            Droplet(icon: "xmark", accessibilityTitle: "Close person details", action: onClose)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.leading, 24)
        .padding(.trailing, trailingPadding)
        .padding(.top, 24)
        .padding(.bottom, 12)
    }

    private func intro(_ profile: PersonProfile) -> some View {
        HStack(alignment: .bottom, spacing: 32) {
            Group {
                if let url = profile.profileURL {
                    CachedImage(
                        url: url,
                        contentMode: .fill,
                        targetSize: CGSize(width: 220, height: 275),
                        focus: UnitPoint(x: 0.5, y: 0.2),
                        placeholder: { DetailLoadingShape(isRound: true) },
                        failure: { portraitFallback(profile.name) }
                    )
                } else {
                    portraitFallback(profile.name)
                }
            }
            .frame(width: 220, height: 275)
            .artCard(18, hovering: false)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                Text(profile.name)
                    .font(.jbs(48, .bold)).tracking(-1.4)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .help(profile.name)
                    .accessibilityAddTraits(.isHeader)
                if let birthday = profile.birthday {
                    Text("Born \(birthday)\(profile.deathday.map { " · died \($0)" } ?? "")")
                        .font(FFont.body)
                        .foregroundStyle(Theme.ink2)
                }
                if let place = profile.placeOfBirth, !place.isEmpty {
                    Text(place)
                        .font(FFont.body)
                        .foregroundStyle(Theme.ink2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func portraitFallback(_ name: String) -> some View {
        Rectangle().fill(Theme.raised)
            .overlay {
                Text(String(name.prefix(1))).font(FFont.display).foregroundStyle(Theme.ink3)
            }
    }

    private func biographySection(_ biography: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle("Biography")
            Text(biography)
                .font(FFont.body)
                .foregroundStyle(Theme.ink.opacity(0.86))
                .lineLimit(biographyExpanded ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .topLeading) {
                    // Measure both versions at the visible text's actual width.
                    // Keeping these independent of expansion avoids a toggle loop.
                    VStack(spacing: 0) {
                        Text(biography).font(FFont.body).lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                biographyCollapsedHeight = $0
                            }
                        Text(biography).font(FFont.body)
                            .fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                biographyFullHeight = $0
                            }
                    }
                    .hidden()
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            if biographyExpanded || biographyFullHeight > biographyCollapsedHeight + 1 {
                PillButton(title: biographyExpanded ? "Show less" : "Read biography",
                           icon: biographyExpanded ? "chevron.up" : "chevron.down", height: 32) {
                    biographyExpanded.toggle()
                }
                .accessibilityValue(biographyExpanded ? "Expanded" : "Collapsed")
            }
        }
        .frame(maxWidth: 600, alignment: .leading)
    }

    private func knownFor(_ items: [MediaItem]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                SectionTitle("Known for")
                Spacer()
                Picker("Sort credits", selection: $creditOrder) {
                    ForEach(PersonCreditOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if items.isEmpty {
                Text(creditOrder == .upcoming ? "No upcoming credits with a release date." : "No credits available.").font(FFont.body).foregroundStyle(Theme.ink3)
            } else {
                DiscoverPosterGrid(items: items, onOpenDetails: onOpenDetails,
                                   onPlay: { playbackItem = $0 },
                                   isWatched: { history.entry(itemID: $0.id)?.watched == true },
                                   onToggleWatched: { item in
                    history.setWatched(history.entry(itemID: item.id)?.watched != true,
                                       itemID: item.id, mediaType: item.type,
                                       title: item.name, poster: item.poster)
                })
            }
        }
    }
}
