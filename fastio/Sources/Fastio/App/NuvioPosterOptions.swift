// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// MainAppContent.kt, PosterZoomActionOverlay.kt and DisintegrationEffect.kt.
// See fastio/Notices/NuvioDesktop.
import AppKit
import SwiftUI

struct NuvioOptionGeometry: Equatable {
    let size: CGSize
    let menuWidth: CGFloat

    init(viewport: CGSize, source: CGSize, scale: CGFloat, actions: Int) {
        let ratio = source.height > 0 ? source.width / source.height : 0.675
        let aspect = ratio.isFinite ? max(0.35, min(2.4, ratio)) : 0.675
        let width = viewport.width * (aspect >= 1 ? 0.8 : 0.6)
        let room = max(32 * scale, viewport.height - (118 + CGFloat(actions) * 53) * scale)
        let height = max(1, min(width / aspect, viewport.height * 0.44, room))
        size = CGSize(width: height * aspect, height: height)
        menuWidth = max(1, min(280 * scale, viewport.width - 48 * scale))
    }
}

/// Keep the target and each command stable while the overlay is on screen.
/// A profile switch or account change invalidates the entire command list.
@MainActor
struct NuvioPosterOptions: Identifiable {
    struct Action {
        let label: String
        let symbol: String
        var destructive = false
        let perform: @MainActor () -> Void

        static func library(_ saved: Bool, perform: @escaping @MainActor () -> Void) -> Self {
            .init(label: saved ? "Remove from library" : "Add to library", symbol: saved ? "trash" : "plus",
                  destructive: saved, perform: perform)
        }

        static func watched(_ watched: Bool, perform: @escaping @MainActor () -> Void) -> Self {
            .init(label: watched ? "Mark as unwatched" : "Mark as watched",
                  symbol: watched ? "checkmark.circle.fill" : "checkmark.circle", perform: perform)
        }
    }

    let id = UUID()
    let owner = ContinueWatchingMetadata.Owner.current
    let title: String
    let subtitle: String?
    let image: String?
    var marker: NuvioPosterMarker? = nil
    var blur = false
    var diskOnly = false
    var source = CGRect.zero
    var radius: CGFloat = 12
    let actions: [Action]

    static func poster(_ item: MediaItem, landscape: Bool, diskOnly: Bool = false) -> Self {
        let saved = LibraryStore.shared.isSaved(id: item.id, type: item.type.rawValue)
        let watched = NuvioPosterMembership.shared.index?.marker(for: item, showLibrary: false) == .watched
            || WatchedStore.shared.isPosterWatched(id: item.id, type: item.type.rawValue)
        return Self(title: item.name, subtitle: homeFormatRelease(item.releaseInfo, year: item.year)
                    ?? libraryDisplayTitle(item.type.rawValue),
                    image: landscape ? item.background ?? item.poster : item.poster ?? item.background,
                    marker: watched ? .watched : (saved ? .library : nil), diskOnly: diskOnly,
                    actions: [
                        .library(saved) {
                            // Apply the frozen intent once even if sync changed membership during the animation.
                            if saved { LibraryStore.shared.remove(id: item.id, type: item.type.rawValue) }
                            else if !LibraryStore.shared.isSaved(id: item.id, type: item.type.rawValue) {
                                LibraryStore.shared.save(item)
                            }
                        },
                        .watched(watched) {
                            if watched { WatchedStore.shared.unmark(item) }
                            else { WatchedStore.shared.mark(item) }
                        }
                    ])
    }
}

@Observable @MainActor
final class NuvioOptionPresenter {
    private(set) var request: NuvioPosterOptions?

    @discardableResult
    func present(_ options: NuvioPosterOptions, from view: NSView, size: CGSize?, radius: CGFloat) -> Bool {
        guard request == nil, !options.actions.isEmpty, options.owner == .current, options.owner.profile != nil,
              let root = view.window?.contentView, !view.visibleRect.isEmpty else { return false }
        var prepared = options
        let bounds = view.convert(CGRect(origin: .zero, size: size ?? view.bounds.size), to: root)
        let y = root.isFlipped ? bounds.minY : root.bounds.maxY - bounds.maxY
        prepared.source = CGRect(x: bounds.minX, y: y, width: bounds.width, height: bounds.height)
        prepared.radius = radius
        request = prepared
        return true
    }

    func finish(_ id: UUID, action: Int?) {
        guard let request, request.id == id else { return }
        self.request = nil
        guard let action, request.actions.indices.contains(action), request.owner == .current,
              request.owner.profile != nil, !SnapshotHarness.isActive else { return }
        request.actions[action].perform()
    }

