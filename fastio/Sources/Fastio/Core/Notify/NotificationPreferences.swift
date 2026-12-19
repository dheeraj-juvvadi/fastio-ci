import Foundation

// MARK: - Notification preferences
//
// Source parity: `NotificationsSettingsPage.kt` keeps a master switch plus an
// "episode release alerts" switch per profile. There is no server-side push in
// this build, so both switches gate the local scheduler
// (`EpisodeReleaseScheduler`) and nothing else; the values persist in
// UserDefaults next to the other lightweight app preferences.

@MainActor
final class NotificationPreferences: ObservableObject {
    static let shared = NotificationPreferences()

    private enum Key {
        static let enabled = "fastio.notifications.enabled"
        static let episodeAlerts = "fastio.notifications.episodeAlerts"
        static let lastRun = "fastio.notifications.lastRun"
        static let lastScheduled = "fastio.notifications.lastScheduled"
        static let lastMessage = "fastio.notifications.lastMessage"
    }

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Key.enabled) }
    }

    /// Episode release alerts are only useful while the master switch is on, so
    /// the UI disables the child switch rather than silently ignoring it.
    @Published var episodeAlerts: Bool {
        didSet { defaults.set(episodeAlerts, forKey: Key.episodeAlerts) }
    }

    @Published private(set) var lastRunAt: Date?
    @Published private(set) var lastScheduledCount: Int
    @Published private(set) var lastMessage: String?

    private let defaults = UserDefaults.standard

    private init() {
        enabled = defaults.object(forKey: Key.enabled) as? Bool ?? true
        episodeAlerts = defaults.object(forKey: Key.episodeAlerts) as? Bool ?? true
        lastScheduledCount = defaults.integer(forKey: Key.lastScheduled)
        lastRunAt = defaults.object(forKey: Key.lastRun) as? Date
        lastMessage = defaults.string(forKey: Key.lastMessage)
    }

    var wantsEpisodeAlerts: Bool { enabled && episodeAlerts }

    func recordRun(scheduled: Int, message: String?) {
        lastRunAt = Date()
        lastScheduledCount = scheduled
        lastMessage = message
        defaults.set(lastRunAt, forKey: Key.lastRun)
        defaults.set(scheduled, forKey: Key.lastScheduled)
        if let message {
            defaults.set(message, forKey: Key.lastMessage)
        } else {
            defaults.removeObject(forKey: Key.lastMessage)
        }
    }
}
