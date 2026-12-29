import SwiftUI

struct DetailSeriesSection: View {
    let item: MediaItem
    let groups: [SeasonGroup]
    let episodeSnapshot: DetailEpisodeSnapshot
    let selectedGroup: SeasonGroup?
    let dataRevision: Int
    let contentWidth: CGFloat
    @Binding var selectedSeason: Int
    @Binding var filter: DetailEpisodeFilter
    let episodeScroll: DetailScrollMemory
    let seriesID: Int?
    let seasonPosters: [Int: String]
    let selectedVideo: Video?
    let onPlay: (Video) -> Void
    let onChooseSource: (Video) -> Void
    let onRuntimes: ([String: Double]) -> Void
    let onShuffle: (() -> Void)?
    let onMarkSeason: (() -> Void)?
    let onMarkAll: (() -> Void)?
    let onMarkEarlier: (() -> Void)?
    let isSeasonWatched: Bool
    let isSeriesWatched: Bool
    var isLoading = false
    var errorMessage: String? = nil
    var onRetry: (() -> Void)? = nil

    private var history: WatchHistory { .shared }
    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.detailContentVisible) private var contentVisible
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.detailFocus) private var pageFocus
    @Environment(\.detailRestoring) private var restoring
    @FocusState private var localFocus: DetailFocus?
    private var focus: FocusState<DetailFocus?>.Binding { pageFocus ?? $localFocus }
    private var focusedEpisodeID: String? {
        guard case .episode(let id) = focus.wrappedValue else { return nil }
        return id
    }
    @State private var filteredEpisodes = [Video]()
    @State private var displayedQuery: SearchRequest?
    @State private var seasonRemaining: Int?
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var enrichmentSettings = EnrichmentStore.shared
    @State private var localizedEpisodes: [Int: TMDBSeasonEpisodes.Episode] = [:]
    @State private var loadedEpisodeRequest: SeasonRequest?
    @State private var enteringEpisode = false
    @State private var seasonInput = ""
    @State private var episodeInput = ""

    private struct SeasonRequest: Hashable {
        let id: Int?
        let season: Int
        let configuration: TmdbConfiguration
    }

    private struct SearchRequest: Equatable, Sendable {
        let revision: Int
        let season: Int
        let localized: Bool
        let query: String
    }

    private var searchRequest: SearchRequest {
        SearchRequest(revision: dataRevision, season: selectedSeason, localized: loadedEpisodeRequest == episodeRequest,
                      query: filter.query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var episodeRequest: SeasonRequest {
        SeasonRequest(id: seriesID, season: selectedSeason,
                      configuration: TmdbConfiguration(settings: enrichmentSettings.settings))
    }

    private var episodes: [Video] {
        selectedGroup?.episodes ?? []
    }

    private var matchingEpisodes: [Video] {
        searchRequest.query.isEmpty ? episodes : filteredEpisodes
    }

    private var watchedPrefix: ArraySlice<Video> {
        episodes.prefix(episodeSnapshot.watchedPrefixes[selectedSeason, default: 0])
    }

    private var selectedInPrefix: Bool {
        guard let selectedVideo, selectedVideo.season == selectedSeason,
              let position = episodeSnapshot.episodePositions[selectedVideo.id] else { return false }
        return position < watchedPrefix.count
    }

    private func displayVideo(_ video: Video) -> Video {
        guard loadedEpisodeRequest == episodeRequest, video.season == selectedSeason, let number = video.episode else {
            return video
        }
        return localizedEpisodes[number]?.applying(to: video) ?? video
    }

    private func duration(for video: Video) -> Double? {
        if let watched = episodeSnapshot.entry(for: video)?.durationSeconds, watched.isFinite, watched > 1, watched / 60 < Double(Int.max) { return watched }
        if loadedEpisodeRequest == episodeRequest, let number = video.episode,
           let minutes = localizedEpisodes[number]?.runtime, minutes > 0 { return Double(minutes) * 60 }
        return video.runtime.map { Double($0) * 60 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            toolbar
            if filter.showsSearch {
                TextField("Find an episode in this season", text: $filter.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 14).frame(height: 36)
                    .background(.white.opacity(0.06), in: Capsule())
                    .focused(focus, equals: .episodeSearch)
                    .accessibilityLabel("Search episodes by name, number or release date")
            }
            rows
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: contentVisible ? episodeRequest : nil) {
            guard contentVisible, let seriesID, selectedSeason >= 0, loadedEpisodeRequest != episodeRequest else { return }
            let request = episodeRequest
            let client = TmdbClient(settings: enrichmentSettings.settings)
            let result = try? await client.episodeMetadata(seriesID: seriesID, season: request.season)
            guard !Task.isCancelled, request == episodeRequest else { return }
            loadedEpisodeRequest = request
            localizedEpisodes = result ?? [:]
        }
        .task(id: contentVisible ? searchRequest : nil) {
            if contentVisible { await prepareSeason() }
        }
    }

    private func prepareSeason() async {
        let request = searchRequest
        let videos = episodes
        let local = request.localized ? localizedEpisodes : [:]
        let snapshot = episodeSnapshot
        let worker = Task.detached(priority: .userInitiated) { () -> DetailSeasonSummary? in
            if Task.isCancelled { return nil }
            return DetailSeasonSummary(videos: videos, season: request.season, snapshot: snapshot,
                                       localized: local, query: request.query)
        }
        let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, let result, request == searchRequest else { return }
        if filteredEpisodes != result.matches { filteredEpisodes = result.matches }
        if seasonRemaining != result.remainingMinutes { seasonRemaining = result.remainingMinutes }
        if displayedQuery != request { displayedQuery = request }
        if request.query.isEmpty, !result.runtimes.isEmpty { onRuntimes(result.runtimes) }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                seasonPicker
                watchedCount.fixedSize()
                Spacer(minLength: 4)
                toolbarActions
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    watchedCount
                    Spacer()
                    toolbarActions
                }
                ScrollView(.horizontal) { seasonPicker }.scrollIndicators(.hidden)
            }
        }
        .padding(.vertical, 8)
    }

    private var toolbarActions: some View {
        HStack(spacing: 4) {
            Button {
                filter.showsSearch.toggle()
                if filter.showsSearch { focus.wrappedValue = .episodeSearch } else { filter.query = "" }
            } label: {
                Image(systemName: "magnifyingglass")
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(filter.showsSearch ? 0.12 : 0), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(episodes.isEmpty)
            .accessibilityLabel("Search episodes")
            .help("Search episodes")
            Menu {
                Button("Find sources by episode number…") {
                    seasonInput = String(max(0, selectedSeason))
                    episodeInput = ""
                    enteringEpisode = true
                }
                .disabled(isLoading)
                if let onShuffle { Button("Play random episode", action: onShuffle) }
                if let onMarkSeason {
                    Button(isSeasonWatched ? "Mark season unwatched" : "Mark season watched", action: onMarkSeason)
                }
                if let onMarkEarlier { Button("Mark earlier seasons watched", action: onMarkEarlier) }
                if let onMarkAll {
                    Button(isSeriesWatched ? "Mark all episodes unwatched" : "Mark all episodes watched", action: onMarkAll)
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 34, height: 34).contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .focused(focus, equals: .seasonMenu)
            .accessibilityLabel("Season actions")
            .help("Season actions")
            .popover(isPresented: $enteringEpisode) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Find episode sources").font(.headline)
                    LabeledContent("Season") { TextField("0 for specials", text: $seasonInput) }
                    LabeledContent("Episode") { TextField("Episode number", text: $episodeInput) }
                    let video = EpisodeWatchWindow.manualVideo(seriesID: item.id, groups: groups, season: seasonInput, episode: episodeInput)
                    Button("Find sources") {
                        guard let video else { return }
                        enteringEpisode = false
                        onChooseSource(displayVideo(video))
                    }
                    .disabled(video == nil)
                    .keyboardShortcut(.defaultAction)
                }
                .textFieldStyle(.roundedBorder)
                .padding(16)
                .frame(width: 260)
            }
        }
        .font(.system(size: 15))
        .foregroundStyle(DetailPalette.ink)
        .fixedSize()
    }

    private var watchedCount: some View {
        let count = episodeSnapshot.watchedCounts[selectedSeason, default: 0]
        let remaining = displayedQuery?.season == selectedSeason ? DetailFormatting.episodeRuntime(seasonRemaining) : nil
        let label = "\(count) of \(episodes.count) watched" + (remaining.map { " · \($0) left" } ?? "")
        return Text(label)
            .font(.system(size: 12))
            .monospacedDigit()
            .foregroundStyle(DetailPalette.secondary)
    }

    private var seasonPicker: some View {
        HStack(spacing: 0) {
            ForEach(groups) { group in
                let selected = group.season == selectedSeason
                Button { if !selected { selectedSeason = group.season } } label: {
                    HStack(spacing: 5) {
                        Text(group.season == 0 ? "Specials" : "Season \(group.season)")
                        Text("\(group.episodes.count)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(selected ? DetailPalette.ink.opacity(0.85) : DetailPalette.muted)
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? DetailPalette.ink : DetailPalette.secondary)
                    .padding(.horizontal, 13).frame(height: 30)
                    .background(.white.opacity(selected ? 0.15 : 0), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.white.opacity(groups.isEmpty ? 0 : 0.06), in: Capsule())
        .fixedSize()
    }

    @ViewBuilder private var rows: some View {
        if episodes.isEmpty {
            HStack(spacing: 12) {
                if isLoading {
                    DetailLoadingShape().frame(maxWidth: 260).frame(height: 24)
                    Text("Loading episodes…")
                } else {
                    Text(errorMessage == nil ? "No episodes are available for this season." : "Couldn't load the episodes.")
                    if errorMessage != nil, let onRetry {
                        PillButton(title: "Retry", icon: "arrow.clockwise", height: 32, action: onRetry)
                    }
                }
            }
            .font(.system(size: 13)).foregroundStyle(DetailPalette.secondary)
        } else if !searchRequest.query.isEmpty &&
                    (displayedQuery?.query != searchRequest.query || displayedQuery?.season != selectedSeason) {
            DetailLoadingShape().frame(maxWidth: 260).frame(height: 24)
        } else if matchingEpisodes.isEmpty {
            HStack {
                Text("No matching episodes.").foregroundStyle(DetailPalette.secondary)
                Button("Clear search") { filter.query = "" }
            }
        } else {
            let searching = !filter.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let horizontal = desktopScale == nil
                ? settings.activeProfileData.meta?.episodeStyle == .horizontal
                : settings.metaScreen.episodeStyle == .horizontal
            let shouldGroup = !searching && !watchedPrefix.isEmpty && (!horizontal || desktopScale == nil)
            let shouldCollapse = shouldGroup && !filter.showsWatched && !selectedInPrefix
            if shouldGroup {
                watchedDisclosure
            }
            let shown = matchingEpisodes.dropFirst(shouldCollapse ? watchedPrefix.count : 0)
            if horizontal {
                if let desktopScale { desktopEpisodeCards(shown, scale: desktopScale) }
                else { episodeCards(shown) }
            } else {
                episodeRows(shown)
            }
        }
    }

    private func episodeRows(_ shown: ArraySlice<Video>) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(shown) { base in
                let video = displayVideo(base)
                DetailEpisodeRow(video: video, fallbackImage: item.background ?? seasonPosters[selectedSeason] ?? item.poster,
                                 progress: progress(for: video), isWatched: isWatched(video),
                                 blurred: settings.metaScreen.blurUnwatched && !isWatched(video),
                                 selected: video.id == selectedVideo?.id, duration: duration(for: video),
                                 remaining: secondsLeft(video), onSelect: { onChooseSource(video) },
                                 onPlay: { onPlay(video) }, onToggleWatched: { toggleWatched(video) },
                                 previousAction: { previousAction(before: video) }, onMarkSeason: onMarkSeason,
                                 seasonWatched: isSeasonWatched, ratings: settings.metaScreen.episodeRatings)
            }
        }
    }

    private func desktopEpisodeCards(_ shown: ArraySlice<Video>, scale: CGFloat) -> some View {
        let metrics = EpisodeCardMetrics.desktop(width: contentWidth, scale: scale,
                                                 radius: settings.posters.desktopCornerRadius)
        let meta = settings.metaScreen
        let next = selectedVideo?.id ?? episodeSnapshot.nextUpBySeason[selectedSeason]?.id
        return ScrollViewReader { proxy in
            NuvioDetailRail(scale: scale, spacing: metrics.contentPadding + 2 * scale, height: metrics.height,
                            scrollbar: true, episodeScroll: episodeScroll) {
                ForEach(shown) { base in
                    let video = displayVideo(base)
                    let watched = isWatched(video)
                    EpisodeCard(video: video, fallbackImage: item.background ?? seasonPosters[selectedSeason] ?? item.poster,
                                progress: progress(for: video), isWatched: watched, metrics: metrics,
                                blurred: meta.blurUnwatched && !watched,
                                isNextUp: video.id == next, isFocused: focusedEpisodeID == video.id,
                                durationSeconds: duration(for: video),
                                onPlay: { onPlay(video) }, onPlayManually: { onChooseSource(video) },
                                onToggleWatched: { toggleWatched(video) }, previousAction: { previousAction(before: video) },
                                onMarkSeason: onMarkSeason, seasonWatched: isSeasonWatched, ratings: meta.episodeRatings)
                        .focused(focus, equals: .episode(video.id))
                        .id(video.id)
                }
            }
            .onChange(of: focusedEpisodeID) { _, id in
                guard screenIsActive, !restoring, let id else { return }
                withAnimation(NuvioDesktop.tween(240, reduced: reduceMotion)) { proxy.scrollTo(id, anchor: .center) }
            }
            .onChange(of: next, initial: true) { _, target in
                if screenIsActive, !restoring, let target, filter.query.isEmpty { proxy.scrollTo(target, anchor: .leading) }
            }
        }
    }

    private func episodeCards(_ shown: ArraySlice<Video>) -> some View {
        let metrics = EpisodeCardMetrics.forWidth(contentWidth)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(shown) { base in
                        let video = displayVideo(base)
                        EpisodeCard(video: video, fallbackImage: seasonPosters[selectedSeason] ?? item.background ?? item.poster,
                                    progress: progress(for: video), isWatched: isWatched(video), metrics: metrics,
                                    blurred: settings.metaScreen.blurUnwatched && !isWatched(video),
                                    isNextUp: video.id == (selectedVideo?.id ?? episodeSnapshot.nextUpBySeason[selectedSeason]?.id),
                                    isFocused: focusedEpisodeID == video.id, durationSeconds: duration(for: video),
                                    onPlay: { onPlay(video) }, onPlayManually: { onChooseSource(video) },
                                    onToggleWatched: { toggleWatched(video) }, previousAction: { previousAction(before: video) })
                            .focused(focus, equals: .episode(video.id))
                            .id(video.id)
                    }
                }
                .padding(.vertical, 12)
            }
            .modifier(DetailSourceScroll(memory: episodeScroll, active: !restoring, axis: .horizontal))
            .frame(height: metrics.height + 24)
            .onChange(of: focusedEpisodeID) { _, id in
                if !restoring, let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private var watchedDisclosure: some View {
        let first = watchedPrefix.first?.episode ?? 1
        let last = watchedPrefix.last?.episode ?? first
        let selectedWatched = selectedInPrefix
        return Button { filter.showsWatched.toggle() } label: {
            HStack(spacing: 10) {
                Image(systemName: "checkmark")
                Text(first == last ? "E\(first) watched" : "E\(first) to E\(last) watched")
                Spacer()
                Text(filter.showsWatched || selectedWatched ? "Hide" : "Show")
                    .fontWeight(.medium)
                    .foregroundStyle(DetailPalette.ink)
            }
            .font(.system(size: 13))
            .foregroundStyle(DetailPalette.secondary)
            .frame(height: 42)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) { Rectangle().fill(DetailPalette.line).frame(height: 1) }
        }
        .buttonStyle(.plain)
        .disabled(selectedWatched)
    }

    private func progress(for video: Video) -> Double {
        isWatched(video) ? 0 : episodeSnapshot.entry(for: video)?.progress ?? 0
    }

    private func secondsLeft(_ video: Video) -> Double? {
        duration(for: video).map { max(0, $0 * (1 - progress(for: video))) }
    }

    private func isWatched(_ video: Video) -> Bool { episodeSnapshot.isWatched(video) }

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

    private func previousAction(before video: Video) -> PreviousEpisodeAction? {
        guard let count = episodeSnapshot.previousReleasedCounts[video.id], count > 0 else { return nil }
        let allWatched = (episodeSnapshot.firstUnwatchedIndex ?? count) >= count
        return PreviousEpisodeAction(areWatched: allWatched) {
            let released = episodeSnapshot.released.prefix(count)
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


/// Compute a complete time estimate only when every remaining released episode
/// has a known runtime. Search never changes the season summary.
struct DetailSeasonSummary: Sendable {
    var matches = [Video]()
    var runtimes = [String: Double]()
    var remainingMinutes: Int?

    init(videos: [Video], season: Int, snapshot: DetailEpisodeSnapshot,
         localized: [Int: TMDBSeasonEpisodes.Episode], query: String) {
        for video in videos {
            if Task.isCancelled { return }
            let metadata = video.episode.flatMap { localized[$0] }
            if !query.isEmpty, EpisodeWatchWindow.matches(metadata?.applying(to: video) ?? video, query: query) {
                matches.append(video)
            }
            if let minutes = metadata?.runtime, minutes > 0 {
                runtimes[video.id] = Double(minutes) * 60
            }
        }
        var seconds = 0.0
        for video in snapshot.seasons[season] ?? [] where !snapshot.isWatched(video) {
            let entry = snapshot.entry(for: video)
            let watchedDuration = entry.flatMap { $0.durationSeconds > 1 ? $0.durationSeconds : nil }
            guard let duration = watchedDuration ?? runtimes[video.id], duration.isFinite else { return }
            seconds += duration * (1 - (entry?.progress ?? 0))
        }
        guard seconds > 0, seconds.isFinite, seconds / 60 < Double(Int.max) else { return }
        remainingMinutes = Int(ceil(seconds / 60))
    }
}
