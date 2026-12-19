import SwiftUI

/// Geometry is known on the first layout pass, including the space reserved for
/// an automatic Sources offer. The page never animates its width or text layout.
struct DetailLayout: Equatable {
    let viewport: CGSize
    let series: Bool
    let reservePanel: Bool

    // At the 1,024 pt minimum window the expanded rail can leave 876 pt.
    // Keep 452 pt for the 256 pt split, 12 pt gap and 184 pt icon group.
    var docksPanel: Bool { viewport.width >= 874 }
    var panelSpace: CGFloat { docksPanel && reservePanel ? Self.pickerWidth(in: viewport.width) + 16 : 0 }
    var leading: CGFloat { viewport.width < 1100 ? 24 : 32 }
    var trailing: CGFloat { viewport.width < 1100 ? 30 : 40 }
    var copyWidth: CGFloat { max(1, viewport.width - panelSpace - leading - trailing) }
    var heroHeight: CGFloat { min(series ? 520 : 664, max(400, viewport.height - 110)) }
    var columns: Int { max(2, min(panelSpace > 0 ? 6 : 9, Int((copyWidth + 16) / 116))) }

    static func pickerWidth(in container: CGFloat) -> CGFloat {
        if container < 400 { return max(0, container - 32) }
        if container < 1150 { return 352 }
        if container < 1340 { return 400 }
        return 464
    }
}

/// Selection, source lookup and the episode horizon consume one revision.
/// Build it on a worker so neither scrolling nor source updates sort a season.
struct DetailEpisodeData: Sendable, Equatable {
    var groups: [SeasonGroup] = []
    var groupIndex: [Int: Int] = [:]
    var snapshot = DetailEpisodeSnapshot()
    var seasonCount = 0
    var episodeCount = 0
    var earliestUnwatchedSeason: Int?

    init() {}

    init(item: MediaItem, history: [WatchHistoryEntry], preferFurthest: Bool, now: Date = Date()) {
        groups = DetailFormatting.groupedEpisodes(item.videos)
        snapshot = DetailEpisodeSnapshot(item: item, groups: groups, entries: history,
                                         preferFurthest: preferFurthest, now: now)
        for (index, group) in groups.enumerated() {
            groupIndex[group.season] = index
            guard group.season > 0 else { continue }
            seasonCount += 1
            episodeCount += group.episodes.count
            if earliestUnwatchedSeason == nil, snapshot.seasons[group.season]?.isEmpty == false,
               !snapshot.watchedSeasons.contains(group.season) {
                earliestUnwatchedSeason = group.season
            }
        }
    }

    func group(_ season: Int) -> SeasonGroup? {
        guard let index = groupIndex[season] else { return nil }
        return groups[index]
    }
}

struct DetailSourceTarget: Hashable, Sendable {
    let profile: UUID?
    let title: String
    let type: MediaType
    let videoID: String?
    let season: Int?
    let episode: Int?

    init(item: MediaItem, video: Video?, profile: UUID?) {
        self.profile = profile
        title = item.id
        type = item.type
        videoID = video?.id
        season = video?.season
        episode = video?.episode
    }
}

/// The page owns the request, even when the picker is closed. Keep per-addon
/// progress in this small observer instead of invalidating the whole hero.
@MainActor
final class DetailSources: ObservableObject {
    let loader = StreamsLoader()
}

struct DetailSourceStatus: Equatable {
    let target: DetailSourceTarget
    let playable: Bool
    let checking: Bool
}

struct DetailSourceMonitor: View {
    let item: MediaItem
    let video: Video?
    let target: DetailSourceTarget
    let retry: Int
    @ObservedObject var loader: StreamsLoader
    @State private var handledRetry = 0
    @Environment(\.screenIsActive) private var active

    private struct Request: Equatable {
        let target: DetailSourceTarget
        let retry: Int
    }
    let onStatus: (DetailSourceStatus) -> Void

