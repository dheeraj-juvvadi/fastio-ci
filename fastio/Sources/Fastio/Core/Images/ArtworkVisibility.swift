import AppKit
import Combine
import Darwin
import Observation
import SwiftUI

extension EnvironmentValues {
    /// Selected tab independently of keyboard focus. Absent on a standalone
    /// image, where the existing screen activity signal remains the fallback.
    @Entry var artworkIsVisible: Bool? = nil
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
    private(set) var suspended = false
    private(set) var profileRevision: UInt64 = 0

    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private let anchors = NSHashTable<NSView>.weakObjects()
    @ObservationIgnored private var occlusionTask: Task<Void, Never>?
    @ObservationIgnored private var releaseTask: Task<Void, Never>?
    @ObservationIgnored private var occluded = false
    @ObservationIgnored private var playing = false
    @ObservationIgnored private var changingProfile = false

    private init() {
        offscreenHost = SnapshotHarness.isActive || IsolatedRun.isActive || NSClassFromString("XCTestCase") != nil || NSApp == nil
        guard !offscreenHost || IsolatedRun.isActive else { return }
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

    private var hasVisibleBrowser: Bool {
        guard !NSApp.isHidden else { return false }
        return anchors.allObjects.contains { anchor in
            guard let window = anchor.window else { return false }
            let state = BrowseWindowState(ordered: window.isVisible, miniaturized: window.isMiniaturized,
                                          exposed: window.occlusionState.contains(.visible))
            return state.needsArtwork(offscreen: offscreenHost)
        }
    }

    private func windowStateChanged() {
        occlusionTask?.cancel()
        guard !hasVisibleBrowser else {
            occluded = false
            updateSuspension()
            return
        }
        // AppKit reports brief occlusion while moving or ordering a window.
        occlusionTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, !Task.isCancelled, !self.hasVisibleBrowser else { return }
            self.occluded = true
            self.updateSuspension()
        }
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
        let next = occluded || playing || changingProfile
        guard next != suspended else { return }
        suspended = next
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
