import SwiftUI

// MARK: - Gallery hero
//
// The approved Gallery style (mockups/home-gallery, 9/10 on Dec 12): the hero's
// titles as real posters on their own horizontal track. The selected cover is
// flat in the centre; its neighbours turn toward it and fade into the page
// wash, which takes its colour from the selected poster. No backdrop is drawn,
// so no other title ever sits over a selected film's art.
//
// It uses the same hero height as Classic, so switching styles never moves the
// shelves, and the same selection, Play, Details and Library actions.
//
// Input: trackpad and wheel scroll the native horizontal ScrollView (vertical
// scrolling passes through to Home), clicks select a side cover or open the
// selected one, and ← → / Return / Space work when the track has focus. No
// timers: nothing advances on its own, and a hidden Home does no work.

struct HomeHeroGallery: View {
    let entries: [HomeHeroEntry]
    var height: CGFloat
    let selection: HomeHeroSelection
    var onOpenDetails: (MediaItem) -> Void
    var onPlay: (MediaItem) -> Void

    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var library = LibraryStore.shared

    @State private var centered: String?
    @State private var trackWidth: CGFloat = 0
    @State private var ambient: AmbientArt?
    @State private var playPendingItemID: String?
    @FocusState private var trackFocused: Bool

    private var ids: [String] { entries.map(\.id) }
    private var currentIndex: Int { centered.flatMap { ids.firstIndex(of: $0) } ?? 0 }
    private var currentItem: MediaItem? { entries.isEmpty ? nil : entries[min(currentIndex, entries.count - 1)].item }
    private var coverHeight: CGFloat { CGFloat(HomeGalleryDepth.coverHeight(heroHeight: Double(height))) }
    private var coverWidth: CGFloat { CGFloat(HomeGalleryDepth.coverWidth(heroHeight: Double(height))) }
    private var spacing: CGFloat { (coverWidth * 0.12).rounded() }

