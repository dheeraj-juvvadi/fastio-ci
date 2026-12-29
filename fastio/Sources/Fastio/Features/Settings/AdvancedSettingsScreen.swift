import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Advanced (source settings/AdvancedSettingsPage.kt)
//
// Source sections: startup, diagnostics and cache. Voluntary MetricKit reporting
// and manual diagnostics exports have separate inputs and delivery paths.

struct AdvancedSettingsScreen: View {
    let onBack: () -> Void
    let maintenanceOnly: Bool
    @Environment(\.settingsLedger) private var ledger
    @Environment(\.screenIsActive) private var active
    @ObservedObject private var appearanceStore = AppearanceStore.shared
    private let settings = Settings.shared
    @ObservedObject private var crashes = CrashReporting.shared

    @State private var refreshed = false
    @State private var pruning = false
    @State private var usage = CacheUsage()
    @State private var cacheRevision: UInt64 = 0
    @State private var cacheStatus: String?
    @State private var exportMessage: String?
    @State private var includePlayerLog = false
    @AppStorage(PreheatPreferences.debugKey) private var preheatDebug = PreheatPreferences.debugByDefault

    init(onBack: @escaping () -> Void) {
        self.init(onBack: onBack, maintenanceOnly: false)
    }

    init(onBack: @escaping () -> Void, maintenanceOnly: Bool) {
        self.onBack = onBack
        self.maintenanceOnly = maintenanceOnly
    }

    var body: some View {
        SettingsPageChrome(title: maintenanceOnly ? "Local controls and diagnostics" : "Advanced", onBack: onBack) {
            if !maintenanceOnly { startupControls }
            if ledger == nil { DiscordPresenceSettings() }
            if !maintenanceOnly { SoftwareUpdateSettings() }
            AgentControlSettings()
            diagnostics
            SettingsSection(title: "Developer") {
                SettingsGroup {
                    SettingsSwitchRow(
                        title: "Show Preheat predictions",
                        subtitle: "Outline the predicted target and show accuracy and lead time for this window. Pointer data stays on this Mac.",
                        isOn: $preheatDebug
                    )
                }
            }
            cache
        }
        .task(id: active ? cacheRevision : nil, priority: .utility) {
            guard active, let next = await CacheUsage.measure(), !Task.isCancelled else { return }
            if usage != next { usage = next }
        }
        .onDisappear { includePlayerLog = false }
    }

    @ViewBuilder
    private var startupControls: some View {
        SettingsSection(title: "Startup") {
            SettingsGroup {
                SettingsSwitchRow(
                    title: "Remember last profile",
                    subtitle: "Reopen on the profile that was active when you quit.",
                    isOn: Binding(
                        get: { appearanceStore.settings.rememberLastProfile },
                        set: { appearanceStore.settings.rememberLastProfile = $0 }
                    )
                )
            }
        }

        SettingsSection(title: "Controller") {
            SettingsGroup {
                SettingsSwitchRow(
                    title: "Controller Input",
                    subtitle: "Use a gamepad to navigate and control playback. Turn this off if another app maps your controller to keyboard shortcuts.",
                    isOn: $appearanceStore.settings.controllerInputEnabled
                )
                SettingsSwitchRow(
                    title: "Controller & Keyboard Sounds",
                    subtitle: "Play audio feedback during keyboard and controller navigation.",
                    isOn: $appearanceStore.settings.controllerNavigationSounds
                )
            }
        }
    }

    private var diagnostics: some View {
        SettingsSection(title: "Diagnostics") {
            SettingsGroup {
                if let summary = crashes.previousRun {
                    SettingsStaticRow(title: "Previous launch", subtitle: summary.text + " This summary is only shared if you export it.",
                                      systemImage: "stethoscope") {
                        Button("Dismiss") { crashes.dismissPreviousRun() }
                            .accessibilityLabel("Dismiss previous launch summary")
                    }
                }
                if let endpoint = crashes.endpoint {
                    SettingsSwitchRow(title: "Share crash reports",
                        subtitle: "Send crash codes, app version and Fastio stack offsets to " + (endpoint.host ?? "the publisher")
                            + ". Applies to all profiles on this Mac.",
                        isOn: Binding(get: { crashes.enabled }, set: { crashes.setEnabled($0) }))
                } else {
                    SettingsInfoRow(text: "Crash sharing is unavailable in this build. You can export local diagnostics below.",
                                    symbol: "stethoscope")
                }
                if let notice = crashes.notice { SettingsInfoRow(text: notice, symbol: "exclamationmark.circle") }
                SettingsSwitchRow(title: "Include player log in export",
                                  subtitle: "The log may contain titles, URLs and file paths. Known tokens are redacted.",
                                  isOn: $includePlayerLog)
                SettingsNavigationRow(
                    title: "Export diagnostics",
                    subtitle: exportMessage
                        ?? "Save the app version, cache sizes and any previous launch summary to a file.",
                    showsChevron: false,
                    action: exportDiagnostics
                )
                SettingsNavigationRow(
                    title: "Reveal player log",
                    subtitle: "Show the log file in Finder.",
                    showsChevron: false,
                    action: revealPlayerLog
                )
            }
        }
    }

