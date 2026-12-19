import SwiftUI

struct DetailSeriesSection: View {
    let item: MediaItem
    let groups: [SeasonGroup]
    let episodeSnapshot: DetailEpisodeSnapshot
    @Binding var selectedSeason: Int
    var seriesID: Int?
    var seasonPosters: [Int: String] = [:]
    let onPlay: (Video) -> Void
    var onChooseSource: ((Video) -> Void)? = nil
    var isLoading = false
    var errorMessage: String? = nil
    var onRetry: (() -> Void)? = nil

    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var settings = Settings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var enrichmentSettings = EnrichmentStore.shared
    @State private var localizedEpisodes: [Int: TMDBSeasonEpisodes.Episode] = [:]
    @State private var loadedEpisodeRequest: SeasonRequest?
    private struct SeasonRequest: Hashable {
        let id: Int?
        let season: Int
        let configuration: TmdbConfiguration
    }

    @State private var size = CGSize(width: 1124, height: 900)
    @State private var enteringEpisode = false
    @State private var seasonInput = ""
    @State private var episodeInput = ""
    @State private var episodeQuery = ""
    @State private var rowHovered = false
    @State private var visibleEpisodeIDs: Set<String> = []
    @State private var scrollEdges = SeriesScrollEdges()
    @FocusState private var focusedEpisodeID: String?

    private var orderedGroups: [SeasonGroup] {
        groups.sorted {
            ($0.season == 0 ? Int.max : $0.season) < ($1.season == 0 ? Int.max : $1.season)
        }
    }

    private var episodeRequest: SeasonRequest {
        SeasonRequest(id: seriesID, season: selectedSeason,
                      configuration: TmdbConfiguration(settings: enrichmentSettings.settings))
    }

    private var episodes: [Video] {
        (groups.first(where: { $0.season == selectedSeason }) ?? orderedGroups.first)?.episodes ?? []
    }