    func cancel() {
        if request != nil { request = nil }
    }

    func preview() {
        guard SnapshotHarness.isActive, request == nil else { return }
        request = .poster(SnapshotHarness.movie, landscape: false, diskOnly: true)
    }
}

extension EnvironmentValues {
    @Entry var nuvioOptions: NuvioOptionPresenter? = nil
}

struct NuvioOptionsHost: ViewModifier {
    let enabled: Bool
    let profile: UUID?
    let tab: AppTab
    let scale: CGFloat
    @State private var presenter = NuvioOptionPresenter()
    @State private var hover = NuvioHoverPresenter()
    @State private var haze = false
    @Environment(\.accessibilityReduceTransparency) private var opaque

    func body(content: Content) -> some View {
        let current = enabled ? presenter.request : nil
        content
            .overlay {
                if enabled, current == nil { NuvioHoverLayer(presenter: hover, scale: scale) }
            }
            .environment(\.nuvioHover, enabled ? hover : nil)
            .environment(\.nuvioOptions, enabled ? presenter : nil)
            .blur(radius: current != nil && haze && !opaque ? 36 * scale : 0)
            .disabled(current != nil)
            .accessibilityHidden(current != nil)
            .overlay {
                if let current {
                    NuvioPosterOverlay(options: current, scale: scale, presenter: presenter, haze: $haze)
                        .id(current.id)
                }
            }
            .overlayPreferenceValue(NuvioControllerContextKey.self) { context in
                if enabled {
                    NuvioControllerHints(tab: tab, context: current == nil ? context : .modal, scale: scale)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: current?.id) { _, id in
                if id == nil && haze { haze = false }
                if id != nil { hover.cancel() }
            }
            .onChange(of: enabled) { _, _ in reset() }
            .onChange(of: profile) { _, _ in reset() }
            .onChange(of: tab) { _, _ in reset() }
            .onDisappear { reset() }
            .task {
                guard enabled, tab != .settings, SnapshotHarness.isActive else { return }
                let flags = ProcessInfo.processInfo.environment
                if flags["FASTIO_SNAPSHOT_POSTER_OPTIONS"] == "1" { presenter.preview() }
                else if flags["FASTIO_SNAPSHOT_HOVER"] == "1" { hover.preview() }
            }
    }

    private func reset() {
        presenter.cancel()
        hover.cancel()
    }
}

/// Only the actual hover or keyboard target mounts an anchor. The existing
/// app-local event monitor can then resolve Shift-F10 or a secondary click
/// without a geometry reader, a tap gesture, or an event monitor on each card.
struct NuvioOptionAnchor: NSViewRepresentable {
    let hovered: Bool
    let focused: Bool
    let size: CGSize?
    let radius: CGFloat
    let options: @MainActor () -> NuvioPosterOptions
    let presenter: NuvioOptionPresenter

    final class Anchor: NSView {
        static weak var hover: Anchor?
        static weak var focus: Anchor?
        var model: NuvioOptionAnchor?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        func set(_ model: NuvioOptionAnchor?) {
            self.model = model
            if model?.hovered == true { Self.hover = self }
            else if Self.hover === self { Self.hover = nil }
            if model?.focused == true { Self.focus = self }
            else if Self.focus === self { Self.focus = nil }
        }
    }

    static func isKeyboardOptions(code: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        if !flags.intersection([.option, .command, .control]).isEmpty { return false }
        return code == 110 || (code == 109 && flags.contains(.shift))
    }

    static func handle(_ event: NSEvent) -> Bool {
        guard event.type != .mouseMoved else { return false }
        let keyboard = event.type == .keyDown
        if keyboard {
            guard isKeyboardOptions(code: event.keyCode, flags: event.modifierFlags),
                  (event.window?.firstResponder as? NSTextView)?.isEditable != true else { return false }
        } else {
            // Option-click keeps the extended Fastio context menu, including
            // collection and recommendation actions, available in this theme.
            guard !event.modifierFlags.contains(.option), event.type == .rightMouseDown ||
                    (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return false }
        }
        guard let view = keyboard ? Anchor.focus : Anchor.hover, let model = view.model,
              let window = view.window, window === event.window, window === NSApp.keyWindow,
              window.isVisible, !view.isHiddenOrHasHiddenAncestor, model.presenter.request == nil,
              keyboard || view.visibleRect.contains(view.convert(event.locationInWindow, from: nil)) else { return false }
        let result = model.presenter.present(model.options(), from: view, size: model.size, radius: model.radius)
        if result { NuvioInputState.shared.setKeyboard(keyboard) }
        return result
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.set(self) }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.set(nil) }
}

