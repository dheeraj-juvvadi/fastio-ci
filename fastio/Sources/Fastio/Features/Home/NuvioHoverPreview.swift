// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// HomePosterHoverPreview.kt. See fastio/Notices/NuvioDesktop.
import AppKit
import Combine
import FastioRecsBridge
import Observation
import SwiftUI

struct NuvioHoverGeometry {
    let viewport: CGSize
    let scale: CGFloat
    private var margin: CGFloat { 16 * scale }
    var width: CGFloat { min(420 * scale, max(1, viewport.width - 2 * margin)) }

    func origin(anchor: CGRect, height: CGFloat) -> CGPoint {
        let maxX = max(margin, viewport.width - width - margin)
        let maxY = max(margin, viewport.height - height - margin)
        return CGPoint(x: min(maxX, max(margin, anchor.midX - width / 2)),
                       y: min(maxY, max(margin, anchor.minY - 24 * scale)))
    }

    static func metadata(_ item: MediaItem) -> String {
        let type = item.type.rawValue
        var parts = [type.prefix(1).uppercased() + type.dropFirst()]
        if let release = homeFormatRelease(item.releaseInfo, year: item.year), !release.isEmpty {
            parts.append(release)
        }
        if let rating = item.rating, rating.isFinite && rating > 0 {
            parts.append(String(format: "IMDb %.1f", rating))
        }
        return parts.joined(separator: " • ")
    }
}

extension EnvironmentValues {
    @Entry var nuvioHover: NuvioHoverPresenter? = nil
}

/// One popup per window. The poster may be clipped inside a shelf, but the
/// popup is laid out above that shelf and receives pointer events itself.
@MainActor @Observable
final class NuvioHoverPresenter {
    struct Request: Identifiable {
        let id: UUID
        let owner: ContinueWatchingMetadata.Owner
        let item: MediaItem
        let anchor: CGRect
        let preferences: PosterHoverPreferences
        let reduced: Bool
        let onOpen: (@MainActor () -> Void)?
        let onWatched: (@MainActor () -> Void)?
        let onLibrary: (@MainActor () -> Void)?
    }

    private static weak var active: NuvioHoverPresenter?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    @ObservationIgnored private var anchor: UUID?
    @ObservationIgnored private var insidePopup = false
    private(set) var showing: Request?

    static func dismiss(in window: NSWindow?) {
        guard let active, window == nil || active.window === window else { return }
        active.cancel()
    }

    func enter(_ request: Request, in window: NSWindow,
               eligible: @escaping @MainActor () -> Bool = { true }) {
        guard request.preferences.enabled, request.owner == .current, request.owner.profile != nil,
              !SnapshotHarness.isActive, eligible() else { return }
        if Self.active !== self { Self.active?.cancel() }
        // Re-entering the source while crossing the popup's edge must keep
        // both its dwell and any trailer already playing.
        if let showing, showing.owner == request.owner, self.window === window,
           showing.item.id == request.item.id, showing.item.type == request.item.type,
           showing.preferences == request.preferences, showing.reduced == request.reduced,
           showing.anchor.intersects(request.anchor) {
            closeTask?.cancel()
            closeTask = nil
            anchor = request.id
            return
        }
        cancel()
        Self.active = self
        self.window = window
        anchor = request.id
        PosterHoverSession.shared.begin(request.id, item: request.item,
                                        preferences: request.preferences, reduceMotion: request.reduced,
                                        desktop: true) { [weak self] in
            guard let self, anchor == request.id else { return }
            guard eligible(), request.owner == .current, self.window?.isKeyWindow == true,
                  self.window?.attachedSheet == nil else {
                cancel()
                return
            }
            withAnimation(NuvioDesktop.standard(260, reduced: request.reduced)) { self.showing = request }
        }
    }

    func leave(_ id: UUID) {
        guard anchor == id else { return }
        guard let showing else {
            cancel()
            return
        }
        anchor = nil
        scheduleClose(showing.id)
    }

    func hover(_ value: Bool, id: UUID) {
        guard showing?.id == id else { return }
        insidePopup = value
        closeTask?.cancel()
        if !value { scheduleClose(id) }
    }