    var body: some View {
        let requested = loader.hasRequested(item: item, video: video, settings: .shared)
        let status = DetailSourceStatus(target: target,
                                       playable: requested && loader.hasPlayableSource,
                                       checking: !requested || loader.isLoading || loader.pendingPlugins > 0
                                         || (loader.streams.isEmpty && loader.emptyMessage == nil && loader.errorMessage == nil))
        Color.clear
            .onChange(of: active ? status : nil, initial: true) { _, next in
                if let next { onStatus(next) }
            }
            .task(id: active ? Request(target: target, retry: retry) : nil) {
                guard active, !Task.isCancelled else { return }
                if retry != handledRetry {
                    handledRetry = retry
                    if loader.hasRequested(item: item, video: video, settings: .shared) {
                        await loader.retry(item: item, video: video, settings: .shared)
                        return
                    }
                }
                await loader.load(item: item, video: video, settings: .shared)
            }
    }
}

/// The source action is available even when the series provider has no
/// episode list. Never send a series ID to a movie-style stream request.
struct DetailEpisodePrompt: View {
    let item: MediaItem
    let groups: [SeasonGroup]
    let loading: Bool
    let error: String?
    let retry: () -> Void
    let close: () -> Void
    let choose: (Video) -> Void
    @State private var season = ""
    @State private var episode = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Sources").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close source picker", action: close)
            }
            Text(item.name).font(.system(size: 13)).foregroundStyle(DetailPalette.secondary)
            if loading {
                DetailLoadingShape().frame(height: 16)
                DetailLoadingShape().frame(width: 184, height: 16)
                Text("Loading episodes…").font(.system(size: 13))
            } else {
                Text(error ?? "No episode is selected.").foregroundStyle(DetailPalette.secondary)
                if error != nil { Button("Retry metadata", action: retry) }
            }
            LabeledContent("Season") { TextField("0 for specials", text: $season) }
            LabeledContent("Episode") { TextField("Episode number", text: $episode) }
            let target = EpisodeWatchWindow.manualVideo(seriesID: item.id, groups: groups, season: season, episode: episode)
            Button("Find sources") { if let target { choose(target) } }
                .disabled(target == nil)
            Spacer(minLength: 0)
        }
        .textFieldStyle(.roundedBorder)
        .padding(22)
        .foregroundStyle(DetailPalette.ink)
        .background(DetailPalette.canvas, in: RoundedRectangle(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(DetailPalette.line) }
    }
}

extension MetaScreenSettings {
    /// The fresh profile follows the approved reading order. Existing custom
    /// ordering and visibility survive the move from tabs to a continuous page.
    func detailFlow(series: Bool) -> [MetaSectionKey] {
        let defaults = MetaSectionKey.allCases.filter { !$0.isPinned }
        let order = sections.map(\.key).filter { !$0.isPinned }
        let preferred: [MetaSectionKey] = [.episodes, .cast, .details, .production, .trailers,
                                           .collection, .moreLikeThis, .comments]
        var result = [MetaSectionKey]()
        for key in order == defaults ? preferred : order {
            guard isEnabled(key), series || key != .episodes else { continue }
            let destination: MetaSectionKey = key == .production ? .details : key
            if !result.contains(destination) { result.append(destination) }
        }
        return result
    }
}

extension DetailSplitSource {
    /// A recommended row is not a selected file. Only a confirmed selection
    /// supplies marks, including the meaningful case of an unmarked file.
    static func resolve(target: DetailSourceTarget, status: DetailSourceStatus?,
                        selectedMarks: [DetailFormatMark]?, lookupPending: Bool,
                        hasTarget: Bool, metadataReady: Bool, discoveryEnabled: Bool) -> Self {
        let current = status?.target == target ? status : nil
        return Self(hasPlayableSource: hasTarget && (selectedMarks != nil || current?.playable == true),
                    isChecking: hasTarget ? (current?.checking ?? discoveryEnabled) || lookupPending : !metadataReady,
                    marks: hasTarget ? selectedMarks ?? [] : [])
    }
}
