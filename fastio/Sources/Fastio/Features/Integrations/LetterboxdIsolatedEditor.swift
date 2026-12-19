#if DEBUG
import Foundation

/// A single explicit edit trial may use the Settings instance already backed
/// by the marked, throwaway store. Ordinary isolated views have no grant.
@MainActor
final class LetterboxdIsolatedEditor {
    struct Scope: Equatable {
        let profile: UUID
        let directory: URL

        init?(enabled: Bool, viewOnly: Bool, isolated: URL?, override: URL?,
              fixture: UUID, active: UUID?, profiles: [UUID]) {
            guard enabled, !viewOnly, let isolated, isolated.isFileURL,
                  isolated == override, active == fixture, profiles == [fixture] else { return nil }
            profile = fixture
            directory = isolated
        }

        func accepts(_ current: Self?, owner: UUID?) -> Bool {
            owner == profile && current == self
        }
    }

    private let scope: Scope
    private let enabled: @MainActor () -> Bool
    private weak var injected: Settings?

    init?(settings: Settings, enabled: @escaping @MainActor () -> Bool) {
        guard let scope = Self.current(settings, enabled: enabled()) else { return nil }
        let marker = scope.directory.appendingPathComponent("fastio-isolated.marker")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: marker.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        self.scope = scope
        self.enabled = enabled
        injected = settings
    }

    func destination(for owner: UUID?) -> Settings? {
        guard let injected, scope.accepts(Self.current(injected, enabled: enabled()), owner: owner) else { return nil }
        return injected
    }

    func invalidate() {
        injected = nil
    }

    private static func current(_ settings: Settings, enabled: Bool) -> Scope? {
        Scope(enabled: enabled, viewOnly: SnapshotHarness.isActive || OfflinePlaybackHarness.isActive ||
                StartupPlaybackHarness.isActive, isolated: IsolatedRun.directory,
              override: StoreLocation.overrideDirectory, fixture: IsolatedRun.profile.id,
              active: settings.activeProfileID, profiles: settings.profiles.map(\.id))
    }
}
#endif
