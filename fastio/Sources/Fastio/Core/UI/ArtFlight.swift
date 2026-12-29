import SwiftUI

// Legacy comparison for the isolated home-flight snapshot. Production title
// navigation never layers a card image over the destination or its controls.

@MainActor
final class ArtFlight: ObservableObject {
    static let shared = ArtFlight()

    struct Source: Equatable {
        let itemID: String
        let url: URL?
        var radius: CGFloat = Radius.artwork
        /// The wide picture the card becomes. A tall poster never fills a hero.
        var landing: URL?
    }

    struct Trip: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        let landing: URL?
        let from: CGRect
        let radius: CGFloat
        let returning: Bool
    }

    @Published private(set) var trip: Trip?
    /// The raised card's frame, in window space. Only a hovered or focused card
    /// reports it, so scrolling a page of cards costs nothing.
    private var candidate: (source: Source, rect: CGRect)?
    private var origins: [String: (source: Source, rect: CGRect, viewport: CGSize)] = [:]
    /// The window's size; a card's remembered place is void once it changes.
    var viewport: CGSize = .zero

    func report(_ source: Source, rect: CGRect) { candidate = (source, rect) }
    /// The card lost the pointer or left the screen: its frame is no longer true.
    func retract(_ source: Source) { if candidate?.source == source { candidate = nil } }

    func open(_ itemID: String, reduceMotion: Bool) {
        guard !reduceMotion, let candidate, candidate.source.itemID == itemID,
              let url = candidate.source.url, candidate.rect.width > 8 else { return }
        origins[itemID] = (candidate.source, candidate.rect, viewport)
        trip = Trip(url: url, landing: candidate.source.landing, from: candidate.rect, radius: candidate.source.radius, returning: false)
    }

    func close(_ itemID: String, reduceMotion: Bool) {
        guard let origin = origins.removeValue(forKey: itemID), !reduceMotion,
              origin.viewport == viewport, let url = origin.source.url else { return }
        trip = Trip(url: url, landing: origin.source.landing, from: origin.rect, radius: origin.source.radius, returning: true)
    }

    func finish(_ id: UUID) { if trip?.id == id { trip = nil } }
}

/// Draws the travelling artwork above the pages and below the rail.
struct ArtFlightLayer: View {
    @ObservedObject private var flight = ArtFlight.shared
    @VisibleArtworkRevision private var revision
    @Environment(\.motionPolicy) private var motion

    var body: some View {
        GeometryReader { proxy in
            if motion.allowsMotion, let trip = flight.trip, let revision {
                let origin = proxy.frame(in: .global).origin
                FlyingArt(trip: trip, revision: revision,
                          from: trip.from.offsetBy(dx: -origin.x, dy: -origin.y),
                          to: CGRect(x: 0, y: 0, width: proxy.size.width,
                                     height: HeroMetrics.height(viewport: proxy.size.height)))
                    .id(trip.id)
            }
        }
        .onChange(of: revision) { _, _ in
            if let trip = flight.trip { flight.finish(trip.id) }
        }
        .onChange(of: motion.allowsMotion ? nil : flight.trip?.id, initial: true) { _, suppressed in
            if let suppressed { flight.finish(suppressed) }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { ArtFlight.shared.viewport = $0 }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct FlyingArt: View {
    let trip: ArtFlight.Trip
    let revision: UInt64
    let from: CGRect
    let to: CGRect
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var landing: CGImage?
    @State private var arrived = false
    @State private var dissolved = false

    private var rect: CGRect { arrived == trip.returning ? from : to }
    private var radius: CGFloat { arrived == trip.returning ? trip.radius : 0 }

    var body: some View {
        ZStack {
            // Something to hang the task on before the picture is ready.
            Color.clear
            if let image {
                ZStack {
                    picture(image)
                    if let landing {
                        picture(landing).opacity(arrived == trip.returning ? 0 : 1)
                    }
                }
                .frame(width: rect.width, height: rect.height)
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .shadow(color: .black.opacity(0.4), radius: 24, y: 14)
                .position(x: rect.midX, y: rect.midY)
                .opacity(dissolved ? 0 : 1)
            }
        }
        .onDisappear {
            if image != nil { image = nil }
            if landing != nil { landing = nil }
            ArtFlight.shared.finish(trip.id)
        }
        .task {
            defer { ArtFlight.shared.finish(trip.id) }
            guard let request = DirectArtworkRequest(trip.url, revision: revision), request.isCurrent else { return }
            // Both are normally memory-cached: the card is on screen and the
            // page asks for the same backdrop.
            let box = await ImagePipeline.shared.imageBox(for: trip.url, targetSize: from.size, scale: displayScale)
            guard request.isCurrent, let box else { return }
            var wide: CGImage?
            if let url = trip.landing {
                wide = url == trip.url ? box.image
                    : await Self.firstResult(within: .milliseconds(120)) { [scale = displayScale, size = to.size] in
                        await ImagePipeline.shared.imageBox(for: url, targetSize: size, scale: scale)
                    }?.image
            }
            guard request.isCurrent else { return }
            landing = wide
            image = box.image
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard request.isCurrent else { return }
            withAnimation(Motion.flight) { arrived = true }
            // With no wide picture the card only hints at the direction.
            let carries = wide != nil || trip.returning
            withAnimation(.easeOut(duration: carries ? 0.28 : 0.2).delay(trip.returning ? 0.24 : carries ? 0.22 : 0.02)) {
                dissolved = true
            }
            try? await Task.sleep(for: .milliseconds(620))
        }
    }

    private func picture(_ image: CGImage) -> some View {
        Image(decorative: image, scale: displayScale)
            .resizable()
            .scaledToFill()
            .frame(width: rect.width, height: rect.height)
    }

    /// The flight never waits on the network.
    private static func firstResult(within limit: Duration,
                                    _ load: @escaping @Sendable () async -> CGImageBox?) async -> CGImageBox? {
        await withTaskGroup(of: CGImageBox?.self) { group in
            group.addTask { await load() }
            group.addTask { try? await Task.sleep(for: limit); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

// MARK: - Shared hero geometry
//
// Home and a title's page use the same hero height and the same copy column, so
// moving between them keeps the logo, facts and Play in place.

enum HeroMetrics {
    static func height(viewport: CGFloat) -> CGFloat { min(860, max(450, viewport * 0.67)) }
    static let copyWidth: CGFloat = 560
    static let leading: CGFloat = 24
    static let bottom: CGFloat = 44
    static func logo(width: CGFloat, height: CGFloat) -> CGSize {
        CGSize(width: min(420, max(260, width * 0.36)), height: min(150, max(84, height * 0.2)))
    }
}

// MARK: - Push a title on the current stack

struct PushTitleAction {
    let perform: (MediaItem) -> Void
    func callAsFunction(_ item: MediaItem) { perform(item) }
}

private struct PushTitleKey: EnvironmentKey { static let defaultValue: PushTitleAction? = nil }
private struct RailWidthKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }

extension EnvironmentValues {
    /// Related titles open in the same stack, with the same Back, instead of
    /// stacking sheets. Nil inside a sheet.
    var pushTitle: PushTitleAction? {
        get { self[PushTitleKey.self] }
        set { self[PushTitleKey.self] = newValue }
    }
    /// The navigation rail's current width; art runs under it.
    var railWidth: CGFloat {
        get { self[RailWidthKey.self] }
        set { self[RailWidthKey.self] = newValue }
    }
}
