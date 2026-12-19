import Foundation

// MARK: - Account data cleanup
//
// This is an EXPLICIT user action, never part of sign-out or session
// invalidation. Before touching account-derived rows it copies settings.json to
// `settings.json.bak-<ts>`; watch history is never touched, and cursors are
// archived rather than unlinked. Profiles keep their UUID so a later sign-in
// re-matches the same local history file.

@MainActor
public final class AccountDataCleaner {
    public static let shared = AccountDataCleaner()

    private init() {}

    public func clearAccountData() {
        // Recoverable first: the whole document is copied aside before the
        // account-scoped debrid rows are removed in memory.
        StoreLocation.backup(StoreLocation.settingsFile)
        let settings = Settings.shared
        let accountProfiles = settings.profiles.filter { $0.profileIndex != nil }

        if !accountProfiles.isEmpty {
            var perProfile = settings.perProfile
            for profile in accountProfiles {
                let key = profile.id.uuidString
                guard var data = perProfile[key] else { continue }
                data.debrid = DebridSettings()
                perProfile[key] = data
            }
            settings.perProfile = perProfile
        }

        TrackingSyncBackend.shared.clearCursors()
    }
}
