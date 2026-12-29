import FastioRecsBridge
import SwiftUI

/// A single hovered card can request trailer metadata or present a trailer.
@MainActor final class PosterHoverSession: ObservableObject {
    static let shared = PosterHoverSession()

    struct Presentation: Equatable {
        let owner: UUID
        var reservesTrailer: Bool
        var videoID: String?
    }

    @Published private(set) var presentation: Presentation?
    var reservesTrailer: Bool { presentation?.reservesTrailer == true }

    private var owner: UUID?
    private var task: Task<Void, Never>?
    private var previewResolver: Task<String?, Never>?
    private let wait: @MainActor (Double) async throws -> Void
    private let resolve: @MainActor (MediaItem) async -> String?

    init(wait: @escaping @MainActor (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         resolve: @escaping @MainActor (MediaItem) async -> String? = { await HomeBannerTrailer.resolve($0) }) {
        self.wait = wait
        self.resolve = resolve
    }

    func begin(_ id: UUID, item: MediaItem, preferences: PosterHoverPreferences, reduceMotion: Bool,
               desktop: Bool = false, ready: (@MainActor () -> Void)? = nil) {
        task?.cancel()
        previewResolver?.cancel()
        previewResolver = nil
        owner = id
        presentation = nil
        guard preferences.enabled else { return }
        let videoAllowed = preferences.trailers && !reduceMotion && !SnapshotHarness.isActive
        if desktop && videoAllowed {
            // The source begins trailer resolution after one second, independently
            // of the popup dwell. A result cannot take over an unrelated card.
            previewResolver = Task { @MainActor [weak self] in
                guard let self else { return nil }
                do { try await wait(1) } catch { return nil }
                guard !Task.isCancelled, owner == id else { return nil }
                return await resolve(item)
            }
        }
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await wait(preferences.delay) } catch { return }
            guard !Task.isCancelled, owner == id else { return }
            presentation = Presentation(owner: id, reservesTrailer: videoAllowed)
            ready?()
            guard videoAllowed, !Task.isCancelled, owner == id else { return }
            let key: String?
            if let previewResolver { key = await previewResolver.value }
            else { key = await resolve(item) }
            guard !Task.isCancelled, owner == id else { return }
            presentation = Presentation(owner: id, reservesTrailer: key != nil, videoID: key)
        }
    }

    func finishTrailer(_ id: UUID) {
        guard owner == id, presentation?.owner == id else { return }
        presentation = Presentation(owner: id, reservesTrailer: false)
    }

    func leave(_ id: UUID) {
        guard owner == id else { return }
        owner = nil
        task?.cancel()
        task = nil
        previewResolver?.cancel()
        previewResolver = nil
        presentation = nil
    }
}

extension View {
    /// Only a hovered card instantiates the preview view and listens to playback.
    func posterPreview(item: MediaItem, hovered: Bool, preferences: PosterHoverPreferences, profile: UUID?,
                       onOpen: (@MainActor () -> Void)? = nil, onWatched: (@MainActor () -> Void)? = nil,
                       onLibrary: (@MainActor () -> Void)? = nil) -> some View {
        overlay {
            if hovered && preferences.enabled {
                PosterHoverHost(item: item, preferences: preferences, onOpen: onOpen,
                                onWatched: onWatched, onLibrary: onLibrary)
                    .id("\(profile?.uuidString ?? "")/\(item.type.rawValue)/\(item.id)")
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct PosterHoverHost: View {
    let item: MediaItem
    let preferences: PosterHoverPreferences
    let onOpen: (@MainActor () -> Void)?
    let onWatched: (@MainActor () -> Void)?
    let onLibrary: (@MainActor () -> Void)?
    @Environment(\.nuvioHover) private var hover
    @Environment(\.isEnabled) private var enabled
    @State private var owner = UUID()
    // The host is mounted by a real pointer enter. Scroll visibility can revoke
    // it afterwards; standalone posters also work without a ScrollView.
    @State private var onscreen = true
    @State private var movieActive = true
    @State private var sheetPresented = false
    @Environment(\.screenIsActive) private var activeTab
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var session = PosterHoverSession.shared

    private struct Request: Hashable {
        let preferences: PosterHoverPreferences
        let reduceMotion: Bool
    }

    private var request: Request? {
        guard enabled && onscreen && activeTab && scenePhase == .active && !movieActive && !sheetPresented else { return nil }
        return Request(preferences: preferences, reduceMotion: reduceMotion)
    }

    var body: some View {
        ZStack {
            Color.clear
            if let hover, let request {
                NuvioHoverAnchor(presenter: hover, item: item, preferences: request.preferences,
                                 reduced: request.reduceMotion, onOpen: onOpen, onWatched: onWatched,
                                 onLibrary: onLibrary)
                    .id(request)
            } else if hover == nil, let state = session.presentation, state.owner == owner, request != nil {
                PosterPreviewPanel(item: item, videoID: state.videoID, preferences: preferences,
                                   onFinish: { session.finishTrailer(owner) })
            }
        }
        .onScrollVisibilityChange(threshold: 0.4) { onscreen = $0 }
        .onReceive(PlayerBridge.shared.$state.map(\.isActive).removeDuplicates()) { movieActive = $0 }
        .onChange(of: request, initial: true) { _, value in
            if hover == nil, let value {
                session.begin(owner, item: item, preferences: value.preferences, reduceMotion: value.reduceMotion)
            } else { session.leave(owner) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification)) { _ in
            sheetPresented = true
            session.leave(owner)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in sheetPresented = false }
        .onDisappear { session.leave(owner) }
    }
}

struct PosterPreviewPanel: View {
    let item: MediaItem
    let videoID: String?
    let preferences: PosterHoverPreferences
    var onFinish: () -> Void = {}

    private func completed() {
        guard let media = RecsMedia(item: item) else { return }
        ForYouHost.shared.record(.preview, media: media)
    }

    private var facts: String {
        [item.year.map(String.init), DetailFormatting.runtimeLabel(item.runtime), item.genres?.first]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [.clear, .black.opacity(0.92)], startPoint: .top, endPoint: .bottom)
                if let videoID {
                    VStack(spacing: 0) {
                        HomeTrailerPlayer(videoID: videoID, muted: !preferences.sound, startSeconds: preferences.start, onCompleted: completed, onFinish: onFinish)
                            .frame(height: min(geometry.size.height, geometry.size.width * 9 / 16))
                        Spacer(minLength: 0)
                    }
                }
                if videoID == nil || !landscape {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).font(FFont.body.weight(.bold)).lineLimit(2)
                        if !facts.isEmpty {
                            Text(facts).font(FFont.caption).lineLimit(1).foregroundStyle(.white.opacity(0.85))
                        }
                        if let description = item.description, !description.isEmpty,
                           videoID == nil || geometry.size.height > 220 {
                            Text(description).font(FFont.caption).lineLimit(landscape ? 2 : 3)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .foregroundStyle(.white)
        }
    }
}
