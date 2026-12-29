// Nuvio Desktop 0.1.44-beta, GPL-3.0. Native implementation by Fastio.
// PlayerSidePanel.kt, PlayerEpisodesPanel.kt and PlayerSourcesPanel.kt.
// See fastio/Notices/NuvioDesktop.
import SwiftUI
import Combine

/// Created only for the lifetime of a panel. The menu can be dismissed by
/// Escape, a controller, the player closing, or its own backdrop button.
@MainActor @Observable
final class PlayerCatalogPresentation {
    let route: PlaybackPanelRoute
    var revealed = false
    private(set) var closing = false
    private(set) var selection: Video?
    var remove: () -> Void = {}
    var reduced = false

    init(_ route: PlaybackPanelRoute) { self.route = route }

    func show() {
        guard !closing, !revealed else { return }
        revealed = true
    }

    func select(_ episode: Video) {
        guard !closing, route.current else { return }
        let downloads = DownloadManager.shared
        if downloads.profileID == route.profileID,
           let local = downloads.playableDownload(itemID: route.identity.itemID,
               mediaType: route.identity.mediaType.rawValue, season: episode.season, episode: episode.episode) {
            close(immediate: true)
            downloads.play(local.id)
            return
        }
        selection = episode
    }

    func back() {
        if selection != nil { selection = nil }
        else { close() }
    }

    func close(immediate: Bool = false) {
        if immediate {
            closing = true
            revealed = false
            remove()
            return
        }
        guard !closing else { return }
        closing = true
        if !revealed || reduced { remove(); return }
        withAnimation(NuvioDesktop.tween(200), completionCriteria: .removed) {
            revealed = false
        } completion: { [weak self] in self?.remove() }
    }
}

