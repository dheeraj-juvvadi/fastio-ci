import AppKit
import Combine
import Foundation

/// A replaced bundle can reset the Dock tile while Launch Services registers
/// the new build. Reapply once at activation, after the normal AppGate task.
/// The icon itself has one source of truth in the app-wide appearance document.
@MainActor
final class AppIconRestoration {
    static let shared = AppIconRestoration(defaults: .standard)
    private let defaults: UserDefaults
    private let releaseKey = "fastio.dockIcon.appliedRelease"
    private var activation: AnyCancellable?

    init(defaults: UserDefaults) { self.defaults = defaults }

    func prepareForLaunch() {
        guard Bundle.main.bundleIdentifier == "com.fastio.app", StoreLocation.overrideDirectory == nil,
              let app = NSApp, app.activationPolicy() != .prohibited,
              needsRestore(version: AppVersion.display, build: AppVersion.build) else { return }
        if app.isActive {
            restoreCurrentIcon()
        } else {
            activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification, object: app)
                .prefix(1)
                .sink { [weak self] _ in
                    Task { @MainActor in self?.restoreCurrentIcon() }
                }
        }
    }

    private func restoreCurrentIcon() {
        activation = nil
        // Read at activation in case the user has restored a backup since launch.
        restore(AppearanceStore.shared.settings.dockIcon, version: AppVersion.display, build: AppVersion.build) { style in
            let previous: NSImage? = NSApp.applicationIconImage
            style.apply()
            let image: NSImage? = NSApp.applicationIconImage
            return image !== previous && image?.isValid == true
        }
    }

    private func needsRestore(version: String, build: String) -> Bool {
        defaults.string(forKey: releaseKey) != "\(version)#\(build)"
    }

    /// The release stamp is only committed after applying the selected image.
    /// No Finder metadata or files inside the signed app are changed.
    @discardableResult
    func restore(_ style: DockIconStyle, version: String, build: String, apply: (DockIconStyle) -> Bool) -> Bool {
        guard needsRestore(version: version, build: build), apply(style) else { return false }
        defaults.set("\(version)#\(build)", forKey: releaseKey)
        return true
    }
}
