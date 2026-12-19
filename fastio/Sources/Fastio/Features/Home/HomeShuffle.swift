import SwiftUI

struct HomeShuffleTarget: Identifiable {
    let id = UUID()
    let item: MediaItem
    var video: Video?
}

/// A shelf shuffle chooses a released movie or episode, then uses the normal
/// source picker. It never plays an unaired episode or mutates shelf order.
struct HomeShuffleSheet: View {
    let target: HomeShuffleTarget
    private let snapshotStreams: [ScoredStream]?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var loader: MetaDetailLoader
    @State private var selectedVideo: Video?
    @State private var ready = false
    @FocusState private var focusedStream: String?
    @State private var infoStream: ScoredStream?

    init(target: HomeShuffleTarget, snapshotStreams: [ScoredStream]? = nil) {
        self.target = target
        self.snapshotStreams = snapshotStreams
        _loader = StateObject(wrappedValue: MetaDetailLoader(item: target.item))
    }

    private var isPreview: Bool { SnapshotHarness.isActive || snapshotStreams != nil }

    var body: some View {
        Group {
            if isPreview {
                previewSources
            } else if ready {
                StreamListView(item: loader.item, video: selectedVideo,
                               onClose: { dismiss() }, initialStartFromBeginning: true)
            } else {
                VStack(alignment: .leading, spacing: 20) {
                    sheetHeader(title: "Shuffle.")
                    if loader.isLoading {
                        StatusLine(label: "Finding an episode", timer: true)
                    } else {
                        Text("No released episodes.").font(FFont.section).foregroundStyle(Theme.ink)
                        Text(loader.errorMessage ?? "Try another title or update its metadata.")
                            .font(FFont.body).foregroundStyle(Theme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    PillButton(title: "Done", isOn: true) { dismiss() }
                }
                .padding(24)
                .frame(width: 560, height: 480, alignment: .topLeading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            }
        }
        .artContext(false)
        .presentationBackground(.clear)
        .onExitCommand { dismiss() }
        .task {
            guard !isPreview else { return }
            if target.item.type.rawValue != "series" {
                ready = true
                return
            }
            if let video = target.video { selectedVideo = video; ready = true; return }
            await loader.load(settings: Settings.shared)
            guard !Task.isCancelled else { return }
            selectedVideo = loader.item.videos?.filter {
                ($0.season ?? 0) > 0 && (homeReleaseDate($0.released) ?? .distantPast) <= Date()
            }.randomElement()
            ready = selectedVideo != nil
        }
    }

    private func sheetHeader(title: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(FFont.page).foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(target.item.name).font(FFont.caption).foregroundStyle(Theme.ink2)
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
            Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close shuffle") { dismiss() }
        }
    }

    private var previewSources: some View {
        let streams = snapshotStreams ?? [SnapshotHarness.stream]
        return VStack(alignment: .leading, spacing: 16) {
            sheetHeader(title: "Choose a source.")
            FTag("Start from beginning")
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(streams) { scored in
                        StreamRow(scored: scored, onSelect: {}, focus: $focusedStream,
                                  onMove: { _ in }, onInfo: { infoStream = scored })
                            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    if streams.isEmpty {
                        Text("No sources found.").font(FFont.body).foregroundStyle(Theme.ink2)
                    }
                }
                .padding(4)
            }
            if !streams.isEmpty { PlayCapsule(title: "Play", sub: "Start from beginning") {} }
        }
        .padding(24)
        .frame(width: 560, height: 620, alignment: .topLeading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .sheet(item: $infoStream) { StreamInfoSheet(scored: $0) }
    }
}