    private func scheduleClose(_ id: UUID) {
        guard !insidePopup, anchor == nil else { return }
        closeTask?.cancel()
        closeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard let self, !insidePopup, anchor == nil, let request = showing, request.id == id else { return }
            withAnimation(NuvioDesktop.tween(170, reduced: request.reduced)) { self.cancel() }
        }
    }

    func cancel() {
        let id = showing?.id ?? anchor
        closeTask?.cancel()
        closeTask = nil
        insidePopup = false
        anchor = nil
        window = nil
        if showing != nil { showing = nil }
        if Self.active === self { Self.active = nil }
        if let id { PosterHoverSession.shared.leave(id) }
    }

    func perform(_ request: Request, dismiss: Bool = false, _ action: @MainActor () -> Void) {
        guard showing?.id == request.id, !SnapshotHarness.isActive else { return }
        guard request.owner == .current, request.owner.profile != nil else {
            cancel()
            return
        }
        if dismiss { cancel() }
        action()
    }

    func preview() {
        guard SnapshotHarness.isActive else { return }
        showing = Request(id: UUID(), owner: .current, item: SnapshotHarness.movie,
                          anchor: CGRect(x: 348, y: 425, width: 126, height: 186),
                          preferences: .init(), reduced: true, onOpen: {}, onWatched: nil, onLibrary: nil)
    }
}

/// Instantiated only while the source card is under the pointer. Capture
/// the position after layout so even AppKit-backed shelves use the real rect.
struct NuvioHoverAnchor: NSViewRepresentable {
    let presenter: NuvioHoverPresenter
    let item: MediaItem
    let preferences: PosterHoverPreferences
    let reduced: Bool
    let onOpen: (@MainActor () -> Void)?
    let onWatched: (@MainActor () -> Void)?
    let onLibrary: (@MainActor () -> Void)?

    final class Anchor: NSView {
        var model: NuvioHoverAnchor?
        weak var activity: HomeScrollActivity?
        private var id: UUID?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { end() } else { start() }
        }

        private func eligible(_ token: UUID) -> Bool {
            guard id == token, let window, !visibleRect.isEmpty, !isHiddenOrHasHiddenAncestor else { return false }
            guard let activity else { return true }
            guard !activity.moving, !NuvioInputState.shared.keyboard else { return false }
            return visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }

        func start() {
            guard id == nil, model != nil, window != nil, activity?.moving != true else { return }
            let next = UUID()
            id = next
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, let model, self.eligible(next), let window, let root = window.contentView else { return }
                let box = convert(bounds, to: root)
                let y = root.isFlipped ? box.minY : root.bounds.maxY - box.maxY
                let rect = CGRect(x: box.minX, y: y, width: box.width, height: box.height)
                let request = NuvioHoverPresenter.Request(
                    id: next, owner: .current, item: model.item, anchor: rect,
                    preferences: model.preferences, reduced: model.reduced,
                    onOpen: model.onOpen, onWatched: model.onWatched, onLibrary: model.onLibrary)
                model.presenter.enter(request, in: window) { [weak self] in self?.eligible(next) == true }
            }
        }

        func end() {
            guard let id, let presenter = model?.presenter else { return }
            self.id = nil
            Task { @MainActor [weak presenter] in presenter?.leave(id) }
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.activity = context.environment.homeScrollActivity
        view.model = self
        if view.activity?.moving == true { view.end() }
        else { view.start() }
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.end()
        view.activity = nil
        view.model = nil
    }
}

private struct NuvioHoverPlacement: Layout {
    let anchor: CGRect
    let scale: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let geometry = NuvioHoverGeometry(viewport: bounds.size, scale: scale)
        for card in subviews {
            let proposal = ProposedViewSize(width: geometry.width, height: nil)
            let height = card.sizeThatFits(proposal).height
            let point = geometry.origin(anchor: anchor, height: height)
            card.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                       anchor: .topLeading, proposal: proposal)
        }
    }
}

