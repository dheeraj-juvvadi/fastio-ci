import AppKit
import Combine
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

/// One observer for the application, not one AppKit observer per poster.
/// A visible, unfocused window need not discard its artwork. Application
/// occlusion covers hiding and minimizing the last visible window as well.
@MainActor @Observable
final class ArtworkVisibility {
    static let shared = ArtworkVisibility()
    let offscreenHost: Bool
    private(set) var suspended = false
    private(set) var profileRevision: UInt64 = 0

    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private var occlusionTask: Task<Void, Never>?
    @ObservationIgnored private var occluded = false
    @ObservationIgnored private var playing = false
    @ObservationIgnored private var changingProfile = false

    private init() {
        offscreenHost = SnapshotHarness.isActive || IsolatedRun.isActive || NSClassFromString("XCTestCase") != nil || NSApp == nil
        guard !offscreenHost else { return }
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSApplication.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification] {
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
        windowStateChanged()
    }

    private func windowStateChanged() {
        occlusionTask?.cancel()
        guard NSApp.isHidden || !NSApp.occlusionState.contains(.visible) else {
            occluded = false
            updateSuspension()
            return
        }
        // AppKit reports brief occlusion while moving or ordering a window.
        occlusionTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, !Task.isCancelled, NSApp.isHidden || !NSApp.occlusionState.contains(.visible) else { return }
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
        Task { [weak self] in
            guard self?.suspended == next else { return }
            await ImagePipeline.shared.setBrowseSuspended(next)
        }
    }
}