    var body: some View {
        VStack(spacing: 0) {
            track
                .frame(height: coverHeight + 24)
            if let item = currentItem {
                selectedDetails(item)
                    .padding(.top, 14)
            }
        }
        .padding(.bottom, HeroMetrics.bottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .frame(height: height)
        .preference(key: AmbientArtKey.self, value: ambient)
        .artContext(!entries.isEmpty)
        .onAppear {
            let remembered = selection.index(in: ids).map { ids[$0] }
            centered = remembered ?? ids.first
            selection.id = centered
        }
        .onChange(of: ids) { _, current in
            if centered.map({ !current.contains($0) }) ?? true { centered = current.first }
        }
        .onChange(of: centered) { _, id in
            if let id { selection.id = id }
            if playPendingItemID != nil { playPendingItemID = nil }
        }
        .onDisappear { playPendingItemID = nil }
        .task(id: ambientSource) { await loadAmbient() }
    }

    // MARK: Track

    private var track: some View {
        let pitch = coverWidth + spacing
        let width = trackWidth
        let still = reduceMotion
        return ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: spacing) {
                    ForEach(entries) { entry in
                        let selected = entry.id == (centered ?? ids.first)
                        HomeGalleryCover(item: entry.item, width: coverWidth, height: coverHeight,
                                         selected: selected, focused: selected && trackFocused)
                            .visualEffect { content, proxy in
                                let frame = proxy.frame(in: .scrollView(axis: .horizontal))
                                let distance = pitch > 0 && width > 0 ? Double((frame.midX - width / 2) / pitch) : 0
                                let effect = HomeGalleryDepth.effect(distance: distance, reduceMotion: still)
                                return content
                                    .scaleEffect(effect.scale)
                                    .rotation3DEffect(.degrees(effect.turn), axis: (x: 0, y: 1, z: 0), perspective: 0.7)
                                    .opacity(effect.opacity)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { tap(entry) }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(entry.item.name)
                            .accessibilityHint(selected ? "Opens details" : "Selects this title")
                            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction { tap(entry) }
                            .id(entry.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.never)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $centered, anchor: .center)
            .contentMargins(.horizontal, max(0, (trackWidth - coverWidth) / 2), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { trackWidth = $0 }
            .onChange(of: trackWidth) { _, _ in
                // The margins that centre a cover depend on the width; re-centre
                // the selected cover when it is first known or the window resizes.
                // Never on scroll, so a fling is never fought.
                if let centered { reader.scrollTo(centered, anchor: .center) }
            }
        }
        .focusable()
        .focused($trackFocused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { move(-1) ? .handled : .ignored }
        .onKeyPress(.rightArrow) { move(1) ? .handled : .ignored }
        .onKeyPress(.return) {
            guard let item = currentItem else { return .ignored }
            onOpenDetails(item)
            return .handled
        }
        .onKeyPress(.space) {
            guard let item = currentItem else { return .ignored }
            play(item)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Featured titles")
        .accessibilityValue(currentItem.map { "\($0.name), \(currentIndex + 1) of \(entries.count)" } ?? "")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: _ = move(1)
            case .decrement: _ = move(-1)
            @unknown default: break
            }
        }
    }

    // MARK: Selected title

    private func selectedDetails(_ item: MediaItem) -> some View {
        VStack(spacing: 8) {
            Text(item.name)
                .jbs(26, .semibold)
                .tracking(-0.3)
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 640)
                .accessibilityAddTraits(.isHeader)
            HeroFacts(item: item)
            actions(item)
                .padding(.top, 10)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, HeroMetrics.leading)
    }

    private func actions(_ item: MediaItem) -> some View {
        let label = playLabel(for: item, progress: HomeHeroProgress.progress(for: item, entries: history.entries))
        let saved = library.isSaved(id: item.id, type: item.type.rawValue)
        return FGlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                Droplet(icon: "chevron.left", size: 36, accessibilityTitle: "Previous featured title") { _ = move(-1) }
                    .disabled(currentIndex == 0)
                Droplet(icon: saved ? "bookmark.fill" : "bookmark", size: 48,
                        accessibilityTitle: saved ? "Remove \(item.name) from library" : "Add \(item.name) to library") {
                    _ = library.toggle(item)
                }
                .burst(when: saved)
                PlayCapsule(
                    title: label.title,
                    sub: label.subtitle,
                    progress: label.fraction,
                    isLoading: playPendingItemID == item.id,
                    accessibilityTitle: "\(label.title) \(item.name)",
                    action: { play(item) }
                )
                Droplet(icon: "info.circle", size: 48, accessibilityTitle: "Details for \(item.name)") {
                    onOpenDetails(item)
                }
                Droplet(icon: "chevron.right", size: 36, accessibilityTitle: "Next featured title") { _ = move(1) }
                    .disabled(currentIndex >= entries.count - 1)
            }
        }
    }

    // MARK: Actions

    private func tap(_ entry: HomeHeroEntry) {
        if entry.id == centered {
            onOpenDetails(entry.item)
        } else {
            withAnimation(reduceMotion ? nil : Motion.sheet) { centered = entry.id }
        }
    }

    @discardableResult
    private func move(_ offset: Int) -> Bool {
        let next = HomeGalleryDepth.step(from: currentIndex, by: offset, count: ids.count)
        guard ids.indices.contains(next), next != currentIndex else { return false }
        withAnimation(reduceMotion ? nil : Motion.sheet) { centered = ids[next] }
        return true
    }

    private func play(_ item: MediaItem) {
        // Same guard as Classic: a second press cannot push a duplicate page.
        guard playPendingItemID == nil else { return }
        playPendingItemID = item.id
        onPlay(item)
    }

    // MARK: Ambient wash

    /// Only while Home is the visible, active screen.
    private var ambientSource: URL? {
        guard screenIsActive, scenePhase == .active, let item = currentItem else { return nil }
        return (item.poster ?? item.background).flatMap(URL.init(string:))
    }

    private func loadAmbient() async {
        guard let url = ambientSource, ambient?.id != url else { return }
        // A trackpad fling passes several covers; colour the page for the one
        // it settles on, not every cover on the way.
        do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        let size = CGSize(width: coverWidth, height: coverHeight)
        guard let box = await ImagePipeline.shared.imageBox(for: url, targetSize: size, scale: displayScale),
              !Task.isCancelled else { return }
        let image = await Task.detached(priority: .utility) {
            ArtBackdrop<EmptyView>.makeAmbient(box.image)
        }.value
        guard !Task.isCancelled, let image else { return }
        ambient = AmbientArt(id: url, image: image)
    }
}

/// One poster on the Gallery track. Real artwork only: the poster, else the
/// title's own backdrop cropped to the frame; a flat surface while it loads.
private struct HomeGalleryCover: View {
    let item: MediaItem
    let width: CGFloat
    let height: CGFloat
    let selected: Bool
    let focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        CachedImage(url: (item.poster ?? item.background).flatMap(URL.init(string:)),
                    targetSize: CGSize(width: width, height: height)) {
            HomeShimmer(corner: Radius.card)
        } failure: {
            ZStack {
                HomeShimmer(corner: Radius.card)
                Text(item.name)
                    .jbs(15, .semibold)
                    .foregroundStyle(Theme.ink2)
                    .multilineTextAlignment(.center)
                    .padding(16)
            }
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Theme.ink.opacity(selected ? 0.18 : 0.08), lineWidth: 1) }
        .fFocusRing(shape, isFocused: focused)
    }
}