struct PlayerCatalogPanel: View {
    let model: PlayerCatalogPresentation
    @State private var directory: PlayerEpisodeDirectory?
    @State private var selectedSeason: Int?
    @State private var reloading = 0
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.layoutDirection) private var direction

    private var route: PlaybackPanelRoute { model.route }

    var body: some View {
        GeometryReader { frame in
            let scale = NuvioDesktop.scale(width: frame.size.width, height: frame.size.height)
            let width = min(520 * scale, frame.size.width)
            let height = frame.size.height
            ZStack(alignment: .trailing) {
                Color.black.opacity(0.34)
                    .contentShape(Rectangle())
                    .onTapGesture { model.close() }
                    .accessibilityHidden(true)
                content(scale: scale, width: width, height: height)
                    .environment(\.nuvioDesktopScale, scale)
                    .environment(\.screenIsActive, model.revealed && !model.closing)
                    .frame(width: width, height: height, alignment: .topLeading)
                    .background(Theme.backgroundElevated)
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 16 * scale, bottomLeadingRadius: 16 * scale))
                    .offset(x: model.revealed || reduced ? 0 : (direction == .rightToLeft ? -width : width))
                    .animation(NuvioDesktop.tween(model.revealed ? 250 : 200, reduced: reduced), value: model.revealed)
            }
            .opacity(model.revealed ? 1 : 0)
            .animation(NuvioDesktop.tween(model.revealed ? 200 : 160, reduced: reduced), value: model.revealed)
            .allowsHitTesting(!model.closing)
        }
        .preferredColorScheme(.dark)
        .onAppear { model.reduced = reduced; model.show() }
        .onChange(of: reduced) { _, new in model.reduced = new }
        .onReceive(Settings.shared.$activeProfileID.removeDuplicates()) { profile in
            if profile != route.profileID { model.close(immediate: true) }
        }
        .task(id: reloading) { await load() }
        .onExitCommand { model.back() }
    }

    @ViewBuilder private func content(scale: CGFloat, width: CGFloat, height: CGFloat) -> some View {
        if let directory, route.menu == .sources || model.selection != nil {
            let video = model.selection ?? directory.current
            if route.identity.mediaType == .series && video == nil {
                empty(scale: scale)
            } else {
                StreamListView(item: directory.item, video: video,
                    onClose: { model.close() }, initialStartFromBeginning: false, explicitSelection: true,
                    choosingReplacement: true,
                    replacementPosition: route.position(for: video, sample: PlayerBridge.shared.playbackControlSample,
                                                        profile: Settings.shared.activeProfileID),
                    sheetHeight: height, containerWidth: width, originalLanguage: route.identity.originalLanguage,
                    playerPanel: model)
                    .id(video?.id ?? route.identity.itemID)
            }
        } else {
            VStack(alignment: .leading, spacing: 16 * scale) {
                PlayerPanelHeader(text: route.menu == .episodes ? "Episodes" : "Sources", scale: scale,
                                  close: { model.close() })
                if let directory {
                    if directory.seasons.isEmpty { empty(scale: scale) }
                    else { episodes(directory, scale: scale) }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(24 * scale)
        }
    }

    private func load() async {
        guard route.current, !model.closing else { return }
        var item = route.item
        if item.type == .series {
            // MetaDetailLoader shares the current profile and response cache.
            // Don't perform a second search for each tap in the same series.
            let loader = MetaDetailLoader(item: item)
            await loader.load(settings: .shared)
            guard !Task.isCancelled, !model.closing, route.current else { return }
            if loader.item.id == item.id && loader.item.type == item.type { item = loader.item }
            if item.videos?.isEmpty != false, let next = route.identity.nextEpisode,
               next.itemID == item.id, !next.remainingVideos.isEmpty {
                item.videos = next.shuffleCatalog ?? next.remainingVideos
            }
        }
        let entries = item.type == .series ? WatchHistory.shared.entries : []
        let identity = route.identity
        let loadedItem = item
        let build = Task.detached(priority: .userInitiated) {
            PlayerEpisodeDirectory(item: loadedItem, playing: identity, entries: entries)
        }
        let result = await withTaskCancellationHandler { await build.value } onCancel: { build.cancel() }
        guard !Task.isCancelled, !model.closing, route.current else { return }
        selectedSeason = result.initialSeason(identity.season)
        directory = result
    }

    private func empty(scale: CGFloat) -> some View {
        VStack(spacing: 12 * scale) {
            Text(NuvioText.string("No episodes available")).foregroundStyle(Theme.ink2)
            Button(NuvioText.string("Retry")) { directory = nil; reloading += 1 }
            Button(NuvioText.string("Close")) { model.close() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func episodes(_ directory: PlayerEpisodeDirectory, scale: CGFloat) -> some View {
        let season = directory.initialSeason(selectedSeason)
        let rows = directory.groups[season] ?? []
        VStack(spacing: 12 * scale) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12 * scale) {
                        ForEach(directory.seasons, id: \.self) { index in
                            let title = index == 0 ? NuvioText.string("Specials") : "\(NuvioText.string("Season")) \(index)"
                            PlayerPanelChip(title: title, selected: index == season, scale: scale) {
                                if selectedSeason != index { selectedSeason = index }
                            }
                            .id(index)
                        }
                    }.padding(4 * scale)
                }
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: season, initial: true) { old, new in
                    withAnimation(NuvioDesktop.tween(200, reduced: old == new || reduced)) {
                        reader.scrollTo(new, anchor: .leading)
                    }
                }
            }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 12 * scale) {
                        ForEach(rows.indices, id: \.self) { offset in
                            let video = rows[offset]
                            let progress = directory.progress(video)
                            PlayerEpisodeButton(video: video, playing: route.isPlaying(video), entry: progress,
                                blurUnwatched: Settings.shared.metaScreen.blurUnwatched,
                                scale: scale, choose: { model.select(video) })
                                .id(offset)
                        }
                    }
                    .padding(.top, 4 * scale)
                    .padding(.bottom, 8 * scale)
                }
                .onChange(of: season, initial: true) { _, new in
                    let index = new == route.identity.season ? directory.currentIndex : 0
                    if rows.indices.contains(index) { reader.scrollTo(index, anchor: .top) }
                }
            }
        }
    }
}

