import Foundation
import AppKit
import UserNotifications

// MARK: - Local notification service
//
// Source parity: `NotificationsSettingsPage.kt` (permission state, master
// switch, test notification). Upstream delivers alerts from its own push
// service; on macOS this build uses `UNUserNotificationCenter` local
// notifications instead, which need no Push entitlement and no server.
//
// `UNUserNotificationCenter.current()` traps when the process has no bundle
// identifier (a bare `swift run` binary). Every entry point therefore checks
// `isSupported` first and the settings screen shows a labelled platform
// limitation instead of crashing.

@MainActor
final class NotificationService: ObservableObject {
    static let shared = NotificationService()

    enum Permission: Equatable {
        case unknown
        case notDetermined
        case authorized
        case denied
        /// Running without an app bundle, so notifications are impossible.
        case unavailable

        var label: String {
            switch self {
            case .unknown: return "Checking…"
            case .notDetermined: return "Not requested"
            case .authorized: return "Allowed"
            case .denied: return "Denied in System Settings"
            case .unavailable: return "Unavailable in this build"
            }
        }

        var isGranted: Bool { self == .authorized }
    }

    @Published private(set) var permission: Permission = .unknown
    @Published private(set) var pendingCount: Int = 0

    /// Notification identifier prefix owned by the episode scheduler.
    nonisolated static let episodePrefix = "fastio.air."

    let isSupported: Bool = Bundle.main.bundleIdentifier != nil

    private let presenter = NotificationPresenter()
    private var refreshed = false

    private init() {}

    func refreshPermission() async {
        guard isSupported else {
            permission = .unavailable
            return
        }
        installDelegateIfNeeded()
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        permission = Self.map(settings.authorizationStatus)
    }

    @discardableResult
    func requestPermission() async -> Bool {
        guard isSupported else {
            permission = .unavailable
            return false
        }
        installDelegateIfNeeded()
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            permission = granted ? .authorized : .denied
            return granted
        } catch {
            permission = .denied
            return false
        }
    }

    @discardableResult
    func sendTestNotification() async -> Bool {
        let accepted = await deliver(
            identifier: "fastio.test.\(UUID().uuidString)",
            title: "fastio notifications are on",
            body: "Episode release alerts will arrive like this.",
            in: 1
        )
        await reloadPendingIdentifiers()
        return accepted
    }

    /// Schedules a one-shot alert at `date`. Returns false when the pipeline is
    /// unavailable or permission is missing, so the caller can report the gap.
    @discardableResult
    func schedule(identifier: String, title: String, body: String, at date: Date,
                  command: ShortcutCommand? = nil) async -> Bool {
        guard isSupported, date > Date() else { return false }
        if permission == .unknown { await refreshPermission() }
        guard permission.isGranted else { return false }
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute],
            from: date
        )
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let command {
            // Category adds the actionable Play button; userInfo carries the target.
            content.categoryIdentifier = PlayNotification.category
            content.userInfo = command.userInfo
        }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func deliver(identifier: String, title: String, body: String, in seconds: TimeInterval,
                 command: ShortcutCommand? = nil) async -> Bool {
        await schedule(
            identifier: identifier,
            title: title,
            body: body,
            at: Date().addingTimeInterval(seconds),
            command: command
        )
    }

    func cancel(identifiers: [String]) async {
        guard isSupported, !identifiers.isEmpty else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func cancelAllEpisodeAlerts() async {
        guard isSupported else { return }
        let requests = await UNUserNotificationCenter.current().pendingNotificationRequests()
        let identifiers = requests.map(\.identifier).filter { $0.hasPrefix(Self.episodePrefix) }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
        await reloadPendingIdentifiers()
    }

    func reloadPendingIdentifiers() async {
        guard isSupported else {
            pendingCount = 0
            return
        }
        let requests = await UNUserNotificationCenter.current().pendingNotificationRequests()
        pendingCount = requests.map(\.identifier).filter { $0.hasPrefix(Self.episodePrefix) }.count
    }

    func pendingEpisodeDate(for identifier: String) async -> Date? {
        guard isSupported else { return nil }
        let requests = await UNUserNotificationCenter.current().pendingNotificationRequests()
        guard let request = requests.first(where: { $0.identifier == identifier }),
              let trigger = request.trigger as? UNCalendarNotificationTrigger else { return nil }
        return trigger.nextTriggerDate()
    }

    /// macOS 13+ moved the pane under the Notifications extension; the old
    /// preference anchor is kept as a fallback for older panes.
    func openSystemNotificationSettings() {
        let modern = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        let legacy = URL(string: "x-apple.systempreferences:com.apple.preference.notifications")
        if let modern, NSWorkspace.shared.open(modern) { return }
        if let legacy { NSWorkspace.shared.open(legacy) }
    }

    /// Called at launch: a Play tap that cold-launches the app is delivered to
    /// the delegate only if it is installed before launch finishes.
    func installAtLaunch() { installDelegateIfNeeded() }

    private func installDelegateIfNeeded() {
        guard isSupported, !refreshed else { return }
        refreshed = true
        let center = UNUserNotificationCenter.current()
        center.delegate = presenter
        center.setNotificationCategories([PlayNotification.makeCategory()])
    }

    private static func map(_ status: UNAuthorizationStatus) -> Permission {
        switch status {
        case .authorized, .provisional, .ephemeral: return .authorized
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }
}

/// Keeps alerts visible while the app is frontmost (macOS suppresses banners
/// for the active app unless the delegate opts in).
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    /// The Play button or a tap on the banner. Routing goes through
    /// `ShortcutRouter`, which waits for the profile gate on a cold launch.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let command = PlayNotification.command(
            userInfo: response.notification.request.content.userInfo,
            action: response.actionIdentifier
        )
        completionHandler()
        guard let command else { return }
        Task { @MainActor in
            NSApplication.shared.activate()
            await ShortcutRouter.shared.perform(command)
        }
    }
}