private struct NuvioSecondaryAction: ViewModifier {
    let hovered: Bool
    let focused: Bool
    let size: CGSize?
    let radius: CGFloat
    let options: @MainActor () -> NuvioPosterOptions
    @Environment(\.nuvioOptions) private var presenter
    @Environment(\.screenIsActive) private var active

    func body(content: Content) -> some View {
        content.nuvioControllerContext(focused && active && presenter != nil ? .options : []).background {
            if (hovered || focused), active, let presenter {
                NuvioOptionAnchor(hovered: hovered, focused: focused, size: size, radius: radius,
                                  options: options, presenter: presenter)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

extension View {
    func nuvioSecondary(hovered: Bool, focused: Bool, size: CGSize? = nil, radius: CGFloat = 12,
                        options: @escaping @MainActor () -> NuvioPosterOptions) -> some View {
        modifier(NuvioSecondaryAction(hovered: hovered, focused: focused, size: size,
                                      radius: radius, options: options))
    }
}

private struct NuvioPosterOverlay: View {
    let options: NuvioPosterOptions
    let scale: CGFloat
    let presenter: NuvioOptionPresenter
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @State private var zoom = false
    @Binding var haze: Bool
    @State private var menu = false
    @State private var closing = false
    @State private var ash: CGFloat = 0
    @State private var hover: Int?
    @State private var center = CGPoint.zero
    @FocusState private var focused: Int?

    var body: some View {
        GeometryReader { proxy in
            let metrics = NuvioOptionGeometry(viewport: proxy.size, source: options.source.size, scale: scale,
                                               actions: options.actions.count)
            ZStack {
                Group {
                    if opaque { Theme.canvas }
                    else { Color.black.opacity(0.45) }
                }
                .opacity(haze ? 1 : 0)
                .contentShape(Rectangle())
                .onTapGesture { close() }
                VStack(spacing: 0) {
                    Color.clear.frame(width: metrics.size.width, height: metrics.size.height)
                        .onGeometryChange(for: CGPoint.self) { geometry in
                            let frame = geometry.frame(in: .global)
                            return CGPoint(x: frame.midX, y: frame.midY)
                        } action: { point in
                            if center != point { center = point }
                        }
                        .overlay { preview(metrics) }
                    caption
                        .frame(width: max(metrics.menuWidth, metrics.size.width))
                        .offset(y: menu ? 0 : 10 * scale).opacity(menu ? 1 : 0)
                        .padding(.top, 18 * scale)
                    choices
                        .frame(width: metrics.menuWidth)
                        .opacity(menu ? 1 : 0)
                        .scaleEffect(menu ? 1 : 0.62, anchor: .top)
                        .padding(.top, 14 * scale)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .preferredColorScheme(.dark)
        .accessibilityAddTraits(.isModal)
        .onExitCommand { close() }
        .accessibilityAction(.escape) { close() }
        .task {
            if reduced || SnapshotHarness.isActive {
                zoom = true
                if !haze { haze = true }
                menu = true
                if NuvioInputState.shared.keyboard { focused = 0 }
                return
            }
            await Task.yield()
            guard !Task.isCancelled, !closing else { return }
            withAnimation(NuvioDesktop.standard(260)) { haze = true }
            withAnimation(.interpolatingSpring(stiffness: 340, damping: 2 * sqrt(340))) { zoom = true }
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            guard !closing else { return }
            withAnimation(.interpolatingSpring(stiffness: 420, damping: 1.6 * sqrt(420))) { menu = true }
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            if !closing && NuvioInputState.shared.keyboard { focused = 0 }
        }
    }

    private var caption: some View {
        VStack(spacing: 4 * scale) {
            Text(options.title).font(NuvioDesktop.font(16 * scale, .semibold))
                .foregroundStyle(Theme.ink).lineLimit(2)
            if let text = options.subtitle, !text.isEmpty {
                Text(text).font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.ink3).lineLimit(1)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 12 * scale)
    }

    private var choices: some View {
        VStack(spacing: 0) {
            ForEach(options.actions.indices, id: \.self) { index in
                let action = options.actions[index]
                if index > 0 { Theme.ink.opacity(0.08).frame(height: scale) }
                Button { close(index) } label: {
                    HStack(spacing: 12 * scale) {
                        Text(NuvioText.string(action.label)).font(NuvioDesktop.font(16 * scale).weight(.medium))
                            .lineLimit(1).minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                        Image(systemName: action.symbol).font(.system(size: 17 * scale, weight: .medium))
                            .frame(width: 20 * scale, height: 20 * scale)
                    }
                    .foregroundStyle(action.destructive ? Color(hex: "E36A8A") : Theme.ink)
                    .padding(.horizontal, 18 * scale).padding(.vertical, 16 * scale)
                    .background(hover == index ? Theme.ink.opacity(0.08) : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($focused, equals: index).focusEffectDisabled()
                .fFocusRing(RoundedRectangle(cornerRadius: 12 * scale), isFocused: focused == index)
                .onHover { inside in
                    if inside && hover != index { hover = index }
                    else if !inside && hover == index { hover = nil }
                }
                .onKeyPress(.upArrow) { focused = max(0, index - 1); return .handled }
                .onKeyPress(.downArrow) { focused = min(options.actions.count - 1, index + 1); return .handled }
                .onKeyPress(.return) { close(index); return .handled }
                .accessibilityIdentifier("nuvio-option-\(index)")
            }
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20 * scale))
        .clipShape(RoundedRectangle(cornerRadius: 20 * scale))
        .disabled(closing)
    }

    private func preview(_ metrics: NuvioOptionGeometry) -> some View {
        let travel = !reduced && !options.source.isEmpty && center != .zero
        let scaleFactor = max(0.01, options.source.width / metrics.size.width)
        let from = travel && !zoom
        let shape = RoundedRectangle(cornerRadius: from ? options.radius / scaleFactor : 18 * scale)
        return CachedImage(url: options.image.flatMap(URL.init(string:)), targetSize: metrics.size,
                           diskOnly: options.diskOnly, placeholder: { Theme.raised }, failure: {
            Theme.raised.overlay { Text(options.title).font(FFont.body).multilineTextAlignment(.center).padding() }
        })
        .frame(width: metrics.size.width, height: metrics.size.height)
        .blur(radius: options.blur ? 18 * scale : 0)
        .clipShape(shape)
        .overlay(alignment: .topTrailing) {
            if let marker = options.marker {
                Image(systemName: marker.symbol).font(.system(size: 12 * scale, weight: .bold))
                    .foregroundStyle(Theme.palette.onSecondary)
                    .frame(width: 24 * scale, height: 24 * scale)
                    .background(Theme.accentFill, in: Circle()).padding(8 * scale)
            }
        }
        .mask { NuvioAshMask(progress: ash) }
        .shadow(color: .black.opacity(zoom && ash == 0 ? 0.45 : 0), radius: 18 * scale, y: 8 * scale)
        .scaleEffect(from ? scaleFactor : 1)
        .offset(x: from ? options.source.midX - center.x : 0, y: from ? options.source.midY - center.y : 0)
        .opacity(zoom || travel ? 1 : 0)
        .allowsHitTesting(false)
    }

    private func close(_ index: Int? = nil) {
        guard !closing else { return }
        closing = true
        if reduced {
            presenter.finish(options.id, action: index)
            return
        }
        let destroying = index.map { options.actions[$0].destructive } ?? false
        withAnimation(NuvioDesktop.tween(destroying ? 160 : 140)) { menu = false }
        withAnimation(NuvioDesktop.standard(260)?.delay(destroying ? 1.24 : 0.08)) { haze = false }
        let animation: Animation = destroying ? .timingCurve(0.4, 0, 0.2, 1, duration: 1.5)
            : .interpolatingSpring(stiffness: 460, damping: 2 * sqrt(460))
        withAnimation(animation, completionCriteria: .removed) {
            if destroying { ash = 1 } else { zoom = false }
        } completion: {
            presenter.finish(options.id, action: index)
        }
    }
}

/// A bounded, deterministic dissolving edge. The mask exists only on the
/// temporary preview and has no timeline or work when the menu is dismissed.
private struct NuvioAshMask: Shape {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        if progress <= 0 { return Path(rect) }
        if progress >= 1 { return Path() }
        var path = Path()
        let step = rect.width / 48
        for column in 0..<48 {
            let jitter = CGFloat((column * 37 + column * column * 11) % 53) / 53
            let t = max(0, min(1, progress * 1.32 - jitter * 0.32))
            let height = rect.height * (1 - t)
            let x = CGFloat(column) * step
            path.addRect(CGRect(x: x, y: 0, width: step + 0.5, height: height))
            let radius = (1 - t) * min(3, step * 0.5)
            for row in 1...4 {
                let y = height + CGFloat(row) * (4 + 13 * jitter)
                path.addEllipse(in: CGRect(x: x, y: y, width: radius, height: radius))
            }
        }
        return path
    }
}
