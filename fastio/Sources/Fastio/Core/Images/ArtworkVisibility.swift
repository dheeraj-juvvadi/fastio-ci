import AppKit
import Combine
import Darwin
import Observation
import SwiftUI

extension EnvironmentValues {
    /// Selected tab independently of keyboard focus. Absent on a standalone
    /// image, where the existing screen activity signal remains the fallback.
    @Entry var artworkIsVisible: Bool? = nil
    /// A small, already mounted result pane can hold its own painted images
    /// while the shared decoded cache and background work are released.
    @Entry var artworkPhase: ArtworkPhase?
}

enum ArtworkPhase: Equatable {
    case active, covered, released

    func forPane(selected: Bool?, active: Bool) -> Self {
        (selected ?? active) ? self : .released
    }
}

enum ArtworkRetention {
    static func permitsView(tab: Bool?, screenActive: Bool, suspended: Bool, offscreenHost: Bool) -> Bool {
        !suspended && (tab ?? (screenActive || offscreenHost))
    }
}

struct BrowseWindowState: Equatable {
    let ordered: Bool
    let miniaturized: Bool
    let exposed: Bool

    func needsArtwork(offscreen: Bool) -> Bool {
        // An ordered off-display window can still be rendering a capture.
        ordered && !miniaturized && (exposed || offscreen)
    }
}

/// Count only windows with an actual browse surface. A visible preferences
/// panel or a floating player alone must not keep the poster wall in memory.
struct BrowseWindowAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            ArtworkVisibility.shared.moved(self)
        }
    }
}

/// One set of observations for every browse window. Losing keyboard focus
/// alone never evicts artwork from a window that is still onscreen.
@MainActor @Observable
final class ArtworkVisibility {
    static let shared = ArtworkVisibility()
    let offscreenHost: Bool
    private(set) var phase: ArtworkPhase = .active
    var suspended: Bool { phase != .active }
    private(set) var profileRevision: UInt64 = 0

    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private let anchors = NSHashTable<NSView>.weakObjects()
    @ObservationIgnored private var occlusionTask: Task<Void, Never>?
    @ObservationIgnored private var releaseTask: Task<Void, Never>?
    @ObservationIgnored private var exposure: ArtworkPhase = .active
    @ObservationIgnored private let pressure = DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical], queue: .main)
    @ObservationIgnored private var constrained = false
    @ObservationIgnored private var playing = false
    @ObservationIgnored private var changingProfile = false

    private init() {
        offscreenHost = SnapshotHarness.isActive || IsolatedRun.isActive || NSClassFromString("XCTestCase") != nil || NSApp == nil
        guard !offscreenHost || IsolatedRun.isActive else { return }
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let event = self.pressure.data
                self.memoryPressureChanged(!event.contains(.normal) || !event.isDisjoint(with: [.warning, .critical]))
            }
        }
        pressure.activate()
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSApplication.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.windowStateChanged() }
                .store(in: &subscriptions)
        }
        EmbeddedPlayerPresenter.shared.$overlay.map { $0 != nil }.removeDuplicates()
            .sink { [weak self] playing in
                self?.playing = playing
                self?.updateSuspension()
            }
            .store(in: &subscriptions)
        Settings.shared.$activeProfileID.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.changeProfile() }
            .store(in: &subscriptions)
    }

    fileprivate func moved(_ anchor: NSView) {
        guard !offscreenHost || IsolatedRun.isActive else { return }
        if anchor.window == nil { anchors.remove(anchor) } else { anchors.add(anchor) }
        // AppKit can attach the anchor during a SwiftUI view update.
        Task { @MainActor [weak self] in self?.windowStateChanged() }
    }

    private var browserExposure: ArtworkPhase {
        guard !NSApp.isHidden else { return .released }
        var result = ArtworkPhase.released
        for anchor in anchors.allObjects {
            guard let window = anchor.window, !window.isMiniaturized else { continue }
            let state = BrowseWindowState(ordered: window.isVisible, miniaturized: window.isMiniaturized,
                                          exposed: window.occlusionState.contains(.visible))
            if state.needsArtwork(offscreen: offscreenHost) { return .active }
            // An ordinary window on another Space is still owned by this
            // browser. Closing, minimising or hiding it retires its contents.
            if state.ordered || !window.isOnActiveSpace { result = .covered }
        }
        return result
    }

    private func windowStateChanged() {
        let next = browserExposure
        if next != .covered || exposure != .active {
            occlusionTask?.cancel()
            occlusionTask = nil
            setExposure(next)
            return
        }
        // AppKit reports brief occlusion while moving or ordering a window.
        guard occlusionTask == nil else { return }
        occlusionTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.occlusionTask = nil
            self.setExposure(self.browserExposure)
        }
    }

    func setExposure(_ next: ArtworkPhase) {
        guard exposure != next else { return }
        exposure = next
        updateSuspension()
    }

    func memoryPressureChanged(_ value: Bool) {
        guard constrained != value else { return }
        constrained = value
        updateSuspension()
    }

    private func changeProfile() {
        profileRevision &+= 1
        let revision = profileRevision
        changingProfile = true
        updateSuspension()
        Task { [weak self] in
            await ImagePipeline.shared.profileChanged()
            guard let self, self.profileRevision == revision else { return }
            self.changingProfile = false
            self.updateSuspension()
        }
    }

    private func updateSuspension() {
        let wasSuspended = suspended
        // After a purge, never rebuild a covered pane until it is exposed.
        let release = playing || changingProfile ||
            (exposure == .covered && (constrained || phase == .released))
        let updated: ArtworkPhase = release ? .released : exposure
        guard phase != updated else { return }
        phase = updated
        let next = suspended
        guard next != wasSuspended else { return }
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            guard self?.suspended == next else { return }
            await ImagePipeline.shared.setBrowseSuspended(next)
            guard next, !Task.isCancelled, self?.suspended == true else { return }
            await ResponseCache.shared.evictMemory()
            // Give AppKit one opportunity to commit the released surfaces.
            // A quick return to the window cancels this single trim.
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard self?.suspended == true, !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                _ = malloc_zone_pressure_relief(nil, 0)
            }.value
        }
    }
}