struct PlayerPanelHeader: View {
    let text: String
    let scale: CGFloat
    let close: () -> Void
    var body: some View {
        HStack(spacing: 12 * scale) {
            Text(NuvioText.string(text)).font(NuvioDesktop.font(22 * scale, .semibold))
                .foregroundStyle(Theme.ink).lineLimit(1).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(action: close) {
                Text(NuvioText.string("Close")).font(NuvioDesktop.font(14 * scale, .semibold))
                    .padding(.horizontal, 16 * scale).padding(.vertical, 10 * scale)
                    .background(Theme.backgroundCard, in: RoundedRectangle(cornerRadius: 12 * scale))
            }.buttonStyle(.plain).foregroundStyle(Theme.ink2)
        }
    }
}

struct PlayerPanelChip: View {
    let title: String
    let selected: Bool
    let scale: CGFloat
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).lineLimit(1).font(NuvioDesktop.font(14 * scale, .semibold))
                .foregroundStyle(selected ? Theme.lampInk : Theme.ink)
                .padding(.horizontal, 20 * scale).padding(.vertical, 10 * scale)
                .background(selected ? Theme.lamp : Theme.backgroundCard, in: Capsule())
                .overlay(Capsule().strokeBorder(selected ? Color.clear : Theme.line, lineWidth: 1))
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct PlayerEpisodeButton: View {
    let video: Video
    let playing: Bool
    let entry: WatchHistoryEntry?
    let blurUnwatched: Bool
    let scale: CGFloat
    let choose: () -> Void
    @FocusState private var focused: Bool
    @State private var hot = false

    private var watched: Bool { entry?.isEffectivelyCompleted == true }

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .top, spacing: 14 * scale) {
                still
                VStack(alignment: .leading, spacing: 5 * scale) {
                    Text(video.title?.isEmpty == false ? (video.title ?? "") : video.label)
                        .font(NuvioDesktop.font(16 * scale, .semibold))
                        .foregroundStyle(Theme.ink).lineLimit(2)
                    if let summary = video.overview, !summary.isEmpty {
                        Text(summary).font(NuvioDesktop.font(14 * scale)).lineLimit(3).foregroundStyle(Theme.ink2)
                    }
                    if playing {
                        Text(NuvioText.string("Playing")).font(NuvioDesktop.font(12 * scale, .semibold))
                            .foregroundStyle(Theme.lamp)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10 * scale)
            .contentShape(Rectangle())
            .background(hot || focused || playing ? Theme.backgroundCard : .clear,
                        in: RoundedRectangle(cornerRadius: 16 * scale))
            .overlay(RoundedRectangle(cornerRadius: 16 * scale)
                .strokeBorder(focused ? Theme.focusRing : .clear, lineWidth: 2 * scale))
        }
        .buttonStyle(.plain)
        .focused($focused).onHover { if hot != $0 { hot = $0 } }
        .accessibilityValue(playing ? NuvioText.string("Playing") : watched ? NuvioText.string("Watched") : "")
    }

    private var still: some View {
        ZStack {
            Theme.raised2
            if let path = video.thumbnail, let url = URL(string: path) {
                CachedImage(url: url, contentMode: .fill, targetSize: CGSize(width: 130 * scale, height: 90 * scale),
                            placeholder: { Color.clear }, failure: { Color.clear })
                    .blur(radius: blurUnwatched && !watched && !playing ? 18 * scale : 0)
            }
        }
        .frame(width: 130 * scale, height: 90 * scale)
        .overlay(alignment: .bottomLeading) {
            Text(video.label).lineLimit(1).font(NuvioDesktop.font(12 * scale, .semibold)).foregroundStyle(.white)
                .padding(.horizontal, 8 * scale).padding(.vertical, 4 * scale)
                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6 * scale))
                .padding(8 * scale)
        }
        .overlay(alignment: .topTrailing) {
            if watched { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.lamp).padding(8 * scale) }
        }
        .overlay(alignment: .bottomLeading) {
            if let entry, entry.progress > 0, !watched {
                GeometryReader { proxy in
                    Theme.lamp.frame(width: proxy.size.width * min(entry.progress, 1), height: 3 * scale)
                }.frame(height: 3 * scale)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12 * scale))
    }
}