    private var cache: some View {
        SettingsSection(title: "Cache") {
            SettingsGroup {
                SettingsNavigationRow(
                    title: "Remove expired responses",
                    subtitle: pruning ? "Checking saved responses…" : "Keep usable metadata and remove expired or outdated cache files.",
                    showsChevron: false, enabled: !pruning, action: pruneResponses
                )
                cacheRow("Images", detail: "Artwork and thumbnails", bytes: usage.images, kind: .images)
                cacheRow("Metadata & streams", detail: "Addon, catalog and debrid responses", bytes: usage.http, kind: .http)
                cacheRow("Network responses", detail: "Shared URLSession cache", bytes: usage.network, kind: .network)
                SettingsNavigationRow(
                    title: "Refresh continue watching",
                    subtitle: refreshed
                        ? "Refreshed."
                        : "Discard in-memory drift and reload this profile's saved rows.",
                    showsChevron: false,
                    action: {
                        settings.saveNow()
                        settings.restoreActiveWatchHistory()
                        refreshed = true
                    }
                )
                if let cacheStatus {
                    SettingsInfoRow(text: cacheStatus, symbol: "checkmark.circle")
                }
            }
        }
    }

    // MARK: - Cache rows

    private func cacheRow(_ title: String, detail: String, bytes: Int64, kind: CacheKind) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(FFont.body.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text("\(detail) · \(DownloadFormat.bytes(bytes))")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
            }
            Spacer(minLength: 12)
            SettingsDangerButton(title: "Clear", confirmationTitle: "Click again to clear") { clear(kind) }
                .disabled(bytes == 0)
                .help("\(kind.explanation) This cannot be undone.")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .modifier(SettingsRowHighlight(title: title))
    }

    private func pruneResponses() {
        guard !pruning else { return }
        pruning = true
        Task(priority: .utility) {
            let removed = await ResponseCache.shared.pruneDisk()
            cacheStatus = removed == 1 ? "Removed one response." : "Removed \(removed) responses."
            cacheRevision &+= 1
            pruning = false
        }
    }

    private func clear(_ kind: CacheKind) {
        // An explicit clear may finish after leaving this page. Only a visible
        // page starts a new measurement and there is never a periodic poll.
        Task {
            switch kind {
            case .images: await ImagePipeline.shared.clearDiskCache()
            case .http: await ResponseCache.shared.clearAll()
            case .network: await CacheUsage.clearNetwork()
            }
            cacheRevision &+= 1
            let message = "Cleared \(kind.title.lowercased()) cache."
            if cacheStatus != message { cacheStatus = message }
        }
    }

    private struct CacheUsage: Equatable, Sendable {
        var images: Int64 = 0
        var http: Int64 = 0
        var network: Int64 = 0

        @concurrent static func clearNetwork() async {
            URLCache.shared.removeAllCachedResponses()
        }

        @concurrent static func measure() async -> Self? {
            guard !Task.isCancelled, let images = directorySize(ImagePipeline.diskDirectory) else { return nil }
            var http: Int64 = 0
            if let url = ResponseCache.diskDirectory {
                guard let size = directorySize(url) else { return nil }
                http = size
            }
            guard !Task.isCancelled else { return nil }
            return Self(images: images, http: http, network: Int64(URLCache.shared.currentDiskUsage))
        }

        private static func directorySize(_ url: URL) -> Int64? {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
            guard let enumerator = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
            ) else { return 0 }
            var total: Int64 = 0
            while !Task.isCancelled {
                let bytes = autoreleasepool { () -> Int64? in
                    guard let file = enumerator.nextObject() as? URL else { return nil }
                    guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { return 0 }
                    return Int64(values.fileSize ?? 0)
                }
                guard let bytes else { return total }
                total += bytes
            }
            return nil
        }
    }

    // MARK: - Diagnostics

    private func exportDiagnostics() {
        defer { includePlayerLog = false }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "fastio-diagnostics-\(Self.stamp()).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = diagnosticsText()
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            exportMessage = "Saved diagnostics."
        } catch {
            exportMessage = "Couldn’t save diagnostics. Choose a writable location and try again."
        }
    }

    private func revealPlayerLog() {
        let directory = StoreLocation.directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("player.log")
        if FileManager.default.fileExists(atPath: log.path) {
            NSWorkspace.shared.activateFileViewerSelecting([log])
        } else {
            NSWorkspace.shared.open(directory)
        }
    }

    private func diagnosticsText() -> String {
        var lines = [
            "fastio diagnostics",
            "version \(AppVersion.display) (\(AppVersion.build))",
            "generated \(ISO8601DateFormatter().string(from: Date()))",
            "profiles \(settings.profiles.count)",
            "downloads \(DownloadManager.shared.items.count)",
            "cache images \(DownloadFormat.bytes(usage.images))",
            "cache http \(DownloadFormat.bytes(usage.http))",
            "cache network \(DownloadFormat.bytes(usage.network))"
        ]
        if let summary = crashes.previousRun { lines.append("previous launch \(summary.text)") }
        if includePlayerLog {
            lines.append(contentsOf: ["", "---- player.log (tail) ----", Self.playerLogTail()])
        }
        return lines.joined(separator: "\n")
    }

    private static func playerLogTail(limit: Int = 256 * 1024) -> String {
        let url = StoreLocation.directory.appendingPathComponent("player.log")
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return "(no player log)"
        }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(limit) ? size - UInt64(limit) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        return LogRedaction.redact(String(decoding: data, as: UTF8.self))
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter.string(from: Date())
    }

    // MARK: - Cache kinds

    private enum CacheKind: String, Identifiable {
        case images
        case http
        case network

        var id: String { rawValue }

        var title: String {
            switch self {
            case .images: return "Image"
            case .http: return "Metadata & streams"
            case .network: return "Network responses"
            }
        }

        var explanation: String {
            switch self {
            case .images:
                return "Artwork and thumbnails will download again as they are shown."
            case .http:
                return "Addon, catalog and debrid responses will be fetched again on the next request."
            case .network:
                return "Cached HTTP responses will be fetched again on the next request."
            }
        }
    }
}
