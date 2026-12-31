import AppKit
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
// Input: horizontal swipes and mouse drags turn the track. Vertical scrolling
// passes through to Home. Clicks select a side cover or open the
// selected one, and ← → / Return / Space work when the track has focus. No
// timers: nothing advances on its own, and a hidden Home does no work.

extension ControlPreheat {
    /// Gallery and Discover both navigate to Details with autoPlay enabled.
    /// Resume bypasses manual source selection, but a fresh Play does not.
    static func hero(_ item: MediaItem, history: [WatchHistoryEntry], shelf: [WatchHistoryEntry],
                     enabled: Bool, shuffle: Bool, autoplay: StreamAutoplayMode,
                     on surface: String, scope: PlaybackSourceAttempt.Scope) -> Self? {
        guard enabled, !shuffle else { return nil }
        let control = surface + "/" + HomeHeroEntry.id(for: item)
        let candidate = home(item, history: history, shelf: shelf, on: control, scope: scope)
        if autoplay == .manual, case let .playback(intent) = candidate.destination, case .play = intent.action {
            return details(item, on: control)
        }
        return candidate
    }
}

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
    @VisibleArtworkRevision private var revision
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var library = LibraryStore.shared

    @State private var cursor: Int?
    @State private var ambient: AmbientArt?
    @State private var playPendingItemID: String?
    @FocusState private var trackFocused: Bool

    private var ids: [String] { entries.map(\.id) }
    private var position: Int { cursor ?? selection.index(in: ids) ?? 0 }
    private var currentIndex: Int { GalleryTrack.index(position, count: entries.count) }
    private var currentItem: MediaItem? { entries.isEmpty ? nil : entries[min(currentIndex, entries.count - 1)].item }
    private var coverHeight: CGFloat { CGFloat(HomeGalleryDepth.coverHeight(heroHeight: Double(height))) }
    private var coverWidth: CGFloat { CGFloat(HomeGalleryDepth.coverWidth(heroHeight: Double(height))) }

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
        .preference(key: AmbientArtKey.self, value: revision == nil ? nil : ambient)
        .artContext(!entries.isEmpty)
        .onAppear { restoreSelection() }
        .onChange(of: ids) { _, _ in restoreSelection() }
        .onChange(of: revision) { _, _ in ambient = nil }
        .onDisappear { playPendingItemID = nil }
        .task(id: ambientRequest) { await loadAmbient() }
    }

    // MARK: Track

    private var track: some View {
        GalleryPosters(entries: entries, position: position, width: coverWidth, height: coverHeight,
                       focused: trackFocused, active: screenIsActive, reduceMotion: reduceMotion,
                       move: { _ = move($0) }, open: onOpenDetails)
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
                    .disabled(entries.count < 3 && currentIndex == 0)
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
                .preheatTarget(playPreheat(for: item))
                Droplet(icon: "info.circle", size: 48, accessibilityTitle: "Details for \(item.name)") {
                    onOpenDetails(item)
                }
                Droplet(icon: "chevron.right", size: 36, accessibilityTitle: "Next featured title") { _ = move(1) }
                    .disabled(entries.count < 3 && currentIndex >= entries.count - 1)
            }
        }
    }

    // MARK: Actions

    private func playPreheat(for item: MediaItem) -> ControlPreheat? {
        let shelf = Settings.shared.home.showContinueWatching ? history.continueWatching : []
        // Home mounts Gallery only outside the desktop layout that supports shuffle.
        return ControlPreheat.hero(item, history: history.entries, shelf: shelf, enabled: playPendingItemID == nil,
            shuffle: false, autoplay: Settings.shared.streamSelection.preheatAutoplayMode,
            on: "home-gallery", scope: .current)
    }

    private func restoreSelection() {
        let index = selection.index(in: ids) ?? 0
        cursor = index
        selection.id = ids.indices.contains(index) ? ids[index] : nil
        playPendingItemID = nil
    }

    @discardableResult
    private func move(_ offset: Int) -> Bool {
        let next = GalleryTrack.target(from: position, by: offset, count: entries.count)
        let index = GalleryTrack.index(next, count: entries.count)
        guard entries.indices.contains(index), index != currentIndex else { return false }
        selection.id = entries[index].id
        playPendingItemID = nil
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.29, extraBounce: 0)) { cursor = next }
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
    private var ambientRequest: DirectArtworkRequest? {
        guard screenIsActive, scenePhase == .active || SnapshotHarness.isActive, let item = currentItem else { return nil }
        return DirectArtworkRequest((item.poster ?? item.background).flatMap(URL.init(string:)), revision: revision)
    }

    private func loadAmbient() async {
        guard let request = ambientRequest, request.isCurrent, ambient?.id != request.url else { return }
        // A trackpad fling passes several covers; colour the page for the one
        // it settles on, not every cover on the way.
        do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        let size = CGSize(width: coverWidth, height: coverHeight)
        guard request.isCurrent,
              let box = await ImagePipeline.shared.imageBox(for: request.url, targetSize: size, scale: displayScale),
              request.isCurrent else { return }
        let image = await Task.detached(priority: .utility) {
            ArtBackdrop<EmptyView>.makeAmbient(box.image)
        }.value
        guard request.isCurrent, let image else { return }
        ambient = AmbientArt(id: request.url, image: image)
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


/// Keep dragging local to the small set of covers. The metadata, history,
/// playback buttons and the entire Home grid stay out of per-pixel updates.
private struct GalleryPosters: View {
    let entries: [HomeHeroEntry]
    let position: Int
    let width: CGFloat
    let height: CGFloat
    let focused: Bool
    let active: Bool
    let reduceMotion: Bool
    let move: (Int) -> Void
    let open: (MediaItem) -> Void

    @GestureState private var translation: CGFloat = 0
    @Environment(\.homeScrollActivity) private var activity
    private var pitch: CGFloat { max(1, width * 0.944) }

    var body: some View {
        ZStack {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                let distance = GalleryTrack.distance(Double(index - position), count: entries.count)
                let selected = distance == 0
                let relative = Double(index - position) + Double(translation / pitch)
                let pose = GalleryTrack.pose(offset: relative, count: entries.count, reduceMotion: reduceMotion)
                HomeGalleryCover(item: entry.item, width: width, height: height,
                                 selected: selected, focused: selected && focused)
                    .contentShape(Rectangle())
                    .onTapGesture { selected ? open(entry.item) : move(Int(distance)) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(entry.item.name)
                    .accessibilityHint(selected ? "Opens details" : "Selects this title")
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { selected ? open(entry.item) : move(Int(distance)) }
                    .modifier(GalleryProjection(relative: relative, count: entries.count, width: width,
                                                reduceMotion: reduceMotion))
                    .allowsHitTesting(pose.opacity > 0.1)
                    .accessibilityHidden(pose.opacity < 0.1)
                    .zIndex(1 - abs(distance))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .contentShape(Rectangle())
        .simultaneousGesture(drag)
        .overlay {
            if active && entries.count > 1 { GalleryWheel(move: move) }
        }
        .animation(reduceMotion || translation != 0 ? nil : .snappy(duration: 0.29, extraBounce: 0),
                   value: translation == 0)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .local)
            .onChanged { _ in activity?.directInput() }
            .updating($translation) { event, amount, transaction in
                guard !reduceMotion, entries.count > 1, abs(event.translation.width) > abs(event.translation.height) else { return }
                transaction.animation = nil
                let movingPastEnd = entries.count == 2
                    && ((position == 0 && event.translation.width > 0) || (position == 1 && event.translation.width < 0))
                amount = event.translation.width * (movingPastEnd ? 0.15 : 1)
            }
            .onEnded { event in
                guard abs(event.translation.width) > abs(event.translation.height) else { return }
                move(GalleryTrack.release(translation: event.translation.width,
                                          predicted: event.predictedEndTranslation.width, pitch: pitch))
            }
    }
}

/// Animate the unwrapped travel. Interpolating an x offset instead would
/// send a jacket across the front when it wraps around the back.
private struct GalleryProjection: AnimatableModifier {
    var relative: Double
    let count: Int
    let width: CGFloat
    let reduceMotion: Bool
    var animatableData: Double {
        get { relative }
        set { relative = newValue }
    }

    func body(content: Content) -> some View {
        let pose = GalleryTrack.pose(offset: relative, count: count, reduceMotion: reduceMotion)
        return content
            .scaleEffect(pose.scale)
            .rotation3DEffect(.degrees(pose.turn), axis: (x: 0, y: 1, z: 0), perspective: 0.42)
            .opacity(pose.opacity)
            .offset(x: pose.x * width)
    }
}

/// Only the pointer above this strip can turn it. AppKit continues to route
/// vertical wheel events, normal clicks, drags and keyboard focus to Home.
private struct GalleryWheel: NSViewRepresentable {
    let move: (Int) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        view.move = move
        view.activity = context.environment.homeScrollActivity
    }

    final class Surface: NSView {
        var move: ((Int) -> Void)?
        weak var activity: HomeScrollActivity?
        private var lastScroll: TimeInterval?
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .scrollWheel,
                  abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else { return nil }
            return super.hitTest(point)
        }

        override func scrollWheel(with event: NSEvent) {
            activity?.scrollWheel(event)
            let dx = event.scrollingDeltaX
            guard abs(dx) > abs(event.scrollingDeltaY), !event.modifierFlags.contains(.control) else {
                super.scrollWheel(with: event)
                return
            }
            guard event.momentumPhase.isEmpty, !event.hasPreciseScrollingDeltas || abs(dx) > 2 else { return }
            let advance = lastScroll.map { event.timestamp - $0 > 0.145 } ?? true
            lastScroll = event.timestamp
            if advance || event.phase.contains(.began) { move?(dx < 0 ? 1 : -1) }
        }
    }
}