/// The actionable "Play" notification: category, mapping, and the hook other
/// features (season autopilot) call when a title becomes ready.
enum PlayNotification {
    static let category = "fastio.play"
    static let playAction = "fastio.play.action"
    static let readyPrefix = "fastio.ready."

    enum Reason: Sendable { case newEpisode, autopilot }

    static func makeCategory() -> UNNotificationCategory {
        let play = UNNotificationAction(identifier: playAction, title: "Play", options: [.foreground])
        return UNNotificationCategory(identifier: category, actions: [play], intentIdentifiers: [], options: [])
    }

    /// Play button → play; banner tap → the title's page (no surprise playback);
    /// dismissal or unknown payloads → nothing.
    static func command(userInfo: [AnyHashable: Any], action: String) -> ShortcutCommand? {
        guard let command = ShortcutCommand(userInfo: userInfo) else { return nil }
        switch action {
        case playAction: return command
        case UNNotificationDefaultActionIdentifier:
            switch command {
            case .play(let ref): return .open(TitleRef(type: ref.type, id: ref.id) ?? ref)
            default: return command
            }
        default: return nil
        }
    }

    static func identifier(_ ref: TitleRef) -> String {
        let safe = ref.id.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        return "\(readyPrefix)\(ref.type.rawValue).\(safe).\(ref.season.map(String.init) ?? "x")-\(ref.episode.map(String.init) ?? "x")"
    }

    static func body(_ ref: TitleRef, episodeName: String?, reason: Reason) -> String {
        var parts: [String] = []
        if let season = ref.season, let episode = ref.episode { parts.append("Season \(season), episode \(episode)") }
        if let episodeName, !episodeName.isEmpty { parts.append(episodeName) }
        parts.append(reason == .autopilot ? "Ready to play" : "New episode")
        return parts.joined(separator: " · ")
    }

    /// Posts "<title> is ready" now. Identifiers are stable per episode, so a
    /// repeat announcement replaces the earlier banner instead of stacking.
    @MainActor @discardableResult
    static func announce(title: String, ref: TitleRef, episodeName: String? = nil, reason: Reason) async -> Bool {
        await NotificationService.shared.deliver(
            identifier: identifier(ref), title: title,
            body: body(ref, episodeName: episodeName, reason: reason), in: 1,
            command: .play(ref)
        )
    }
}
