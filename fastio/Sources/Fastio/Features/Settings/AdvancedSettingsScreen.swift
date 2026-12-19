import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Advanced (source settings/AdvancedSettingsPage.kt)
//
// Source sections: startup, diagnostics and cache. Voluntary MetricKit reporting
// and manual diagnostics exports have separate inputs and delivery paths.

struct AdvancedSettingsScreen: View {
    let onBack: () -> Void
    @Environment(\.settingsLedger) private var ledger
    @ObservedObject private var appearanceStore = AppearanceStore.shared
    private let settings = Settings.shared
    @ObservedObject private var crashes = CrashReporting.shared

    @State private var refreshed = false
    @State private var imageBytes: Int64 = 0
    @State private var httpBytes: Int64 = 0
    @State private var networkBytes: Int64 = 0
    @State private var cacheStatus: String?
    @State private var exportMessage: String?

    var body: some View {
        SettingsPageChrome(title: "Advanced", onBack: onBack) {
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

            if ledger == nil { DiscordPresenceSettings() }

            SoftwareUpdateSettings()

            AgentControlSettings()

            SettingsSection(title: "Diagnostics") {
                SettingsGroup {
                    if let endpoint = crashes.endpoint {
                        SettingsSwitchRow(title: "Share crash reports",
                            subtitle: "Send crash codes, app version and Fastio stack offsets to " + (endpoint.host ?? "the publisher")
                                + ". Applies to all profiles on this Mac.",
                            isOn: Binding(get: { crashes.enabled }, set: { crashes.setEnabled($0) }))
                    } else {
                        SettingsInfoRow(text: "Crash reporting is unavailable in this build. You can export local diagnostics below.",
                                        symbol: "stethoscope")
                    }
                    if let notice = crashes.notice { SettingsInfoRow(text: notice, symbol: "exclamationmark.circle") }
                    SettingsNavigationRow(
                        title: "Export diagnostics",
                        subtitle: exportMessage
                            ?? "Version, cache sizes and the recent player log (tokens redacted).",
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

            SettingsSection(title: "Cache") {
                SettingsGroup {
                    cacheRow("Images", detail: "Artwork and thumbnails", bytes: imageBytes, kind: .images)
                    cacheRow("Metadata & streams", detail: "Addon, catalog and debrid responses", bytes: httpBytes, kind: .http)
                    cacheRow("Network responses", detail: "Shared URLSession cache", bytes: networkBytes, kind: .network)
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
        .task { refreshCacheStats() }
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

    private func refreshCacheStats() {
        imageBytes = Self.directorySize(ImagePipeline.diskDirectory)
        httpBytes = ResponseCache.diskDirectory.map(Self.directorySize) ?? 0
        networkBytes = Int64(URLCache.shared.currentDiskUsage)
    }

    private func clear(_ kind: CacheKind) {
        switch kind {
        case .images:
            Task {
                await ImagePipeline.shared.clearDiskCache()
                refreshCacheStats()
            }
        case .http:
            Task {
                await ResponseCache.shared.clearAll()
                refreshCacheStats()
            }
        case .network:
            URLCache.shared.removeAllCachedResponses()
            refreshCacheStats()
        }
        cacheStatus = "Cleared \(kind.title.lowercased()) cache."
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: keys)
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: - Diagnostics

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "fastio-diagnostics-\(Self.stamp()).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = diagnosticsText()
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            exportMessage = "Exported to \(url.lastPathComponent)."
        } catch {
            exportMessage = "Export failed: \(LogRedaction.redact(error.localizedDescription))"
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
            "cache images \(DownloadFormat.bytes(imageBytes))",
            "cache http \(DownloadFormat.bytes(httpBytes))",
            "cache network \(DownloadFormat.bytes(networkBytes))",
            "",
            "---- player.log (tail) ----"
        ]
        lines.append(Self.playerLogTail())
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
