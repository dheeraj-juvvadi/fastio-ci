import SwiftUI

// MARK: - Notifications (source settings/NotificationsSettingsPage.kt)
//
// Source sections: a master switch, "episode release alerts", a test
// notification and the permission state. Upstream delivers release alerts from
// its own push backend; this build has no server side, so the same switches
// drive `EpisodeReleaseScheduler`, which books macOS local notifications from
// TMDB air dates. When the app is run without a bundle identifier the screen
// says so instead of pretending alerts work.

struct NotificationSettingsScreen: View {
    let onBack: () -> Void

    @ObservedObject private var preferences = NotificationPreferences.shared
    @ObservedObject private var service = NotificationService.shared
    @ObservedObject private var scheduler = EpisodeReleaseScheduler.shared

    @State private var status: String?

    var body: some View {
        SettingsPageChrome(title: "Notifications", onBack: onBack) {
            permissionSection
            if service.permission == .denied { deniedSection }
            alertsSection
            scheduleSection
            if !service.isSupported { limitationSection }
        }
        .task {
            await service.refreshPermission()
            await service.reloadPendingIdentifiers()
        }
    }

    // MARK: Sections

    private var permissionSection: some View {
        SettingsSection(title: "Permission") {
            SettingsGroup {
                SettingsValueRow(
                    title: "System permission",
                    subtitle: service.isSupported
                        ? "macOS decides whether fastio may post alerts."
                        : "Run the installed app to enable alerts.",
                    value: service.permission.label,
                    valueColor: service.permission.isGranted ? Theme.accent : Theme.ink2
                )
                SettingsNavigationRow(
                    title: permissionActionTitle,
                    subtitle: permissionActionSubtitle,
                    systemImage: "checkmark.shield.fill",
                    showsChevron: false,
                    enabled: service.isSupported
                ) {
                    Task { await requestPermission() }
                }
            }
        }
    }

    private var deniedSection: some View {
        SettingsSection(title: "Permission needed") {
            SettingsGroup {
                SettingsInfoRow(
                    text: "macOS has notifications switched off for fastio. Release alerts stay off until you allow them.",
                    symbol: "bell.slash"
                )
                SettingsNavigationRow(
                    title: "Open System Settings",
                    subtitle: "Notifications → fastio → Allow Notifications.",
                    systemImage: "gearshape.fill",
                    showsChevron: false
                ) {
                    service.openSystemNotificationSettings()
                    status = "Opened System Settings → Notifications."
                }
                SettingsNavigationRow(
                    title: "Re-check permission",
                    subtitle: "Refresh this screen after changing the macOS setting.",
                    systemImage: "arrow.clockwise",
                    showsChevron: false
                ) {
                    Task {
                        await service.refreshPermission()
                        status = service.permission.isGranted
                            ? "Notifications are allowed."
                            : "Notifications are still denied in System Settings."
                        if service.permission.isGranted, preferences.wantsEpisodeAlerts {
                            await refresh()
                        }
                    }
                }
            }
        }
    }

    private var alertsSection: some View {
        SettingsSection(title: "Alerts") {
            SettingsGroup {
                SettingsSwitchRow(
                    title: "Enable notifications",
                    subtitle: "Master switch for every fastio alert.",
                    isOn: Binding(
                        get: { preferences.enabled },
                        set: { newValue in
                            preferences.enabled = newValue
                            Task { await applyToggle() }
                        }
                    ),
                    enabled: service.isSupported
                )
                SettingsSwitchRow(
                    title: "Episode release alerts",
                    subtitle: "Tell me when a show I'm watching has a new episode.",
                    isOn: Binding(
                        get: { preferences.episodeAlerts },
                        set: { newValue in
                            preferences.episodeAlerts = newValue
                            Task { await applyToggle() }
                        }
                    ),
                    enabled: service.isSupported && preferences.enabled
                )
            }
        }
    }

    private var scheduleSection: some View {
        SettingsSection(title: "Schedule") {
            SettingsGroup {
                SettingsValueRow(
                    title: "Alerts booked",
                    subtitle: bookedSubtitle,
                    value: scheduler.isBusy ? "Working…" : "\(scheduler.scheduled.count)"
                )
                SettingsNavigationRow(
                    title: "Refresh release reminders",
                    subtitle: "Check TMDB for the next episode of every show in progress.",
                    systemImage: "arrow.clockwise",
                    showsChevron: false,
                    enabled: canRefresh
                ) {
                    Task { await refresh() }
                }
                SettingsNavigationRow(
                    title: "Send test notification",
                    subtitle: "Posts one alert a second from now.",
                    systemImage: "bell.badge.fill",
                    showsChevron: false,
                    enabled: service.permission.isGranted
                ) {
                    Task {
                        let accepted = await service.sendTestNotification()
                        status = accepted
                            ? "Test notification sent."
                            : "macOS did not accept the test alert. Check the permission above."
                    }
                }
                SettingsNavigationRow(
                    title: "Cancel scheduled alerts",
                    subtitle: "Removes every pending release reminder.",
                    systemImage: "bell.slash.fill",
                    showsChevron: false,
                    enabled: scheduler.scheduled.count > 0
                ) {
                    Task {
                        await service.cancelAllEpisodeAlerts()
                        scheduler.clearScheduled()
                        status = "Scheduled alerts cleared."
                    }
                }
            }
        }
    }

    private var limitationSection: some View {
        SettingsSection(title: "Platform") {
            SettingsGroup {
                SettingsInfoRow(
                    text: "This process has no bundle identifier, so macOS cannot deliver notifications. The packaged app (fastio.app) supports them.",
                    symbol: "exclamationmark.triangle"
                )
            }
        }
    }

    // MARK: Actions

    private var permissionActionTitle: String {
        switch service.permission {
        case .authorized: return "Permission granted"
        case .denied: return "Open System Settings"
        case .unavailable: return "Unavailable in this build"
        case .unknown, .notDetermined: return "Request permission"
        }
    }

    private var permissionActionSubtitle: String {
        switch service.permission {
        case .authorized: return "fastio can post alerts."
        case .denied: return "Alerts are switched off for fastio in macOS."
        case .unavailable: return "Notifications need the installed app."
        case .unknown, .notDetermined: return "Asks macOS for alert permission."
        }
    }

    private var bookedSubtitle: String {
        if let status { return status }
        if let message = preferences.lastMessage { return message }
        return "Reminders are booked at 09:00 on the day an episode lands."
    }

    private var canRefresh: Bool {
        !scheduler.isBusy && service.permission.isGranted && preferences.wantsEpisodeAlerts
    }

    private func requestPermission() async {
        switch service.permission {
        case .denied:
            service.openSystemNotificationSettings()
            status = "Opened System Settings → Notifications."
        case .authorized:
            status = "Already allowed."
        default:
            let granted = await service.requestPermission()
            status = granted ? "Permission granted." : "Permission denied."
            if granted { await refresh() }
        }
    }

    private func applyToggle() async {
        status = nil
        if preferences.wantsEpisodeAlerts, service.permission.isGranted {
            await refresh()
        } else if preferences.wantsEpisodeAlerts, service.permission == .denied {
            status = "Notifications are off in System Settings; allow fastio to receive alerts."
        } else {
            await service.cancelAllEpisodeAlerts()
            scheduler.clearScheduled()
        }
    }

    private func refresh() async {
        status = "Checking TMDB for upcoming episodes…"
        await scheduler.refresh()
        status = preferences.lastMessage
    }
}