    private var matchingEpisodes: [Video] {
        let query = episodeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return episodes }
        return episodes.filter { EpisodeWatchWindow.matches(displayVideo($0), query: query) }
    }

    private func displayVideo(_ video: Video) -> Video {
        guard loadedEpisodeRequest == episodeRequest, video.season == selectedSeason, let number = video.episode else {
            return video
        }
        return localizedEpisodes[number]?.applying(to: video) ?? video
    }

    private func duration(for video: Video) -> Double? {
        if let watched = entry(for: video)?.durationSeconds, watched > 1 { return watched }
        guard loadedEpisodeRequest == episodeRequest, let number = video.episode,
              let minutes = localizedEpisodes[number]?.runtime, minutes > 0 else { return nil }
        return Double(minutes) * 60
    }

    var body: some View {
        content
            .task(id: episodeRequest) {
                let request = episodeRequest
                localizedEpisodes = [:]
                guard let seriesID else { return }
                let client = TmdbClient(settings: enrichmentSettings.settings)
                let result = try? await client.episodeMetadata(seriesID: seriesID, season: selectedSeason)
                if !Task.isCancelled {
                    loadedEpisodeRequest = request
                    localizedEpisodes = result ?? [:]
                }
            }
            .background(
                GeometryReader { geo in
                    Color.clear.preference(key: SeriesSizeKey.self,
                                           value: CGSize(width: geo.size.width,
                                                         height: geo.bounds(of: .scrollView(axis: .vertical))?.height ?? 900))
                }
            )
            .onPreferenceChange(SeriesSizeKey.self) { size = $0 }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) {
                    SectionTitle("Episodes.")
                    seasonPicker
                    if !episodes.isEmpty { watchedCount }
                }
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        SectionTitle("Episodes.")
                        Spacer()
                        if !episodes.isEmpty { watchedCount }
                    }
                    seasonPicker
                }
            }
            if !isLoading {
                Button("Find sources by episode number…") {
                    seasonInput = String(max(0, selectedSeason))
                    episodeInput = ""
                    enteringEpisode = true
                }
                .popover(isPresented: $enteringEpisode) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Find episode sources").font(.headline)
                        LabeledContent("Season") { TextField("0 for specials", text: $seasonInput) }
                        LabeledContent("Episode") { TextField("Episode number", text: $episodeInput) }
                        Button("Find sources") {
                            guard let video = manualEpisode else { return }
                            enteringEpisode = false
                            (onChooseSource ?? onPlay)(video)
                        }
                        .disabled(manualEpisode == nil)
                        .keyboardShortcut(.defaultAction)
                    }
                    .textFieldStyle(.roundedBorder)
                    .padding(16)
                    .frame(width: 260)
                }
            }
            if !episodes.isEmpty {
                TextField("Find an episode in this season", text: $episodeQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
                    .accessibilityLabel("Search episodes by name, number or release date")
            }
            episodeRow
                .padding(.horizontal, settings.metaScreen.episodeStyle == .list || episodes.isEmpty ? 0 : -24)
                .id(selectedSeason)
                .transition(.opacity)
        }
        .animation(Motion.animation(.easeOut(duration: 0.16), reduceMotion: reduceMotion), value: selectedSeason)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var manualEpisode: Video? {
        EpisodeWatchWindow.manualVideo(seriesID: item.id, groups: groups, season: seasonInput, episode: episodeInput)
    }

    private var watchedCount: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            RollingNumber(text: "\(episodes.filter(isWatched).count)", size: 12, duration: 0.5)
            Text(" of \(episodes.count) watched").font(FFont.caption)
        }
            .foregroundStyle(Theme.ink3)
            .fixedSize()
            .accessibilityLabel("Season \(selectedSeason), \(episodes.filter(isWatched).count) of \(episodes.count) episodes watched")
    }

    private var seasonPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            FGlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    if let poster = seasonPosters[selectedSeason], let url = URL(string: poster) {
                        CachedImage(url: url, targetSize: CGSize(width: 24, height: 36),
                                    placeholder: { Color.clear }, failure: { Color.clear })
                            .frame(width: 24, height: 36)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .accessibilityHidden(true)
                    }
                    ForEach(orderedGroups) { group in
                        FilterPill(title: group.season == 0 ? "Specials" : "Season \(group.season)",
                                   isOn: group.season == selectedSeason) {
                            focusedEpisodeID = nil
                            selectedSeason = group.season
                        }
                    }
                }
                .pillTrack(selectedSeason)
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var episodeRow: some View {
        if isLoading && episodes.isEmpty {
            loadingRow
        } else if errorMessage != nil && episodes.isEmpty {
            HStack(spacing: 12) {
                Text("Couldn't load the episodes.")
                    .font(FFont.body)
                    .foregroundStyle(Theme.ink2)
                if let onRetry {
                    PillButton(title: "Retry", icon: "arrow.clockwise", height: 32, action: onRetry)
                }
            }
            .padding(.vertical, 24)
        } else if !episodes.isEmpty && matchingEpisodes.isEmpty {
            Text("No matching episodes.").foregroundStyle(Theme.ink2)
            Button("Clear episode search") { episodeQuery = "" }
        } else if episodes.isEmpty {
            Text("No episodes are available for this season.")
                .font(FFont.body)
                .foregroundStyle(Theme.ink2)
                .padding(.vertical, 24)
        } else if settings.metaScreen.episodeStyle == .list {
            LazyVStack(spacing: 10) {
                ForEach(matchingEpisodes) { base in
                    let video = displayVideo(base)
                    EpisodeListRow(
                        video: video,
                        fallbackImage: seasonPosters[selectedSeason] ?? item.background ?? item.poster,
                        progress: progress(for: video),
                        isWatched: isWatched(video),
                        blurred: settings.metaScreen.blurUnwatched && !isWatched(video),
                        isNextUp: video.id == nextUpEpisode?.id,
                        durationSeconds: duration(for: video),
                        onPlay: { onPlay(video) },
                        onPlayManually: { (onChooseSource ?? onPlay)(video) },
                        onToggleWatched: { toggleWatched(video) },
                        previousAction: { previousAction(before: video) },
                        isFocused: focusedEpisodeID == video.id
                    )
                    .focused($focusedEpisodeID, equals: video.id)
                }
            }
            .onKeyPress(.upArrow) { moveFocus(direction: -1) }
            .onKeyPress(.downArrow) { moveFocus(direction: 1) }
        } else {
            cardRow
        }
    }

    private var loadingRow: some View {
        let metrics = EpisodeCardMetrics.forWidth(size.width, windowHeight: size.height)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 16) {
                ForEach(0..<4) { _ in
                    VStack(alignment: .leading, spacing: 11) {
                        EpisodeStillPlaceholder()
                            .frame(width: metrics.width, height: metrics.width * 9 / 16)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        Capsule().fill(Theme.raised).frame(width: metrics.width * 0.65, height: 14)
                        Capsule().fill(Theme.raised).frame(width: metrics.width * 0.85, height: 12)
                    }
                }
            }
            .padding(.vertical, 8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading episodes")
    }

    private var cardRow: some View {
        let metrics = EpisodeCardMetrics.forWidth(size.width, windowHeight: size.height)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(matchingEpisodes) { base in
                        let video = displayVideo(base)
                        EpisodeCard(
                            video: video, fallbackImage: seasonPosters[selectedSeason] ?? item.background ?? item.poster,
                            progress: progress(for: video), isWatched: isWatched(video), metrics: metrics,
                            blurred: settings.metaScreen.blurUnwatched && !isWatched(video),
                            isNextUp: video.id == nextUpEpisode?.id,
                            isFocused: focusedEpisodeID == video.id,
                            durationSeconds: duration(for: video),
                            onPlay: { onPlay(video) }, onPlayManually: { (onChooseSource ?? onPlay)(video) },
                            onToggleWatched: { toggleWatched(video) },
                            previousAction: { previousAction(before: video) }
                        )
                        .id(video.id)
                        .focused($focusedEpisodeID, equals: video.id)
                        .onScrollVisibilityChange(threshold: 0.1) { visible in
                            if visible { visibleEpisodeIDs.insert(video.id) }
                            else { visibleEpisodeIDs.remove(video.id) }
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
            .frame(height: metrics.height + 40)
            .padding(.vertical, -10)
            .onScrollGeometryChange(for: SeriesScrollEdges.self) { geometry in
                SeriesScrollEdges(leading: geometry.contentOffset.x > 1,
                                  trailing: geometry.contentOffset.x + geometry.containerSize.width < geometry.contentSize.width - 1)
            } action: { _, edges in scrollEdges = edges }
            .mask { edgeMask }
            .overlay(alignment: .topLeading) {
                if scrollEdges.leading {
                    rowChevron("chevron.left", title: "Previous episodes", metrics: metrics) {
                        scrollEpisodes(direction: -1, proxy: proxy)
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if scrollEdges.trailing {
                    rowChevron("chevron.right", title: "More episodes", metrics: metrics) {
                        scrollEpisodes(direction: 1, proxy: proxy)
                    }
                }
            }
            .onHover { rowHovered = $0 }
            .onKeyPress(.leftArrow) { moveFocus(direction: -1) }
            .onKeyPress(.rightArrow) { moveFocus(direction: 1) }
            .onChange(of: focusedEpisodeID) { _, episodeID in
                guard let episodeID else { return }
                withAnimation(Motion.animation(Motion.snap, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(episodeID, anchor: .center)
                }
            }
            .task(id: matchingEpisodes.map(\.id)) {
                await Task.yield()
                guard !Task.isCancelled else { return }
                let preferredID = nextUpEpisode?.id
                let matches = matchingEpisodes
                if let episodeID = matches.first(where: { $0.id == preferredID })?.id ?? matches.first?.id {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { proxy.scrollTo(episodeID, anchor: .leading) }
                }
            }
        }
    }

    private var edgeMask: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [scrollEdges.leading ? .clear : .black, .black],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: 24)
            Color.black
            LinearGradient(colors: [.black, scrollEdges.trailing ? .clear : .black],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: 24)
        }
    }

    private func rowChevron(_ icon: String, title: String, metrics: EpisodeCardMetrics,
                            action: @escaping () -> Void) -> some View {
        Droplet(icon: icon, size: 32, accessibilityTitle: title, action: action)
            .artContext()
            .padding(.horizontal, 10)
            .padding(.top, metrics.width * 9 / 32 + 4)
            .opacity(rowHovered || focusedEpisodeID != nil ? 1 : 0)
            .allowsHitTesting(rowHovered || focusedEpisodeID != nil)
            .accessibilityHidden(!rowHovered && focusedEpisodeID == nil)
            .fMotion(Motion.snap, value: rowHovered)
    }

    private func scrollEpisodes(direction: Int, proxy: ScrollViewProxy) {
        let visibleIndices = matchingEpisodes.indices.filter { visibleEpisodeIDs.contains(matchingEpisodes[$0].id) }
        let current = direction > 0 ? (visibleIndices.last ?? 0) : (visibleIndices.first ?? 0)
        let target = min(matchingEpisodes.count - 1, max(0, current + direction))
        guard matchingEpisodes.indices.contains(target) else { return }
        withAnimation(Motion.animation(Motion.snap, reduceMotion: reduceMotion)) {
            proxy.scrollTo(matchingEpisodes[target].id, anchor: direction > 0 ? .leading : .trailing)
        }
    }

    private func moveFocus(direction: Int) -> KeyPress.Result {
        guard let focusedEpisodeID,
              let current = matchingEpisodes.firstIndex(where: { $0.id == focusedEpisodeID }) else { return .ignored }
        let target = min(matchingEpisodes.count - 1, max(0, current + direction))
        self.focusedEpisodeID = matchingEpisodes[target].id
        return .handled
    }

    private func entry(for video: Video) -> WatchHistoryEntry? {
        episodeSnapshot.entry(for: video)
    }

    private func progress(for video: Video) -> Double {
        guard let entry = entry(for: video), !entry.isEffectivelyCompleted else { return 0 }
        return entry.progress
    }

    private func isWatched(_ video: Video) -> Bool {
        episodeSnapshot.isWatched(video)
    }

    private func toggleWatched(_ video: Video) {
        guard let season = video.season, let episode = video.episode else { return }
        let watched = !isWatched(video)
        if !watched, season > 0 { history.remove(id: item.id) }
        history.setEpisodeWatched(
            watched,
            item: item,
            season: season,
            episode: episode,
            title: video.title, videoID: video.id
        )
    }

    private var nextUpEpisode: Video? {
        let season = episodes.first?.season ?? selectedSeason
        return episodeSnapshot.nextUpBySeason[season]
    }

    private func previousAction(before video: Video) -> PreviousEpisodeAction? {
        let prior = EpisodeWatchWindow.previous(in: orderedGroups.flatMap(\.episodes), before: video)
        let released = DetailEpisodeState.released(prior)
        guard !released.isEmpty else { return nil }
        let allWatched = released.allSatisfy(isWatched)
        return PreviousEpisodeAction(areWatched: allWatched) {
            if allWatched && released.contains(where: { ($0.season ?? 0) > 0 }) {
                history.remove(id: item.id)
            }
            for episode in released where isWatched(episode) != !allWatched {
                guard let season = episode.season, let number = episode.episode else { continue }
                history.setEpisodeWatched(!allWatched, item: item, season: season,
                                          episode: number, title: episode.title, videoID: episode.id)
            }
        }
    }
}

