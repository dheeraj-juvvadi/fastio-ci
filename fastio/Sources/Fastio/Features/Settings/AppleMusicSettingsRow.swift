import Combine
import SwiftUI

struct AppleMusicSettingsRow: View {
    private struct Owner: Identifiable { let id: UUID }
    @State private var owner: Owner?

    var body: some View {
        SettingsNavigationRow(title: "Apple Music", subtitle: "Music used for film suggestions on this Mac",
                              systemImage: "music.note", enabled: Settings.shared.activeProfileID != nil) {
            if let profile = Settings.shared.activeProfileID { owner = Owner(id: profile) }
        }
        .sheet(item: $owner) { AppleMusicSettingsSheet(profile: $0.id) }
        .onReceive(Settings.shared.$activeProfileID.removeDuplicates()) { profile in
            if let owner, owner.id != profile { self.owner = nil }
        }
    }
}

struct AppleMusicSettingsSheet: View {
    private enum Action { case check, importLibrary, forget }
    let profile: UUID
    var connection: MusicLibraryConnection = .shared
    @Environment(\.dismiss) private var dismiss
    @State private var action: Action? = .check
    @State private var count: Int?
    @State private var problem: MusicLibraryConnection.Problem?
    @State private var confirmForget = false
    @State private var exportBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Text("Apple Music").font(FFont.page).accessibilityAddTraits(.isHeader)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close Apple Music") { dismiss() }
            }
            HStack {
                Text("This profile").font(FFont.body.weight(.semibold))
                Spacer()
                if action != nil { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Text(status).monospacedDigit().foregroundStyle(Theme.ink2)
            }
            .accessibilityElement(children: .combine)
            VStack(alignment: .leading, spacing: 8) {
                Text("Fastio uses composers or artists, albums, play counts and dates from up to 200 songs to suggest films in For You. Imports stay on this Mac and only update when you choose.")
                if let problem {
                    Text(message(for: problem)).foregroundStyle(Theme.warn)
                }
            }
            .font(FFont.body).foregroundStyle(Theme.ink2)
            .fixedSize(horizontal: false, vertical: true)
            MusicExportSection(profile: profile, connection: connection, savedCount: count, busy: $exportBusy) { imported in
                count = imported
                problem = nil
            }
            .disabled(action != nil || problem == .storage)
            if !exportBusy {
                HStack(spacing: 12) {
                    if count != nil || problem == .storage {
                        PillButton(title: "Forget…", height: 36, accessibilityTitle: "Forget this profile’s music import") {
                            confirmForget = true
                        }
                    }
                    Spacer()
                    if connection.canImport {
                        PillButton(title: count == nil ? "Import music" : "Refresh music", height: 36, isOn: true) {
                            action = .importLibrary
                        }
                    } else {
                        PillButton(title: "Done", height: 36) { dismiss() }
                    }
                }
                .disabled(action != nil)
            }
        }
        .font(FFont.body)
        .foregroundStyle(Theme.ink)
        .padding(24)
        .frame(width: 460, alignment: .leading)
        .background(Theme.canvas)
        .environment(\.flatControls, true)
        .onExitCommand { dismiss() }
        .onReceive(AuthStore.shared.$state.map(\.userId).removeDuplicates().dropFirst()) { _ in dismiss() }
        .task(id: action) { await perform(action) }
        .alert("Forget this profile’s music import?", isPresented: $confirmForget) {
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) { action = .forget }
        } message: {
            Text("Fastio will delete the imported data for this profile. Your Apple Music library and system permission will stay unchanged.")
        }
    }

    private var status: String {
        switch action {
        case .check: return "Checking…"
        case .importLibrary: return "Importing…"
        case .forget: return "Removing…"
        case nil:
            if problem == .storage { return "Couldn’t check import" }
            guard let count else { return "Off" }
            return count == 1 ? "1 song imported" : "\(count) songs imported"
        }
    }

    private func message(for problem: MusicLibraryConnection.Problem) -> String {
        switch problem {
        case .disabled: return "Apple Music import is unavailable."
        case .denied: return "To import music, allow Fastio to access your media library in System Settings."
        case .restricted: return "Media library access is restricted on this Mac."
        case .readFailed: return "Fastio couldn’t read your library. Try again later."
        case .storage: return "Fastio couldn’t access this profile’s saved music. Try again."
        case .busy: return "Another import is in progress. Try again when it finishes."
        }
    }

    private func perform(_ action: Action?) async {
        guard let action else { return }
        problem = nil
        do {
            switch action {
            case .check: count = try await connection.savedCount(for: profile)
            case .importLibrary: count = try await connection.importLibrary(for: profile)
            case .forget:
                try await connection.forget(for: profile)
                count = nil
            }
        } catch is CancellationError {
            dismiss()
        } catch {
            problem = error as? MusicLibraryConnection.Problem ?? .storage
        }
        self.action = nil
    }
}
