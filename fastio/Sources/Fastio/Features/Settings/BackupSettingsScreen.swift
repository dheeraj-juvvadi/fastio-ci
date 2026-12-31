import SwiftUI
import UniformTypeIdentifiers

// MARK: - Backup & Restore
//
// Not present in the upstream settings tree (the source syncs through the
// account instead), so this is a local document export/import built on the
// same JSON document the app already writes: schemaVersion, profiles,
// activeProfileID, perProfile and appearance. Restore validates the document
// before replacing anything and keeps the previous file as a backup.

struct BackupSettingsScreen: View {
    let onBack: () -> Void
    @ObservedObject private var settings = Settings.shared

    @State private var status: String?
    @State private var statusIsError = false
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var exportDocument: SettingsBackupDocument?

    var body: some View {
        SettingsPageChrome(title: "Backup & Restore", subtitle: "Export or replace profiles, addons and settings on this Mac.", onBack: onBack) {
            SettingsSection(title: "Backup") {
                SettingsGroup {
                    SettingsNavigationRow(
                        title: "Export settings",
                        subtitle: "Write profiles, addons, debrid keys and playback settings to a JSON file.",
                        systemImage: "square.and.arrow.up"
                    ) {
                        export()
                    }
                    SettingsNavigationRow(
                        title: "Restore settings",
                        subtitle: "Replace the current configuration from a previously exported file.",
                        systemImage: "square.and.arrow.down"
                    ) {
                        showingImporter = true
                    }
                }
            }

            if let status {
                SettingsSection(title: "Result") {
                    SettingsGroup {
                        SettingsInfoRow(
                            text: status,
                            symbol: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                    }
                }
            }

            SettingsSection(title: "Data") {
                SettingsGroup {
                    SettingsInfoRow(text: "Settings file: \(StoreLocation.settingsFile.path)")
                    SettingsInfoRow(text: "\(settings.profiles.count) profiles · \(settings.addons.count) addons in the active profile")
                }
            }
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                restore(from: url)
            case .failure(let error):
                setStatus(error.localizedDescription, isError: true)
            }
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: "fastio-settings"
        ) { result in
            switch result {
            case .success(let url):
                setStatus("Exported to \(url.lastPathComponent).", isError: false)
            case .failure(let error):
                setStatus(error.localizedDescription, isError: true)
            }
        }
    }

    private func export() {
        settings.stashActiveWatchHistory()
        settings.saveNow()
        do {
            let data = try Data(contentsOf: StoreLocation.settingsFile)
            exportDocument = SettingsBackupDocument(data: data)
            showingExporter = true
        } catch {
            setStatus("Could not read settings: \(error.localizedDescription)", isError: true)
        }
    }

    private func restore(from url: URL) {
        let needsAccess = url.startAccessingSecurityScopedResource()
        defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let document = try decoder.decode(AppData.self, from: data)
            guard !document.profiles.isEmpty else {
                setStatus("That file contains no profiles.", isError: true)
                return
            }

            // Keep the current document so a restore is reversible.
            let backup = StoreLocation.settingsFile
                .appendingPathExtension("pre-restore-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.copyItem(at: StoreLocation.settingsFile, to: backup)

            // Normalize imported data keys before switching the active stores.
            // Explicit restore keeps the selection saved in the backup.
            let restored = Settings.startupDocument(document)
            settings.profiles = restored.profiles
            settings.perProfile = restored.perProfile
            settings.activeProfileID = document.restoredProfileID
            settings.appearance = document.appearance
            settings.restoreActiveWatchHistory()
            settings.saveNow()

            setStatus("Restored \(settings.profiles.count) profiles.", isError: false)
        } catch {
            setStatus("Not a valid fastio settings file: \(error.localizedDescription)", isError: true)
        }
    }

    private func setStatus(_ message: String, isError: Bool) {
        status = message
        statusIsError = isError
    }
}

struct SettingsBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
