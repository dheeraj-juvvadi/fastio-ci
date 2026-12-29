// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// EpisodeShuffleSheet.kt. See fastio/Notices/NuvioDesktop.
import SwiftUI

struct NuvioEpisodeShuffleSheet: View {
    enum Start { case play, manual, beginning }
    let item: MediaItem
    let owner: ContinueWatchingMetadata.Owner
    let blur: Bool
    let allowManual: Bool
    let dismiss: () -> Void
    let start: (Video, Bool, Start) -> Void
    @State private var picker = NuvioShuffleSequence()
    @State private var pool: NuvioShufflePool?
    @State private var includeWatched = false
    @State private var selected: Video?
    @State private var starting = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    if selected != nil {
                        Button { selected = nil } label: { Image(systemName: "arrow.backward") }
                            .buttonStyle(.plain).accessibilityLabel(NuvioText.string("Back"))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(NuvioText.string("Shuffle")).font(NuvioDesktop.font(22, .semibold))
                        Text(item.name).font(NuvioDesktop.font(14)).lineLimit(1).foregroundStyle(Theme.ink3)
                    }
                    Spacer()
                    Button(action: dismiss) { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel(NuvioText.string("Close"))
                }
                if let pool {
                    if let selected { preview(selected, pool: pool) }
                    else { choices(pool) }
                } else {
                    FLoader().frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            .padding(20)
        }
        .frame(width: 460, height: selected == nil ? 290 : 635)
        .animation(NuvioDesktop.tween(180, reduced: reduced), value: selected == nil)
        .background(Theme.surface).foregroundStyle(Theme.ink).preferredColorScheme(.dark)
        .onExitCommand {
            if selected != nil { selected = nil } else { dismiss() }
        }
        .task {
            guard owner == .current else { return }
            let id = item.id, videos = item.videos ?? []
            let entries = WatchHistory.shared.entries
            let marks = WatchedStore.shared.items
            let value = await Task.detached(priority: .userInitiated) {
                NuvioShufflePool(id: id, videos: videos, entries: entries, marks: marks)
            }.value
            guard !Task.isCancelled, owner == .current else { return }
            pool = value
        }
    }

    @ViewBuilder private func choices(_ pool: NuvioShufflePool) -> some View {
        Text(NuvioText.string("Choose which episodes to shuffle.")).font(NuvioDesktop.font(16))
        if pool.all.isEmpty {
            Text(NuvioText.string("No episodes are available to shuffle.")).foregroundStyle(Theme.ink3)
        } else {
            ForEach([false, true], id: \.self) { include in
                let list = pool.videos(includeWatched: include)
                Button {
                    includeWatched = include
                    selected = picker.next(list)
                } label: {
                    HStack {
                        Text(NuvioText.string(include ? "All episodes" : "Unwatched episodes"))
                        Spacer()
                        Text("\(list.count)").foregroundStyle(Theme.ink3)
                    }
                    .padding(14).background(Theme.raised, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain).disabled(list.isEmpty)
            }
            if pool.unwatched.isEmpty {
                Text(NuvioText.string("You have watched every episode. Choose All episodes to watch again."))
                    .font(NuvioDesktop.font(12)).foregroundStyle(Theme.ink3)
            }
        }
    }

    private func preview(_ video: Video, pool: NuvioShufflePool) -> some View {
        let watched = pool.watched.contains(video.id)
        let hidden = blur && !watched
        let resume = pool.inProgress.contains(video.id)
        let list = pool.videos(includeWatched: includeWatched)
        return VStack(alignment: .leading, spacing: 12) {
            Theme.raised.aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if !hidden, let url = video.thumbnail.flatMap(URL.init(string:)) {
                        CachedImage(url: url, targetSize: CGSize(width: 420, height: 236)) {
                            Theme.raised
                        } failure: { Theme.raised }
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: hidden ? "eye.slash" : "play.rectangle").font(.system(size: 32))
                            if hidden {
                                Text(NuvioText.string("Artwork hidden to avoid spoilers")).font(NuvioDesktop.font(12))
                            }
                        }
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    Text(NuvioText.string(watched ? "Watched" : "Unwatched")).font(NuvioDesktop.font(12, .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 6)).padding(12)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
            Text(NuvioText.string(includeWatched ? "All episodes" : "Unwatched episodes"))
                .font(NuvioDesktop.font(12)).foregroundStyle(Theme.ink3)
            HStack {
                Text(NuvioText.string("Your episode"))
                Spacer()
                Text(video.label)
            }
            .font(NuvioDesktop.font(14, .semibold)).foregroundStyle(Theme.accent)
            Text(video.title ?? video.label).font(NuvioDesktop.font(22, .bold)).lineLimit(2)
            if let overview = video.overview, !overview.isEmpty {
                Text(overview).font(NuvioDesktop.font(14)).foregroundStyle(Theme.ink2).lineLimit(3)
            }
            Button { choose(video, .play) } label: {
                Text(NuvioText.string(resume ? "Resume" : "Play episode"))
                    .font(NuvioDesktop.font(16, .semibold)).foregroundStyle(Theme.palette.onSecondary)
                    .frame(maxWidth: .infinity, minHeight: 46).background(Theme.accentFill, in: Capsule())
            }
            .buttonStyle(.plain).keyboardShortcut(.defaultAction)
            if list.count > 1 {
                Button { selected = picker.next(list) } label: {
                    Label(NuvioText.string("Shuffle again"), systemImage: "shuffle")
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .overlay { Capsule().strokeBorder(Theme.border) }
                }
                .buttonStyle(.plain)
            } else {
                Text(NuvioText.string("This is the only episode in your selection.")).font(NuvioDesktop.font(12))
            }
            if allowManual { Button(NuvioText.string("Play manually")) { choose(video, .manual) }.buttonStyle(.link) }
            if resume { Button(NuvioText.string("Start from beginning")) { choose(video, .beginning) }.buttonStyle(.link) }
        }
        .disabled(starting)
    }

    private func choose(_ video: Video, _ intent: Start) {
        guard !starting, owner == .current, owner.profile != nil else { return }
        starting = true
        start(video, includeWatched, intent)
    }
}
