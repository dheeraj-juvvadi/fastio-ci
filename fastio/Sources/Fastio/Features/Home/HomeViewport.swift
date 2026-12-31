import SwiftUI

/// Start work on approach and keep it through a wider return path. The
/// image band must fit entirely inside the native row's lifetime.
struct HomeShelfWindow: Equatable, Sendable {
    let lead: CGFloat
    let retention: CGFloat
    var outer: CGFloat { lead + retention }

    static let row = Self(lead: 860, retention: 290)
    static let artwork = Self(lead: 460, retention: 300)
    static let custom = Self(lead: 1100, retention: 340)
}

/// All offsets in this interval give the same answer. A 120 Hz pan rarely
/// crosses an edge, even with hundreds of provider shelves.
struct HomeViewportBand: Equatable {
    let upper: CGFloat
    let lower: CGFloat

    init?(rect: CGRect, viewport: CGFloat, threshold: CGFloat, lead: CGFloat) {
        guard rect.minY.isFinite, rect.maxY.isFinite, rect.height > 0, viewport > 0,
              viewport.isFinite, threshold.isFinite, lead.isFinite else { return nil }
        let required = rect.height * min(1, max(0, threshold)) - max(0, lead)
        guard required <= viewport else { return nil }
        lower = rect.minY + required - viewport
        upper = rect.maxY - required
    }

    func contains(_ y: CGFloat) -> Bool { y >= lower && y <= upper }

    func unchanged(around y: CGFloat) -> ClosedRange<CGFloat> {
        if y < lower { return -CGFloat.infinity...lower.nextDown }
        if y > upper { return upper.nextUp...CGFloat.infinity }
        return lower...upper
    }
}

/// Geometry lives in document coordinates, never in the window's moving
/// coordinate space. Each marker belongs to its own page and section.
@MainActor final class HomeViewport {
    private var markers: [ObjectIdentifier: Marker] = [:]
    private var valid: ClosedRange<CGFloat>?
    private var viewport = CGRect.zero

    @MainActor final class Marker {
        var id = ""
        var rect = CGRect.zero
        var threshold: CGFloat = 0
        var lead: CGFloat = 0
        var retention: CGFloat = 0
        var changed: ((Bool) -> Void)?
        private(set) var isVisible: Bool?
        private weak var page: HomeViewport?
        private var disappeared = false

        // SwiftUI can retain the marker across a navigation push. Its
        // document frame may be identical on return, so there needn't
        // be another geometry callback to restore the registration.
        func appear(_ shelf: HomeShelfMarker, in viewport: HomeViewport?) {
            disappeared = false
            update(shelf, in: viewport)
        }

        func update(_ shelf: HomeShelfMarker, in viewport: HomeViewport?, frame: CGRect? = nil) {
            if page !== viewport {
                page?.remove(self)
                page = nil
            }
            let next = frame ?? rect
            guard !disappeared, let viewport else {
                rect = next
                return
            }
            page = viewport
            viewport.place(self, id: shelf.id, rect: next, threshold: shelf.threshold,
                           lead: shelf.lead, retention: shelf.retention, changed: shelf.changed)
        }

        func disappear() {
            disappeared = true
            page?.remove(self)
            page = nil
        }

        func check(_ viewport: CGRect) -> ClosedRange<CGFloat>? {
            guard changed != nil, viewport.height > 0, rect.height > 0 else { return nil }
            // A warm shelf stays available a little farther than a cold
            // shelf starts. Cache the interval for the *new* state so a
            // reversal anywhere inside the extra margin is a no-op.
            func band(_ warm: Bool) -> HomeViewportBand? {
                HomeViewportBand(rect: rect, viewport: viewport.height, threshold: threshold,
                                 lead: lead + (warm ? retention : 0))
            }
            var current = band(isVisible == true)
            let value = current?.contains(viewport.minY) ?? false
            if isVisible != value {
                isVisible = value
                if retention > 0 { current = band(value) }
                changed?(value)
            }
            return current?.unchanged(around: viewport.minY)
        }

        func leave() {
            if isVisible == true { changed?(false) }
            isVisible = nil
            changed = nil
        }
    }

    func place(_ marker: Marker, id: String, rect: CGRect, threshold: CGFloat, lead: CGFloat, retention: CGFloat = 0,
               changed: ((Bool) -> Void)?) {
        guard rect.minY.isFinite, rect.maxY.isFinite, rect.width.isFinite, !rect.isEmpty else {
            remove(marker)
            marker.rect = .zero
            return
        }
        let key = ObjectIdentifier(marker)
        let retention = retention.isFinite ? max(0, retention) : 0
        if markers[key] != nil, marker.id == id, marker.rect == rect, marker.threshold == threshold,
           marker.lead == lead, marker.retention == retention, (marker.changed == nil) == (changed == nil) {
            marker.changed = changed
            return
        }
        markers[key] = marker
        if marker.id != id { marker.leave() }
        marker.id = id
        marker.rect = rect
        marker.threshold = threshold
        marker.lead = lead
        marker.retention = retention
        marker.changed = changed
        valid = nil
        _ = marker.check(viewport)
    }

    func remove(_ marker: Marker) {
        guard markers.removeValue(forKey: ObjectIdentifier(marker)) != nil else { return }
        valid = nil
        marker.leave()
    }

    func rectangle(of id: String) -> CGRect? {
        // A catalog's preload marker includes its heading. The poster
        // visibility marker covers only the artwork and may arrive first.
        let rect = markers.values.reduce(CGRect.null) { $1.id == id ? $0.union($1.rect) : $0 }
        return rect.isNull ? nil : rect
    }

    func move(to next: CGRect) {
        guard !next.isEmpty, next.width.isFinite, next.minY.isFinite, next.maxY.isFinite else { return }
        let sameHeight = viewport.height == next.height
        viewport = next
        if sameHeight, valid?.contains(next.minY) == true { return }
        var lower = -CGFloat.infinity, upper = CGFloat.infinity
        for marker in markers.values {
            if let band = marker.check(next) {
                lower = max(lower, band.lowerBound)
                upper = min(upper, band.upperBound)
            }
        }
        valid = lower...upper
    }
}

struct HomeShelfMarker: View {
    let id: String
    var lead: CGFloat = 0
    var retention: CGFloat = 0
    var threshold: CGFloat = 0
    var changed: ((Bool) -> Void)? = nil
    @Environment(\.homeScrollActivity) private var activity
    @State private var marker = HomeViewport.Marker()

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named("home-document"))
            } action: { rect in
                marker.update(self, in: activity?.viewport, frame: rect)
            }
            .onAppear { marker.appear(self, in: activity?.viewport) }
            .onChange(of: activity.map { ObjectIdentifier($0) }) { marker.update(self, in: activity?.viewport) }
            .onChange(of: id) { marker.update(self, in: activity?.viewport) }
            .onDisappear { marker.disappear() }
    }
}

extension HomeShelfMarker {
    init(id: String, window: HomeShelfWindow, changed: @escaping (Bool) -> Void) {
        self.init(id: id, lead: window.lead, retention: window.retention, changed: changed)
    }
}