private struct NuvioHoverSlide: GeometryEffect {
    var animatableData: CGFloat
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 0, y: size.height * animatableData))
    }
}

struct NuvioHoverLayer: View {
    let presenter: NuvioHoverPresenter
    let scale: CGFloat
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NuvioHoverPlacement(anchor: presenter.showing?.anchor ?? .zero, scale: scale) {
            if let request = presenter.showing {
                NuvioHoverCard(request: request, presenter: presenter, scale: scale)
                    .id(request.id)
                    .transition(request.reduced ? .identity : transition)
                    .background { notifications }
            }
        }
    }

    private var notifications: some View {
        Color.clear.allowsHitTesting(false)
            .onChange(of: phase) { _, value in if value != .active { presenter.cancel() } }
            .onReceive(PlayerBridge.shared.$state.map(\.isActive).removeDuplicates()) { active in
                if active { presenter.cancel() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification)) { note in
                NuvioHoverPresenter.dismiss(in: note.object as? NSWindow)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                NuvioHoverPresenter.dismiss(in: note.object as? NSWindow)
            }
    }

    private var transition: AnyTransition {
        func slide(_ denominator: CGFloat) -> AnyTransition {
            .modifier(active: NuvioHoverSlide(animatableData: 1 / denominator),
                      identity: NuvioHoverSlide(animatableData: 0))
        }
        let intro = AnyTransition.opacity.combined(with: slide(18))
            .animation(.timingCurve(0, 0, 0, 1, duration: 0.26))
            .combined(with: .scale(scale: 0.9).animation(NuvioDesktop.standard(260)))
        let outro = AnyTransition.opacity.combined(with: slide(32)).combined(with: .scale(scale: 0.97))
        return .asymmetric(insertion: intro, removal: outro)
    }
}

