import AppKit
import SwiftUI
import Combine

/// One object per vertical scroll view. The environment value stays identical
/// during a gesture. Only a pointer target under the cursor observes motion.
@MainActor @Observable
final class HomeScrollActivity {
    let viewport = HomeViewport()
    let moveRequests = PassthroughSubject<(String, Int), Never>()
    @ObservationIgnored weak var page: HomePageScroll?
    @ObservationIgnored private var rows = NSMapTable<NSString, HomePosterLane.Controller>.strongToWeakObjects()
    @ObservationIgnored private weak var pointerRow: HomePosterLane.Controller?
    @ObservationIgnored private weak var focusedRow: HomePosterLane.Scroller?
    @ObservationIgnored private let hoverRegions = NSHashTable<HomeHoverRegion>.weakObjects()
    @ObservationIgnored private var liveSources = Set<ObjectIdentifier>()
    @ObservationIgnored private var reveals = [ObjectIdentifier: HomeScrollReveal]()
    @ObservationIgnored private var wheelDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var wheelTask: Task<Void, Never>?
    @ObservationIgnored private var resetting = false
    var ambient: AmbientArt?
    var surfaceTint: Color?
    var overArt = false
    private(set) var moving = false

    /// The page, a nested shelf and a mouse coast can overlap. One ending
    /// must not wake previews while another still owns the clip.
    func update(_ phase: ScrollPhase, source: AnyObject? = nil) {
        let key = ObjectIdentifier(source ?? self)
        if phase == .interacting || phase == .decelerating || phase == .animating {
            liveSources.insert(key)
            if phase != .animating { cancelReveals() }
        } else if phase == .idle {
            guard liveSources.remove(key) != nil else { return }
        } else { return }
        publishMotion()
    }

    func scrollWheel(_ event: NSEvent) {
        let unphased = event.phase.isEmpty && event.momentumPhase.isEmpty
        guard unphased || event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 ||
              event.phase.contains(.began) || event.momentumPhase.contains(.began) else { return }
        directInput()
    }

    /// Plain wheels do not necessarily send a live-scroll pair. A single
    /// sleeper also bridges the gap between finger lift and momentum.
    func directInput() {
        wheelDeadline = ContinuousClock.now + .milliseconds(90)
        cancelReveals()
        guard wheelTask == nil else { return }
        publishMotion()
        wheelTask = Task { @MainActor [weak self] in
            while let until = self?.wheelDeadline {
                do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if self.wheelDeadline != until { continue }
                self.wheelDeadline = nil
                self.wheelTask = nil
                self.publishMotion()
                return
            }
        }
    }

    func started(_ reveal: HomeScrollReveal) {
        reveals[ObjectIdentifier(reveal)] = reveal
        publishMotion()
    }

    func finished(_ reveal: HomeScrollReveal) {
        reveals.removeValue(forKey: ObjectIdentifier(reveal))
        publishMotion()
    }

    private func cancelReveals() {
        // The iterator holds the old values while cancel removes its entry.
        for reveal in reveals.values { reveal.cancel() }
    }

    func reset() {
        resetting = true
        defer { resetting = false }
        wheelTask?.cancel()
        wheelTask = nil
        wheelDeadline = nil
        liveSources.removeAll()
        pointerRow?.clearPointer()
        pointerRow = nil
        refreshHover(at: nil)
        if let window = page?.window { NuvioHoverPresenter.dismiss(in: window) }
        cancelReveals()
        if moving { moving = false }
    }

    private func publishMotion() {
        guard !resetting else { return }
        let next = wheelDeadline != nil || !liveSources.isEmpty || !reveals.isEmpty
        guard moving != next else { return }
        moving = next
        focusedRow?.refreshFocusLift()
        if next {
            pointerRow?.clearPointer()
            pointerRow = nil
            if let window = page?.window { NuvioHoverPresenter.dismiss(in: window) }
        } else {
            if let page { page.refreshPointer() }
            else { refreshHover(at: nil) }
        }
    }

    func claimPointer(_ controller: HomePosterLane.Controller) {
        guard pointerRow !== controller else { return }
        pointerRow?.clearPointer()
        pointerRow = controller
    }

    func setFocused(_ row: HomePosterLane.Scroller, _ focused: Bool) {
        if focused { focusedRow = row }
        else if focusedRow === row { focusedRow = nil }
    }

    func register(_ target: HomeHoverRegion) { hoverRegions.add(target) }
    func remove(_ target: HomeHoverRegion) { hoverRegions.remove(target) }

    func refreshHover(at point: CGPoint?) {
        let target = moving ? nil : point
        for region in hoverRegions.allObjects { region.refresh(at: target) }
    }

    func acceptsHover(inside: Bool) -> Bool { inside && !moving }

    func register(_ controller: HomePosterLane.Controller, for id: String) {
        guard rows.object(forKey: id as NSString) !== controller else { return }
        rows.setObject(controller, forKey: id as NSString)
    }

    func remove(_ controller: HomePosterLane.Controller, for id: String) {
        if pointerRow === controller { pointerRow = nil }
        if rows.object(forKey: id as NSString) === controller { rows.removeObject(forKey: id as NSString) }
    }

    func focus(row: String, index: Int) -> Bool {
        rows.object(forKey: row as NSString)?.focus(index) == true
    }
}

extension EnvironmentValues {
    @Entry var homeScrollActivity: HomeScrollActivity? = nil
}

/// SwiftUI-only cards have no native cell to hit test. Keep their geometry
/// in document coordinates and sample once at rest, including for a mouse
/// that hasn't moved since the previous row was underneath it.
@MainActor @Observable
final class HomeHoverRegion {
    @ObservationIgnored var frame = CGRect.null
    var inside = false

    func refresh(at point: CGPoint?) {
        let next = point.map { frame.contains($0) } ?? false
        if inside != next { inside = next }
    }
}

private struct HomeHover: ViewModifier {
    let changed: (Bool) -> Void
    @Environment(\.homeScrollActivity) private var activity
    @State private var region = HomeHoverRegion()

    func body(content: Content) -> some View {
        // Only the pointer target reads the input mode. Keyboard navigation
        // must immediately close a stationary hover preview.
        let eligible = region.inside && (!Theme.isNuvio || !NuvioInputState.shared.keyboard)
        return content
            .background {
                if let activity {
                    Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("home-document")) } action: {
                            region.frame = $0
                        }
                        .onAppear { activity.register(region) }
                        .onDisappear { activity.remove(region) }
                }
            }
            .onHover { inside in
                guard activity?.moving != true, region.inside != inside else { return }
                region.inside = inside
            }
            .onChange(of: activity?.acceptsHover(inside: eligible) ?? eligible) { _, hover in
                if !hover, activity?.moving == true {
                    Motion.immediately { changed(false) }
                } else { changed(hover) }
            }
            .onDisappear {
                if region.inside {
                    region.inside = false
                    changed(false)
                }
            }
    }
}

extension View {
    /// Passing underneath a stationary pointer isn't a request to lift a
    /// card or start a trailer. Re-evaluate the final target at rest.
    func onHomeHover(_ changed: @escaping (Bool) -> Void) -> some View {
        modifier(HomeHover(changed: changed))
    }
}