private struct SeriesSizeKey: PreferenceKey {
    static var defaultValue = CGSize.zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

private struct SeriesScrollEdges: Equatable {
    var leading = false
    var trailing = false
}

// MARK: - List-style episode row

private struct EpisodeListRow: View {
    let video: Video
    let fallbackImage: String?
    let progress: Double
    let isWatched: Bool
    let blurred: Bool
    var isNextUp: Bool = false
    var durationSeconds: Double? = nil
    let onPlay: () -> Void
    var onPlayManually: (() -> Void)? = nil
    var onToggleWatched: (() -> Void)? = nil
    var previousAction: () -> PreviousEpisodeAction? = { nil }

    var isFocused = false
    @State private var hovering = false

    private var imageURL: String? { video.thumbnail ?? fallbackImage }

    private var accessibleTitle: String {
        let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode)
        let title = video.title ?? "Episode"
        return code.map { "\($0) \(title)" } ?? title
    }

    private func playManually() {
        if let onPlayManually = onPlayManually { onPlayManually() } else { onPlay() }
    }

    var body: some View {
        Button(action: onPlay) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    if let raw = imageURL, let url = URL(string: raw) {
                        CachedImage(
                            url: url,
                            contentMode: .fill,
                            targetSize: CGSize(width: 168, height: 94),
                            placeholder: { EpisodeStillPlaceholder() },
                            failure: { EpisodeStillPlaceholder(isLoading: false) }
                        )
                        .blur(radius: blurred ? 14 : 0)
                    } else {
                        EpisodeStillPlaceholder(isLoading: false)
                    }
                    Image(systemName: "play.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 32, height: 32)
                        .fGlass(Circle())
                        .opacity(hovering || isFocused ? 1 : 0)
                }
                .frame(width: 168, height: 94)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .fFocusRing(RoundedRectangle(cornerRadius: 6), isFocused: isFocused)
                .opacity(isWatched ? 0.55 : 1)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        if let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode) {
                            FTag(code)
                        }
                        if isNextUp {
                            FTag("Next episode")
                        }
                        if isWatched {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.ok)
                        }
                    }
                    Text(video.title ?? "Episode")
                        .jbs(14, .semibold)
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text(EpisodeCardMetadata.label(video: video, duration: durationSeconds,
                                                   progress: progress, isWatched: isWatched))
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink3)
                    if let overview = video.overview, !overview.isEmpty {
                        Text(overview)
                            .jbs(12, .regular)
                            .foregroundStyle(Theme.ink2)
                            .lineLimit(2)
                    }
                    if progress > 0 {
                        ProgressPill(fraction: progress)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .artContext()
        .onHover { hovering = $0 }
        .fMotion(Motion.snap, value: hovering)
        .fMotion(.easeOut(duration: 0.18), value: isWatched)
        .onKeyPress(.return) { onPlay(); return .handled }
        .onKeyPress(.space) {
            guard let onToggleWatched else { return .ignored }
            onToggleWatched()
            return .handled
        }
        .help("Play \(accessibleTitle)")
        .accessibilityLabel("Play \(accessibleTitle)")
        .accessibilityValue(isWatched ? "Watched" : (isNextUp ? "Next episode" : "Unwatched"))
        .accessibilityAction(named: "Choose source") { playManually() }
        .accessibilityAction(named: isWatched ? "Mark unwatched" : "Mark watched") {
            onToggleWatched?()
        }
        .contextMenu {
            let previous = previousAction()
            ForEach(EpisodeMenu.entries(isWatched: isWatched, previousAreWatched: previous?.areWatched)) { entry in
                Button(entry.title) {
                    switch entry.action {
                    case .toggleWatched: onToggleWatched?()
                    case .markPreviousWatched: previous?.perform()
                    case .playManually: playManually()
                    case .play: onPlay()
                    }
                }
            }
        }
    }
}