private struct NuvioHoverCard: View {
    let request: NuvioHoverPresenter.Request
    let presenter: NuvioHoverPresenter
    let scale: CGFloat
    @ObservedObject private var session = PosterHoverSession.shared
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var watchedStore = WatchedStore.shared
    @State private var hovered = false
    private var item: MediaItem { request.item }
    private var saved: Bool { library.isSaved(id: item.id, type: item.type.rawValue) }
    private var watched: Bool {
        if let index = NuvioPosterMembership.shared.index {
            return index.marker(for: item, showLibrary: false) == .watched
        }
        return watchedStore.isPosterWatched(id: item.id, type: item.type.rawValue)
    }
    private var video: String? {
        guard let state = session.presentation, state.owner == request.id else { return nil }
        return state.videoID
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16 * scale, style: .circular)
        VStack(alignment: .leading, spacing: 0) {
            banner
                .contentShape(Rectangle())
                .onTapGesture(perform: open)
            VStack(alignment: .leading, spacing: 10 * scale) {
                details.contentShape(Rectangle()).onTapGesture(perform: open)
                if request.onOpen != nil {
                    Spacer().frame(height: 2 * scale)
                    actions
                }
            }
            .padding(.horizontal, 18 * scale).padding(.top, 14 * scale).padding(.bottom, 18 * scale)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.canvas, in: shape)
        .clipShape(shape).contentShape(shape)
        .overlay { shape.strokeBorder(Theme.ink.opacity(0.16), lineWidth: scale).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.54), radius: 24 * scale, y: 10 * scale)
        .nuvioSecondary(hovered: hovered, focused: false, radius: 16 * scale) {
            .poster(item, landscape: true)
        }
        .onHover { inside in
            hovered = inside
            presenter.hover(inside, id: request.id)
        }
        .accessibilityElement(children: .contain)
    }

    private func open() {
        if let action = request.onOpen { presenter.perform(request, dismiss: true, action) }
    }

    private func completed() {
        guard request.owner == .current, session.presentation?.owner == request.id,
              !SnapshotHarness.isActive, let media = RecsMedia(item: item) else { return }
        ForYouHost.shared.record(.preview, media: media)
    }

    private var banner: some View {
        Theme.surface.aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                let size = CGSize(width: 420 * scale, height: 420 * scale * 9 / 16)
                CachedImage(url: (item.background ?? item.poster).flatMap(URL.init(string:)),
                            targetSize: size, diskOnly: SnapshotHarness.isActive) {
                    Color.clear
                } failure: { Color.clear }
                if let video {
                    HomeTrailerPlayer(videoID: video, muted: !request.preferences.sound,
                                      startSeconds: request.preferences.start, onCompleted: completed) {
                        session.finishTrailer(request.id)
                    }
                    .allowsHitTesting(false)
                }
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: Theme.canvas.opacity(0.08), location: 0.58),
                    .init(color: Theme.canvas.opacity(0.94), location: 1)
                ], startPoint: .top, endPoint: .bottom).allowsHitTesting(false)
            }
            .clipped()
            .overlay(alignment: .bottomLeading) { branding }
            .overlay(alignment: .topTrailing) {
                if watched {
                    Image(systemName: "checkmark").font(.system(size: 10 * scale, weight: .bold))
                        .foregroundStyle(Theme.palette.onSecondary).frame(width: 20 * scale, height: 20 * scale)
                        .background(Theme.accentFill, in: Circle()).padding(10 * scale)
                        .accessibilityLabel(NuvioText.string("Watched"))
                }
            }
    }

    private var title: some View {
        Text(item.name).font(NuvioDesktop.font(24 * scale, .bold)).foregroundStyle(Theme.ink)
            .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var branding: some View {
        if let logo = item.logo.flatMap(URL.init(string:)) {
            let size = CGSize(width: 180 * scale, height: 52 * scale)
            CachedImage(url: logo, contentMode: .fit, targetSize: size, diskOnly: SnapshotHarness.isActive) {
                Color.clear
            } failure: { title }
            .frame(width: size.width, height: size.height, alignment: .leading)
            .padding(.leading, 18 * scale).padding(.bottom, 14 * scale)
        } else {
            title.padding(.horizontal, 18 * scale).padding(.bottom, 16 * scale)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10 * scale) {
            Text(NuvioHoverGeometry.metadata(item))
                .font(NuvioDesktop.font(14 * scale, .semibold)).foregroundStyle(Theme.ink2).lineLimit(1)
            if let genres = item.genres?.prefix(3).joined(separator: " • "), !genres.isEmpty {
                Text(genres).font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.ink3).lineLimit(1)
            }
            if let description = item.description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(description).font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.ink)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actions: some View {
        HStack(spacing: 10 * scale) {
            Button(action: open) {
                HStack(spacing: 8 * scale) {
                    Text(NuvioText.string("View Details")).font(NuvioDesktop.font(14 * scale, .semibold)).lineLimit(1)
                    Image(systemName: "arrow.forward").font(.system(size: 16 * scale, weight: .medium))
                }
                .foregroundStyle(Theme.palette.onSecondary)
                .padding(.horizontal, 16 * scale).frame(maxWidth: .infinity).frame(height: 40 * scale)
                .background(Theme.accentFill, in: RoundedRectangle(cornerRadius: 16 * scale, style: .circular))
            }
            .buttonStyle(.plain).focusable(false)
            icon(watched ? "checkmark.circle.fill" : "checkmark.circle", active: watched,
                 title: watched ? "Mark as unwatched" : "Mark as watched") {
                presenter.perform(request) {
                    if let action = request.onWatched { action() }
                    else if watched { watchedStore.unmark(item) }
                    else { watchedStore.mark(item) }
                }
            }
            icon(saved ? "checkmark" : "plus", active: saved,
                 title: saved ? "Remove from library" : "Add to library") {
                presenter.perform(request) {
                    if let action = request.onLibrary { action() } else { _ = library.toggle(item) }
                }
            }
        }
    }

    private func icon(_ symbol: String, active: Bool, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 20 * scale, weight: .medium))
                .foregroundStyle(active ? Theme.accent : Theme.ink)
                .frame(width: 40 * scale, height: 40 * scale)
                .background(Theme.raised, in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain).focusable(false)
        .help(NuvioText.string(title)).accessibilityLabel(NuvioText.string(title))
    }
}
